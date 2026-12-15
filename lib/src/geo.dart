import 'dart:math' as math;

/// A point on the earth, in degrees.
class GeoPoint {
  const GeoPoint(this.lat, this.lon);

  final double lat;
  final double lon;

  Map<String, double> toJson() => {'lat': lat, 'lon': lon};

  factory GeoPoint.fromJson(Map<String, dynamic> json) =>
      GeoPoint((json['lat'] as num).toDouble(), (json['lon'] as num).toDouble());

  @override
  String toString() => 'GeoPoint($lat, $lon)';
}

const double _earthRadiusM = 6371000.0;

double _rad(double deg) => deg * math.pi / 180.0;

/// Great-circle distance between two points, in metres.
double distanceM(GeoPoint a, GeoPoint b) {
  final dLat = _rad(b.lat - a.lat);
  final dLon = _rad(b.lon - a.lon);
  final h = math.pow(math.sin(dLat / 2), 2) +
      math.cos(_rad(a.lat)) * math.cos(_rad(b.lat)) * math.pow(math.sin(dLon / 2), 2);
  return 2 * _earthRadiusM * math.asin(math.min(1.0, math.sqrt(h)));
}

/// Where a position falls on a route line.
class RouteProgress {
  const RouteProgress({
    required this.alongM,
    required this.remainingM,
    required this.offRouteM,
    required this.snapped,
  });

  /// Distance travelled along the route from its start, in metres.
  final double alongM;

  /// Distance left along the route to its end, in metres.
  final double remainingM;

  /// How far the position is from the route line, in metres.
  final double offRouteM;

  /// The nearest point on the route line.
  final GeoPoint snapped;
}

/// A route polyline with cumulative distances, for fast "km left" lookups.
class RouteLine {
  RouteLine(this.points) : assert(points.length >= 2) {
    _cumulative = List<double>.filled(points.length, 0);
    for (var i = 1; i < points.length; i++) {
      _cumulative[i] = _cumulative[i - 1] + distanceM(points[i - 1], points[i]);
    }
  }

  final List<GeoPoint> points;
  late final List<double> _cumulative;

  double get lengthM => _cumulative.last;

  /// Distance from the route start to vertex [i], in metres.
  double cumulativeAt(int i) => _cumulative[i];

  /// Projects [p] onto the nearest segment of the route.
  ///
  /// Uses a local equirectangular projection per segment, which is accurate
  /// to well under a metre for the short segments a river route has.
  RouteProgress progressOf(GeoPoint p) {
    var bestDist = double.infinity;
    var bestAlong = 0.0;
    var bestPoint = points.first;

    for (var i = 0; i < points.length - 1; i++) {
      final a = points[i];
      final b = points[i + 1];
      final cosLat = math.cos(_rad((a.lat + b.lat) / 2));
      // Local planar coordinates in metres, origin at a.
      final bx = _rad(b.lon - a.lon) * cosLat * _earthRadiusM;
      final by = _rad(b.lat - a.lat) * _earthRadiusM;
      final px = _rad(p.lon - a.lon) * cosLat * _earthRadiusM;
      final py = _rad(p.lat - a.lat) * _earthRadiusM;
      final segLen2 = bx * bx + by * by;
      var t = segLen2 == 0 ? 0.0 : (px * bx + py * by) / segLen2;
      t = t.clamp(0.0, 1.0);
      final dx = px - t * bx;
      final dy = py - t * by;
      final d = math.sqrt(dx * dx + dy * dy);
      if (d < bestDist) {
        bestDist = d;
        final segLen = _cumulative[i + 1] - _cumulative[i];
        bestAlong = _cumulative[i] + t * segLen;
        bestPoint = GeoPoint(a.lat + t * (b.lat - a.lat), a.lon + t * (b.lon - a.lon));
      }
    }

    return RouteProgress(
      alongM: bestAlong,
      remainingM: lengthM - bestAlong,
      offRouteM: bestDist,
      snapped: bestPoint,
    );
  }

  /// Distance along the route of the point nearest to [p], in metres.
  double alongOf(GeoPoint p) => progressOf(p).alongM;

  /// South-west and north-east corners of the route, padded by [padDeg].
  (GeoPoint, GeoPoint) bounds({double padDeg = 0.0}) {
    var minLat = points.first.lat, maxLat = minLat;
    var minLon = points.first.lon, maxLon = minLon;
    for (final p in points) {
      minLat = math.min(minLat, p.lat);
      maxLat = math.max(maxLat, p.lat);
      minLon = math.min(minLon, p.lon);
      maxLon = math.max(maxLon, p.lon);
    }
    return (
      GeoPoint(minLat - padDeg, minLon - padDeg),
      GeoPoint(maxLat + padDeg, maxLon + padDeg),
    );
  }
}

/// "12,3 км" style formatting for kilometres.
String formatKm(double metres) {
  final km = metres / 1000.0;
  final text = km >= 100 ? km.toStringAsFixed(0) : km.toStringAsFixed(1);
  return '${text.replaceAll('.', ',')} км';
}

/// "3 ч 20 мин" style formatting for a paddling time at [speedKmh].
String formatDuration(double metres, double speedKmh) {
  final totalMin = (metres / 1000.0 / speedKmh * 60).round();
  final h = totalMin ~/ 60;
  final m = totalMin % 60;
  if (h == 0) return '$m мин';
  return m == 0 ? '$h ч' : '$h ч $m мин';
}
