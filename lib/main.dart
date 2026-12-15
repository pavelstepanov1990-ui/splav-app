import 'dart:async';
import 'dart:math' show Point;

import 'package:material_ui/material_ui.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'src/brouter.dart';
import 'src/geo.dart';
import 'src/route_store.dart';

/// Free OpenStreetMap vector style, no API key, allowed to be stored offline.
const String kMapStyle = 'https://tiles.openfreemap.org/styles/liberty';

void main() => runApp(const SplavApp());

class SplavApp extends StatelessWidget {
  const SplavApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Сплав',
      theme: ThemeData(colorSchemeSeed: const Color(0xFF0E7490), useMaterial3: true),
      home: const RiverMapPage(),
    );
  }
}

enum Mode { planning, navigating }

class RiverMapPage extends StatefulWidget {
  const RiverMapPage({super.key});

  @override
  State<RiverMapPage> createState() => _RiverMapPageState();
}

class _RiverMapPageState extends State<RiverMapPage> {
  final _router = BRouterClient();
  final _store = RouteStore();

  MapLibreMapController? _map;
  bool _styleReady = false;

  final List<GeoPoint> _waypoints = [];
  RouteLine? _route;
  double _speedKmh = 4.0;
  bool _busy = false;
  String? _error;

  Mode _mode = Mode.planning;
  StreamSubscription<Position>? _gps;
  RouteProgress? _progress;
  double? _gpsAccuracyM;

  double? _offlineProgress; // 0..100 while downloading
  String? _offlineDone;

  @override
  void initState() {
    super.initState();
    _restore();
  }

  @override
  void dispose() {
    _gps?.cancel();
    WakelockPlus.disable();
    super.dispose();
  }

  Future<void> _restore() async {
    final saved = await _store.load();
    if (saved == null || saved.line.length < 2) return;
    setState(() {
      _waypoints
        ..clear()
        ..addAll(saved.waypoints);
      _route = RouteLine(saved.line);
      _speedKmh = saved.speedKmh;
    });
    await _redraw(fit: true);
  }

  // ---------- Map ----------

  void _onMapCreated(MapLibreMapController c) => _map = c;

  Future<void> _onStyleLoaded() async {
    _styleReady = true;
    await _redraw(fit: true);
  }

  Future<void> _onMapClick(Point<double> _, LatLng at) async {
    if (_mode != Mode.planning || _busy) return;
    final p = GeoPoint(at.latitude, at.longitude);
    setState(() {
      _error = null;
      if (_route != null) {
        // A new tap after a finished route starts a new plan.
        _waypoints.clear();
        _route = null;
      }
      _waypoints.add(p);
    });
    await _redraw();
    if (_waypoints.length >= 2) await _buildRoute();
  }

