import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'group_api.dart';
import 'group_store.dart';

enum MediaKind { photo, video }

/// A photo or video attached to a chat message.
class ChatMedia {
  ChatMedia({
    required this.kind,
    this.path,
    this.fileName,
    this.bytes,
    this.durationMs,
    this.uploaded = false,
  });

  final MediaKind kind;

  /// Where it is on the server ("CODE/random.jpg"); null until a ticket.
  String? path;

  /// The copy on this phone (in the chat media folder), for own messages.
  final String? fileName;
  final int? bytes;
  final int? durationMs;

  /// The file is on the server; only the message is left to send.
  bool uploaded;

  String get ext {
    final source = fileName ?? path ?? '';
    final dot = source.lastIndexOf('.');
    final e = dot < 0 ? '' : source.substring(dot + 1).toLowerCase();
    if (e.isNotEmpty) return e;
    return kind == MediaKind.video ? 'mp4' : 'jpg';
  }

  String get contentType => switch (ext) {
        'png' => 'image/png',
        'heic' => 'image/heic',
        'mov' => 'video/quicktime',
        'mp4' => 'video/mp4',
        _ => 'image/jpeg',
      };

  /// What the server gets with the message.
  Map<String, dynamic> toServer() => {
        'path': path,
        'kind': kind.name,
        'bytes': ?bytes,
        'duration_ms': ?durationMs,
      };

  Map<String, dynamic> toJson() => {
        ...toServer(),
        'file': fileName,
        'uploaded': uploaded,
      };

  static ChatMedia? fromJson(Object? j) {
    if (j is! Map<String, dynamic>) return null;
    return ChatMedia(
      kind: j['kind'] == 'video' ? MediaKind.video : MediaKind.photo,
      path: j['path'] as String?,
      fileName: j['file'] as String?,
      bytes: (j['bytes'] as num?)?.toInt(),
      durationMs: (j['duration_ms'] as num?)?.toInt(),
      uploaded: j['uploaded'] as bool? ?? false,
    );
  }
}

/// One message in a group chat.
class ChatMessage {
  const ChatMessage({
    required this.clientId,
    required this.memberId,
    required this.name,
    required this.body,
    required this.writtenAt,
    this.id,
    this.media,
  });

  final ChatMedia? media;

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
        media: ChatMedia.fromJson(j['media']),
      );

  /// The server's copy of a message this phone sent: keeps the local file.
  ChatMessage withLocalFileOf(ChatMessage sent) {
    final mine = sent.media?.fileName;
    final m = media;
    if (mine == null || m == null) return this;
    return ChatMessage(
      id: id,
      clientId: clientId,
      memberId: memberId,
      name: name,
      body: body,
      writtenAt: writtenAt,
      media: ChatMedia(
        kind: m.kind,
        path: m.path,
        fileName: mine,
        bytes: m.bytes,
        durationMs: m.durationMs,
        uploaded: true,
      ),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'client_id': clientId,
        'member_id': memberId,
        'name': name,
        'body': body,
        'written_at': writtenAt.toUtc().toIso8601String(),
        'media': media?.toJson(),
      };
}

/// Chat of one group, kept on the phone: received messages and the ones
/// still waiting for a signal.
class ChatState {
  ChatState({
    List<ChatMessage>? received,
    List<ChatMessage>? outbox,
    this.lastReadId = 0,
    List<int>? toDelete,
    List<String>? filesToDelete,
    this.deletedSince,
  })  : received = received ?? [],
        outbox = outbox ?? [],
        toDelete = toDelete ?? [],
        filesToDelete = filesToDelete ?? [];

  /// Messages this phone deleted while offline: to tell the server.
  final List<int> toDelete;

  /// Server files of deleted messages still to remove from storage.
  final List<String> filesToDelete;

  /// Server time of the last check for messages others deleted.
  String? deletedSince;

  /// Kept on the phone per group.
  static const maxKept = 500;

  final List<ChatMessage> received;
  final List<ChatMessage> outbox;
  int lastReadId;

