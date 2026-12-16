import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'geo.dart';

/// GPS fixes worse than this are not put into the track: they zigzag and
/// add kilometres that were never paddled.
const double kTrackMaxAccuracyM = 50;

/// A new point goes into the track only this far from the last one, so a
/// boat standing at the shore does not collect "distance" from GPS noise.
const double kTrackMinStepM = 8;

/// The GPS track being recorded right now.
///
/// Recorded on every trip, with or without a planned route. After the trip
/// it goes to "Мои маршруты" (and later to the map of rafted rivers).
class TrackRecorder {
  TrackRecorder({
    required this.startedAt,
    this.routeId,
    this.plannedStart,
    List<GeoPoint>? points,
    double distanceM = 0,
    this.lastAt,
  })  : points = points ?? [],
        _distanceM = distanceM; // ignore: prefer_initializing_formals

  final DateTime startedAt;

  /// The planned route the trip followed, if any. Null for a trip with no
  /// planning ("Старт отсюда") that has not been saved anywhere.
  final String? routeId;

  /// The start tapped on the map for a plan with only a start that was not
  /// saved, to show it again after a restart.
  final GeoPoint? plannedStart;

  final List<GeoPoint> points;
  double _distanceM;
  DateTime? lastAt;

  /// Distance actually covered, along the recorded points.
  double get lengthM => _distanceM;

  GeoPoint? get start => points.isEmpty ? null : points.first;

  /// Adds a GPS fix. Returns true if the point went into the track.
  bool add(GeoPoint p, double accuracyM, DateTime at) {
    if (accuracyM > kTrackMaxAccuracyM && points.isNotEmpty) return false;
    if (points.isEmpty) {
      points.add(p);
      lastAt = at;
      return true;
    }
    final step = distanceM(points.last, p);
    // Noise: ignore steps smaller than the GPS error itself.
    if (step < kTrackMinStepM || step < accuracyM * 0.5) return false;
    points.add(p);
    _distanceM += step;
    lastAt = at;
    return true;
  }

  Map<String, dynamic> toJson() => {
        'started_at': startedAt.toUtc().toIso8601String(),
        'route_id': routeId,
        if (plannedStart != null) 'planned_start': plannedStart!.toJson(),
        'distance_m': _distanceM,
        'last_at': lastAt?.toUtc().toIso8601String(),
        'points': [for (final p in points) [p.lat, p.lon]],
      };

  factory TrackRecorder.fromJson(Map<String, dynamic> j) => TrackRecorder(
        startedAt: DateTime.parse(j['started_at'] as String),
        routeId: j['route_id'] as String?,
        plannedStart: j['planned_start'] is Map
            ? GeoPoint.fromJson((j['planned_start'] as Map).cast<String, dynamic>())
            : null,
        distanceM: (j['distance_m'] as num?)?.toDouble() ?? 0,
        lastAt: j['last_at'] is String ? DateTime.tryParse(j['last_at'] as String) : null,
        points: [
          for (final p in j['points'] as List)
            GeoPoint(((p as List)[0] as num).toDouble(), (p[1] as num).toDouble()),
        ],
      );
}

/// Keeps the track being recorded on the phone, so a restart or the phone
/// killing the app does not lose it.
class ActiveTrackStore {
  static const _key = 'active_track_v1';

  Future<TrackRecorder?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return null;
    try {
      return TrackRecorder.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> save(TrackRecorder? t) async {
    final prefs = await SharedPreferences.getInstance();
    if (t == null) {
      await prefs.remove(_key);
    } else {
      await prefs.setString(_key, jsonEncode(t.toJson()));
    }
  }
}
