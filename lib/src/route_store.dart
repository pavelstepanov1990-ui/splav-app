import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'geo.dart';

/// A planned river trip saved on the phone.
class SavedRoute {
  SavedRoute({
    required this.waypoints,
    required this.line,
    required this.speedKmh,
    this.id,
    this.name,
    DateTime? createdAt,
    this.offlineRegionId,
    this.allowCanals = false,
  }) : createdAt = createdAt ?? DateTime.now();

  final List<GeoPoint> waypoints;
  final List<GeoPoint> line;
  final double speedKmh;

  /// Null until the route is stored.
  final String? id;
  final String? name;
  final DateTime createdAt;

  /// The downloaded offline map for this route, if any.
  final int? offlineRegionId;

  /// The user allowed the route to go along canals.
  final bool allowCanals;

  bool get hasOfflineMap => offlineRegionId != null;

  double get lengthM => line.length < 2 ? 0 : RouteLine(line).lengthM;

  /// "Маршрут 23,4 км · 16.12" when the user gave no name.
  String get title => (name != null && name!.trim().isNotEmpty) ? name! : defaultName(lengthM, createdAt);

  static String defaultName(double lengthM, DateTime at) {
    final d = at.toLocal();
    return 'Маршрут ${formatKm(lengthM)} · '
        '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';
  }

  SavedRoute copyWith({
    String? id,
    String? name,
    double? speedKmh,
    int? offlineRegionId,
    bool clearOffline = false,
  }) =>
      SavedRoute(
        waypoints: waypoints,
        line: line,
        speedKmh: speedKmh ?? this.speedKmh,
        id: id ?? this.id,
        name: name ?? this.name,
        createdAt: createdAt,
        offlineRegionId: clearOffline ? null : (offlineRegionId ?? this.offlineRegionId),
        allowCanals: allowCanals,
      );

  /// The part other phones need (used for group trips).
  Map<String, dynamic> toJson() => {
        'waypoints': [for (final p in waypoints) p.toJson()],
        'line': [for (final p in line) [p.lat, p.lon]],
        'speedKmh': speedKmh,
      };

  /// Everything, for this phone's storage.
  Map<String, dynamic> toStorageJson() => {
        ...toJson(),
        'id': id,
        'name': name,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'offlineRegionId': offlineRegionId,
        'allowCanals': allowCanals,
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
        id: json['id'] as String?,
        name: json['name'] as String?,
        createdAt: json['createdAt'] is String ? DateTime.tryParse(json['createdAt'] as String) : null,
        offlineRegionId: (json['offlineRegionId'] as num?)?.toInt(),
        allowCanals: json['allowCanals'] == true,
      );
}

/// Keeps all planned trips on the phone, and which one is open, so they
/// survive an app restart with no network.
class RouteStore {
  static const _listKey = 'routes_v2';
  static const _currentKey = 'current_route_id_v2';
  static const _legacyKey = 'current_route_v1';

  /// All saved routes, newest first.
  Future<List<SavedRoute>> all() async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    return _read(prefs);
  }

  /// The route that is open now.
  Future<SavedRoute?> load() async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    final id = prefs.getString(_currentKey);
    if (id == null) return null;
    for (final r in _read(prefs)) {
      if (r.id == id) return r;
    }
    return null;
  }

  /// Stores [route] (adds it, or replaces the one with the same id) and makes
  /// it the open route. Returns it with its id.
  Future<SavedRoute> save(SavedRoute route) async {
    final prefs = await SharedPreferences.getInstance();
    await _migrate(prefs);
    final stored = route.id == null ? route.copyWith(id: newId()) : route;
    final list = _read(prefs)..removeWhere((r) => r.id == stored.id);
    list.insert(0, stored);
    await _write(prefs, list);
    await prefs.setString(_currentKey, stored.id!);
    return stored;
  }

  /// Opens a saved route.
  Future<SavedRoute?> select(String id) async {
    final prefs = await SharedPreferences.getInstance();
    for (final r in _read(prefs)) {
      if (r.id == id) {
        await prefs.setString(_currentKey, id);
        return r;
      }
    }
    return null;
  }

  Future<void> delete(String id) async {
    final prefs = await SharedPreferences.getInstance();
    final list = _read(prefs)..removeWhere((r) => r.id == id);
    await _write(prefs, list);
    if (prefs.getString(_currentKey) == id) await prefs.remove(_currentKey);
  }

  /// Closes the open route. It stays in the list.
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_currentKey);
  }

  static String newId() {
    final r = Random.secure();
    return '${DateTime.now().millisecondsSinceEpoch}-${r.nextInt(1 << 30)}';
  }

  List<SavedRoute> _read(SharedPreferences prefs) {
    final raw = prefs.getString(_listKey);
    if (raw == null) return [];
    try {
      return [
        for (final j in jsonDecode(raw) as List) SavedRoute.fromJson(j as Map<String, dynamic>),
      ];
    } on Object {
      return [];
    }
  }

  Future<void> _write(SharedPreferences prefs, List<SavedRoute> list) =>
      prefs.setString(_listKey, jsonEncode([for (final r in list) r.toStorageJson()]));

  /// Moves the single route of the first version into the list.
  Future<void> _migrate(SharedPreferences prefs) async {
    final raw = prefs.getString(_legacyKey);
    if (raw == null) return;
    try {
      final old = SavedRoute.fromJson(jsonDecode(raw) as Map<String, dynamic>).copyWith(id: newId());
      final list = _read(prefs)..insert(0, old);
      await _write(prefs, list);
      await prefs.setString(_currentKey, old.id!);
    } on Object {
      // Unreadable old data: drop it.
    }
    await prefs.remove(_legacyKey);
  }
}
