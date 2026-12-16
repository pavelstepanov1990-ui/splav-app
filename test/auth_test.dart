import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/auth_api.dart';
import 'package:splav_app/src/auth_service.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/route_store.dart';
import 'package:splav_app/src/route_sync.dart';

Map<String, dynamic> _session({String token = 'access-1', int expiresIn = 3600, String? name}) => {
  'access_token': token,
  'refresh_token': 'refresh-1',
  'expires_in': expiresIn,
  'user': {
    'id': 'user-1',
    'email': 'pasha@example.com',
    'user_metadata': {'name': ?name},
    'app_metadata': {'provider': 'email'},
  },
};

SavedRoute _route(String id, DateTime updated, {String? name, int? offline}) => SavedRoute(
  id: id,
  name: name,
  waypoints: const [GeoPoint(53.9, 27.5), GeoPoint(53.8, 27.6)],
  line: const [GeoPoint(53.9, 27.5), GeoPoint(53.8, 27.6)],
  speedKmh: 4,
  createdAt: DateTime.utc(2026, 12, 1),
  updatedAt: updated,
  offlineRegionId: offline,
);

void main() {
  group('auth api', () {
    test('sign in with email sends the right request and reads the session', () async {
      late http.Request sent;
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'sb_publishable_k',
        client: MockClient((req) async {
          sent = req;
          return http.Response(
            jsonEncode(_session(name: 'Паша')),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final s = await api.signInWithEmail(' pasha@example.com ', 'secret1');
      expect(sent.url.toString(), 'https://x.supabase.co/auth/v1/token?grant_type=password');
      expect(sent.headers['apikey'], 'sb_publishable_k');
      expect(jsonDecode(sent.body), {'email': 'pasha@example.com', 'password': 'secret1'});
      expect(s.userId, 'user-1');
      expect(s.name, 'Паша');
      expect(s.provider, 'email');
      expect(s.label, 'Паша');
    });

    test('sign up asks to confirm email when no session comes back', () async {
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((_) async => http.Response(jsonEncode({'id': 'user-1', 'email': 'a@b.c'}), 200)),
      );
      expect(await api.signUpWithEmail('a@b.c', 'secret1'), isA<ConfirmEmail>());
    });

    test('sign up with a session signs in at once', () async {
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((_) async => http.Response(jsonEncode(_session()), 200)),
      );
      expect(await api.signUpWithEmail('a@b.c', 'secret1'), isA<SignedUp>());
    });

    test('Apple and Google tokens go to the id_token grant with the raw nonce', () async {
      late http.Request sent;
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((req) async {
          sent = req;
          return http.Response(jsonEncode(_session()), 200);
        }),
      );
      await api.signInWithIdToken(provider: 'apple', idToken: 'jwt', nonce: 'raw');
      expect(sent.url.query, 'grant_type=id_token');
      expect(jsonDecode(sent.body), {'provider': 'apple', 'id_token': 'jwt', 'nonce': 'raw'});
      await api.signInWithIdToken(provider: 'google', idToken: 'jwt');
      expect(jsonDecode(sent.body), {'provider': 'google', 'id_token': 'jwt'});
    });

    test('errors are explained in Russian', () async {
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient(
          (_) async =>
              http.Response('{"code":400,"error_code":"invalid_credentials","msg":"Invalid login credentials"}', 400),
        ),
      );
      await expectLater(
        api.signInWithEmail('a@b.c', 'wrong12'),
        throwsA(isA<AuthException>().having((e) => e.message, 'message', 'Неверный email или пароль')),
      );
      expect(AuthApi.explain('{"msg":"User already registered"}'), contains('уже зарегистрирован'));
      expect(AuthApi.explain('{"msg":"Email not confirmed"}'), contains('не подтверждён'));
    });

    test('no network is reported as offline', () async {
      final api = AuthApi(
        url: 'https://x.supabase.co',
        key: 'k',
        client: MockClient((_) async => throw http.ClientException('no route')),
      );
      await expectLater(
        api.signInWithEmail('a@b.c', 'secret1'),
        throwsA(isA<AuthException>().having((e) => e.offline, 'offline', true)),
      );
    });

    test('not configured: a clear message, no request', () async {
      final api = AuthApi(url: '', key: '', client: MockClient((_) async => fail('no request expected')));
      expect(api.isConfigured, isFalse);
      await expectLater(api.signInWithEmail('a@b.c', 'secret1'), throwsA(isA<AuthException>()));
    });
  });

  group('auth service', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('session survives a restart', () async {
      final api = AuthApi(url: 'https://x', key: 'k', client: MockClient((_) async => fail('no request')));
      final a = AuthService(api: api);
      await a.signedInWith(AuthSession.fromAuthResponse(_session(name: 'Паша')));
      final b = AuthService(api: api);
      await b.restore();
      expect(b.signedIn, isTrue);
      expect(b.session!.name, 'Паша');
      expect(await b.accessToken(), 'access-1');
    });

    test('an old key is renewed before use', () async {
      var refreshes = 0;
      final api = AuthApi(
        url: 'https://x',
        key: 'k',
        client: MockClient((req) async {
          expect(req.url.query, 'grant_type=refresh_token');
          refreshes++;
          return http.Response(jsonEncode(_session(token: 'access-2')), 200);
        }),
      );
      final a = AuthService(api: api);
      await a.signedInWith(AuthSession.fromAuthResponse(_session(expiresIn: 30)));
      final both = await Future.wait([a.accessToken(), a.accessToken()]);
      expect(both, ['access-2', 'access-2']);
      expect(refreshes, 1);
    });

    test('offline: keeps the session; rejected: signs out', () async {
      var offline = true;
      final api = AuthApi(
        url: 'https://x',
        key: 'k',
        client: MockClient((_) async {
          if (offline) throw http.ClientException('no network');
          return http.Response('{"msg":"Invalid Refresh Token: Refresh Token Not Found"}', 400);
        }),
      );
      final a = AuthService(api: api);
      await a.signedInWith(AuthSession.fromAuthResponse(_session(expiresIn: 30)));
      expect(await a.accessToken(), 'access-1');
      expect(a.signedIn, isTrue);
      offline = false;
      expect(await a.accessToken(), isNull);
      expect(a.signedIn, isFalse);
    });
  });

  group('groups with an account', () {
    test('a signed-in user is sent as the user, not as anonymous', () async {
      late http.Request sent;
      final api = GroupApi(
        url: 'https://x',
        key: 'sb_publishable_k',
        accessToken: () async => 'user-jwt',
        client: MockClient((req) async {
          sent = req;
          return http.Response('"ABC123"', 200);
        }),
      );
      await api.createGroup(name: 'g', memberId: 'm', token: 't', memberName: 'n', route: const {});
      expect(sent.headers['Authorization'], 'Bearer user-jwt');
      expect(sent.headers['apikey'], 'sb_publishable_k');
    });

    test('without an account a publishable key goes only as apikey', () async {
      late http.Request sent;
      final api = GroupApi(
        url: 'https://x',
        key: 'sb_publishable_k',
        accessToken: () async => null,
        client: MockClient((req) async {
          sent = req;
          return http.Response('"ABC123"', 200);
        }),
      );
      await api.createGroup(name: 'g', memberId: 'm', token: 't', memberName: 'n', route: const {});
      expect(sent.headers.containsKey('Authorization'), isFalse);
    });
  });

  group('route cloud sync', () {
    final t0 = DateTime.utc(2026, 12, 10);
    final t1 = DateTime.utc(2026, 12, 11);

    CloudRoute cloud(String id, DateTime at, {String? name, bool deleted = false}) => CloudRoute(
      id: id,
      updatedAt: at,
      deleted: deleted,
      data: deleted ? null : _route(id, at, name: name).toCloudJson(),
    );

    test('new routes on the phone go up, new ones in the cloud come down', () {
      final plan = planSync(local: [_route('a', t0)], localDeleted: const {}, remote: [cloud('b', t0)]);
      expect(plan.local.map((r) => r.id), unorderedEquals(['a', 'b']));
      expect(plan.upload.map((c) => c.id), ['a']);
      expect(plan.upload.single.data!.containsKey('offlineRegionId'), isFalse);
    });

    test('the newer copy wins', () {
      final plan = planSync(
        local: [
          _route('a', t0, name: 'old'),
          _route('b', t1, name: 'new here'),
        ],
        localDeleted: const {},
        remote: [
          cloud('a', t1, name: 'new there'),
          cloud('b', t0, name: 'old'),
        ],
      );
      final byId = {for (final r in plan.local) r.id: r};
      expect(byId['a']!.name, 'new there');
      expect(byId['b']!.name, 'new here');
      expect(plan.upload.map((c) => c.id), ['b']);
    });

    test('a deletion on this phone deletes in the cloud', () {
      final plan = planSync(local: const [], localDeleted: {'a': t1}, remote: [cloud('a', t0)]);
      expect(plan.local, isEmpty);
      expect(plan.upload.single.deleted, isTrue);
    });

    test('a deletion on another phone deletes here', () {
      final plan = planSync(local: [_route('a', t0)], localDeleted: const {}, remote: [cloud('a', t1, deleted: true)]);
      expect(plan.local, isEmpty);
      expect(plan.upload, isEmpty);
    });

    test('a later change elsewhere beats an earlier deletion here', () {
      final plan = planSync(
        local: const [],
        localDeleted: {'a': t0},
        remote: [cloud('a', t1, name: 'kept')],
      );
      expect(plan.local.single.name, 'kept');
      expect(plan.upload, isEmpty);
    });

    test('sync keeps the offline map downloaded on this phone', () async {
      SharedPreferences.setMockInitialValues({});
      final store = RouteStore();
      final saved = await store.save(_route('a', t0, name: 'old', offline: 7));
      final later = saved.updatedAt.add(const Duration(hours: 1));
      final requests = <http.Request>[];
      final sync = RouteSync(
        url: 'https://x',
        key: 'k',
        store: store,
        client: MockClient((req) async {
          requests.add(req);
          if (req.method == 'GET') {
            return http.Response(
              jsonEncode([cloud(saved.id!, later, name: 'renamed').toJson(), cloud('b', later).toJson()]),
              200,
            );
          }
          return http.Response('', 201);
        }),
      );
      expect(await sync.sync('jwt'), isTrue);
      final all = {for (final r in await store.all()) r.id: r};
      expect(all[saved.id]!.name, 'renamed');
      expect(all[saved.id]!.offlineRegionId, 7);
      expect(all.containsKey('b'), isTrue);
      expect(requests.first.headers['Authorization'], 'Bearer jwt');
      expect(requests.where((r) => r.method == 'POST'), isEmpty);
    });

    test('deleting a route is remembered until the next sync', () async {
      SharedPreferences.setMockInitialValues({});
      final store = RouteStore();
      final saved = await store.save(_route('a', t0));
      await store.delete(saved.id!);
      expect((await store.deleted()).keys, [saved.id]);
      List<dynamic>? uploaded;
      final sync = RouteSync(
        url: 'https://x',
        key: 'k',
        store: store,
        client: MockClient((req) async {
          if (req.method == 'GET') return http.Response(jsonEncode([cloud(saved.id!, t0).toJson()]), 200);
          uploaded = jsonDecode(req.body) as List;
          expect(req.url.query, 'on_conflict=user_id,id');
          return http.Response('', 201);
        }),
      );
      await sync.sync('jwt');
      expect((uploaded!.single as Map)['deleted'], isTrue);
      expect(await store.deleted(), isEmpty);
    });
  });
}
