import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'geo.dart';

/// A planned river trip saved on the phone.
class SavedRoute {
  SavedRoute({required this.waypoints, required this.line, required this.speedKmh});

  final List<GeoPoint> waypoints;
  final List<GeoPoint> line;
  final double speedKmh;

  Map<String, dynamic> toJson() => {
        'waypoints': [for (final p in waypoints) p.toJson()],
        'line': [for (final p in line) [p.lat, p.lon]],
        'speedKmh': speedKmh,
      };

  factory SavedRoute.fromJson(Map<String, dynamic> json) => SavedRoute(
        waypoints: [
          for (final p in json['waypoints'] as List) GeoPoint.fromJson(p as Map<String, dynamic>),
        ],
        line: [
          for (final p in json['line'] as List)
            GeoPoint(((p as List)[0] as num).toDouble(), (p[1] as num).toDouble()),
        ],
        speedKmh: (json['speedKmh'] as num?)?.toDouble() ?? 4.0,
      );
}

/// Keeps the current trip so it survives an app restart with no network.
class RouteStore {
  static const _key = 'current_route_v1';

  Future<void> save(SavedRoute route) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, jsonEncode(route.toJson()));
  }

  Future<SavedRoute?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_key);
    if (raw == null) return null;
    try {
      return SavedRoute.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } on Object {
      return null;
    }
  }

  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
  }
}
