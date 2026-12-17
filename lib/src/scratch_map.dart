import 'dart:math' as math;

import 'geo.dart';
import 'route_store.dart';

/// The "scratch map": every river stretch the user has paddled, over all
/// years, and how many times each stretch was paddled.
///
/// Built on the phone from the trips in "Мои маршруты" (recorded GPS tracks
/// and planned routes marked as paddled), so it works offline and needs
/// nothing new on the server: the trips already sync to the cloud.

/// Tracks are compared every this many metres.
const double kScratchStepM = 50;

/// Two passes closer than about this count as the same stretch of river
/// (GPS error, opposite banks of a wide river). Grid cell size; a sample
/// looks at its own cell and the 8 around it.
const double kScratchCellM = 60;

/// How many passes a colour on the map stands for: 1, 2, 3–4, 5 and more.
int scratchLevel(int passes) => passes >= 5
    ? 4
    : passes >= 3
    ? 3
    : passes;

/// A trip that goes onto the scratch map.
bool isScratchTrip(SavedRoute r) => r.recorded && r.line.length >= 2;

/// When a trip happened: when it started, else when it was saved.
DateTime scratchTripDate(SavedRoute r) => (r.tripStartedAt ?? r.createdAt).toLocal();

/// A piece of one trip's line where every point was paddled the same number
/// of times (by any trips).
class ScratchPiece {
  ScratchPiece(this.points, this.passes, this.trips);

  final List<GeoPoint> points;

  /// How many different trips went along this piece (the most anywhere on it).
  final int passes;

  /// Indexes (in [ScratchMap.trips]) of the trips that went along any part of it.
  final Set<int> trips;
}

/// What a year (or all years) adds up to.
class ScratchStats {
  ScratchStats({required this.trips, required this.totalM, required this.newM});

  /// Number of trips.
  final int trips;

  /// All kilometres paddled, repeats included.
  final double totalM;

  /// Kilometres of river paddled for the first time ever.
  final double newM;
}

class ScratchMap {
  ScratchMap._(this.trips, this.pieces, this.total, this.years);

  /// The trips on the map, oldest first.
  final List<SavedRoute> trips;

  /// The lines to draw.
  final List<ScratchPiece> pieces;

  /// All years together.
  final ScratchStats total;

  /// Per year, newest first.
  final Map<int, ScratchStats> years;

  bool get isEmpty => trips.isEmpty;

  /// Builds the map from all saved routes (non-trips are skipped).
  factory ScratchMap.build(Iterable<SavedRoute> routes) {
    final trips = routes.where(isScratchTrip).toList()
      ..sort((a, b) => scratchTripDate(a).compareTo(scratchTripDate(b)));
    if (trips.isEmpty) {
      return ScratchMap._(const [], const [], ScratchStats(trips: 0, totalM: 0, newM: 0), const {});
    }

    // A flat grid in metres around the first point: accurate enough for
    // telling "same stretch" within a country, and cheap.
    final origin = trips.first.line.first;
    final mPerDegLat = 111320.0;
    double mPerDegLon(double lat) => 111320.0 * math.cos(lat * math.pi / 180).abs().clamp(0.01, 1.0);
    (int, int) cellOf(GeoPoint p) => (
      ((p.lat - origin.lat) * mPerDegLat / kScratchCellM).floor(),
      ((p.lon - origin.lon) * mPerDegLon(p.lat) / kScratchCellM).floor(),
    );

    // Samples along each trip, and which trips visited each grid cell.
    final samples = <List<GeoPoint>>[];
    final cells = <(int, int), Set<int>>{};
    for (var t = 0; t < trips.length; t++) {
      final s = resample(trips[t].line, kScratchStepM);
      samples.add(s);
      for (final p in s) {
        (cells[cellOf(p)] ??= <int>{}).add(t);
      }
    }

    Set<int> near(GeoPoint p) {
      final (r, c) = cellOf(p);
      final out = <int>{};
      for (var dr = -1; dr <= 1; dr++) {
        for (var dc = -1; dc <= 1; dc++) {
          final v = cells[(r + dr, c + dc)];
          if (v != null) out.addAll(v);
        }
      }
      return out;
    }

    final pieces = <ScratchPiece>[];
    final yearTrips = <int, int>{};
    final yearTotal = <int, double>{};
    final yearNew = <int, double>{};
    var newM = 0.0;
    var totalM = 0.0;

    for (var t = 0; t < trips.length; t++) {
      final s = samples[t];
      final year = scratchTripDate(trips[t]).year;
      yearTrips[year] = (yearTrips[year] ?? 0) + 1;
      final len = RouteLine(trips[t].line).lengthM;
      yearTotal[year] = (yearTotal[year] ?? 0) + len;
      totalM += len;

      // Split the trip into pieces of the same colour.
      List<GeoPoint>? run;
      Set<int>? runTrips;
      var runLevel = -1;
      var runMax = 0;
      for (var i = 0; i < s.length; i++) {
        final who = near(s[i]);
        // First time on this stretch: no earlier trip went near it.
        if (i > 0 && !who.any((o) => o < t)) {
          final step = distanceM(s[i - 1], s[i]);
          newM += step;
          yearNew[year] = (yearNew[year] ?? 0) + step;
        }
        final level = scratchLevel(who.length);
        if (run == null || level != runLevel) {
          if (run != null) {
            run.add(s[i]); // close the gap between pieces
            if (run.length >= 2) pieces.add(ScratchPiece(run, runMax, runTrips!));
          }
          run = [s[i]];
          runTrips = {...who};
          runLevel = level;
          runMax = who.length;
        } else {
          run.add(s[i]);
          runTrips!.addAll(who);
          runMax = math.max(runMax, who.length);
        }
      }
      if (run != null && run.length >= 2) pieces.add(ScratchPiece(run, runMax, runTrips!));
    }

    // Fewer passes first, so busier stretches are drawn on top.
    pieces.sort((a, b) => scratchLevel(a.passes).compareTo(scratchLevel(b.passes)));

    final years = <int, ScratchStats>{
      for (final y in yearTrips.keys.toList()..sort((a, b) => b.compareTo(a)))
        y: ScratchStats(trips: yearTrips[y]!, totalM: yearTotal[y]!, newM: yearNew[y] ?? 0),
    };
    return ScratchMap._(trips, pieces, ScratchStats(trips: trips.length, totalM: totalM, newM: newM), years);
  }
}

/// Points along [line] every [stepM] metres (the first and last point kept).
List<GeoPoint> resample(List<GeoPoint> line, double stepM) {
  if (line.length < 2) return List.of(line);
  final out = <GeoPoint>[line.first];
  var carry = 0.0; // metres since the last sample
  for (var i = 1; i < line.length; i++) {
    final a = line[i - 1];
    final b = line[i];
    final seg = distanceM(a, b);
    if (seg == 0) continue;
    var at = stepM - carry; // where on this segment the next sample falls
    while (at <= seg) {
      final f = at / seg;
      out.add(GeoPoint(a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f));
      at += stepM;
    }
    carry = seg - (at - stepM);
  }
  final last = line.last;
  if (distanceM(out.last, last) > 1) out.add(last);
  return out;
}
