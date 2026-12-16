import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/brouter.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/group_store.dart';
import 'package:splav_app/src/route_store.dart';
import 'package:splav_app/src/trip_stats.dart';

SavedRoute _route(double lon2, {String? name}) => SavedRoute(
      waypoints: [const GeoPoint(54.0, 27.0), GeoPoint(54.0, lon2)],
      line: [const GeoPoint(54.0, 27.0), GeoPoint(54.0, lon2)],
      speedKmh: 4,
      name: name,
    );

const _geojson = '{"type":"FeatureCollection","features":[{"type":"Feature",'
    '"geometry":{"type":"LineString","coordinates":[[27.0,54.0],[27.1,54.0]]}}]}';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('saved routes', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('keeps every route and remembers the open one', () async {
      final store = RouteStore();
      final a = await store.save(_route(27.1, name: 'Ислочь'));
      final b = await store.save(_route(27.2));
      expect(a.id, isNotNull);
      expect(b.id, isNot(a.id));
      expect((await store.all()).map((r) => r.id), [b.id, a.id]);
      expect((await store.load())!.id, b.id);

      await store.select(a.id!);
      expect((await store.load())!.title, 'Ислочь');

      await store.clear();
      expect(await store.load(), isNull);
      expect(await store.all(), hasLength(2));

      await store.delete(a.id!);
      expect((await store.all()).single.id, b.id);
    });

    test('saving again replaces, and keeps the offline map', () async {
      final store = RouteStore();
      final a = await store.save(_route(27.1));
      await store.save(a.copyWith(offlineRegionId: 7));
      final all = await store.all();
      expect(all, hasLength(1));
      expect(all.single.hasOfflineMap, isTrue);
      expect(all.single.offlineRegionId, 7);
    });

    test('moves the single route of the old version into the list', () async {
      SharedPreferences.setMockInitialValues({
        'current_route_v1': jsonEncode(_route(27.1).toJson()),
      });
      final store = RouteStore();
      final open = await store.load();
      expect(open, isNotNull);
      expect(await store.all(), hasLength(1));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('current_route_v1'), isNull);
    });

    test('default name has the length', () {
      expect(_route(27.1).title, startsWith('Маршрут 6,5 км · '));
    });
  });

  group('moving time', () {
    final t0 = DateTime.utc(2027, 1, 10, 10);

    test('paddling counts, a lunch stop does not', () {
      final trip = TripStart(t0, 0);
      // 1 km in 15 min = 4 km/h, fixes every 5 min: moving.
      for (var i = 0; i <= 3; i++) {
        trip.addFix(i * 1000 / 3, t0.add(Duration(minutes: 5 * i)));
      }
      // 40 min on the shore, GPS wakes up after the stop: not moving.
      trip.addFix(1030, t0.add(const Duration(minutes: 55)));
      // 1 km more in 15 min.
      for (var i = 1; i <= 3; i++) {
        trip.addFix(1030 + i * 1000 / 3, t0.add(Duration(minutes: 55 + 5 * i)));
      }
      expect(trip.moving, const Duration(minutes: 30));
      expect(trip.stoppedAt(t0.add(const Duration(minutes: 70))), const Duration(minutes: 40));
      final v = movingSpeedKmh(distanceM: 2030, movingTime: trip.moving)!;
      expect(v, closeTo(4.06, 0.01));
    });

    test('survives a restart', () {
      final trip = TripStart(t0, 100)..addFix(100, t0)..addFix(600, t0.add(const Duration(minutes: 5)));
      final again = TripStart.fromJson(jsonDecode(jsonEncode(trip.toJson())) as Map<String, dynamic>);
      expect(again.moving, const Duration(minutes: 5));
      expect(again.lastAlongM, 600);
      expect(again.alongAtStartM, 100);
    });
  });

  group('river routing', () {
    // A fake BRouter server: answers profile uploads, counts route requests.
    http.Response Function(http.Request) server({
      required http.Response Function(String profile) route,
      void Function()? onUpload,
    }) =>
        (req) {
          if (req.method == 'POST') {
            onUpload?.call();
            final strict = req.body.contains('waterway=canal 100000');
            return http.Response(jsonEncode({'profileid': strict ? 'custom_river' : 'custom_canal'}), 200);
          }
          return route(req.url.queryParameters['profile']!);
        };

    test('tries again after a dropped request', () async {
      var calls = 0;
      final client = BRouterClient(client: MockClient((req) async {
        if (req.method == 'POST') return http.Response('{"profileid":"custom_1"}', 200);
        calls++;
        if (calls == 1) throw http.ClientException('Connection reset');
        return http.Response(_geojson, 200);
      }));
      final line = await client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(calls, 2);
      expect(line, hasLength(2));
    });

    test('says the server is busy, not that there is no internet', () async {
      final client = BRouterClient(client: MockClient((req) async => req.method == 'POST'
          ? http.Response('{"profileid":"custom_1"}', 200)
          : http.Response('overloaded', 503)));
      expect(
        () => client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>().having((e) => e.message, 'message', contains('перегружен'))),
      );
    });

    test('a point off the river is not retried, only tried once more with canals', () async {
      final asked = <String>[];
      final client = BRouterClient(client: MockClient((req) async => server(route: (profile) {
            asked.add(profile);
            return http.Response('from-position not mapped in existing datafile', 400);
          })(req)));
      await expectLater(
        client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>().having((e) => e.message, 'message', contains('реку'))),
      );
      expect(asked, ['custom_river', 'custom_canal']);
    });

    test('keeps to rivers and does not touch canals when a river way exists', () async {
      final asked = <String>[];
      final client = BRouterClient(client: MockClient((req) async => server(route: (profile) {
            asked.add(profile);
            return http.Response(_geojson, 200);
          })(req)));
      final r = await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(asked, ['custom_river']);
      expect(r.mode, WaterMode.riverOnly);
      expect(r.warning, isNull);
    });

    test('falls back to canals only when rivers cannot join the points', () async {
      final client = BRouterClient(client: MockClient((req) async => server(
          route: (profile) => profile == 'custom_river'
              ? http.Response('no track found', 400)
              : http.Response(_lyubcha, 200))(req)));
      final r = await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(r.mode, WaterMode.withCanals);
      expect(r.canalM, 8727);
      expect(r.warning, contains('по каналу'));
    });

    test('canals switched on by the user go straight to the canal profile', () async {
      final asked = <String>[];
      final client = BRouterClient(client: MockClient((req) async => server(route: (profile) {
            asked.add(profile);
            return http.Response(_geojson, 200);
          })(req)));
      await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)], allowCanals: true);
      expect(asked, ['custom_canal']);
    });

    test('uploads the profile once, and again after a server error', () async {
      var uploads = 0;
      var gets = 0;
      final client = BRouterClient(client: MockClient((req) async => server(
          onUpload: () => uploads++,
          route: (_) {
            gets++;
            return gets == 2 ? http.Response('', 500) : http.Response(_geojson, 200);
          })(req)));
      await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(uploads, 1);
      await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(uploads, 2);
      expect(gets, 3);
    });

    test('uses the stock river profile if the server refuses ours', () async {
      final asked = <String>[];
      final client = BRouterClient(client: MockClient((req) async {
        if (req.method == 'POST') return http.Response('no', 403);
        asked.add(req.url.queryParameters['profile']!);
        return http.Response(_geojson, 200);
      }));
      await client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(asked, ['river']);
    });

    test('counts km on canals and against the flow (Neman near Lyubcha)', () {
      final r = BRouterClient.parseResult(_lyubcha);
      expect(r.canalM, 8727);
      expect(r.upstreamM, 9711);
      expect(r.warning, allOf(contains('8,7 км по каналу'), contains('9,7 км против течения')));
    });

    test('crosses a lake to the shore in a straight line and says so', () {
      final r = BRouterClient.parseResult(_lake);
      expect(r.straightM, 1850);
      expect(r.canalM, 0);
      expect(r.warning, contains('1,9 км по прямой'));
      expect(brouterProfile(WaterMode.riverOnly), contains('add_beeline = true'));
    });

    test('a point far from any river is refused, not joined by a long line', () async {
      final far = _lake.replaceAll('"1850"', '"26000"');
      final client = BRouterClient(client: MockClient((req) async => server(route: (_) => http.Response(far, 200))(req)));
      await expectLater(
        client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>().having((e) => e.message, 'message', contains('26,0 км от ближайшей реки'))),
      );
    });

    test('explains a river broken on the map', () async {
      final client = BRouterClient(client: MockClient((req) async =>
          server(route: (_) => http.Response('target island detected for section 1', 400))(req)));
      await expectLater(
        client.route([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>().having((e) => e.message, 'message', contains('река прерывается'))),
      );
    });

    test('the river-only profile forbids canals, the other only penalises them', () {
      expect(brouterProfile(WaterMode.riverOnly), contains('waterway=canal 100000'));
      expect(brouterProfile(WaterMode.withCanals), contains('waterway=canal 40'));
      expect(brouterProfile(WaterMode.riverOnly), contains('reversedirection=yes'));
    });

    test('remembers that canals were allowed for a route', () {
      final r = SavedRoute(
          waypoints: const [GeoPoint(54, 27), GeoPoint(54, 27.1)],
          line: const [GeoPoint(54, 27), GeoPoint(54, 27.1)],
          speedKmh: 4,
          allowCanals: true);
      expect(SavedRoute.fromJson(r.toStorageJson()).allowCanals, isTrue);
      expect(SavedRoute.fromJson(r.toJson()).allowCanals, isFalse);
    });
  });
}

