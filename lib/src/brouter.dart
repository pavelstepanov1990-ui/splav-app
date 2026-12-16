import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'geo.dart';

/// Builds routes along rivers with the public BRouter server.
///
/// BRouter (https://github.com/abrensch/brouter, MIT) routes on OpenStreetMap
/// waterways with its `river` profile. The route is built online, then saved
/// on the phone so navigation works without a network.
/// Which water the route may use.
enum WaterMode {
  /// Rivers only, downstream preferred. Canals and ditches are not used.
  riverOnly,

  /// Rivers first, canals only where there is no other way.
  withCanals,
}

/// A built route plus the parts the paddler should double-check.
class RiverRouteResult {
  const RiverRouteResult({
    required this.points,
    this.canalM = 0,
    this.upstreamM = 0,
    this.straightM = 0,
    this.mode = WaterMode.riverOnly,
  });

  final List<GeoPoint> points;

  /// Metres along canals (waterway=canal in OpenStreetMap; in Belarus and
  /// Russia these are often drainage ditches, not paddleable).
  final double canalM;

  /// Metres against the flow of a river.
  final double upstreamM;

  /// Metres in a straight line from the nearest river to a point placed
  /// away from it: across a lake, reservoir or sea, where OpenStreetMap has
  /// no river line.
  final double straightM;

  /// The water the route was built on. [WaterMode.withCanals] when canals
  /// were allowed by the user or needed to connect the points.
  final WaterMode mode;

  /// A short warning for the user, or null when the route is clean.
  String? get warning {
    final parts = <String>[
      if (canalM >= 200) '${formatKm(canalM)} по каналу',
      if (upstreamM >= 200) '${formatKm(upstreamM)} против течения',
    ];
    final lines = <String>[
      if (parts.isNotEmpty)
        'Проверь маршрут: ${parts.join(' и ')}. '
            'Если там не пройти, нажми «Поправить» и поставь точку на нужной реке.',
      if (straightM >= 200)
        '${formatKm(straightM)} по прямой от реки до точки (через озеро или водохранилище). '
            'Если там суша, передвинь точку на воду.',
    ];
    return lines.isEmpty ? null : lines.join('\n');
  }
}

/// Routing profiles for BRouter, sent to the server as custom profiles.
///
/// The stock `river` profile treats every waterway=river and waterway=canal
/// the same and ignores the flow, so near Lyubcha on the Neman it cut through
/// a tributary (upstream) and melioration canals. These profiles keep to the
/// main river: going against the flow costs 4x, canals are forbidden
/// ([WaterMode.riverOnly]) or cost 40x ([WaterMode.withCanals]).
/// Streams, ditches and drains are not in BRouter's data at all.
/// Lakes are areas, not lines, so a point on a lake away from any river line
/// is joined to the nearest river by a straight line (`add_beeline`): the
/// route crosses the lake to the shore instead of stopping where the river
/// enters it.
/// Costs of 10000 and more mean "never use" in BRouter.
String brouterProfile(WaterMode mode) {
  final canalCost = mode == WaterMode.riverOnly ? 100000 : 40;
  return '''
---context:global
assign add_beeline = true
assign downhillcost 0
assign downhillcutoff 1.5
assign uphillcost 0
assign uphillcutoff 1.5

---context:way
assign turncost 0
assign initialcost 0
assign upstream = reversedirection=yes
assign costfactor
  switch route=canoe switch upstream 3 1
  switch waterway=river switch upstream 4 1
  switch or waterway=fairway or waterway=lock waterway=lock_gate 1.2
  switch waterway=canal $canalCost
  100000

---context:node
assign initialcost 0
''';
}

/// Builds routes along rivers with the public BRouter server.
///
/// BRouter (https://github.com/abrensch/brouter, MIT) routes on OpenStreetMap
/// waterways. We upload our own profile ([brouterProfile]) once per app run.
/// The route is built online, then saved on the phone so navigation works
/// without a network.
class BRouterClient {
  BRouterClient({http.Client? client, this.baseUrl = 'https://brouter.de/brouter'})
      : _client = client ?? http.Client();

  final http.Client _client;
  final String baseUrl;

  /// Profile ids the server gave us for this app run.
  final Map<WaterMode, String> _profileIds = {};

  /// Returns the river route through [waypoints] (start, optional middle
  /// points, finish).
  Future<List<GeoPoint>> riverRoute(List<GeoPoint> waypoints) async =>
      (await route(waypoints)).points;

  /// Builds a route through [waypoints]. With [allowCanals] false it first
  /// tries rivers only and falls back to canals when the points cannot be
  /// joined otherwise.
  Future<RiverRouteResult> route(List<GeoPoint> waypoints, {bool allowCanals = false}) async {
    final result = await _route(waypoints, allowCanals: allowCanals);
    if (result.straightM > maxStraightM) {
      throw BRouterException('Точка в ${formatKm(result.straightM)} от ближайшей реки. '
          'Поставь её на реку, озеро или водохранилище.');
    }
    return result;
  }

  /// Longest straight line across a lake we accept (Нарочь is ~12 km wide);
  /// a longer one means the point is on land far from any river.
  static const maxStraightM = 15000.0;

  Future<RiverRouteResult> _route(List<GeoPoint> waypoints, {required bool allowCanals}) async {
    if (waypoints.length < 2) {
      throw ArgumentError('Нужно минимум две точки: старт и финиш');
    }
    if (!allowCanals) {
      try {
        return await _routeWith(waypoints, WaterMode.riverOnly);
      } on _RoutingFailed {
        // No river-only way between the points: try with canals.
      }
    }
    try {
      return await _routeWith(waypoints, WaterMode.withCanals);
    } on _RoutingFailed catch (e) {
      throw BRouterException(_explain(e.body));
    }
  }

