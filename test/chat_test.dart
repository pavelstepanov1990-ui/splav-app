import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/group_chat.dart';
import 'package:splav_app/src/group_store.dart';

const _me = Identity(memberId: 'M1', token: 't', name: 'Паша');

http.Response _json(Object o) => http.Response.bytes(utf8.encode(jsonEncode(o)), 200);

/// A tiny fake of the two chat functions on the server.
class FakeServer {
  bool online = true;
  final rows = <Map<String, dynamic>>[];
  int sends = 0;
  final uploads = <String, int>{};
  int tickets = 0;

  MockClient get client => MockClient((req) async {
        if (!online) throw http.ClientException('no signal');
        if (req.url.path.contains('/storage/v1/object/trip-media/')) {
          final path = req.url.path.split('/storage/v1/object/trip-media/').last;
          if (uploads.containsKey(path)) return http.Response('{"error":"Duplicate","message":"The resource already exists"}', 409);
          uploads[path] = req.bodyBytes.length;
          return http.Response('{}', 200);
        }
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        if (req.url.path.endsWith('trip_media_ticket')) {
          tickets++;
          return _json('ABC234/file$tickets.${body['p_ext']}');
        }
        if (req.url.path.endsWith('trip_send_message')) {
          sends++;
          final existing = rows.where((r) => r['client_id'] == body['p_client_id']).firstOrNull;
          if (existing != null) return _json(existing);
          final row = {
            'id': rows.length + 1,
            'member_id': body['p_member_id'],
            'client_id': body['p_client_id'],
            'name': 'Паша',
            'body': body['p_body'],
            'written_at': body['p_written_at'],
            'media': body['p_media'],
          };
          rows.add(row);
          return _json(row);
        }
        final after = body['p_after_id'] as int;
        return _json(rows.where((r) => (r['id'] as int) > after).toList());
      });

