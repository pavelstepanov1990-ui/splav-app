import 'package:flutter_test/flutter_test.dart';
import 'package:splav_app/src/geo.dart';
import 'package:splav_app/src/route_store.dart';
import 'package:splav_app/src/scratch_map.dart';

/// A straight track going north from [lat] for [km], [offsetM] east of the
/// line at 27.0 (to imitate GPS on the other bank).
SavedRoute trip(DateTime day, {double lat = 54.0, double km = 2, double offsetM = 0, bool recorded = true}) {
  final lon = 27.0 + offsetM / (111320 * 0.5878); // cos(54°)
  final n = (km * 1000 / 20).round();
  return SavedRoute(
    waypoints: const [],
    line: [for (var i = 0; i <= n; i++) GeoPoint(lat + i * 20 / 111320, lon)],
    speedKmh: 4,
    recorded: recorded,
    tripStartedAt: day,
  );
}

void main() {
  test('resample keeps the length and steps evenly', () {
    final line = trip(DateTime(2026)).line;
    final s = resample(line, 50);
    expect(s.first.lat, line.first.lat);
    expect(s.last.lat, line.last.lat);
    expect(s.length, 41);
    expect(RouteLine(s).lengthM, closeTo(RouteLine(line).lengthM, 1));
  });

  test('empty without recorded trips', () {
    final m = ScratchMap.build([trip(DateTime(2026), recorded: false)]);
    expect(m.isEmpty, isTrue);
    expect(m.pieces, isEmpty);
  });

  test('repeat passes are counted, new km only once', () {
    final m = ScratchMap.build([
      trip(DateTime(2025, 6, 1)),
      // Same stretch again a year later, on the other bank, and 1 km further.
      trip(DateTime(2026, 7, 1), km: 3, offsetM: 40),
      // Somewhere else entirely.
      trip(DateTime(2026, 8, 1), lat: 55.0),
    ]);
    expect(m.total.trips, 3);
    expect(m.total.totalM, closeTo(7000, 20));
    expect(m.total.newM, closeTo(5000, 120));
    expect(m.years.keys, [2026, 2025]);
    expect(m.years[2025]!.newM, closeTo(2000, 60));
    expect(m.years[2026]!.newM, closeTo(3000, 120));
    expect(m.years[2026]!.trips, 2);

    final busiest = m.pieces.map((p) => p.passes).reduce((a, b) => a > b ? a : b);
    expect(busiest, 2);
    final twice = m.pieces.where((p) => p.passes == 2).fold<double>(0, (s, p) => s + RouteLine(p.points).lengthM);
    // Both trips draw the shared 2 km.
    expect(twice, closeTo(4000, 250));
    // Busier stretches are drawn last (on top).
    expect(m.pieces.last.passes, 2);
  });

  test('levels group 3–4 and 5+', () {
    expect(
      [
        for (final n in [1, 2, 3, 4, 5, 9]) scratchLevel(n),
      ],
      [1, 2, 3, 3, 4, 4],
    );
  });

  test('marking a plan as paddled makes a trip and survives storage', () {
    final plan = trip(DateTime(2026), recorded: false);
    final done = plan.markedPaddled(DateTime(2019, 6, 15, 12));
    expect(done.recorded, isTrue);
    expect(done.fromPlan, isTrue);
    expect(isScratchTrip(done), isTrue);
    final back = SavedRoute.fromJson(done.toStorageJson());
    expect(back.fromPlan, isTrue);
    expect(scratchTripDate(back).year, 2019);
    expect(back.title, startsWith('Сплав 2'));
    expect(back.title, endsWith('15.06.2019'));
  });
}
