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
    test('tries again after a dropped request', () async {
      var calls = 0;
      final client = BRouterClient(client: MockClient((_) async {
        calls++;
        if (calls == 1) throw http.ClientException('Connection reset');
        return http.Response(_geojson, 200);
      }));
      final line = await client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]);
      expect(calls, 2);
      expect(line, hasLength(2));
    });

    test('says the server is busy, not that there is no internet', () async {
      final client = BRouterClient(client: MockClient((_) async => http.Response('overloaded', 503)));
      expect(
        () => client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>().having((e) => e.message, 'message', contains('перегружен'))),
      );
    });

    test('a point off the river is not retried', () async {
      var calls = 0;
      final client = BRouterClient(client: MockClient((_) async {
        calls++;
        return http.Response('from-position not mapped in existing datafile', 400);
      }));
      await expectLater(
        client.riverRoute([const GeoPoint(54, 27), const GeoPoint(54, 27.1)]),
        throwsA(isA<BRouterException>()),
      );
      expect(calls, 1);
    });
  });
}
