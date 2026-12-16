import 'package:material_ui/material_ui.dart';

import 'geo.dart';
import 'group_store.dart' show formatDate;
import 'weather.dart';

const _weekdays = ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'];

String _dayName(DateTime d) =>
    '${_weekdays[d.weekday - 1]} ${d.day.toString().padLeft(2, '0')}.${d.month.toString().padLeft(2, '0')}';

String _temp(double t) {
  final r = t.round();
  return r > 0 ? '+$r°' : '$r°';
}

String _num(double v) => v < 10 ? v.toStringAsFixed(1).replaceAll('.', ',') : v.round().toString();

/// Weather at the start of the route for the days of the trip.
class TripWeather extends StatefulWidget {
  const TripWeather({
    super.key,
    required this.at,
    required this.start,
    this.end,
    required this.service,
    this.today,
  });

  final GeoPoint at;
  final DateTime start;
  final DateTime? end;
  final WeatherService service;

  /// For tests; the phone's date otherwise.
  final DateTime? today;

  @override
  State<TripWeather> createState() => _TripWeatherState();
}

class _TripWeatherState extends State<TripWeather> {
  Future<WeatherForecast>? _future;
  late ForecastWindow _window;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TripWeather old) {
    super.didUpdateWidget(old);
    if (old.at.lat != widget.at.lat ||
        old.at.lon != widget.at.lon ||
        old.start != widget.start ||
        old.end != widget.end) {
      _load();
    }
  }

  void _load() {
    _window = ForecastWindow.of(widget.start, widget.end, widget.today ?? DateTime.now());
    _future = _window.hasDays ? widget.service.forecast(widget.at, _window.from!, _window.to!) : null;
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final w = _window;
    final title = Text('Погода у старта', style: t.titleMedium);
    if (w.isPast) return const SizedBox.shrink();
    if (!w.hasDays) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          title,
          Text('Прогноз появится ${formatDate(w.availableFrom!)}: '
              'погоду считают не дальше чем на $forecastDays дней вперёд.'),
        ],
      );
    }
    return FutureBuilder<WeatherForecast>(
      future: _future,
      builder: (context, snap) {
        final children = <Widget>[title];
        if (snap.connectionState != ConnectionState.done) {
          children.add(const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: LinearProgressIndicator(),
          ));
        } else if (snap.hasError || snap.data == null || snap.data!.days.isEmpty) {
          children.add(Row(children: [
            const Expanded(child: Text('Не удалось загрузить прогноз. Нужен интернет.')),
            TextButton(onPressed: () => setState(_load), child: const Text('Ещё раз')),
          ]));
        } else {
          final f = snap.data!;
          for (final d in f.days) {
            children.add(_dayRow(context, d));
          }
          final old = DateTime.now().difference(f.fetchedAt);
          if (old > const Duration(hours: 3)) {
            children.add(Text('Прогноз от ${formatDate(f.fetchedAt.toLocal())}, без интернета не обновился.',
                style: t.bodySmall));
          }
          final today = DateTime.now();
          if (f.days.any((d) => d.date.difference(today).inDays >= 7)) {
            children.add(Text('Дальше недели прогноз примерный, проверь ближе к дате.', style: t.bodySmall));
          }
        }
        if (w.availableFrom != null) {
          children.add(Text('Остальные дни сплава появятся в прогнозе позже, по одному в день.',
              style: t.bodySmall));
        }
        children.add(Text('Данные: Open-Meteo.com (CC BY 4.0)', style: t.bodySmall?.copyWith(color: Colors.grey)));
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: children);
      },
    );
  }

  Widget _dayRow(BuildContext context, WeatherDay d) {
    final t = Theme.of(context).textTheme;
    final rain = d.precipMm >= 0.1
        ? '💧 ${_num(d.precipMm)} мм${d.precipChance != null ? ' (${d.precipChance}%)' : ''}'
        : '💧 сухо';
    final wind = '💨 ${d.windMs.round()}${d.gustMs != null && d.gustMs! >= d.windMs + 3 ? '–${d.gustMs!.round()}' : ''} м/с';
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            SizedBox(width: 72, child: Text(_dayName(d.date), style: t.bodyMedium)),
            Text('${d.icon} ', style: const TextStyle(fontSize: 18)),
            Expanded(
              child: Text('${_temp(d.tMax)} / ${_temp(d.tMin)} ночью · ${d.label}', style: t.bodyMedium),
            ),
          ]),
          Padding(
            padding: const EdgeInsets.only(left: 72),
            child: Text('$rain · $wind', style: t.bodySmall),
          ),
          for (final warn in d.warnings)
            Padding(
              padding: const EdgeInsets.only(left: 72),
              child: Text('⚠️ $warn', style: t.bodySmall?.copyWith(color: Colors.deepOrange)),
            ),
        ],
      ),
    );
  }
}