  Future<void> _redraw({bool fit = false}) async {
    final map = _map;
    if (map == null || !_styleReady) return;
    await map.clearLines();
    await map.clearCircles();

    final route = _route;
    if (route != null) {
      await map.addLine(LineOptions(
        geometry: [for (final p in route.points) LatLng(p.lat, p.lon)],
        lineColor: '#0E7490',
        lineWidth: 5,
        lineOpacity: 0.85,
        lineJoin: 'round',
      ));
    }
    for (var i = 0; i < _waypoints.length; i++) {
      final p = _waypoints[i];
      final isStart = i == 0;
      await map.addCircle(CircleOptions(
        geometry: LatLng(p.lat, p.lon),
        circleRadius: 9,
        circleColor: isStart ? '#16A34A' : '#DC2626',
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 3,
      ));
    }

    if (fit && route != null) {
      final (sw, ne) = route.bounds(padDeg: 0.01);
      await map.animateCamera(CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(sw.lat, sw.lon), northeast: LatLng(ne.lat, ne.lon)),
        left: 40, top: 160, right: 40, bottom: 260,
      ));
    }
  }

  // ---------- Route ----------

  Future<void> _buildRoute() async {
    setState(() => _busy = true);
    try {
      final line = await _router.riverRoute(_waypoints);
      final route = RouteLine(line);
      setState(() => _route = route);
      await _store.save(SavedRoute(waypoints: _waypoints, line: line, speedKmh: _speedKmh));
      await _redraw(fit: true);
    } on Object catch (e) {
      setState(() {
        _error = e is BRouterException
            ? e.message
            : 'Нет связи с сервером маршрутов. Маршрут строится, когда есть интернет.';
        _waypoints.removeLast();
      });
      await _redraw();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reset() async {
    await _stopNavigation();
    await _store.clear();
    setState(() {
      _waypoints.clear();
      _route = null;
      _error = null;
      _offlineDone = null;
    });
    await _redraw();
  }

  // ---------- Offline map ----------

  Future<void> _downloadOffline() async {
    final route = _route;
    if (route == null) return;
    final (sw, ne) = route.bounds(padDeg: 0.03);
    setState(() {
      _offlineProgress = 0;
      _offlineDone = null;
    });
    try {
      await setOfflineTileCountLimit(200000);
      await downloadOfflineRegion(
        OfflineRegionDefinition(
          bounds: LatLngBounds(
            southwest: LatLng(sw.lat, sw.lon),
            northeast: LatLng(ne.lat, ne.lon),
          ),
          mapStyleUrl: kMapStyle,
          minZoom: 8,
          maxZoom: 15,
        ),
        metadata: {'name': 'Маршрут ${formatKm(route.lengthM)}'},
        onEvent: (event) {
          if (!mounted) return;
          setState(() {
            if (event is InProgress) {
              _offlineProgress = event.progress;
            } else if (event is Success) {
              _offlineProgress = null;
              _offlineDone = 'Карта маршрута сохранена, работает без сети';
            } else if (event is Error) {
              _offlineProgress = null;
              _offlineDone = 'Карта не скачалась: ${event.cause.message ?? event.cause.code}';
            }
          });
        },
      );
    } on Object catch (e) {
      setState(() {
        _offlineProgress = null;
        _offlineDone = 'Карта не скачалась: $e';
      });
    }
  }

  // ---------- Navigation ----------

  Future<bool> _ensureLocationPermission() async {
    if (!await Geolocator.isLocationServiceEnabled()) {
      setState(() => _error = 'Включи геолокацию в настройках телефона');
      return false;
    }
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied || perm == LocationPermission.deniedForever) {
      setState(() => _error = 'Нужен доступ к геолокации для навигатора');
      return false;
    }
    return true;
  }

  Future<void> _startNavigation() async {
    final route = _route;
    if (route == null || !await _ensureLocationPermission()) return;
    await WakelockPlus.enable();
    setState(() {
      _mode = Mode.navigating;
      _error = null;
    });
    _gps = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.best,
        distanceFilter: 10,
      ),
    ).listen((pos) {
      final here = GeoPoint(pos.latitude, pos.longitude);
      setState(() {
        _progress = route.progressOf(here);
        _gpsAccuracyM = pos.accuracy;
      });
      _map?.animateCamera(CameraUpdate.newLatLng(LatLng(pos.latitude, pos.longitude)));
    }, onError: (Object e) {
      setState(() => _error = 'GPS: $e');
    });
  }

  Future<void> _stopNavigation() async {
    await _gps?.cancel();
    _gps = null;
    await WakelockPlus.disable();
    if (mounted) {
      setState(() {
        _mode = Mode.planning;
        _progress = null;
      });
    }
  }

  // ---------- UI ----------

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          MapLibreMap(
            styleString: kMapStyle,
            initialCameraPosition: const CameraPosition(
              target: LatLng(53.95, 26.9), // Ислочь, Беларусь
              zoom: 9,
            ),
            onMapCreated: _onMapCreated,
            onStyleLoadedCallback: _onStyleLoaded,
            onMapClick: _onMapClick,
            myLocationEnabled: true,
            myLocationRenderMode: MyLocationRenderMode.normal,
            compassEnabled: true,
            annotationOrder: const [AnnotationType.line, AnnotationType.circle],
          ),
          SafeArea(child: Padding(padding: const EdgeInsets.all(12), child: _topCard())),
          if (_route != null)
            Align(
              alignment: Alignment.bottomCenter,
              child: SafeArea(
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: _mode == Mode.navigating ? _navPanel() : _planPanel(),
                ),
              ),
            ),
          if (_busy) const Center(child: CircularProgressIndicator()),
        ],
      ),
    );
  }

  Widget _topCard() {
    final String text;
    if (_error != null) {
      text = _error!;
    } else if (_mode == Mode.navigating) {
      text = 'Навигатор: держи телефон с GPS, экран не гаснет';
    } else if (_waypoints.isEmpty) {
      text = 'Тапни по реке, где начинаешь сплав';
    } else if (_route == null) {
      text = 'Теперь тапни по реке, где финиш';
    } else {
      text = 'Новый тап по карте начнёт новый маршрут';
    }
    return Card(
      color: _error != null ? Colors.red.shade50 : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Expanded(child: Text(text, style: const TextStyle(fontSize: 16))),
            if (_waypoints.isNotEmpty)
              IconButton(
                tooltip: 'Сбросить',
                icon: const Icon(Icons.close),
                onPressed: _reset,
              ),
          ],
        ),
      ),
    );
  }

  Widget _planPanel() {
    final route = _route!;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(formatKm(route.lengthM),
                style: Theme.of(context).textTheme.displaySmall),
            Text('по руслу · ${formatDuration(route.lengthM, _speedKmh)} при ${_speedKmh.toStringAsFixed(1)} км/ч'),
            Slider(
              value: _speedKmh,
              min: 2,
              max: 8,
              divisions: 12,
              label: '${_speedKmh.toStringAsFixed(1)} км/ч',
              onChanged: (v) => setState(() => _speedKmh = v),
              onChangeEnd: (_) => _store.save(SavedRoute(
                  waypoints: _waypoints, line: route.points, speedKmh: _speedKmh)),
            ),
            if (_offlineProgress != null)
              LinearProgressIndicator(value: _offlineProgress! / 100),
            if (_offlineDone != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(_offlineDone!),
              ),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.download),
                    label: const Text('Карта офлайн'),
                    onPressed: _offlineProgress == null ? _downloadOffline : null,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    icon: const Icon(Icons.navigation),
                    label: const Text('Навигатор'),
                    onPressed: _startNavigation,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _navPanel() {
    final route = _route!;
    final p = _progress;
    final offRoute = p != null && p.offRouteM > 150;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Осталось до финиша', style: Theme.of(context).textTheme.labelLarge),
            Text(p == null ? 'Ищу GPS…' : formatKm(p.remainingM),
                style: Theme.of(context).textTheme.displayMedium),
            if (p != null)
              Text('≈ ${formatDuration(p.remainingM, _speedKmh)} · пройдено ${formatKm(p.alongM)} из ${formatKm(route.lengthM)}'),
            if (offRoute)
              Text('Ты в ${formatKm(p.offRouteM)} от маршрута',
                  style: const TextStyle(color: Colors.red)),
            if (_gpsAccuracyM != null)
              Text('Точность GPS ±${_gpsAccuracyM!.round()} м',
                  style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 8),
            OutlinedButton(onPressed: _stopNavigation, child: const Text('Завершить')),
          ],
        ),
      ),
    );
  }
}