  Future<String> _profileId(WaterMode mode) async {
    final known = _profileIds[mode];
    if (known != null) return known;
    try {
      final response = await _client
          .post(Uri.parse('$baseUrl/profile'), body: brouterProfile(mode))
          .timeout(const Duration(seconds: 30));
      if (response.statusCode == 200) {
        final id = (jsonDecode(response.body) as Map<String, dynamic>)['profileid'];
        if (id is String && id.isNotEmpty) return _profileIds[mode] = id;
      }
    } on Object {
      // Fall through to the stock profile below.
    }
    // The server would not take our profile: the stock one still works,
    // it just may cut through canals.
    return 'river';
  }

  Future<RiverRouteResult> _routeWith(List<GeoPoint> waypoints, WaterMode mode) async {
    final lonlats = waypoints
        .map((p) => '${p.lon.toStringAsFixed(6)},${p.lat.toStringAsFixed(6)}')
        .join('|');
    // The public server is sometimes slow or drops a request, so try twice
    // before telling the user.
    Object? lastError;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 2));
      final profile = await _profileId(mode);
      final uri = Uri.parse(
        '$baseUrl?lonlats=$lonlats&profile=$profile&alternativeidx=0&format=geojson',
      );
      final http.Response response;
      try {
        response = await _client.get(uri).timeout(const Duration(seconds: 60));
      } on TimeoutException {
        lastError = BRouterException('Сервер маршрутов долго не отвечает. Попробуй ещё раз через минуту.');
        continue;
      } on Object catch (e) {
        lastError = BRouterException(
            'Не достучался до сервера маршрутов (brouter.de). Проверь интернет и попробуй ещё раз. ($e)');
        continue;
      }
      if (response.statusCode >= 500 && !_isRoutingError(response.body)) {
        // Our uploaded profile may have been cleaned up on the server:
        // upload it again on the next try.
        _profileIds.remove(mode);
        lastError = BRouterException(
            'Сервер маршрутов перегружен (ошибка ${response.statusCode}). Попробуй ещё раз через минуту.');
        continue;
      }
      if (response.statusCode != 200) {
        throw _RoutingFailed(response.body);
      }
      try {
        return parseResult(response.body, mode: mode);
      } on Object {
        throw BRouterException('Сервер маршрутов прислал непонятный ответ. Попробуй ещё раз.');
      }
    }
    throw lastError!;
  }

  /// Parses BRouter's GeoJSON answer, with metres on canals and upstream
  /// taken from its per-segment messages.
  static RiverRouteResult parseResult(String body, {WaterMode mode = WaterMode.riverOnly}) {
    final points = parseGeoJson(body);
    var canalM = 0.0;
    var upstreamM = 0.0;
    var straightM = 0.0;
    final json = jsonDecode(body) as Map<String, dynamic>;
    final props = ((json['features'] as List).first as Map<String, dynamic>)['properties'];
    final messages = props is Map<String, dynamic> ? props['messages'] : null;
    if (messages is List && messages.length > 1) {
      final header = (messages.first as List).cast<Object?>();
      final distI = header.indexOf('Distance');
      final tagsI = header.indexOf('WayTags');
      if (distI >= 0 && tagsI >= 0) {
        for (final row in messages.skip(1)) {
          final r = row as List;
          final metres = double.tryParse('${r[distI]}') ?? 0;
          final tags = '${r[tagsI]}';
          if (tags.contains('direct_segment')) {
            straightM += metres;
          } else if (tags.contains('waterway=canal')) {
            canalM += metres;
          } else if (tags.contains('reversedirection=yes')) {
            upstreamM += metres;
          }
        }
      }
    }
    return RiverRouteResult(points: points, canalM: canalM, upstreamM: upstreamM, straightM: straightM, mode: mode);
  }

  static bool _isRoutingError(String body) =>
      body.contains('not mapped') ||
      body.contains('no track found') ||
      body.contains('from-position') ||
      body.contains('to-position') ||
      body.contains('via-position') ||
      body.contains('island');

  /// Parses BRouter's GeoJSON answer into route points.
  static List<GeoPoint> parseGeoJson(String body) {
    final json = jsonDecode(body) as Map<String, dynamic>;
    final features = json['features'] as List<dynamic>;
    final geometry = (features.first as Map<String, dynamic>)['geometry'] as Map<String, dynamic>;
    final coords = geometry['coordinates'] as List<dynamic>;
    return [
      for (final c in coords)
        GeoPoint(((c as List)[1] as num).toDouble(), (c[0] as num).toDouble()),
    ];
  }

  static String _explain(String body) {
    if (body.contains('island')) {
      return 'Не получилось соединить точки по воде: на карте река прерывается '
          '(например, нет линии через озеро или плотину). Поставь финиш ближе или раздели маршрут на два.';
    }
    if (body.contains('not mapped') || body.contains('no track found')) {
      return 'Не нашёл реку рядом с точкой. Поставь точку прямо на воду.';
    }
    if (body.contains('from-position')) {
      return 'Старт далеко от реки. Поставь точку прямо на воду.';
    }
    if (body.contains('to-position')) {
      return 'Финиш далеко от реки. Поставь точку прямо на воду.';
    }
    final short = body.length > 160 ? '${body.substring(0, 160)}…' : body;
    return 'Маршрут не построился: $short';
  }
}

/// The server answered, but there is no route with this profile.
class _RoutingFailed implements Exception {
  _RoutingFailed(this.body);
  final String body;
}

class BRouterException implements Exception {
  BRouterException(this.message);
  final String message;
  @override
  String toString() => message;
}
