import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:maplibre_gl/maplibre_gl.dart';

import 'geo.dart';
import 'route_store.dart';
import 'scratch_map.dart';

/// Colours and widths of the scratch map, by [scratchLevel]: 1 pass, 2,
/// 3–4, 5 and more. Yellow to purple, so busy stretches stand out.
const List<String> kScratchColors = ['#000000', '#FACC15', '#F97316', '#DC2626', '#7E22CE'];
const List<double> kScratchWidths = [0, 5, 6, 7, 8];
const List<String> kScratchLabels = ['', '1 раз', '2 раза', '3–4 раза', '5 и больше'];

const List<String> _months = [
  'янв', 'фев', 'мар', 'апр', 'мая', 'июн', 'июл', 'авг', 'сен', 'окт', 'ноя', 'дек', //
];

/// "16 июн 2025".
String formatTripDay(DateTime d) => '${d.day} ${_months[d.month - 1]} ${d.year}';

/// "Карта сплавов": every stretch of river paddled, over all years. The
/// more times a stretch was paddled, the brighter it is.
class ScratchMapPage extends StatefulWidget {
  const ScratchMapPage({super.key, required this.styleString, required this.store, this.onOpenTrip});

  final String styleString;
  final RouteStore store;

  /// Opens a trip on the main map (this page closes first).
  final void Function(SavedRoute trip)? onOpenTrip;

  @override
  State<ScratchMapPage> createState() => _ScratchMapPageState();
}

class _ScratchMapPageState extends State<ScratchMapPage> {
  MapLibreMapController? _map;
  bool _styleReady = false;
  ScratchMap? _all;

  /// The year shown, or null for all years.
  int? _year;

