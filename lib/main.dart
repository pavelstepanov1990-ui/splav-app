import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' show Point;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:geolocator/geolocator.dart';
import 'package:maplibre_gl/maplibre_gl.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'src/account_page.dart';
import 'src/auth_service.dart';
import 'src/avatar.dart';
import 'src/brouter.dart';
import 'src/chat_page.dart';
import 'src/geo.dart';
import 'src/group_chat.dart';
import 'src/group_api.dart';
import 'src/group_store.dart';
import 'src/power_settings.dart';
import 'src/profile.dart';
import 'src/route_store.dart';
import 'src/route_sync.dart';
import 'src/scratch_map_page.dart';
import 'src/social_sign_in.dart';
import 'src/track.dart';
import 'src/trip_stats.dart';
import 'src/weather.dart';
import 'src/weather_view.dart';

/// Free OpenStreetMap vector style, no API key, allowed to be stored offline.
const String kMapStyle = 'https://tiles.openfreemap.org/styles/liberty';

/// Colours for group members on the map and in the list.
const List<Color> kMemberColors = [
  Color(0xFF7C3AED),
  Color(0xFFEA580C),
  Color(0xFF0891B2),
  Color(0xFFDB2777),
  Color(0xFF65A30D),
  Color(0xFFCA8A04),
  Color(0xFF4F46E5),
  Color(0xFF0D9488),
];

/// A member's last point counts as fresh for this long.
const Duration kFreshPosition = Duration(minutes: 10);

String _hex(Color c) =>
    '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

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

class _RiverMapPageState extends State<RiverMapPage> with WidgetsBindingObserver {
  final _router = BRouterClient();
  final _store = RouteStore();

  MapLibreMapController? _map;
  bool _styleReady = false;

  final List<GeoPoint> _waypoints = [];
  RouteLine? _route;

  // Correcting a built route: taps add points the route must pass.
  bool _editing = false;
  bool _allowCanals = false;
  final List<GeoPoint> _addedVias = [];
  String? _routeWarning;

  /// The open route as stored on the phone (name, offline map).
  SavedRoute? _saved;
  double _speedKmh = 4.0;
  bool _busy = false;
  String? _error;

  Mode _mode = Mode.planning;
  StreamSubscription<Position>? _gps;
  RouteProgress? _progress;
  double? _gpsAccuracyM;

  double? _offlineProgress; // 0..100 while downloading
  String? _offlineDone;

  // Trip stats (work offline, from this phone's GPS).
  final _groupStore = GroupStore();
  TripStart? _tripStart;

  // The GPS track of the trip under way, recorded with or without a plan.
  final _trackStore = ActiveTrackStore();
  TrackRecorder? _track;
  Line? _trackLine;
  bool _drawingTrack = false;
  DateTime? _trackSavedAt;
  double? _speedNowKmh;

  // Account (optional) and cloud backup of routes.
  final _auth = AuthService();
  late final _social = SocialSignIn(_auth.api);
  final _routeSync = RouteSync();
  Timer? _routeSyncTimer;
  bool _routeSyncing = false;
  DateTime? _lastRouteSync;

  // Photos and "about me" of the open group's members.
  final _profileCache = MemberProfileCache();
  Map<String, MemberProfile> _profiles = {};
  String? _profilesCode;
  DateTime? _profilesAt;
  int _profilesCount = 0;

  // Group trip.
  late final _groupApi = GroupApi(accessToken: _auth.accessToken);
  late final _chat = GroupChat(_groupApi)..addListener(_chatChanged);

  void _chatChanged() {
    if (mounted) setState(() {}); // Unread count on the group panel.
  }
  final _weather = WeatherService();
  Identity? _me;
  Membership? _group;
  GroupStatus? _groupStatus;
  String? _groupNote;
  PositionReport? _pendingReport;
  bool _leaderRouteDirty = false;
  bool _syncing = false;
  List<Circle> _memberCircles = [];
  Timer? _ticker;
  DateTime? _lastSyncAt;
  bool _onScreen = true;
  PowerSettings _power = const PowerSettings();