  int get lastId => received.isEmpty ? 0 : received.last.id!;

  /// Everything to show, oldest first; unsent messages at the end.
  List<ChatMessage> get all => [...received, ...outbox];

  int unreadFrom(String myId) => received.where((m) => m.id! > lastReadId && m.memberId != myId).length;

  /// Drops messages deleted on the server. Returns the removed ones.
  List<ChatMessage> removeIds(Iterable<int> ids) {
    final set = ids.toSet();
    final gone = received.where((m) => set.contains(m.id)).toList();
    received.removeWhere((m) => set.contains(m.id));
    return gone;
  }

  /// Adds messages from the server, drops their copies from the outbox.
  void addReceived(List<ChatMessage> messages) {
    final known = {for (final m in received) m.id};
    final local = {for (final m in outbox) m.clientId: m};
    final deleting = toDelete.toSet();
    for (final m in messages) {
      if (m.id == null || known.contains(m.id) || deleting.contains(m.id)) continue;
      final own = local[m.clientId];
      received.add(own == null ? m : m.withLocalFileOf(own));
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
        'to_delete': toDelete,
        'files_to_delete': filesToDelete,
        'deleted_since': deletedSince,
      };

  factory ChatState.fromJson(Map<String, dynamic> j) => ChatState(
        received: [for (final m in j['received'] as List? ?? const []) ChatMessage.fromJson(m as Map<String, dynamic>)],
        outbox: [for (final m in j['outbox'] as List? ?? const []) ChatMessage.fromJson(m as Map<String, dynamic>)],
        lastReadId: (j['last_read'] as num?)?.toInt() ?? 0,
        toDelete: [for (final id in j['to_delete'] as List? ?? const []) (id as num).toInt()],
        filesToDelete: [for (final p in j['files_to_delete'] as List? ?? const []) p as String],
        deletedSince: j['deleted_since'] as String?,
      );
}

/// Group chat for the open group. Messages written without a signal wait on
/// the phone and go out on the next sync; nothing is lost on a restart.
class GroupChat extends ChangeNotifier {
  GroupChat(this._api, {Future<Directory> Function()? mediaDir}) : _mediaDirFn = mediaDir ?? _defaultMediaDir;

  final GroupApi _api;
  final Future<Directory> Function() _mediaDirFn;

  /// Photos are cut to this size and quality when picked (~200–400 KB).
  static const photoMaxSide = 1600.0;
  static const photoQuality = 70;

  /// Videos must fit these limits: the free server keeps 1 GB in all.
  static const videoMaxDuration = Duration(seconds: 30);
  static const maxFileBytes = 25 * 1024 * 1024;

