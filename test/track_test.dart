import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/group_api.dart';
import 'package:splav_app/src/route_store.dart';
import 'package:splav_app/src/track.dart';
import 'package:splav_app/src/trip_stats.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final t0 = DateTime.utc(2027, 1, 10, 9);

  group('track recorder', () {
    test('counts real moves and ignores GPS noise', () {
      final t = TrackRecorder(startedAt: t0);
      expect(t.add(const GeoPoint(54.0, 27.0), 5, t0), isTrue);
      // 3 m jitter while standing at the shore: not a move.
      expect(t.add(const GeoPoint(54.00002, 27.0), 5, t0), isFalse);
      // A fix with 120 m error: skipped.
      expect(t.add(const GeoPoint(54.01, 27.0), 120, t0), isFalse);
      // 111 m north: counted.
      expect(t.add(const GeoPoint(54.001, 27.0), 5, t0.add(const Duration(minutes: 2))), isTrue);
      expect(t.points, hasLength(2));
      expect(t.lengthM, closeTo(111, 1));
    });

    test('survives a restart', () async {
      SharedPreferences.setMockInitialValues({});
      final t = TrackRecorder(startedAt: t0, plannedStart: const GeoPoint(54.0, 27.0))
        ..add(const GeoPoint(54.0, 27.0), 5, t0)
        ..add(const GeoPoint(54.001, 27.0), 5, t0.add(const Duration(minutes: 1)));
      final store = ActiveTrackStore();
      await store.save(t);
      final back = (await store.load())!;
      expect(back.points, hasLength(2));
      expect(back.lengthM, closeTo(t.lengthM, 0.01));
      expect(back.routeId, isNull);
      expect(back.plannedStart!.lat, 54.0);
      expect(back.startedAt, t0);
      await store.save(null);
      expect(await store.load(), isNull);
    });
  });

  group('plans and tracks in "Мои маршруты"', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('a plan with only a start is kept and named', () async {
      final store = RouteStore();
      final saved = await store.save(SavedRoute(
        waypoints: [const GeoPoint(54.0, 27.0)],
        line: const [],
        speedKmh: 4,
        createdAt: DateTime(DateTime.now().year, 12, 16, 12),
      ));
      final back = (await store.all()).single;
      expect(back.id, saved.id);
      expect(back.isOpenEnded, isTrue);
      expect(back.isUsable, isTrue);
      expect(back.lengthM, 0);
      expect(back.title, 'Старт без финиша · 16.12');
      // Groups get the start too.
      expect(SavedRoute.fromJson(back.toJson()).isOpenEnded, isTrue);
    });

    test('a recorded track keeps its trip times', () async {
      final store = RouteStore();
      await store.save(SavedRoute(
        waypoints: [const GeoPoint(54.0, 27.0), const GeoPoint(54.01, 27.0)],
        line: [const GeoPoint(54.0, 27.0), const GeoPoint(54.005, 27.0), const GeoPoint(54.01, 27.0)],
        speedKmh: 4,
        recorded: true,
        tripStartedAt: DateTime(2027, 1, 10, 9),
        tripFinishedAt: DateTime(2027, 1, 10, 13),
        movingSeconds: 3 * 3600,
      ));
      final back = (await store.all()).single;
      expect(back.recorded, isTrue);
      expect(back.isOpenEnded, isFalse);
      expect(back.movingSeconds, 3 * 3600);
      expect(back.tripStartedAt, DateTime(2027, 1, 10, 9).toUtc());
      expect(back.title, startsWith('Трек 1,1 км · 10.01'));
      // The cloud copy keeps it a track.
      expect(SavedRoute.fromJson(back.toCloudJson()).recorded, isTrue);
      // Renaming keeps it a track.
      expect(back.copyWith(name: 'Ислочь').recorded, isTrue);
    });
  });

  group('group member with no finish', () {
    test('shows the distance paddled', () {
      final m = MemberStatus(
        memberId: 'a',
        name: 'Паша',
        position: const GeoPoint(54.0, 27.0),
        positionAt: t0,
        alongM: 5300,
        avgSpeedKmh: 4.2,
      );
      expect(memberSummary(m, t0, 4), 'пройдено 5,3 км · 4,2 км/ч');
    });

    test('a report with no finish goes to the server and back', () {
      final r = PositionReport(
        position: const GeoPoint(54.0, 27.0),
        accuracyM: 5,
        alongM: 1200,
        remainingM: null,
        avgSpeedKmh: null,
        startedAt: t0,
        positionAt: t0,
      );
      final back = PositionReport.fromJson(r.toJson());
      expect(back.remainingM, isNull);
      expect(back.alongM, 1200);
    });
  });
}