  bool get _isLeader => _group != null && _me != null && _group!.leaderId == _me!.memberId;
  bool get _isFollower => _group != null && !_isLeader;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _restore();
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (!mounted) return;
      if (_onScreen) setState(() {}); // Refresh elapsed time and "N min ago".
      if (_power.shouldSync(now: DateTime.now(), lastSync: _lastSyncAt, appOnScreen: _onScreen)) {
        _syncGroup();
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final onScreen = state == AppLifecycleState.resumed;
    if (onScreen == _onScreen) return;
    _onScreen = onScreen;
    if (!onScreen && _track != null) {
      // The phone may kill the app in the background: keep the track safe.
      _trackStore.save(_track);
      _trackSavedAt = DateTime.now();
    }
    if (onScreen) {
      // Opening the app always brings the group up to date.
      setState(() {});
      _syncGroup();
      _syncRoutes();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _ticker?.cancel();
    _chat.dispose();
    _routeSyncTimer?.cancel();
    _gps?.cancel();
    WakelockPlus.disable();
    super.dispose();
  }

  Future<void> _restore() async {
    _power = await PowerSettings.load();
    await _auth.restore();
    final me = await _groupStore.identity();
    final group = await _groupStore.membership();
    final status = group == null ? null : await _groupStore.lastStatus();
    final pending = group == null ? null : await _groupStore.pendingReport();
    final tripStart = await _groupStore.tripStart();
    final saved = await _store.load();
    final track = await _trackStore.load();
    if (!mounted) return;
    setState(() {
      _me = me;
      _group = group;
      _groupStatus = status;
      _pendingReport = pending;
      _tripStart = tripStart;
      if (saved != null && saved.isUsable) _show(saved);
    });
    await _chat.open(_group?.code, _me);
    await _redraw(fit: true);
    if (track != null) await _resumeTrack(track);
    unawaited(_syncRoutes());
    await _syncGroup();
  }

  // ---------- Account ----------

  /// Backs up routes to the account. Returns an error text, or null.
  Future<String?> _syncRoutes() async {
    if (!_auth.signedIn || _routeSyncing) return null;
    _routeSyncing = true;
    try {
      final token = await _auth.accessToken();
      if (token == null) return null;
      final changed = await _routeSync.sync(token);
      _lastRouteSync = DateTime.now();
      if (changed && mounted) {
        // Another phone may have renamed or changed the open route.
        final open = await _store.load();
        if (mounted && open != null && open.id == _saved?.id && _mode == Mode.planning && !_isFollower) {
          setState(() => _show(open));
          await _redraw();
        }
      }
      return null;
    } on Object {
      return 'Нет связи с сервером. Маршруты сохранены на телефоне и уйдут в облако, когда будет интернет.';
    } finally {
      _routeSyncing = false;
    }
  }

  /// Syncs a little later, so several quick changes go in one go.
  void _routesChanged() {
    if (!_auth.signedIn) return;
    _routeSyncTimer?.cancel();
    _routeSyncTimer = Timer(const Duration(seconds: 5), _syncRoutes);
  }

  Future<void> _openAccount() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => AccountPage(
        auth: _auth,
        social: _social,
        onSignedIn: () async {
          // The account name is the name others see in groups.
          final name = _auth.session?.name;
          if (name != null && name.trim().isNotEmpty) {
            await _groupStore.saveName(name.trim());
            _me = await _groupStore.identity();
          }
          await _syncRoutes();
          unawaited(_refreshProfiles(force: true));
        },
        syncNow: _syncRoutes,
        lastSync: () => _lastRouteSync,
        onSignedOut: () async => _lastRouteSync = null,
        onOpenScratchMap: _openScratchMap,
      ),
    ));
    if (mounted) setState(() {});
  }

  /// Puts [saved] on the screen. Call inside setState.
  void _show(SavedRoute saved) {
    _saved = saved;
    _waypoints
      ..clear()
      ..addAll(saved.waypoints);
    _route = saved.line.length >= 2 ? RouteLine(saved.line) : null;
    _speedKmh = saved.speedKmh;
    _allowCanals = saved.allowCanals;
    _editing = false;
    _addedVias.clear();
    _routeWarning = null;
    _offlineDone = null;
    _error = null;
  }

  /// The plan on the screen: a route, or only a start.
  SavedRoute? _currentSavedRoute() {
    final route = _route;
    if (route == null && _waypoints.length != 1) return null;
    final line = route?.points ?? const <GeoPoint>[];
    final saved = _saved;
    if (saved == null) {
      return SavedRoute(waypoints: List.of(_waypoints), line: line, speedKmh: _speedKmh, allowCanals: _allowCanals);
    }
    return SavedRoute(
      waypoints: List.of(_waypoints),
      line: line,
      speedKmh: _speedKmh,
      id: saved.id,
      name: saved.name,
      createdAt: saved.createdAt,
      offlineRegionId: saved.offlineRegionId,
      allowCanals: _allowCanals,
      recorded: saved.recorded,
      tripStartedAt: saved.tripStartedAt,
      tripFinishedAt: saved.tripFinishedAt,
      movingSeconds: saved.movingSeconds,
    );
  }

  /// A plan with only a start is on the screen (no finish yet).
  bool get _startOnly => _route == null && _waypoints.length == 1;

  /// "23,4 км", or "без финиша" for a plan with only a start.
  String _routeSize(SavedRoute r) => r.isOpenEnded ? 'без финиша' : formatKm(r.lengthM);

  Future<void> _resetTripStart() async {
    _tripStart = null;
    await _groupStore.saveTripStart(null);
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
    final route = _route;
    final correcting = _editing && route != null && _isLeader;
    // The leader of a group with only a start may add a finish later.
    final addingFinish = _isLeader && _startOnly;
    if (_group != null && !correcting && !addingFinish) {
      setState(() => _error = _isLeader
          ? 'Открыта группа «${_group!.name}». Поправить её маршрут: «Править». '
              'Новый маршрут: значок группы → «Закрыть группу».'
          : 'Маршрут задаёт ведущий группы. Свой маршрут: значок группы → «Закрыть группу».');
      return;
    }
    if (_editing && route != null) {
      // Correction: the route must pass this point. Put it between the
      // waypoints it lies between along the current route.
      final along = route.alongOf(p);
      var index = 1;
      while (index < _waypoints.length - 1 && route.alongOf(_waypoints[index]) <= along) {
        index++;
      }
      setState(() {
        _error = null;
        _waypoints.insert(index, p);
        _addedVias.add(p);
      });
      await _redraw();
      await _buildRoute(added: p);
      return;
    }
    setState(() {
      _error = null;
      if (_route != null) {
        // A new tap after a finished route starts a new plan.
        _waypoints.clear();
        _route = null;
        _saved = null;
        _allowCanals = false;
        _addedVias.clear();
        _routeWarning = null;
      }
      _waypoints.add(p);
    });
    await _redraw();
    if (_waypoints.length >= 2) await _buildRoute(added: p);
  }

  /// Takes back the last point added while correcting.
  Future<void> _undoVia() async {
    if (_addedVias.isEmpty || _busy) return;
    final last = _addedVias.removeLast();
    setState(() => _waypoints.remove(last));
    await _buildRoute();
  }

  Future<void> _setAllowCanals(bool v) async {
    if (_busy) return;
    setState(() => _allowCanals = v);
    await _buildRoute();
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
        // A recorded track is orange, a plan is blue.
        lineColor: _saved?.recorded ?? false ? '#EA580C' : '#0E7490',
        lineWidth: 5,
        lineOpacity: 0.85,
        lineJoin: 'round',
      ));
    }
    _trackLine = null;
    final track = _track;
    if (track != null && track.points.length >= 2) _trackLine = await map.addLine(_trackOptions(track));
    for (var i = 0; i < _waypoints.length; i++) {
      final p = _waypoints[i];
      final isStart = i == 0;
      final isFinish = i == _waypoints.length - 1 && i > 0;
      await map.addCircle(CircleOptions(
        geometry: LatLng(p.lat, p.lon),
        circleRadius: isStart || isFinish ? 9 : 7,
        circleColor: isStart ? '#16A34A' : (isFinish ? '#DC2626' : '#F59E0B'),
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 3,
      ));
    }

    _memberCircles = [];
    await _drawMembers();

    if (fit && route != null) {
      final (sw, ne) = route.bounds(padDeg: 0.01);
      await map.animateCamera(CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(sw.lat, sw.lon), northeast: LatLng(ne.lat, ne.lon)),
        left: 40, top: 160, right: 40, bottom: 260,
      ));
    } else if (fit && _startOnly) {
      final s = _waypoints.first;
      await map.animateCamera(CameraUpdate.newLatLngZoom(LatLng(s.lat, s.lon), 12));
    }
  }

  LineOptions _trackOptions(TrackRecorder track) => LineOptions(
        geometry: [for (final p in track.points) LatLng(p.lat, p.lon)],
        lineColor: '#EA580C',
        lineWidth: 4,
        lineOpacity: 0.9,
        lineJoin: 'round',
      );

  /// Draws the track being recorded, a bit longer with each GPS point.
  Future<void> _drawTrack() async {
    final map = _map;
    final track = _track;
    if (map == null || !_styleReady || track == null || track.points.length < 2 || _drawingTrack) return;
    _drawingTrack = true;
    try {
      final line = _trackLine;
      if (line == null) {
        _trackLine = await map.addLine(_trackOptions(track));
      } else {
        await map.updateLine(line, _trackOptions(track));
      }
    } on Object {
      // The map was redrawn meanwhile; the next point draws it again.
      _trackLine = null;
    } finally {
      _drawingTrack = false;
    }
  }

  // ---------- Route ----------

  /// Builds the route through [_waypoints]. If it fails, [added] (the point
  /// just tapped) is taken back.
  Future<void> _buildRoute({GeoPoint? added}) async {
    setState(() => _busy = true);
    try {
      final result = await _router.route(_waypoints, allowCanals: _allowCanals);
      final line = result.points;
      final route = RouteLine(line);
      // A corrected route stays the same saved route (name, offline map).
      // So does the leader's rebuilt group route.
      final previous = _saved;
      // A plan with only a start becomes the same plan with a finish.
      final keep = previous != null && (_isLeader || _editing || added == null || previous.isOpenEnded);
      final saved = await _store.save(SavedRoute(
        waypoints: List.of(_waypoints),
        line: line,
        speedKmh: _speedKmh,
        id: keep ? previous.id : null,
        name: keep ? previous.name : null,
        createdAt: keep ? previous.createdAt : null,
        offlineRegionId: keep ? previous.offlineRegionId : null,
        allowCanals: _allowCanals,
      ));
      _routesChanged();
      setState(() {
        _route = route;
        _saved = saved;
        _error = null;
        _routeWarning = result.warning;
        if (result.mode == WaterMode.withCanals && !_allowCanals && result.canalM >= 200) {
          _routeWarning = 'Только по рекам точки не соединить, пришлось через канал. ${result.warning}';
        }
      });
      await _resetTripStart();
      await _redraw(fit: true);
      if (_isLeader && saved.id == _group!.routeId) {
        _leaderRouteDirty = true;
        unawaited(_syncGroup());
      }
    } on Object catch (e) {
      setState(() {
        _error = e is BRouterException ? e.message : 'Маршрут не построился: $e';
        if (added != null) {
          _waypoints.remove(added);
          _addedVias.remove(added);
        }
      });
      await _redraw();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reset() async {
    // Clearing the map closes the open group; the group stays in the list.
    await _closeGroup();
    await _stopNavigation();
    await _store.clear();
    await _resetTripStart();
    setState(() {
      _waypoints.clear();
      _route = null;
      _saved = null;
      _error = null;
      _offlineDone = null;
      _editing = false;
      _allowCanals = false;
      _addedVias.clear();
      _routeWarning = null;
    });
    await _redraw();
  }

  // ---------- Offline map ----------

  Future<void> _downloadOffline() async {
    final route = _route;
    if (route == null && !_startOnly) return;
    if (_saved == null) {
      // A plan with only a start: keep it in "Мои маршруты" with its map.
      final plan = _currentSavedRoute();
      if (plan == null) return;
      final stored = await _store.save(plan);
      _routesChanged();
      if (!mounted) return;
      setState(() => _saved = stored);
    }
    final routeId = _saved?.id;
    // With no finish, the map covers about 12 km around the start.
    final (sw, ne) = route != null
        ? route.bounds(padDeg: 0.03)
        : (
            GeoPoint(_waypoints.first.lat - 0.11, _waypoints.first.lon - 0.18),
            GeoPoint(_waypoints.first.lat + 0.11, _waypoints.first.lon + 0.18),
          );
    setState(() {
      _offlineProgress = 0;
      _offlineDone = null;
    });
    int? regionId;
    var finished = false;
    Future<void> remember() async {
      if (routeId == null || regionId == null) return;
      final routes = await _store.all();
      final r = routes.where((x) => x.id == routeId).firstOrNull;
      if (r == null) return;
      final old = r.offlineRegionId;
      final updated = r.copyWith(offlineRegionId: regionId);
      final current = await _store.load();
      await _store.save(updated);
      // save() opens the route; keep the one that is open now.
      if (current != null && current.id != routeId) await _store.select(current.id!);
      if (old != null && old != regionId) {
        try {
          await deleteOfflineRegion(old);
        } on Object {
          // Already gone.
        }
      }
      if (mounted && _saved?.id == routeId) setState(() => _saved = updated);
    }

    try {
      await setOfflineTileCountLimit(200000);
      final region = await downloadOfflineRegion(
        OfflineRegionDefinition(
          bounds: LatLngBounds(
            southwest: LatLng(sw.lat, sw.lon),
            northeast: LatLng(ne.lat, ne.lon),
          ),
          mapStyleUrl: kMapStyle,
          minZoom: 8,
          maxZoom: 15,
        ),
        metadata: {'name': _saved?.title ?? 'Маршрут', 'routeId': ?routeId},
        onEvent: (event) {
          if (!mounted) return;
          setState(() {
            if (event is InProgress) {
              _offlineProgress = event.progress;
            } else if (event is Success) {
              _offlineProgress = null;
              _offlineDone = 'Карта маршрута сохранена, работает без сети';
              finished = true;
              remember();
            } else if (event is Error) {
              _offlineProgress = null;
              _offlineDone = 'Карта не скачалась: ${event.cause.message ?? event.cause.code}';
            }
          });
        },
      );
      regionId = region.id;
      if (finished) await remember();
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

  /// Something to navigate: a route, or a plan with only a start.
  bool get _canNavigate => _route != null || _startOnly;

  /// Starts the navigator. With [quick] there is no plan at all: the start
  /// is where the phone is now. A track is recorded either way.
  Future<void> _startNavigation({bool quick = false}) async {
    if (!quick && !_canNavigate) return;
    if (!await _ensureLocationPermission()) return;
    if (_power.keepScreenOn) await WakelockPlus.enable();
    if (_track == null) {
      // A new trip: time and speed count from now.
      await _resetTripStart();
      _track = TrackRecorder(
        startedAt: DateTime.now(),
        routeId: _saved?.id,
        plannedStart: _saved == null && _startOnly ? _waypoints.first : null,
      );
      await _trackStore.save(_track);
      _trackSavedAt = DateTime.now();
    } else {
      _tripStart ??= await _groupStore.tripStart();
    }
    if (!mounted) return;
    setState(() {
      _mode = Mode.navigating;
      _editing = false;
      _error = null;
    });
    await _redraw();
    _listenGps();
  }

  /// "Старт отсюда": no planning, the trip starts where the phone is.
  Future<void> _quickStart() async {
    if (_busy || _mode == Mode.navigating) return;
    await _closeGroup();
    await _store.clear();
    setState(() {
      _waypoints.clear();
      _route = null;
      _saved = null;
      _editing = false;
      _addedVias.clear();
      _routeWarning = null;
      _offlineDone = null;
    });
    await _startNavigation(quick: true);
  }

  void _listenGps() {
    _gps?.cancel();
    _gps = Geolocator.getPositionStream(locationSettings: _locationSettings()).listen(_onFix, onError: (Object e) {
      if (mounted) setState(() => _error = 'GPS: $e');
    });
  }

  /// Re-attaches the GPS with new settings; the trip goes on.
  Future<void> _restartGps() async {
    await _gps?.cancel();
    _gps = null;
    if (_mode == Mode.navigating) _listenGps();
  }

  void _onFix(Position pos) {
    if (!mounted) return;
    final here = GeoPoint(pos.latitude, pos.longitude);
    final now = DateTime.now();
    final route = _route;
    final track = _track;
    final added = track?.add(here, pos.accuracy, now) ?? false;
    if (route == null && _waypoints.isEmpty) {
      // Quick start: the first fix is the start.
      _waypoints.add(here);
      unawaited(_redraw());
    }
    final progress = route?.progressOf(here);
    // With a route: along the route. Without: the distance paddled.
    final along = progress?.alongM ?? track?.lengthM ?? 0;
    _tripStart ??= TripStart(now, along);
    _tripStart!.addFix(along, now);
    _groupStore.saveTripStart(_tripStart);
    if (added) {
      unawaited(_drawTrack());
      final at = _trackSavedAt;
      if (at == null || now.difference(at) > const Duration(seconds: 20)) {
        _trackSavedAt = now;
        _trackStore.save(track);
      }
    }
    setState(() {
      _progress = progress;
      _gpsAccuracyM = pos.accuracy;
      _speedNowKmh = pos.speed >= 0 && pos.accuracy <= kTrackMaxAccuracyM ? pos.speed * 3.6 : null;
      _pendingReport = PositionReport(
        position: here,
        accuracyM: pos.accuracy,
        alongM: along,
        remainingM: progress?.remainingM,
        avgSpeedKmh: _movingSpeed(along),
        startedAt: _tripStart!.startedAt,
        positionAt: now,
      );
    });
    _map?.animateCamera(CameraUpdate.newLatLng(LatLng(pos.latitude, pos.longitude)));
  }

  /// After a restart: goes on with the track the app was recording.
  Future<void> _resumeTrack(TrackRecorder track) async {
    final last = track.lastAt ?? track.startedAt;
    final stale = DateTime.now().difference(last) > GroupStore.tripMaxAge;
    final otherRoute = track.routeId != null && track.routeId != _saved?.id;
    _track = track;
    if (stale || otherRoute) {
      // An old trip, or another route is open: just keep the track.
      await _finishTrack();
      if (mounted) setState(() {});
      return;
    }
    if (track.routeId == null) {
      final start = track.plannedStart ?? track.start;
      setState(() {
        _saved = null;
        _route = null;
        _waypoints
          ..clear()
          ..addAll([?start]);
      });
    }
    await _startNavigation(quick: true);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Продолжаю запись трека: уже ${formatKm(track.lengthM)}')),
      );
    }
  }

  /// Saves the recorded track to "Мои маршруты". Returns it, or null when
  /// there was nothing worth keeping.
  Future<SavedRoute?> _finishTrack() async {
    final track = _track;
    if (track == null) return null;
    _track = null;
    _trackLine = null;
    await _trackStore.save(null);
    if (track.points.length < 2 || track.lengthM < 100) return null;
    final all = await _store.all();
    final plan = track.routeId == null ? null : all.where((r) => r.id == track.routeId).firstOrNull;
    final moving = _tripStart?.moving;
    final movingKmh = moving == null ? null : movingSpeedKmh(distanceM: track.lengthM, movingTime: moving);
    final current = await _store.load();
    final saved = await _store.save(SavedRoute(
      waypoints: [track.points.first, track.points.last],
      line: List.of(track.points),
      speedKmh: (movingKmh ?? _speedKmh).clamp(2.0, 8.0),
      name: plan == null || plan.isOpenEnded ? null : 'Трек: ${plan.title}',
      recorded: true,
      tripStartedAt: track.startedAt,
      tripFinishedAt: track.lastAt ?? DateTime.now(),
      movingSeconds: moving?.inSeconds,
    ));
    // save() opens the track; keep the open plan open.
    if (current != null) {
      await _store.select(current.id!);
    } else {
      await _store.clear();
    }
    _routesChanged();
    return saved;
  }

  Future<void> _confirmFinish() async {
    final km = _track?.lengthM ?? 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Закончить сплав?'),
        content: Text(km >= 100
            ? 'Трек ${formatKm(km)} сохранится в «Мои маршруты».'
            : 'Трек пока слишком короткий, сохранять нечего.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Плывём дальше')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Закончить')),
        ],
      ),
    );
    if (ok == true) await _stopNavigation();
  }

  LocationSettings _locationSettings() {
    final distance = _power.distanceFilterM;
    const accuracy = LocationAccuracy.best;
    if (Platform.isIOS) {
      return AppleSettings(
        accuracy: accuracy,
        distanceFilter: distance,
        activityType: ActivityType.otherNavigation,
        pauseLocationUpdatesAutomatically: false,
        allowBackgroundLocationUpdates: _power.gpsInBackground,
        showBackgroundLocationIndicator: _power.gpsInBackground,
      );
    }
    if (Platform.isAndroid) {
      return AndroidSettings(
        accuracy: accuracy,
        distanceFilter: distance,
        foregroundNotificationConfig: _power.gpsInBackground
            ? const ForegroundNotificationConfig(
                notificationTitle: 'Сплав: навигатор',
                notificationText: 'Считаю км до финиша',
                enableWakeLock: true,
                setOngoing: true,
              )
            : null,
      );
    }
    return LocationSettings(accuracy: accuracy, distanceFilter: distance);
  }

  Future<void> _setPower(PowerSettings p) async {
    final gpsChanged =
        p.gpsInBackground != _power.gpsInBackground || p.preciseGps != _power.preciseGps;
    setState(() => _power = p);
    await p.save();
    if (_mode != Mode.navigating) return;
    if (p.keepScreenOn) {
      await WakelockPlus.enable();
    } else {
      await WakelockPlus.disable();
    }
    if (gpsChanged) await _restartGps();
  }

  void _openPowerSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        Future<void> change(PowerSettings p) async {
          await _setPower(p);
          setSheet(() {});
        }

        final p = _power;
        final t = Theme.of(ctx).textTheme;
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('Экономия батареи', style: t.titleLarge),
                const SizedBox(height: 4),
                const Text('Больше всего батареи тратит экран, потом GPS. Интернет раз в несколько минут почти не тратит.'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Не гасить экран в навигаторе'),
                  subtitle: const Text('Удобно смотреть, но разряжает быстрее всего'),
                  value: p.keepScreenOn,
                  onChanged: (v) => change(p.copyWith(keepScreenOn: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('GPS при погашенном экране'),
                  subtitle: Text(p.gpsInBackground
                      ? 'Км, время на ходу и точка для группы считаются всё время'
                      : 'GPS работает, только когда приложение открыто. Пока телефон в кармане, км не считаются, при открытии всё догонит'),
                  value: p.gpsInBackground,
                  onChanged: (v) => change(p.copyWith(gpsInBackground: v)),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Точный GPS'),
                  subtitle: Text(p.preciseGps ? 'Точка каждые 10 м' : 'Точка каждые 50 м, чуть экономнее'),
                  value: p.preciseGps,
                  onChanged: (v) => change(p.copyWith(preciseGps: v)),
                ),
                const SizedBox(height: 8),
                Text('Связь с группой', style: t.titleMedium),
                const SizedBox(height: 4),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final e in SyncEvery.values)
                      ChoiceChip(
                        label: Text(e.label),
                        selected: p.syncEvery == e,
                        onSelected: (_) => change(p.copyWith(syncEvery: e)),
                      ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  p.syncEvery.interval == null
                      ? 'Точка уходит группе и обновляются другие, только пока приложение открыто.'
                      : 'Отправлять свою точку и получать точки группы ${p.syncEvery == SyncEvery.halfMinute ? 'каждые 30 секунд' : 'раз в ${p.syncEvery.label}'}. При открытии приложения обновится сразу.',
                  style: t.bodySmall,
                ),
              ],
            ),
          ),
        );
      }),
    );
  }

  /// Ends the trip: the GPS stops and the track goes to "Мои маршруты".
  Future<void> _stopNavigation() async {
    await _gps?.cancel();
    _gps = null;
    await WakelockPlus.disable();
    final wasNavigating = _mode == Mode.navigating;
    final track = await _finishTrack();
    await _resetTripStart();
    if (!mounted) return;
    setState(() {
      _mode = Mode.planning;
      _progress = null;
      _speedNowKmh = null;
      // A trip with no finish: show what was paddled.
      if (track != null && _group == null && _route == null) {
        _show(track);
      }
    });
    if (track != null && _saved?.id == track.id) {
      await _store.select(track.id!);
      await _redraw(fit: true);
    } else if (wasNavigating) {
      await _redraw();
    }
    if (track != null && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text('Трек ${formatKm(track.lengthM)} сохранён в «Мои маршруты»'),
      ));
    }
  }

  double? _averageSpeed(double alongM, DateTime now) {
    final start = _tripStart;
    if (start == null) return null;
    return averageSpeedKmh(
      alongAtStartM: start.alongAtStartM,
      alongNowM: alongM,
      startedAt: start.startedAt,
      now: now,
    );
  }

  /// Speed while actually paddling, stops (lunch, shore) left out.
  double? _movingSpeed(double alongM) {
    final start = _tripStart;
    if (start == null) return null;
    return movingSpeedKmh(distanceM: alongM - start.alongAtStartM, movingTime: start.moving);
  }

  // ---------- Group trip ----------

  /// Sends this phone's position and fetches everyone else's.
  /// Without a network it keeps the last known data and tries again later.
  Future<void> _syncGroup() async {
    final group = _group;
    final me = _me;
    if (group == null || me == null || _syncing || !_groupApi.isConfigured) return;
    _syncing = true;
    _lastSyncAt = DateTime.now();
    try {
      if (_leaderRouteDirty && _isLeader) {
        final saved = _currentSavedRoute();
        // Only the group's own route goes to the group.
        if (saved != null && saved.id == group.routeId) {
          final v = await _groupApi.updateRoute(group.code, me.memberId, me.token, saved.toJson());
          _group = group.withRouteVersion(v);
          await _groupStore.saveMembership(_group!);
        }
        _leaderRouteDirty = false;
      }
      final report = _pendingReport;
      if (report != null && !group.finished) {
        await _groupApi.report(group.code, me.memberId, me.token, report);
        if (identical(_pendingReport, report)) _pendingReport = null;
        await _groupStore.savePendingReport(null);
      }
      final status = await _groupApi.status(group.code, me.memberId, me.token);
      if (_group?.code != group.code) return; // Switched meanwhile.
      await _groupStore.saveStatus(status);
      final current = _group!;
      final fresh = current.copyWith(
        name: status.name,
        tripDate: status.tripDate,
        tripEndDate: status.tripEndDate,
        clearDate: status.tripDate == null,
        finished: status.finished,
        memberCount: status.members.length,
      );
      await _groupStore.saveMembership(fresh);
      _group = fresh;
      if (!_isLeader && status.routeVersion > fresh.routeVersion) {
        await _takeGroupRoute(fresh, me);
      }
      if (!mounted) return;
      setState(() {
        _groupStatus = status;
        _groupNote = null;
      });
      await _drawMembers();
      if (_chat.code == group.code) unawaited(_chat.sync());
      unawaited(_refreshProfiles());
    } on GroupException catch (e) {
      if (mounted) setState(() => _groupNote = e.message);
    } on Object {
      // No signal. Keep the last report to send it later.
      final pending = _pendingReport;
      if (pending != null) await _groupStore.savePendingReport(pending);
      if (mounted) setState(() => _groupNote = 'Нет сети: показываю последние известные точки');
    } finally {
      _syncing = false;
    }
  }

  /// Gets members' photos and "about me" now and then (they rarely change).
  Future<void> _refreshProfiles({bool force = false}) async {
    final group = _group;
    final me = _me;
    if (group == null || me == null) return;
    if (_profilesCode != group.code) {
      _profilesCode = group.code;
      _profilesAt = null;
      final cached = await _profileCache.load(group.code);
      if (mounted && _group?.code == group.code) setState(() => _profiles = cached);
    }
    final count = _groupStatus?.members.length ?? 0;
    final at = _profilesAt;
    if (!force &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 10) &&
        count == _profilesCount) {
      return;
    }
    // Someone joined, or 10 minutes passed.
    _profilesAt = DateTime.now();
    _profilesCount = count;
    try {
      final list = await _groupApi.memberProfiles(group.code, me.memberId, me.token);
      await _profileCache.save(group.code, list);
      if (!mounted || _group?.code != group.code) return;
      setState(() => _profiles = {for (final p in list) p.memberId: p});
    } on Object {
      // No network, or profiles.sql not applied yet: names still work.
    }
  }

  String? _avatarUrlOf(String memberId) {
    final path = _profiles[memberId]?.avatarPath;
    return path == null ? null : avatarUrl(path);
  }

  Widget _memberAvatar(MemberStatus m, {double radius = 16}) =>
      UserAvatar(url: _avatarUrlOf(m.memberId), name: m.name, color: _memberColor(m), radius: radius);

  void _showMember(String memberId, String name) {
    final m = _groupStatus?.members.where((x) => x.memberId == memberId).firstOrNull;
    final p = _profiles[memberId];
    showMemberProfile(
      context,
      name: p?.name ?? m?.name ?? name,
      profile: p,
      avatarUrl: _avatarUrlOf(memberId),
      color: m == null ? null : _memberColor(m),
      note: memberId == _me?.memberId
          ? 'Это ты. Фото и «о себе» меняются в Аккаунте.'
          : memberId == _groupStatus?.leaderId
              ? 'Ведущий'
              : null,
    );
  }

  /// Loads the leader's (new) route onto this phone.
  Future<void> _takeGroupRoute(Membership g, Identity me) async {
    final (json, version) = await _groupApi.fetchRoute(g.code, me.memberId, me.token);
    final updated = g.withRouteVersion(version);
    await _groupStore.saveMembership(updated);
    final saved = await _saveGroupRoute(updated, json);
    if (saved == null || !mounted || _group?.code != g.code) return;
    setState(() {
      _group = updated;
      if (_saved?.id == saved.id || _saved == null) {
        _show(saved);
        _progress = null;
      }
    });
    await _store.select(saved.id!);
    // The navigator reads the route on every GPS point: nothing to restart.
    await _redraw(fit: _mode == Mode.planning);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Ведущий обновил маршрут группы')),
      );
    }
  }

  List<MemberStatus> get _others => [
        for (final m in _groupStatus?.members ?? const <MemberStatus>[])
          if (m.memberId != _me?.memberId) m,
      ];

  Color _memberColor(MemberStatus m) {
    final all = _groupStatus?.members ?? const <MemberStatus>[];
    final i = all.indexWhere((x) => x.memberId == m.memberId);
    return kMemberColors[(i < 0 ? 0 : i) % kMemberColors.length];
  }

  Future<void> _drawMembers() async {
    final map = _map;
    if (map == null || !_styleReady) return;
    if (_memberCircles.isNotEmpty) {
      await map.removeCircles(_memberCircles);
      _memberCircles = [];
    }
    if (_group == null) return;
    final now = DateTime.now();
    final options = <CircleOptions>[];
    for (final m in _others) {
      final p = m.position;
      final at = m.positionAt;
      if (p == null || at == null) continue;
      final fresh = now.difference(at) < kFreshPosition;
      options.add(CircleOptions(
        geometry: LatLng(p.lat, p.lon),
        circleRadius: 8,
        circleColor: _hex(_memberColor(m)),
        circleOpacity: fresh ? 1.0 : 0.45,
        circleStrokeColor: '#FFFFFF',
        circleStrokeWidth: 2.5,
      ));
    }
    if (options.isNotEmpty) _memberCircles = await map.addCircles(options);
  }

  Future<bool> _askName(Identity me) async {
    if (me.name.trim().isNotEmpty) return true;
    final accountName = _auth.session?.name?.trim();
    if (accountName != null && accountName.isNotEmpty) {
      await _groupStore.saveName(accountName);
      _me = await _groupStore.identity();
      return true;
    }
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Как тебя подписать?'),
        content: TextField(
          controller: controller,
          autofocus: true,
          textCapitalization: TextCapitalization.words,
          decoration: const InputDecoration(hintText: 'Например, Паша'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Готово'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return false;
    await _groupStore.saveName(name);
    _me = await _groupStore.identity();
    return true;
  }

  void _showError(String message) {
    if (!mounted) return;
    setState(() => _error = message);
  }

  /// The open route, if it can be given to a group.
  SavedRoute? get _routeForGroup => _route == null ? null : _currentSavedRoute();

  /// Creates a new group for a trip with the open route. The group gets its
  /// own copy of the route, so building other routes never changes it.
  Future<void> _createGroup(String groupName, DateTimeRange? dates) async {
    final tripDate = dates?.start;
    final tripEndDate = dates == null || !dates.end.isAfter(dates.start) ? null : dates.end;
    final saved = _routeForGroup;
    var me = _me ?? await _groupStore.identity();
    if (saved == null || !await _askName(me)) return;
    me = _me!;
    setState(() => _busy = true);
    try {
      final code = await _groupApi.createGroup(
        name: groupName,
        memberId: me.memberId,
        token: me.token,
        memberName: me.name,
        route: saved.toJson(),
        tripDate: tripDate,
        tripEndDate: tripEndDate,
      );
      final group = Membership(
        code: code,
        name: groupName,
        leaderId: me.memberId,
        routeVersion: 1,
        tripDate: tripDate,
        tripEndDate: tripEndDate,
        memberCount: 1,
      );
      await _groupStore.saveMembership(group);
      await _saveGroupRoute(group, saved.toJson(), offlineRegionId: saved.offlineRegionId);
      await _activateGroup(group);
      if (mounted) _openGroupSheet();
    } on Object catch (e) {
      _showError(e is GroupException ? e.message : 'Нет связи с сервером. Группа создаётся, когда есть интернет.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _joinGroup(String code) async {
    var me = _me ?? await _groupStore.identity();
    if (!await _askName(me)) return;
    me = _me!;
    setState(() => _busy = true);
    try {
      final joined = await _groupApi.joinGroup(
        code: code,
        memberId: me.memberId,
        token: me.token,
        memberName: me.name,
      );
      final group = Membership(
        code: joined.code,
        name: joined.name,
        leaderId: joined.leaderId,
        routeVersion: joined.routeVersion,
        tripDate: joined.tripDate,
        tripEndDate: joined.tripEndDate,
        finished: joined.finished,
      );
      await _groupStore.saveMembership(group);
      await _saveGroupRoute(group, joined.route);
      await _activateGroup(group);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Ты в группе «${joined.name}». Скачай карту офлайн, пока есть интернет.'),
        ));
      }
    } on Object catch (e) {
      _showError(e is GroupException ? e.message : 'Нет связи с сервером. Войти в группу можно, когда есть интернет.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Stores the group's route in "Мои маршруты" under the group's own id.
  Future<SavedRoute?> _saveGroupRoute(Membership g, Map<String, dynamic> json, {int? offlineRegionId}) async {
    final fromGroup = SavedRoute.fromJson(json);
    if (!fromGroup.isUsable) return null;
    final previous = (await _store.all()).where((r) => r.id == g.routeId).firstOrNull;
    final current = await _store.load();
    final saved = await _store.save(SavedRoute(
      waypoints: fromGroup.waypoints,
      line: fromGroup.line,
      speedKmh: fromGroup.speedKmh,
      id: g.routeId,
      name: 'Группа «${g.name}»',
      createdAt: previous?.createdAt,
      // The old offline map may not cover a changed route; keep it anyway,
      // it is better than none.
      offlineRegionId: offlineRegionId ?? previous?.offlineRegionId,
    ));
    // save() opens the route; keep the one that was open.
    if (current != null && current.id != saved.id) await _store.select(current.id!);
    _routesChanged();
    return saved;
  }

  /// Opens a group: its route goes on the map and its people are shown.
  Future<void> _activateGroup(Membership g) async {
    final me = _me ?? await _groupStore.identity();
    _me = me;
    var route = (await _store.all()).where((r) => r.id == g.routeId).firstOrNull;
    if (route == null) {
      // A group from the first version, or this phone lost the route.
      try {
        final (json, version) = await _groupApi.fetchRoute(g.code, me.memberId, me.token);
        g = g.withRouteVersion(version);
        await _groupStore.saveMembership(g);
        route = await _saveGroupRoute(g, json);
      } on Object catch (e) {
        _showError(e is GroupException
            ? e.message
            : 'Маршрут этой группы ещё не скачан, а сети нет. Открой группу, когда будет интернет.');
        return;
      }
      if (route == null) return;
    }
    if (_mode == Mode.navigating) await _stopNavigation();
    await _groupStore.setActive(g.code);
    final opened = await _store.select(route.id!);
    if (opened == null) return;
    if (opened.id != _saved?.id) await _resetTripStart();
    if (!mounted) return;
    setState(() {
      _group = g;
      _groupStatus = null;
      _groupNote = null;
      _pendingReport = null;
      _editing = false;
      _show(opened);
    });
    await _chat.open(g.code, _me);
    await _redraw(fit: true);
    await _syncGroup();
  }

  /// Closes the open group. It stays in "Мои группы".
  Future<void> _closeGroup() async {
    if (_group == null) return;
    await _groupStore.setActive(null);
    if (!mounted) return;
    setState(() {
      _group = null;
      _groupStatus = null;
      _groupNote = null;
      _pendingReport = null;
    });
    await _chat.open(null, _me);
    await _drawMembers();
  }

  /// Leaves a group for good: on the server and on this phone.
  Future<void> _leaveGroup(Membership g) async {
    final me = _me;
    if (me == null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Выйти из группы «${g.name}»?'),
        content: Text(g.leaderId == me.memberId
            ? 'Ты ведущий. Участники останутся в группе, но управлять ей будет некому.'
            : 'Чтобы вернуться, понадобится код группы.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Выйти')),
        ],
      ),
    );
    if (ok != true) return;
    try {
      await _groupApi.leave(g.code, me.memberId, me.token);
    } on Object {
      // Offline: leave on this phone anyway.
    }
    await _groupStore.leaveGroup(g.code);
    if (_chat.code == g.code) await _chat.open(null, _me);
    await GroupChat.forget(g.code);
    if (_group?.code == g.code && mounted) {
      setState(() {
        _group = null;
        _groupStatus = null;
        _groupNote = null;
        _pendingReport = null;
      });
      await _drawMembers();
    }
  }

  /// Leader: gives the group the route open on the map now.
  Future<void> _replaceGroupRoute(Membership g) async {
    final me = _me;
    final saved = _routeForGroup;
    if (me == null || saved == null) return;
    setState(() => _busy = true);
    try {
      final v = await _groupApi.updateRoute(g.code, me.memberId, me.token, saved.toJson());
      final updated = g.withRouteVersion(v);
      await _groupStore.saveMembership(updated);
      await _saveGroupRoute(updated, saved.toJson(), offlineRegionId: saved.offlineRegionId);
      await _activateGroup(updated);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Маршрут группы «${g.name}» заменён, участникам он придёт сам')),
        );
      }
    } on Object catch (e) {
      _showError(e is GroupException ? e.message : 'Нет связи с сервером. Маршрут группы меняется, когда есть интернет.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Leader: date, name, finished.
  Future<void> _updateGroup(Membership g,
      {String? name, DateTimeRange? dates, bool clearDate = false, bool? finished}) async {
    final tripDate = dates?.start;
    final tripEndDate = dates == null || !dates.end.isAfter(dates.start) ? null : dates.end;
    final me = _me;
    if (me == null) return;
    try {
      await _groupApi.updateGroup(g.code, me.memberId, me.token,
          name: name, tripDate: tripDate, tripEndDate: tripEndDate, clearDate: clearDate, finished: finished);
      final updated = g.copyWith(
          name: name, tripDate: tripDate, tripEndDate: tripEndDate, clearDate: clearDate, finished: finished);
      await _groupStore.saveMembership(updated);
      if (_group?.code == g.code && mounted) setState(() => _group = updated);
    } on Object catch (e) {
      _showError(e is GroupException ? e.message : 'Нет связи с сервером. Попробуй, когда будет интернет.');
    }
  }

  /// Brings dates, names and member counts of all groups from the server.
  Future<List<Membership>> _refreshGroups() async {
    final local = await _groupStore.groups();
    final me = _me;
    if (me == null || !_groupApi.isConfigured) return sortGroups(local);
    try {
      final rows = await _groupApi.myGroups(me.memberId, me.token);
      for (final row in rows) {
        final server = Membership.fromJson(row);
        final mine = local.where((g) => g.code == server.code).firstOrNull;
        if (mine == null) continue; // Left on this phone: stays left.
        final merged = mine.copyWith(
          name: server.name,
          tripDate: server.tripDate,
          tripEndDate: server.tripEndDate,
          clearDate: server.tripDate == null,
          finished: server.finished,
          memberCount: server.memberCount,
        );
        await _groupStore.saveMembership(merged);
        if (_group?.code == merged.code) _group = merged;
      }
      return sortGroups(await _groupStore.groups());
    } on Object {
      return sortGroups(local);
    }
  }

  String _groupWhen(Membership g) {
    final parts = <String>[
      if (g.tripDate != null) formatTripDates(g.tripDate!, g.tripEndDate) else 'без дат',
      if (g.finished) 'завершён',
      g.leaderId == _me?.memberId ? 'ты ведущий' : 'участник',
      if (g.memberCount != null) 'людей: ${g.memberCount}',
    ];
    return parts.join(' · ');
  }

  /// Start and end of the trip. For a one-day trip tap the same day twice.
  Future<DateTimeRange?> _pickDates(DateTime? start, DateTime? end) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return showDateRangePicker(
      context: context,
      initialDateRange: start == null ? null : DateTimeRange(start: start, end: end ?? start),
      firstDate: DateTime(now.year - 1),
      lastDate: DateTime(now.year + 3),
      currentDate: today,
      helpText: 'Даты сплава: начало и конец',
      saveText: 'Готово',
      fieldStartLabelText: 'Начало',
      fieldEndLabelText: 'Конец',
    );
  }

  Future<void> _openGroupSheet() async {
    var groups = sortGroups(await _groupStore.groups());
    if (!mounted) return;
    var refreshing = true;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setSheet) {
        if (refreshing) {
          refreshing = false;
          _refreshGroups().then((g) {
            groups = g;
            if (ctx.mounted) setSheet(() {});
          });
        }
        Future<void> redo(Future<void> Function() action) async {
          await action();
          groups = sortGroups(await _groupStore.groups());
          if (ctx.mounted) setSheet(() {});
        }

        return Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.of(ctx).viewInsets.bottom),
          child: SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.85),
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_group != null) ..._openGroupSection(ctx, redo),
                    ..._groupListSection(ctx, groups, redo),
                    ..._newGroupSection(ctx),
                  ],
                ),
              ),
            ),
          ),
        );
      }),
    );
  }

  List<Widget> _openGroupSection(BuildContext ctx, Future<void> Function(Future<void> Function()) redo) {
    final group = _group!;
    final status = _groupStatus;
    final now = DateTime.now();
    final t = Theme.of(ctx).textTheme;
    return [
      Text(group.name, style: t.titleLarge),
      Text(_groupWhen(group)),
      ..._weatherSection(group),
      const SizedBox(height: 8),
      Row(
        children: [
          Text('Код: ', style: t.titleMedium),
          SelectableText(group.code, style: t.headlineMedium?.copyWith(letterSpacing: 4)),
          const Spacer(),
          IconButton(
            tooltip: 'Скопировать код',
            icon: const Icon(Icons.copy),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: group.code));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('Код скопирован, отправь его группе')),
              );
            },
          ),
        ],
      ),
      const Text('Участники вводят этот код: «Группа» → «Войти по коду».'),
      if (status != null) ...[
        const SizedBox(height: 8),
        Text('Обновлено ${formatAgo(now.difference(status.fetchedAt))}', style: t.bodySmall),
        for (final m in status.members)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: _memberAvatar(m),
            onTap: () => _showMember(m.memberId, m.name),
            title: Text(m.memberId == _me?.memberId
                ? '${m.name} (ты)'
                : m.memberId == status.leaderId
                    ? '${m.name} (ведущий)'
                    : m.name),
            subtitle: Text(_memberLine(m, now)),
          ),
      ],
      const SizedBox(height: 8),
      Wrap(
        spacing: 8,
        runSpacing: 4,
        children: [
          OutlinedButton.icon(
            icon: const Icon(Icons.close),
            label: const Text('Закрыть группу'),
            onPressed: () {
              Navigator.pop(ctx);
              _closeGroup();
            },
          ),
          if (_isLeader) ...[
            OutlinedButton.icon(
              icon: const Icon(Icons.event),
              label: const Text('Даты сплава'),
              onPressed: () => redo(() async {
                final d = await _pickDates(group.tripDate, group.tripEndDate);
                if (d != null) await _updateGroup(group, dates: d);
              }),
            ),
            OutlinedButton.icon(
              icon: Icon(group.finished ? Icons.replay : Icons.flag),
              label: Text(group.finished ? 'Возобновить сплав' : 'Завершить сплав'),
              onPressed: () => redo(() => _updateGroup(group, finished: !group.finished)),
            ),
          ],
        ],
      ),
      const Divider(height: 32),
    ];
  }

  /// Forecast at the start of the group's route for its dates.
  List<Widget> _weatherSection(Membership group) {
    if (group.finished) return const [];
    final start = _waypoints.isNotEmpty ? _waypoints.first : _route?.points.first;
    if (start == null) return const [];
    if (group.tripDate == null) {
      return [
        const SizedBox(height: 8),
        Text(_isLeader
            ? 'Поставь «Даты сплава», и здесь появится прогноз погоды.'
            : 'Когда ведущий поставит даты сплава, здесь появится прогноз погоды.'),
      ];
    }
    return [
      const SizedBox(height: 12),
      TripWeather(at: start, start: group.tripDate!, end: group.tripEndDate, service: _weather),
    ];
  }

  List<Widget> _groupListSection(
      BuildContext ctx, List<Membership> groups, Future<void> Function(Future<void> Function()) redo) {
    final others = groups.where((g) => g.code != _group?.code).toList();
    if (others.isEmpty) return const [];
    final t = Theme.of(ctx).textTheme;
    final openRoute = _routeForGroup;
    return [
      Text(_group == null ? 'Мои группы' : 'Другие мои группы', style: t.titleMedium),
      const Text('Нажми на группу, чтобы открыть её маршрут и участников.'),
      for (final g in others)
        ListTile(
          contentPadding: EdgeInsets.zero,
          leading: Icon(g.finished ? Icons.flag : Icons.groups_outlined),
          title: Text(g.name),
          subtitle: Text('${_groupWhen(g)} · код ${g.code}'),
          onTap: () {
            Navigator.pop(ctx);
            _activateGroup(g);
          },
          trailing: PopupMenuButton<String>(
            onSelected: (action) async {
              switch (action) {
                case 'route':
                  Navigator.pop(ctx);
                  await _replaceGroupRoute(g);
                case 'date':
                  await redo(() async {
                    final d = await _pickDates(g.tripDate, g.tripEndDate);
                    if (d != null) await _updateGroup(g, dates: d);
                  });
                case 'finish':
                  await redo(() => _updateGroup(g, finished: !g.finished));
                case 'leave':
                  await redo(() => _leaveGroup(g));
              }
            },
            itemBuilder: (_) => [
              if (g.leaderId == _me?.memberId && openRoute != null && openRoute.id != g.routeId)
                PopupMenuItem(
                  value: 'route',
                  child: Text('Дать группе открытый маршрут (${_routeSize(openRoute)})'),
                ),
              if (g.leaderId == _me?.memberId) ...[
                const PopupMenuItem(value: 'date', child: Text('Даты сплава')),
                PopupMenuItem(
                  value: 'finish',
                  child: Text(g.finished ? 'Возобновить сплав' : 'Завершить сплав'),
                ),
              ],
              const PopupMenuItem(value: 'leave', child: Text('Выйти из группы')),
            ],
          ),
        ),
      const Divider(height: 32),
    ];
  }

  List<Widget> _newGroupSection(BuildContext ctx) {
    final t = Theme.of(ctx).textTheme;
    final openRoute = _routeForGroup;
    final now = DateTime.now();
    final nameController = TextEditingController(
        text: openRoute == null
            ? 'Сплав ${now.day.toString().padLeft(2, '0')}.${now.month.toString().padLeft(2, '0')}'
            : openRoute.title.replaceFirst(RegExp(r'^Группа «(.*)»$'), r'$1'));
    final codeController = TextEditingController();
    DateTimeRange? date;
    return [
      if (!_groupApi.isConfigured)
        Text('Сервер для групп ещё не подключён в этой сборке.', style: TextStyle(color: Colors.red.shade700)),
      Text('Новая группа (я ведущий)', style: t.titleMedium),
      Text(openRoute == null
          ? 'Сначала открой или построй маршрут: группа получит его.'
          : 'Группа получит открытый маршрут: ${openRoute.title}, ${_routeSize(openRoute)}. '
              'Другие маршруты и группы это не изменит.'),
      TextField(
        controller: nameController,
        decoration: const InputDecoration(labelText: 'Название группы'),
      ),
      StatefulBuilder(
        builder: (ctx, setDate) => Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.event),
            label: Text(date == null
                ? 'Даты сплава (необязательно)'
                : 'Даты: ${formatTripDates(date!.start, date!.end)}'),
            onPressed: () async {
              final d = await _pickDates(date?.start, date?.end);
              if (d != null) setDate(() => date = d);
            },
          ),
        ),
      ),
      FilledButton.icon(
        icon: const Icon(Icons.group_add),
        label: const Text('Создать группу'),
        onPressed: openRoute == null
            ? null
            : () {
                Navigator.pop(ctx);
                final name = nameController.text.trim();
                _createGroup(name.isEmpty ? 'Сплав' : name, date);
              },
      ),
      const SizedBox(height: 20),
      Text('Войти по коду (я участник)', style: t.titleMedium),
      TextField(
        controller: codeController,
        textCapitalization: TextCapitalization.characters,
        decoration: const InputDecoration(labelText: 'Код группы от ведущего'),
      ),
      const SizedBox(height: 8),
      OutlinedButton.icon(
        icon: const Icon(Icons.login),
        label: const Text('Войти в группу'),
        onPressed: () {
          final code = codeController.text.trim().toUpperCase();
          if (code.isEmpty) return;
          Navigator.pop(ctx);
          _joinGroup(code);
        },
      ),
    ];
  }

  String _memberLine(MemberStatus m, DateTime now) {
    final summary = memberSummary(m, now, _speedKmh);
    final at = m.positionAt;
    if (at == null) return summary;
    return '$summary\nна связи ${formatAgo(now.difference(at))}';
  }

  // ---------- Saved routes ----------

  Future<void> _openRoute(SavedRoute r) async {
    final owner = (await _groupStore.groups()).where((g) => g.routeId == r.id).firstOrNull;
    if (owner != null) {
      await _activateGroup(owner);
      return;
    }
    if (_group != null) await _closeGroup();
    if (_mode == Mode.navigating) await _stopNavigation();
    final opened = await _store.select(r.id!);
    if (opened == null || !opened.isUsable) return;
    if (opened.id != _saved?.id) await _resetTripStart();
    setState(() => _show(opened));
    await _redraw(fit: true);
  }

  Future<void> _renameRoute(SavedRoute r) async {
    final controller = TextEditingController(text: r.title);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Название маршрута'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Отмена')),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text.trim()),
            child: const Text('Сохранить'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    final current = await _store.load();
    final renamed = await _store.save(r.copyWith(name: name));
    _routesChanged();
    if (current == null || current.id != r.id) {
      if (current != null) {
        await _store.select(current.id!);
      } else {
        await _store.clear();
      }
    }
    if (mounted && _saved?.id == r.id) setState(() => _saved = renamed);
  }

  /// "Карта сплавов": all rivers paddled, over the years.
  Future<void> _openScratchMap() async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ScratchMapPage(
        styleString: kMapStyle,
        store: _store,
        onOpenTrip: _openRoute,
      ),
    ));
  }

  /// Puts a planned route on the map of rafted rivers as paddled on a date
  /// the user picks (for trips made before the app, or without recording).
  Future<void> _markPaddled(SavedRoute r) async {
    final now = DateTime.now();
    final day = await showDatePicker(
      context: context,
      helpText: 'Когда ты прошёл этот маршрут?',
      initialDate: now,
      firstDate: DateTime(1970),
      lastDate: now,
    );
    if (day == null) return;
    final current = await _store.load();
    await _store.save(r.markedPaddled(DateTime(day.year, day.month, day.day, 12)));
    // save() opens the new entry; keep what was open.
    if (current != null) {
      await _store.select(current.id!);
    } else {
      await _store.clear();
    }
    _routesChanged();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('${formatKm(r.lengthM)} добавлены на карту сплавов (${formatTripDay(day)})'),
      action: SnackBarAction(label: 'Открыть', onPressed: _openScratchMap),
    ));
  }

  Future<void> _deleteRoute(SavedRoute r) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Удалить «${r.title}»?'),
        content: Text(r.hasOfflineMap
            ? 'Маршрут и его офлайн-карта удалятся с телефона${_auth.signedIn ? ' и из облака' : ''}.'
            : 'Маршрут удалится с телефона${_auth.signedIn ? ' и из облака' : ''}.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Отмена')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Удалить')),
        ],
      ),
    );
    if (ok != true) return;
    await _store.delete(r.id!);
    _routesChanged();
    final regionId = r.offlineRegionId;
    final shared = regionId != null && (await _store.all()).any((x) => x.offlineRegionId == regionId);
    if (regionId != null && !shared) {
      try {
        await deleteOfflineRegion(regionId);
      } on Object {
        // Already gone.
      }
    }
    if (_saved?.id == r.id) {
      await _stopNavigation();
      await _resetTripStart();
      setState(() {
        _saved = null;
        _route = null;
        _waypoints.clear();
      });
      await _redraw();
    }
  }

  Future<void> _openRoutesSheet() async {
    var routes = await _store.all();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheet) {
          Future<void> refresh() async {
            routes = await _store.all();
            setSheet(() {});
          }

          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                    child: Row(
                      children: [
                        Expanded(child: Text('Мои маршруты', style: Theme.of(ctx).textTheme.titleLarge)),
                        TextButton.icon(
                          icon: const Icon(Icons.map_outlined),
                          label: const Text('Карта сплавов'),
                          onPressed: () {
                            Navigator.pop(ctx);
                            _openScratchMap();
                          },
                        ),
                      ],
                    ),
                  ),
                  if (routes.isEmpty)
                    const Padding(
                      padding: EdgeInsets.fromLTRB(20, 0, 20, 20),
                      child: Text('Пока пусто. Тапни по реке старт и финиш, и маршрут сохранится здесь. '
                          'Треки сплавов тоже попадают сюда.'),
                    )
                  else
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          for (final r in routes)
                            ListTile(
                              selected: r.id == _saved?.id,
                              leading: Icon(
                                r.recorded
                                    ? Icons.timeline
                                    : r.hasOfflineMap
                                        ? Icons.offline_pin
                                        : Icons.cloud_outlined,
                                color: r.recorded
                                    ? Colors.deepOrange
                                    : r.hasOfflineMap
                                        ? Colors.green.shade700
                                        : null,
                              ),
                              title: Text(r.title),
                              subtitle: Text(r.recorded
                                  ? _trackSummary(r)
                                  : '${_routeSize(r)} · '
                                      '${r.hasOfflineMap ? 'карта скачана' : 'карта не скачана, нужен интернет'}'),
                              onTap: () {
                                Navigator.pop(ctx);
                                _openRoute(r);
                              },
                              trailing: PopupMenuButton<String>(
                                onSelected: (action) async {
                                  if (action == 'rename') await _renameRoute(r);
                                  if (action == 'paddled') await _markPaddled(r);
                                  if (action == 'delete') await _deleteRoute(r);
                                  await refresh();
                                },
                                itemBuilder: (_) => [
                                  const PopupMenuItem(value: 'rename', child: Text('Переименовать')),
                                  if (!r.recorded && r.line.length >= 2)
                                    const PopupMenuItem(value: 'paddled', child: Text('Я его прошёл…')),
                                  const PopupMenuItem(value: 'delete', child: Text('Удалить')),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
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
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_group != null) _groupPanel(),
                    if (_mode == Mode.navigating)
                      _navPanel()
                    else if (_route != null)
                      _planPanel()
                    else if (_startOnly)
                      _startOnlyPanel()
                    else if (_waypoints.isEmpty && _group == null)
                      _quickStartPanel(),
                  ],
                ),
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
    } else if (_mode == Mode.navigating && _route == null) {
      text = 'Пишу трек: км, время и скорость. Финиш не нужен';
    } else if (_mode == Mode.navigating) {
      text = 'Навигатор: держи телефон с GPS, экран не гаснет';
    } else if (_isFollower) {
      text = 'Группа «${_group!.name}»: маршрут от ведущего';
    } else if (_group != null && _startOnly) {
      text = 'Группа «${_group!.name}»: старт без финиша. Тапни по реке, если решишь, где финиш';
    } else if (_group != null) {
      text = 'Группа «${_group!.name}»: ты ведущий. Крестик закроет группу, она останется в списке';
    } else if (_waypoints.isEmpty) {
      text = 'Тапни по реке, где начинаешь сплав, или открой сохранённый маршрут';
    } else if (_route == null) {
      text = 'Тапни по реке, где финиш. Или плыви без финиша: «Навигатор»';
    } else if (_editing) {
      text = 'Тапни по реке, где должен пройти маршрут. Маршрут перестроится через эту точку.';
    } else if (_saved?.recorded ?? false) {
      text = 'Это трек прошлого сплава. Новый тап по карте начнёт новый маршрут';
    } else {
      text = 'Новый тап по карте начнёт новый маршрут';
    }
    return Card(
      color: _error != null ? Colors.red.shade50 : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
        // Up to four buttons share the row with the hint: keep them compact.
        child: IconButtonTheme(
          data: IconButtonThemeData(style: IconButton.styleFrom(visualDensity: VisualDensity.compact)),
          child: Row(
            children: [
              Expanded(child: Text(text, style: const TextStyle(fontSize: 16))),
              IconButton(
                tooltip: 'Аккаунт',
                icon: Icon(_auth.signedIn ? Icons.account_circle : Icons.account_circle_outlined,
                    color: _auth.signedIn ? Theme.of(context).colorScheme.primary : null),
                onPressed: _openAccount,
              ),
              IconButton(
                tooltip: 'Мои маршруты',
                icon: const Icon(Icons.bookmarks_outlined),
                onPressed: _openRoutesSheet,
              ),
              IconButton(
                tooltip: 'Группа',
                icon: Icon(_group == null ? Icons.group_outlined : Icons.groups,
                    color: _group == null ? null : Theme.of(context).colorScheme.primary),
                onPressed: _openGroupSheet,
              ),
              if (_waypoints.isNotEmpty)
                IconButton(
                  tooltip: 'Сбросить',
                  icon: const Icon(Icons.close),
                  onPressed: _reset,
                ),
            ],
          ),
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
            if (_saved != null)
              Text(_saved!.title, style: Theme.of(context).textTheme.labelLarge),
            Text(formatKm(route.lengthM),
                style: Theme.of(context).textTheme.displaySmall),
            if (_saved?.recorded ?? false)
              Text(_trackSummary(_saved!))
            else
              Text('по руслу · ${formatDuration(route.lengthM, _speedKmh)} при ${_speedKmh.toStringAsFixed(1)} км/ч'),
            if (_routeWarning != null)
              Container(
                margin: const EdgeInsets.only(top: 8),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: Colors.amber.shade50,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(_routeWarning!),
              ),
            if (!_isFollower && !(_saved?.recorded ?? false)) _correctionControls(),
            Slider(
              value: _speedKmh,
              min: 2,
              max: 8,
              divisions: 12,
              label: '${_speedKmh.toStringAsFixed(1)} км/ч',
              onChanged: (v) => setState(() => _speedKmh = v),
              onChangeEnd: (_) async {
                final s = _currentSavedRoute();
                if (s == null) return;
                final stored = await _store.save(s);
                _routesChanged();
                if (mounted) setState(() => _saved = stored);
              },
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
                    icon: Icon(_saved?.hasOfflineMap ?? false ? Icons.offline_pin : Icons.download),
                    label: Text(_saved?.hasOfflineMap ?? false ? 'Карта скачана' : 'Карта офлайн'),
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
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.battery_saver),
                label: const Text('Экономия батареи'),
                onPressed: _openPowerSheet,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _correctionControls() {
    if (!_editing) {
      return Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          icon: const Icon(Icons.edit_location_alt_outlined),
          label: const Text('Поправить маршрут'),
          onPressed: _busy ? null : () => setState(() => _editing = true),
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('Можно по каналам'),
          subtitle: const Text('Обычно выключено: мелиоративные каналы и канавы не для сплава'),
          value: _allowCanals,
          onChanged: _busy ? null : _setAllowCanals,
        ),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                icon: const Icon(Icons.undo),
                label: const Text('Убрать точку'),
                onPressed: _addedVias.isEmpty || _busy ? null : _undoVia,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: FilledButton.tonal(
                onPressed: () => setState(() => _editing = false),
                child: const Text('Готово'),
              ),
            ),
          ],
        ),
      ],
    );
  }

  String _etaLine(RouteProgress p) {
    final now = DateTime.now();
    final moving = _movingSpeed(p.alongM);
    final speed = moving ?? _speedKmh;
    final left = timeFor(p.remainingM, speed);
    final how = moving == null
        ? 'при ${_kmh(speed)} км/ч'
        : 'на ходу ${_kmh(speed)} км/ч';
    return '≈ ${formatElapsed(left)} без стоянок ($how) · финиш в ${formatClock(now.add(left))}';
  }

  String _kmh(double v) => v.toStringAsFixed(1).replaceAll('.', ',');

  String _elapsedLine(double? alongM) {
    final now = DateTime.now();
    final start = _tripStart!;
    final elapsed = now.difference(start.startedAt);
    final stopped = start.stoppedAt(now);
    final avg = alongM == null ? null : _averageSpeed(alongM, now);
    final parts = [
      'в пути ${formatElapsed(elapsed)}',
      if (stopped.inMinutes >= 1) 'стоянки ${formatElapsed(stopped)}',
      if (avg != null) 'средняя со стоянками ${_kmh(avg)} км/ч',
    ];
    return parts.join(' · ');
  }

  Future<void> _openChat() async {
    final group = _group;
    if (group == null) return;
    var me = _me ?? await _groupStore.identity();
    if (!await _askName(me)) return;
    me = _me!;
    await _chat.open(group.code, me);
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ChatPage(
        chat: _chat,
        groupName: group.name,
        isLeader: _isLeader,
        avatarOf: (id, name) {
          final m = _groupStatus?.members.where((x) => x.memberId == id).firstOrNull;
          return UserAvatar(
            url: _avatarUrlOf(id),
            name: name,
            color: m == null ? null : _memberColor(m),
            radius: 14,
          );
        },
        onTapMember: _showMember,
      ),
    ));
  }

  Widget _groupPanel() {
    final now = DateTime.now();
    final others = _others;
    return Card(
      child: InkWell(
        onTap: _openGroupSheet,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.groups, size: 18),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text('${_group!.name} · код ${_group!.code}',
                        style: Theme.of(context).textTheme.labelLarge),
                  ),
                  Badge(
                    isLabelVisible: _chat.unread > 0,
                    label: Text('${_chat.unread}'),
                    child: IconButton(
                      tooltip: 'Чат группы',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(_chat.messages.any((m) => m.pending)
                          ? Icons.mark_chat_unread_outlined
                          : Icons.chat_bubble_outline),
                      onPressed: _openChat,
                    ),
                  ),
                ],
              ),
              if (_groupNote != null)
                Text(_groupNote!, style: Theme.of(context).textTheme.bodySmall),
              if (others.isEmpty)
                const Text('Пока никого. Отправь код участникам.')
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 120),
                  child: ListView(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    children: [
                      for (final m in others)
                        Padding(
                          padding: const EdgeInsets.only(top: 4),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.only(top: 4, right: 8),
                                child: CircleAvatar(radius: 6, backgroundColor: _memberColor(m)),
                              ),
                              Expanded(
                                child: Text(
                                  '${m.name}: ${_memberLine(m, now).replaceAll('\n', ' · ')}',
                                  style: Theme.of(context).textTheme.bodySmall,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// "16.12, 10:05–14:30 · на ходу 3 ч 10 мин · 4,1 км/ч" for a recorded track.
  String _trackSummary(SavedRoute r) {
    if (r.fromPlan) return '${formatKm(r.lengthM)} · отмечен пройденным вручную';
    final from = r.tripStartedAt;
    final to = r.tripFinishedAt;
    final moving = r.movingSeconds == null ? null : Duration(seconds: r.movingSeconds!);
    final speed = moving == null ? null : movingSpeedKmh(distanceM: r.lengthM, movingTime: moving);
    return [
      formatKm(r.lengthM),
      if (from != null && to != null) '${formatClock(from)}–${formatClock(to)}',
      if (moving != null && moving.inMinutes >= 1) 'на ходу ${formatElapsed(moving)}',
      if (speed != null) '${_kmh(speed)} км/ч',
    ].join(' · ');
  }

  /// A plan with only a start: paddle until tired, no finish.
  Widget _startOnlyPanel() {
    final t = Theme.of(context).textTheme;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_saved != null) Text(_saved!.title, style: t.labelLarge),
            Text('Старт без финиша', style: t.headlineSmall),
            const SizedBox(height: 4),
            Text(_isFollower
                ? 'Ведущий поставил только старт. Навигатор покажет пройденные км, время и скорость, трек сохранится.'
                : 'Знаешь, где финиш? Тапни по реке, и км посчитаются. '
                    'Нет? Жми «Навигатор»: он покажет пройденные км, время и скорость, а трек сохранится.'),
            if (_offlineProgress != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: LinearProgressIndicator(value: _offlineProgress! / 100),
              ),
            if (_offlineDone != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_offlineDone!),
              ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    icon: Icon(_saved?.hasOfflineMap ?? false ? Icons.offline_pin : Icons.download),
                    label: Text(_saved?.hasOfflineMap ?? false ? 'Карта скачана' : 'Карта офлайн'),
                    onPressed: _offlineProgress == null ? _downloadOffline : null,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    icon: const Icon(Icons.navigation),
                    label: const Text('Навигатор'),
                    onPressed: _busy ? null : _startNavigation,
                  ),
                ),
              ],
            ),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                icon: const Icon(Icons.battery_saver),
                label: const Text('Экономия батареи'),
                onPressed: _openPowerSheet,
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// No plan at all: arrive, tap, paddle.
  Widget _quickStartPanel() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        child: Row(
          children: [
            const Expanded(
              child: Text('Уже на воде? Начни без планирования, трек пойдёт с того места, где ты сейчас.'),
            ),
            const SizedBox(width: 12),
            FilledButton.icon(
              icon: const Icon(Icons.play_arrow),
              label: const Text('Старт'),
              onPressed: _busy ? null : _quickStart,
            ),
          ],
        ),
      ),
    );
  }

  Widget _navPanel() {
    final route = _route;
    final p = _progress;
    final track = _track;
    final t = Theme.of(context).textTheme;
    final offRoute = p != null && p.offRouteM > 150;
    final paddled = track?.lengthM ?? 0;
    final moving = route == null ? _movingSpeed(paddled) : null;
    final start = _waypoints.isEmpty ? null : _waypoints.first;
    final here = track == null || track.points.isEmpty ? null : track.points.last;
    final speedParts = [
      if (moving != null) 'на ходу ${_kmh(moving)} км/ч',
      if (_speedNowKmh != null) 'сейчас ${_kmh(_speedNowKmh!)} км/ч',
    ];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (route != null) ...[
              Text('Осталось до финиша', style: t.labelLarge),
              Text(p == null ? 'Ищу GPS…' : formatKm(p.remainingM), style: t.displayMedium),
              if (p != null) ...[
                Text(_etaLine(p)),
                Text('пройдено ${formatKm(p.alongM)} из ${formatKm(route.lengthM)}'),
              ],
            ] else ...[
              Text('Пройдено', style: t.labelLarge),
              Text(_gpsAccuracyM == null && paddled == 0 ? 'Ищу GPS…' : formatKm(paddled), style: t.displayMedium),
              if (start != null && here != null && distanceM(start, here) >= 200)
                Text('от старта по прямой ${formatKm(distanceM(start, here))}'),
            ],
            if (_tripStart != null)
              Text(_elapsedLine(route == null ? paddled : p?.alongM)),
            if (speedParts.isNotEmpty) Text(speedParts.join(' · ')),
            if (offRoute)
              Text('Ты в ${formatKm(p.offRouteM)} от маршрута',
                  style: const TextStyle(color: Colors.red)),
            if (_gpsAccuracyM != null)
              Text('Точность GPS ±${_gpsAccuracyM!.round()} м · трек пишется', style: t.bodySmall),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.tonalIcon(
                  icon: const Icon(Icons.flag),
                  label: const Text('Финиш'),
                  onPressed: _confirmFinish,
                ),
                const Spacer(),
                TextButton.icon(
                  icon: const Icon(Icons.battery_saver),
                  label: const Text('Батарея'),
                  onPressed: _openPowerSheet,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