  static Future<Directory> _defaultMediaDir() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}/chat_media');
  }

  Directory? _mediaDir;

  /// The folder with photos and videos this phone sent.
  Future<Directory> mediaDir() async {
    final d = _mediaDir ??= await _mediaDirFn();
    if (!await d.exists()) await d.create(recursive: true);
    return d;
  }

  /// The file on this phone for [m], if there is one.
  Future<File?> localFile(ChatMedia m) async {
    final name = m.fileName;
    if (name == null) return null;
    final f = File('${(await mediaDir()).path}/$name');
    return await f.exists() ? f : null;
  }

  /// Link to the server copy.
  String? mediaUrl(ChatMedia m) => m.path == null ? null : _api.mediaUrl(m.path!);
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

  /// Puts a photo or video in the outbox and tries to send it right away.
  /// The file is copied into the app, so it survives a restart. Returns an
  /// error text if the file does not fit, otherwise null.
  Future<String?> sendMedia(File file, MediaKind kind, {Duration? duration, String caption = ''}) async {
    final me = _me;
    if (_code == null || me == null) return null;
    final size = await file.length();
    if (size > maxFileBytes) {
      return 'Файл ${(size / 1024 / 1024).toStringAsFixed(0)} МБ, можно до 25 МБ. Сними видео покороче.';
    }
    if (kind == MediaKind.video && duration != null && duration > videoMaxDuration + const Duration(seconds: 1)) {
      return 'Видео ${duration.inSeconds} с, можно до ${videoMaxDuration.inSeconds} с.';
    }
    final clientId = _newClientId();
    final dot = file.path.lastIndexOf('.');
    var ext = dot < 0 ? '' : file.path.substring(dot + 1).toLowerCase();
    if (!const {'jpg', 'jpeg', 'png', 'heic', 'mp4', 'mov'}.contains(ext)) {
      ext = kind == MediaKind.video ? 'mp4' : 'jpg';
    }
    final name = '$clientId.$ext';
    await file.copy('${(await mediaDir()).path}/$name');
    _state.outbox.add(ChatMessage(
      clientId: clientId,
      memberId: me.memberId,
      name: me.name,
      body: caption.trim(),
      writtenAt: DateTime.now(),
      media: ChatMedia(kind: kind, fileName: name, bytes: size, durationMs: duration?.inMilliseconds),
    ));
    await _save();
    notifyListeners();
    await sync();
    return null;
  }

  /// Removes a message that has not gone out yet.
  Future<void> cancel(ChatMessage m) async {
    _state.outbox.removeWhere((x) => x.clientId == m.clientId);
    final media = m.media;
    if (media != null) {
      try {
        await (await localFile(media))?.delete();
      } on Object {
        // Already gone.
      }
    }
    await _save();
    notifyListeners();
  }

  /// Can this phone delete [m] (own message, or any for the leader)?
  bool canDelete(ChatMessage m, {required bool isLeader}) => m.memberId == myId || isLeader;

  /// Deletes a sent message for everyone: its text, photo or video. Without
  /// a signal it disappears here at once and from the others later.
  Future<void> delete(ChatMessage m) async {
    if (m.pending) {
      await cancel(m);
      return;
    }
    final id = m.id!;
    _state.removeIds([id]);
    if (!_state.toDelete.contains(id)) _state.toDelete.add(id);
    await _deleteLocal(m);
    await _save();
    notifyListeners();
    await sync();
  }

  Future<void> _deleteLocal(ChatMessage m) async {
    final media = m.media;
    if (media == null) return;
    try {
      await (await localFile(media))?.delete();
    } on Object {
      // Already gone.
    }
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
      for (final id in List.of(_state.toDelete)) {
        try {
          final path = await _api.deleteMessage(code, me.memberId, me.token, id);
          if (path != null && !_state.filesToDelete.contains(path)) _state.filesToDelete.add(path);
        } on GroupException catch (e) {
          // Not allowed (someone else's message): show it again on next fetch.
          note = e.message;
        }
        _state.toDelete.remove(id);
        await _save();
      }
      for (final path in List.of(_state.filesToDelete)) {
        await _api.deleteMedia(path);
        _state.filesToDelete.remove(path);
        await _save();
      }
      for (final m in List.of(_state.outbox)) {
        final media = m.media;
        if (media != null) {
          if (media.path == null) {
            media.path = await _api.mediaTicket(code, me.memberId, me.token, media.ext);
            await _save();
          }
          if (!media.uploaded) {
            final file = await localFile(media);
            if (file == null) {
              // The file is gone from the phone: nothing to send.
              _state.outbox.removeWhere((x) => x.clientId == m.clientId);
              await _save();
              continue;
            }
            await _api.uploadMedia(media.path!, await file.readAsBytes(), media.contentType);
            media.uploaded = true;
            await _save();
            notifyListeners();
          }
        }
        final sent = await _api.sendMessage(code, me.memberId, me.token, m.clientId, m.body, m.writtenAt,
            media: media?.toServer());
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
      final (deleted, serverTime) = await _api.deletedMessages(code, me.memberId, me.token, _state.deletedSince);
      if (_code != code) return false;
      for (final m in _state.removeIds(deleted)) {
        await _deleteLocal(m);
      }
      _state.deletedSince = serverTime;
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
