import 'geo.dart';
import 'group_api.dart';

/// Below this much time or distance the real average speed is too noisy,
/// so the planned speed is used instead.
const Duration kMinStatsTime = Duration(minutes: 5);
const double kMinStatsDistanceM = 200;

/// Average speed since the trip start, in km/h, counting stops.
///
/// Returns null while there is too little data to trust it.
double? averageSpeedKmh({
  required double alongAtStartM,
  required double alongNowM,
  required DateTime startedAt,
  required DateTime now,
}) {
  final elapsed = now.difference(startedAt);
  final done = alongNowM - alongAtStartM;
  if (elapsed < kMinStatsTime || done < kMinStatsDistanceM) return null;
  return done / 1000.0 / (elapsed.inSeconds / 3600.0);
}

/// Slower than this along the route counts as a stop (lunch, shore, toilet).
const double kStopSpeedKmh = 0.8;

/// How much of the time between two GPS fixes was spent moving.
///
/// A long gap (GPS only while the app is open) counts as moving when the
/// boat covered the distance at paddling speed, and as a stop otherwise.
Duration movingPart({
  required double fromAlongM,
  required DateTime fromAt,
  required double toAlongM,
  required DateTime toAt,
}) {
  final dt = toAt.difference(fromAt);
  if (dt <= Duration.zero) return Duration.zero;
  final kmh = (toAlongM - fromAlongM) / 1000.0 / (dt.inMilliseconds / 3600000.0);
  return kmh >= kStopSpeedKmh ? dt : Duration.zero;
}

/// Speed over the time actually spent moving, in km/h, stops left out.
double? movingSpeedKmh({required double distanceM, required Duration movingTime}) {
  if (movingTime < kMinStatsTime || distanceM < kMinStatsDistanceM) return null;
  return distanceM / 1000.0 / (movingTime.inMilliseconds / 3600000.0);
}

/// Time to cover [metres] at [speedKmh].
Duration timeFor(double metres, double speedKmh) {
  if (speedKmh <= 0) return Duration.zero;
  return Duration(seconds: (metres / 1000.0 / speedKmh * 3600).round());
}

/// Where a member probably is now, if they kept their average speed since
/// the last report. Gives the reported distance when the report is old
/// (over [maxAge]) or has no speed, to avoid guessing too far.
double? estimatedRemainingM(MemberStatus m, DateTime now,
    {Duration maxAge = const Duration(hours: 2)}) {
  final remaining = m.remainingM;
  if (remaining == null) return null;
  final at = m.positionAt;
  final speed = m.avgSpeedKmh;
  if (at == null || speed == null || speed <= 0) return remaining;
  final age = now.difference(at);
  if (age.isNegative || age > maxAge) return remaining;
  final moved = speed * 1000.0 * age.inSeconds / 3600.0;
  return (remaining - moved).clamp(0.0, remaining);
}

/// "2 ч 05 мин", "45 мин".
String formatElapsed(Duration d) {
  final totalMin = d.inMinutes;
  final h = totalMin ~/ 60;
  final m = totalMin % 60;
  if (h == 0) return '$m мин';
  return '$h ч ${m.toString().padLeft(2, '0')} мин';
}

/// "только что", "7 мин назад", "2 ч 10 мин назад".
String formatAgo(Duration d) {
  if (d.inMinutes < 1) return 'только что';
  return '${formatElapsed(d)} назад';
}

/// "15:40" for a moment, in the phone's time zone.
String formatClock(DateTime t) {
  final l = t.toLocal();
  return '${l.hour.toString().padLeft(2, '0')}:${l.minute.toString().padLeft(2, '0')}';
}

/// One line about how a member is doing, for the group list.
String memberSummary(MemberStatus m, DateTime now, double plannedSpeedKmh) {
  final at = m.positionAt;
  if (at == null || (m.remainingM == null && m.alongM == null)) return 'ещё не стартовал';
  if (m.remainingM == null) {
    // A trip with no finish: how far they have paddled.
    return [
      'пройдено ${formatKm(m.alongM!)}',
      if (m.avgSpeedKmh != null) '${m.avgSpeedKmh!.toStringAsFixed(1).replaceAll('.', ',')} км/ч',
    ].join(' · ');
  }
  final remaining = estimatedRemainingM(m, now) ?? m.remainingM!;
  final speed = m.avgSpeedKmh ?? plannedSpeedKmh;
  final eta = now.add(timeFor(remaining, speed));
  final parts = <String>[
    'осталось ${formatKm(remaining)}',
    if (m.avgSpeedKmh != null) '${m.avgSpeedKmh!.toStringAsFixed(1).replaceAll('.', ',')} км/ч',
    if (remaining > 50) 'финиш ≈ ${formatClock(eta)}',
  ];
  return parts.join(' · ');
}
