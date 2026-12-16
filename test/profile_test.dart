import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/auth_api.dart';
import 'package:splav_app/src/auth_service.dart';
import 'package:splav_app/src/avatar.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/profile.dart';
import 'package:splav_app/src/profile_page.dart';

http.Response _json(Object o, [int status = 200]) => http.Response.bytes(utf8.encode(jsonEncode(o)), status);

Future<AuthService> _signedIn() async {
  final auth = AuthService(
    api: AuthApi(url: 'https://x', key: 'k', client: MockClient((_) async => fail('auth'))),
  );
  await auth.signedInWith(
    AuthSession.fromAuthResponse({
      'access_token': 'jwt',
      'refresh_token': 'r',
      'expires_in': 3600,
      'user': {
        'id': 'u1',
        'email': 'pasha@example.com',
        'user_metadata': <String, dynamic>{},
        'app_metadata': <String, dynamic>{},
      },
    }),
  );
  return auth;
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('age in Russian', () {
    expect(formatAge(21), '21 год');
    expect(formatAge(23), '23 года');
    expect(formatAge(25), '25 лет');
    expect(formatAge(11), '11 лет');
    expect(formatAge(14), '14 лет');
    expect(formatAge(36), '36 лет');
    expect(formatAge(42), '42 года');
  });

  test('profile is loaded, saved with upsert and kept for offline', () async {
    final requests = <http.Request>[];
    final api = ProfileApi(
      url: 'https://x',
      key: 'k',
      client: MockClient((req) async {
        requests.add(req);
        if (req.method == 'GET') {
          return _json([
            {'user_id': 'u1', 'name': 'Паша', 'birth_year': 1990, 'gender': 'male', 'show_phone': false},
          ]);
        }
        return http.Response('', 201);
      }),
    );
    final p = await api.load('jwt', 'u1');
    expect(p.name, 'Паша');
    expect(p.gender, Gender.male);
    expect(p.ageAt(DateTime(2026, 12, 16)), 36);
    expect(requests.single.url.query, 'select=*&user_id=eq.u1');
    expect(requests.single.headers['Authorization'], 'Bearer jwt');
    expect((await api.cached('u1'))!.name, 'Паша');
    expect(await api.cached('someone-else'), isNull);

    await api.save('jwt', 'u1', const Profile(name: 'Павел', phone: '+375291234567', showPhone: true));
    final post = requests.last;
    expect(post.url.query, 'on_conflict=user_id');
    expect(post.headers['Prefer'], contains('merge-duplicates'));
    final body = jsonDecode(post.body) as Map<String, dynamic>;
    expect(body['user_id'], 'u1');
    expect(body['show_phone'], isTrue);
    expect(body['gender'], isNull);
  });

  test('avatar goes into the user\'s own folder', () async {
    late http.Request sent;
    final api = ProfileApi(
      url: 'https://x',
      key: 'k',
      client: MockClient((req) async {
        sent = req;
        return http.Response('{"Key":"avatars/u1/a.jpg"}', 200);
      }),
    );
    final path = await api.uploadAvatar('jwt', 'u1', [1, 2, 3]);
    expect(path, startsWith('u1/'));
    expect(path, endsWith('.jpg'));
    expect(sent.url.path, '/storage/v1/object/avatars/$path');
    expect(sent.headers['Content-Type'], 'image/jpeg');
    expect(api.urlOf(path), 'https://x/storage/v1/object/public/avatars/$path');
  });

  test('missing server setup is explained', () async {
    final api = ProfileApi(
      url: 'https://x',
      key: 'k',
      client: MockClient((_) async => http.Response('{"statusCode":"404","error":"Bucket not found"}', 400)),
    );
    await expectLater(
      api.uploadAvatar('jwt', 'u1', [1]),
      throwsA(isA<ProfileException>().having((e) => e.message, 'message', contains('profiles.sql'))),
    );
  });

  test('group members\' profiles: phone only when shared', () async {
    final api = GroupApi(
      url: 'https://x',
      key: 'k',
      client: MockClient((req) async {
        expect(req.url.path, '/rest/v1/rpc/trip_member_profiles');
        return _json([
          {'member_id': 'm1', 'name': 'Паша', 'age': 36, 'gender': 'male', 'phone': null, 'avatar_path': 'u1/a.jpg'},
          {'member_id': 'm2', 'name': 'Оля', 'phone': '+375 29 000-00-00'},
        ]);
      }),
    );
    final list = await api.memberProfiles('ABC123', 'm1', 't');
    expect(list.first.phone, isNull);
    expect(list.first.age, 36);
    expect(list.last.phone, '+375 29 000-00-00');

    await MemberProfileCache().save('abc123', list);
    final cached = await MemberProfileCache().load('ABC123');
    expect(cached['m1']!.avatarPath, 'u1/a.jpg');
  });

  testWidgets('profile form: wrong year is caught, then saved', (tester) async {
    tester.view.physicalSize = const Size(1080, 4000);
    addTearDown(tester.view.reset);
    final auth = await _signedIn();
    Map<String, dynamic>? saved;
    final api = ProfileApi(
      url: 'https://x',
      key: 'k',
      client: MockClient((req) async {
        if (req.method == 'GET') return _json([]);
        saved = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response('', 201);
      }),
    );
    Profile? callback;
    await tester.pumpWidget(
      MaterialApp(
        home: ProfilePage(auth: auth, api: api, onSaved: (p) async => callback = p),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('pasha@example.com'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'Имя (так тебя видят в группах)'), 'Паша');
    await tester.enterText(find.widgetWithText(TextField, 'Год рождения'), '19');
    await tester.ensureVisible(find.text('Сохранить'));
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Год рождения: четыре цифры'), findsOneWidget);
    expect(saved, isNull);

    await tester.enterText(find.widgetWithText(TextField, 'Год рождения'), '1990');
    await tester.enterText(find.widgetWithText(TextField, 'Профессия'), 'Инструктор');
    await tester.ensureVisible(find.text('Женский'));
    await tester.tap(find.text('Мужской'));
    await tester.ensureVisible(find.text('Сохранить'));
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(saved!['birth_year'], 1990);
    expect(saved!['gender'], 'male');
    expect(saved!['profession'], 'Инструктор');
    expect(saved!['phone'], isNull);
    expect(saved!['show_phone'], isFalse);
    expect(callback!.name, 'Паша');
    expect(find.text('Профиль сохранён'), findsOneWidget);
  });

  testWidgets('member card shows only what the person shared', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showMemberProfile(
              context,
              name: 'Оля',
              profile: const MemberProfile(memberId: 'm2', age: 23, hobbies: 'байдарки'),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Оля'), findsOneWidget);
    expect(find.text('23 года'), findsOneWidget);
    expect(find.text('байдарки'), findsOneWidget);
    expect(find.byIcon(Icons.phone_outlined), findsNothing);
  });
}
