import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'group_api.dart';
import 'group_store.dart';

/// One message in a group chat.
class ChatMessage {
  const ChatMessage({
    required this.clientId,
    required this.memberId,
    required this.name,
    required this.body,
    required this.writtenAt,
    this.id,
  });

  /// Server number; null while the message waits to be sent.
  final int? id;

  /// Made by the phone that wrote it, so a resend never doubles it.
  final String clientId;
  final String memberId;
  final String name;
  final String body;

  /// When the author pressed "send".
  final DateTime writtenAt;

  bool get pending => id == null;

  factory ChatMessage.fromJson(Map<String, dynamic> j) => ChatMessage(
        id: (j['id'] as num?)?.toInt(),
        clientId: j['client_id'] as String,
        memberId: j['member_id'] as String,
        name: j['name'] as String? ?? '',
        body: j['body'] as String,
        writtenAt: DateTime.tryParse((j['written_at'] ?? j['created_at'] ?? '') as String) ?? DateTime.now(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'client_id': clientId,
        'member_id': memberId,
        'name': name,
        'body': body,
        'written_at': writtenAt.toUtc().toIso8601String(),
      };
}

/// Chat of one group, kept on the phone: received messages and the ones
/// still waiting for a signal.
class ChatState {
  ChatState({List<ChatMessage>? received, List<ChatMessage>? outbox, this.lastReadId = 0})
      : received = received ?? [],
        outbox = outbox ?? [];

  /// Kept on the phone per group.
  static const maxKept = 500;

  final List<ChatMessage> received;
  final List<ChatMessage> outbox;
  int lastReadId;

  int get lastId => received.isEmpty ? 0 : received.last.id!;

  /// Everything to show, oldest first; unsent messages at the end.
  List<ChatMessage> get all => [...received, ...outbox];

  int unreadFrom(String myId) => received.where((m) => m.id! > lastReadId && m.memberId != myId).length;

  /// Adds messages from the server, drops their copies from the outbox.
  void addReceived(List<ChatMessage> messages) {
    final known = {for (final m in received) m.id};
    for (final m in messages) {
      if (m.id == null || known.contains(m.id)) continue;
      received.add(m);
      known.add(m.id);
    }
    received.sort((a, b) => a.id!.compareTo(b.id!));
    if (received.length > maxKept) received.removeRange(0, received.length - maxKept);
    final sent = {for (final m in messages) m.clientId};
    outbox.removeWhere((m) => sent.contains(m.clientId));
  }

  Map<String, dynamic> toJson() => {
        'received': [for (final m in received) m.toJson()],
        'outbox': [for (final m in outbox) m.toJson()],
        'last_read': lastReadId,
      };

  factory ChatState.fromJson(Map<String, dynamic> j) => ChatState(
        received: [for (final m in j['received'] as List? ?? const []) ChatMessage.fromJson(m as Map<String, dynamic>)],
        outbox: [for (final m in j['outbox'] as List? ?? const []) ChatMessage.fromJson(m as Map<String, dynamic>)],
        lastReadId: (j['last_read'] as num?)?.toInt() ?? 0,
      );
}

/// Group chat for the open group. Messages written without a signal wait on
/// the phone and go out on the next sync; nothing is lost on a restart.
class GroupChat extends ChangeNotifier {
  GroupChat(this._api);

  final GroupApi _api;
  String? _code;
  Identity? _me;
  ChatState _state = ChatState();
  bool _syncing = false;
  String? note;

  String? get code => _code;
  List<ChatMessage> get messages => _state.all;
  int get unread => _me == null ? 0 : _state.unreadFrom(_me!.memberId);
  String? get myId => _me?.memberId;

  static String _key(String code) => 'chat_v1_$code';

  /// Switches to the chat of [code] (null: no group open).
  Future<void> open(String? code, Identity? me) async {
    _me = me;
    if (code == _code) return;
    _code = code;
    note = null;
    _state = ChatState();
    if (code != null) {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(code));
      if (raw != null) {
        try {
          _state = ChatState.fromJson(jsonDecode(raw) as Map<String, dynamic>);
        } on Object {
          _state = ChatState();
        }
      }
    }
    notifyListeners();
  }

  /// Forgets the chat of a group this phone left.
  static Future<void> forget(String code) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key(code));
  }

  Future<void> _save() async {
    final code = _code;
    if (code == null) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key(code), jsonEncode(_state.toJson()));
  }

  /// Puts a message in the outbox and tries to send it right away.
  Future<void> send(String text) async {
    final me = _me;
    final body = text.trim();
    if (_code == null || me == null || body.isEmpty) return;
    _state.outbox.add(ChatMessage(
      clientId: _newClientId(),
      memberId: me.memberId,
      name: me.name,
      body: body.length > 2000 ? body.substring(0, 2000) : body,
      writtenAt: DateTime.now(),
    ));
    await _save();
    notifyListeners();
    await sync();
  }

  /// Removes a message that has not gone out yet.
  Future<void> cancel(ChatMessage m) async {
    _state.outbox.removeWhere((x) => x.clientId == m.clientId);
    await _save();
    notifyListeners();
  }

  /// Everything shown counts as read.
  Future<void> markRead() async {
    if (_state.lastReadId == _state.lastId) return;
    _state.lastReadId = _state.lastId;
    await _save();
    notifyListeners();
  }

  /// Sends what waits, then fetches new messages. Returns false without a
  /// signal; the outbox stays for the next try.
  Future<bool> sync() async {
    final code = _code;
    final me = _me;
    if (code == null || me == null || _syncing || !_api.isConfigured) return false;
    _syncing = true;
    try {
      for (final m in List.of(_state.outbox)) {
        final sent = await _api.sendMessage(code, me.memberId, me.token, m.clientId, m.body, m.writtenAt);
        if (_code != code) return false;
        _state.addReceived([ChatMessage.fromJson(sent)]);
        await _save();
        notifyListeners();
      }
      while (true) {
        final rows = await _api.messagesSince(code, me.memberId, me.token, _state.lastId);
        if (_code != code) return false;
        if (rows.isEmpty) break;
        _state.addReceived([for (final r in rows) ChatMessage.fromJson(r)]);
        if (rows.length < 200) break;
      }
      note = null;
      await _save();
      notifyListeners();
      return true;
    } on GroupException catch (e) {
      note = e.message;
      notifyListeners();
      return false;
    } on Object {
      note = _state.outbox.isEmpty ? 'Нет сети' : 'Нет сети: сообщения уйдут, когда появится связь';
      notifyListeners();
      return false;
    } finally {
      _syncing = false;
    }
  }

  static String _newClientId() {
    final r = Random.secure();
    return '${DateTime.now().microsecondsSinceEpoch}-${r.nextInt(1 << 31)}';
  }

  @visibleForTesting
  ChatState get state => _state;
}