  void othersWrite(String text) => rows.add({
        'id': rows.length + 1,
        'member_id': 'M2',
        'client_id': 'other-${rows.length}',
        'name': 'Вася',
        'body': text,
        'written_at': DateTime.utc(2027, 1, 20, 12).toIso8601String(),
      });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  GroupApi api(FakeServer s) => GroupApi(url: 'https://x.supabase.co', key: 'k', client: s.client);

  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('chat_media'));
  tearDown(() async => tmp.delete(recursive: true));

  Future<File> photo(int size) async {
    final f = File('${tmp.path}/picked_${DateTime.now().microsecondsSinceEpoch}.jpg');
    await f.writeAsBytes(List.filled(size, 7));
    return f;
  }

  test('a photo taken with no signal waits, then uploads once and is sent', () async {
    final server = FakeServer()..online = false;
    final chat = GroupChat(api(server), mediaDir: () async => Directory('${tmp.path}/media'));
    await chat.open('ABC234', _me);
    expect(await chat.sendMedia(await photo(300000), MediaKind.photo, caption: 'Стоянка'), isNull);
    final m = chat.messages.single;
    expect(m.pending, isTrue);
    expect(m.media!.uploaded, isFalse);
    expect(await chat.localFile(m.media!), isNotNull);

    // Restart on the river, then the signal comes back.
    final again = GroupChat(api(server), mediaDir: () async => Directory('${tmp.path}/media'));
    await again.open('ABC234', _me);
    server.online = true;
    expect(await again.sync(), isTrue);
    expect(server.uploads.values.single, 300000);
    final sent = again.messages.single;
    expect(sent.pending, isFalse);
    expect(sent.body, 'Стоянка');
    expect(sent.media!.path, 'ABC234/file1.jpg');
    // Our own photo still shows from the phone, no download needed.
    expect(await again.localFile(sent.media!), isNotNull);
    expect(again.mediaUrl(sent.media!), 'https://x.supabase.co/storage/v1/object/public/trip-media/ABC234/file1.jpg');

    await again.sync();
    expect(server.uploads, hasLength(1));
    expect(server.rows, hasLength(1));
  });

  test('upload that got through but lost its answer is not repeated as an error', () async {
    final server = FakeServer();
    server.uploads['ABC234/file1.jpg'] = 1; // Already on the server.
    final chat = GroupChat(api(server), mediaDir: () async => Directory('${tmp.path}/media'));
    await chat.open('ABC234', _me);
    await chat.sendMedia(await photo(1000), MediaKind.photo);
    expect(chat.messages.single.pending, isFalse);
  });

  test('too big or too long video is refused before queueing', () async {
    final server = FakeServer();
    final chat = GroupChat(api(server), mediaDir: () async => Directory('${tmp.path}/media'));
    await chat.open('ABC234', _me);
    final long = await photo(1000);
    expect(await chat.sendMedia(long, MediaKind.video, duration: const Duration(seconds: 95)), contains('до 30 с'));
    final big = File('${tmp.path}/big.mp4');
    final raf = await big.open(mode: FileMode.write);
    await raf.setPosition(GroupChat.maxFileBytes + 10);
    await raf.writeByte(0);
    await raf.close();
    expect(await chat.sendMedia(big, MediaKind.video), contains('25 МБ'));
    expect(chat.messages, isEmpty);
  });

  test('a message written with no signal waits and goes out later, once', () async {
    final server = FakeServer()..online = false;
    final chat = GroupChat(api(server));
    await chat.open('ABC234', _me);

    await chat.send('Обед на правом берегу');
    expect(chat.messages.single.pending, isTrue);
    expect(chat.note, contains('уйдут'));

    // The app restarts on the river.
    final again = GroupChat(api(server));
    await again.open('ABC234', _me);
    expect(again.messages.single.pending, isTrue);

    server.online = true;
    expect(await again.sync(), isTrue);
    expect(again.messages.single.pending, isFalse);
    expect(server.rows, hasLength(1));

    // Nothing is sent twice.
    await again.sync();
    expect(server.rows, hasLength(1));
  });

  test('receives others and counts unread', () async {
    final server = FakeServer()
      ..othersWrite('Мы у моста')
      ..othersWrite('Ждём');
    final chat = GroupChat(api(server));
    await chat.open('ABC234', _me);
    await chat.sync();
    expect(chat.messages.map((m) => m.body), ['Мы у моста', 'Ждём']);
    expect(chat.unread, 2);
    await chat.markRead();
    expect(chat.unread, 0);
    server.othersWrite('Плывём');
    await chat.sync();
    expect(chat.unread, 1);
  });

  test('each group has its own chat', () async {
    final server = FakeServer();
    final chat = GroupChat(api(server));
    await chat.open('AAA111', _me);
    await chat.send('для первой');
    await chat.open('BBB222', _me);
    expect(chat.messages, isEmpty);
    await chat.open('AAA111', _me);
    expect(chat.messages.single.body, 'для первой');
    await GroupChat.forget('AAA111');
    await chat.open('BBB222', _me);
    await chat.open('AAA111', _me);
    expect(chat.messages, isEmpty);
  });

  test('an unsent message can be taken back', () async {
    final server = FakeServer()..online = false;
    final chat = GroupChat(api(server));
    await chat.open('ABC234', _me);
    await chat.send('опечатка');
    await chat.cancel(chat.messages.single);
    server.online = true;
    await chat.sync();
    expect(server.sends, 0);
    expect(chat.messages, isEmpty);
  });

  test('blank text is not sent', () async {
    final server = FakeServer();
    final chat = GroupChat(api(server));
    await chat.open('ABC234', _me);
    await chat.send('   ');
    expect(chat.messages, isEmpty);
  });

  test('keeps at most 500 messages on the phone', () {
    final s = ChatState();
    s.addReceived([
      for (var i = 1; i <= 520; i++)
        ChatMessage(id: i, clientId: 'c$i', memberId: 'M2', name: 'В', body: '$i', writtenAt: DateTime(2027)),
    ]);
    expect(s.received, hasLength(500));
    expect(s.received.first.id, 21);
    expect(s.lastId, 520);
  });
}
