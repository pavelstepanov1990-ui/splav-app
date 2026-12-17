import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'geo.dart';

/// A river trip saved on the phone: a planned route (start and finish),
/// a plan with only a start, or a GPS track recorded on a trip.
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
    DateTime? updatedAt,
    this.recorded = false,
    this.tripStartedAt,
    this.tripFinishedAt,
    this.movingSeconds,
    this.fromPlan = false,
  })  : createdAt = createdAt ?? DateTime.now(),
        updatedAt = updatedAt ?? createdAt ?? DateTime.now();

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

  /// Last change, to tell which copy is newer when syncing with the cloud.
  final DateTime updatedAt;

  /// A GPS track recorded on a trip (not a plan).
  final bool recorded;

  /// For a recorded track: when the trip started and ended, and how long
  /// the boat was actually moving.
  final DateTime? tripStartedAt;
  final DateTime? tripFinishedAt;
  final int? movingSeconds;

  /// A trip paddled without recording: a planned route the user marked as
  /// paddled on a date (for trips from past years). Its line is the plan.
  final bool fromPlan;

  bool get hasOfflineMap => offlineRegionId != null;

  /// A plan with only a start: paddle until tired, no finish.
  bool get isOpenEnded => line.length < 2 && waypoints.isNotEmpty;

  /// Something that can be opened on the map.
  bool get isUsable => line.length >= 2 || waypoints.isNotEmpty;

  double get lengthM => line.length < 2 ? 0 : RouteLine(line).lengthM;

  /// "Маршрут 23,4 км · 16.12" when the user gave no name.
  String get title => (name != null && name!.trim().isNotEmpty)
      ? name!
      : recorded
          ? '${fromPlan ? 'Сплав' : 'Трек'} ${formatKm(lengthM)} · ${_day(tripStartedAt ?? createdAt)}'
          : isOpenEnded
              ? 'Старт без финиша · ${_day(createdAt)}'
              : defaultName(lengthM, createdAt);

  static String defaultName(double lengthM, DateTime at) => 'Маршрут ${formatKm(lengthM)} · ${_day(at)}';

  static String _day(DateTime at) {
    final d = at.toLocal();
    return '${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}'
        '${d.year == DateTime.now().year ? '' : '.${d.year}'}';
  }

  /// This plan, as a trip paddled on [day] (for the map of rafted rivers).
  /// A new entry: the plan itself stays as it is.
  SavedRoute markedPaddled(DateTime day) => SavedRoute(
        waypoints: waypoints,
        line: line,
        speedKmh: speedKmh,
        name: (name != null && name!.trim().isNotEmpty) ? name : null,
        allowCanals: allowCanals,
        recorded: true,
        fromPlan: true,
        tripStartedAt: day,
        tripFinishedAt: day,
      );

  SavedRoute copyWith({
    String? id,
    String? name,
    double? speedKmh,
    int? offlineRegionId,
    bool clearOffline = false,
    DateTime? updatedAt,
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
        updatedAt: updatedAt ?? this.updatedAt,
        recorded: recorded,
        tripStartedAt: tripStartedAt,
        tripFinishedAt: tripFinishedAt,
        movingSeconds: movingSeconds,
        fromPlan: fromPlan,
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
        'updatedAt': updatedAt.toUtc().toIso8601String(),
        if (recorded) 'recorded': true,
        if (tripStartedAt != null) 'tripStartedAt': tripStartedAt!.toUtc().toIso8601String(),
        if (tripFinishedAt != null) 'tripFinishedAt': tripFinishedAt!.toUtc().toIso8601String(),
        if (movingSeconds != null) 'movingSeconds': movingSeconds,
        if (fromPlan) 'fromPlan': true,
      };

  /// What goes to the cloud: everything except things that only make sense
  /// on this phone (the downloaded offline map).
  Map<String, dynamic> toCloudJson() => toStorageJson()..remove('offlineRegionId');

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
        updatedAt: json['updatedAt'] is String ? DateTime.tryParse(json['updatedAt'] as String) : null,
        recorded: json['recorded'] == true,
        tripStartedAt: json['tripStartedAt'] is String ? DateTime.tryParse(json['tripStartedAt'] as String) : null,
        tripFinishedAt:
            json['tripFinishedAt'] is String ? DateTime.tryParse(json['tripFinishedAt'] as String) : null,
        movingSeconds: (json['movingSeconds'] as num?)?.toInt(),
        fromPlan: json['fromPlan'] == true,
      );
}

/// Keeps all planned trips on the phone, and which one is open, so they
/// survive an app restart with no network.
class RouteStore {
  static const _listKey = 'routes_v2';
  static const _currentKey = 'current_route_id_v2';
  static const _legacyKey = 'current_route_v1';
  static const _deletedKey = 'routes_deleted_v1';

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
    final stored = route.copyWith(id: route.id ?? newId(), updatedAt: DateTime.now());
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
    // Remember the deletion so the cloud copy gets deleted too.
    final gone = _readDeleted(prefs)..[id] = DateTime.now();
    await _writeDeleted(prefs, gone);
    if (prefs.getString(_currentKey) == id) await prefs.remove(_currentKey);
  }

  /// Closes the open route. It stays in the list.
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_currentKey);
  }

  /// Saves the result of a cloud sync. [routes] replace the list as a whole;
  /// offline maps downloaded on this phone are kept.
  Future<void> replaceAll(List<SavedRoute> routes, Map<String, DateTime> deleted) async {
    final prefs = await SharedPreferences.getInstance();
    final offline = {for (final r in _read(prefs)) r.id: r.offlineRegionId};
    final list = [
      for (final r in routes)
        offline[r.id] == null ? r : r.copyWith(offlineRegionId: offline[r.id]),
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    await _write(prefs, list);
    await _writeDeleted(prefs, deleted);
    final current = prefs.getString(_currentKey);
    if (current != null && !list.any((r) => r.id == current)) await prefs.remove(_currentKey);
  }

  /// Routes deleted on this phone that the cloud may still have.
  Future<Map<String, DateTime>> deleted() async {
    final prefs = await SharedPreferences.getInstance();
    return _readDeleted(prefs);
  }

  Map<String, DateTime> _readDeleted(SharedPreferences prefs) {
    final raw = prefs.getString(_deletedKey);
    if (raw == null) return {};
    try {
      return {
        for (final e in (jsonDecode(raw) as Map<String, dynamic>).entries)
          e.key: DateTime.parse(e.value as String),
      };
    } on Object {
      return {};
    }
  }

  Future<void> _writeDeleted(SharedPreferences prefs, Map<String, DateTime> deleted) => prefs.setString(
      _deletedKey, jsonEncode({for (final e in deleted.entries) e.key: e.value.toUtc().toIso8601String()}));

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