  /// The map for [_year] (same as [_all] for all years).
  ScratchMap? _shown;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _map?.onLineTapped.remove(_onLineTapped);
    super.dispose();
  }

  Future<void> _load() async {
    final routes = await widget.store.all();
    if (!mounted) return;
    setState(() {
      _all = ScratchMap.build(routes);
      _shown = _all;
    });
    await _draw(fit: true);
  }

  void _setYear(int? year) {
    final all = _all;
    if (all == null) return;
    setState(() {
      _year = year;
      _shown = year == null ? all : ScratchMap.build(all.trips.where((t) => scratchTripDate(t).year == year));
    });
    _draw(fit: true);
  }

  void _onMapCreated(MapLibreMapController c) {
    _map = c;
    c.onLineTapped.add(_onLineTapped);
  }

  Future<void> _onStyleLoaded() async {
    _styleReady = true;
    await _draw(fit: true);
  }

  Future<void> _draw({bool fit = false}) async {
    final map = _map;
    final shown = _shown;
    if (map == null || !_styleReady || shown == null) return;
    await map.clearLines();
    if (shown.pieces.isEmpty) return;
    await map.addLines(
      [
        for (final p in shown.pieces)
          LineOptions(
            geometry: [for (final g in p.points) LatLng(g.lat, g.lon)],
            lineColor: kScratchColors[scratchLevel(p.passes)],
            lineWidth: kScratchWidths[scratchLevel(p.passes)],
            lineOpacity: 0.9,
            lineJoin: 'round',
          ),
      ],
      [
        for (var i = 0; i < shown.pieces.length; i++) {'piece': i},
      ],
    );
    if (fit) await _fit([for (final t in shown.trips) ...t.line]);
  }

  Future<void> _fit(List<GeoPoint> points) async {
    final map = _map;
    if (map == null || points.isEmpty) return;
    var minLat = points.first.lat, maxLat = minLat, minLon = points.first.lon, maxLon = minLon;
    for (final p in points) {
      minLat = math.min(minLat, p.lat);
      maxLat = math.max(maxLat, p.lat);
      minLon = math.min(minLon, p.lon);
      maxLon = math.max(maxLon, p.lon);
    }
    const pad = 0.01;
    await map.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(southwest: LatLng(minLat - pad, minLon - pad), northeast: LatLng(maxLat + pad, maxLon + pad)),
        left: 30,
        top: 30,
        right: 30,
        bottom: MediaQuery.of(context).size.height * 0.35,
      ),
    );
  }

  /// Tapped a stretch: say which trips went along it.
  void _onLineTapped(Line line) {
    final shown = _shown;
    final i = line.data?['piece'];
    if (shown == null || i is! int || i >= shown.pieces.length) return;
    final piece = shown.pieces[i];
    final trips = [for (final t in piece.trips) shown.trips[t]]
      ..sort((a, b) => scratchTripDate(a).compareTo(scratchTripDate(b)));
    final n = piece.passes;
    final times = n == 1 ? 'Пройдено 1 раз' : 'Пройдено $n ${n >= 2 && n <= 4 ? 'раза' : 'раз'}';
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text('$times: ${trips.map((t) => formatTripDay(scratchTripDate(t))).join(', ')}')),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Карта сплавов')),
      body: Stack(
        children: [
          MapLibreMap(
            styleString: widget.styleString,
            initialCameraPosition: const CameraPosition(target: LatLng(53.95, 26.9), zoom: 7),
            onMapCreated: _onMapCreated,
            onStyleLoadedCallback: _onStyleLoaded,
            compassEnabled: false,
            annotationOrder: const [AnnotationType.line],
          ),
          DraggableScrollableSheet(
            initialChildSize: 0.32,
            minChildSize: 0.14,
            maxChildSize: 0.85,
            builder: (ctx, scroll) => Material(
              elevation: 8,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
              clipBehavior: Clip.antiAlias,
              child: _sheet(ctx, scroll),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sheet(BuildContext context, ScrollController scroll) {
    final all = _all;
    final t = Theme.of(context).textTheme;
    if (all == null) return const Center(child: CircularProgressIndicator());
    if (all.isEmpty) {
      return ListView(
        controller: scroll,
        padding: const EdgeInsets.all(20),
        children: [
          Text('Пока ни одного сплава', style: t.titleLarge),
          const SizedBox(height: 8),
          const Text(
            'Здесь копятся все реки, по которым ты прошёл. Запусти «Навигатор» на сплаве: '
            'трек запишется сам и после «Финиша» появится на этой карте.\n\n'
            'Прошлые сплавы тоже можно добавить: построй маршрут от старта до финиша, '
            'потом в «Мои маршруты» у него «⋮» → «Я его прошёл» и выбери дату.',
          ),
        ],
      );
    }
    final stats = _year == null ? all.total : all.years[_year]!;
    final trips = _shown!.trips.reversed.toList(); // newest first
    return ListView(
      controller: scroll,
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Center(
          child: Container(
            width: 36,
            height: 4,
            margin: const EdgeInsets.only(bottom: 12),
            decoration: BoxDecoration(color: Colors.grey.shade400, borderRadius: BorderRadius.circular(2)),
          ),
        ),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              ChoiceChip(label: const Text('Все годы'), selected: _year == null, onSelected: (_) => _setYear(null)),
              for (final y in all.years.keys)
                Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: ChoiceChip(label: Text('$y'), selected: _year == y, onSelected: (_) => _setYear(y)),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            _stat(context, formatKm(stats.newM), 'новых рек'),
            _stat(context, formatKm(stats.totalM), 'всего'),
            _stat(context, '${stats.trips}', _trips(stats.trips)),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          _year == null
              ? '«Новых рек» — сколько км русла ты прошёл хотя бы раз. Повторы считаются только во «всего».'
              : '«Новых рек» — км, где ты в $_year году прошёл впервые.',
          style: t.bodySmall,
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 4,
          children: [
            for (var l = 1; l <= 4; l++)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 18,
                    height: 6,
                    decoration: BoxDecoration(
                      color: Color(int.parse('FF${kScratchColors[l].substring(1)}', radix: 16)),
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(kScratchLabels[l], style: t.bodySmall),
                ],
              ),
          ],
        ),
        const SizedBox(height: 4),
        Text('Тапни по линии на карте, чтобы увидеть, когда там плыл.', style: t.bodySmall),
        const Divider(height: 24),
        Text('История сплавов', style: t.titleMedium),
        for (final trip in trips)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: Icon(trip.fromPlan ? Icons.edit_calendar_outlined : Icons.timeline, color: Colors.deepOrange),
            title: Text(trip.name?.trim().isNotEmpty ?? false ? trip.name! : formatKm(trip.lengthM)),
            subtitle: Text(
              [
                formatTripDay(scratchTripDate(trip)),
                if (trip.name?.trim().isNotEmpty ?? false) formatKm(trip.lengthM),
                if (trip.fromPlan) 'отмечен вручную',
              ].join(' · '),
            ),
            onTap: () => _fit(trip.line),
            trailing: widget.onOpenTrip == null
                ? null
                : IconButton(
                    tooltip: 'Открыть на главной карте',
                    icon: const Icon(Icons.open_in_new),
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onOpenTrip!(trip);
                    },
                  ),
          ),
      ],
    );
  }

  static String _trips(int n) {
    final d10 = n % 10, d100 = n % 100;
    if (d10 == 1 && d100 != 11) return 'сплав';
    if (d10 >= 2 && d10 <= 4 && (d100 < 12 || d100 > 14)) return 'сплава';
    return 'сплавов';
  }

  Widget _stat(BuildContext context, String value, String label) {
    final t = Theme.of(context).textTheme;
    return Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(value, style: t.headlineSmall),
          Text(label, style: t.bodySmall),
        ],
      ),
    );
  }
}