// What brouter.de's stock `river` profile returned for Stolbtsy -> Lyubcha:
// 9.7 km up a tributary and 8.7 km of melioration canal.
const _lyubcha = '{"type":"FeatureCollection","features":[{"type":"Feature","properties":{'
    '"track-length":"101868","messages":['
    '["Longitude","Latitude","Elevation","Distance","CostPerKm","ElevCost","TurnCost","NodeCost","InitialCost","WayTags","NodeTags","Time","Energy"],'
    '["26180820","53682730","131","83430","1000","0","0","0","0","waterway=river","","0","0"],'
    '["26077955","53701132","130","9711","1000","0","0","0","0","reversedirection=yes waterway=river","","0","0"],'
    '["26076636","53751192","129","8727","1000","0","0","0","0","waterway=canal","","0","0"]]},'
    '"geometry":{"type":"LineString","coordinates":[[26.74,53.47],[26.07,53.75]]}}]}';

// A river ending in a lake, finish on the far shore.
const _lake = '{"type":"FeatureCollection","features":[{"type":"Feature","properties":{'
    '"track-length":"21850","messages":['
    '["Longitude","Latitude","Elevation","Distance","CostPerKm","ElevCost","TurnCost","NodeCost","InitialCost","WayTags","NodeTags","Time","Energy"],'
    '["26180820","53682730","131","20000","1000","0","0","0","0","waterway=river","","0","0"],'
    '["26076636","53751192","129","1850","1000","0","0","0","0","direct_segment=2","","0","0"]]},'
    '"geometry":{"type":"LineString","coordinates":[[26.74,53.47],[26.07,53.75]]}}]}';
