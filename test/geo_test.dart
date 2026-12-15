import 'package:flutter_test/flutter_test.dart';
import 'package:splav_app/src/brouter.dart';
import 'package:splav_app/src/geo.dart';

void main() {
  group('distanceM', () {
    test('one degree of latitude is about 111.2 km', () {
      final d = distanceM(const GeoPoint(54, 27), const GeoPoint(55, 27));
      expect(d, closeTo(111195, 50));
    });
  });

  group('RouteLine', () {
    // A straight 2 km line north along a meridian, with a middle vertex.
    final line = RouteLine(const [
      GeoPoint(54.0, 27.0),
      GeoPoint(54.009, 27.0),
      GeoPoint(54.018, 27.0),
    ]);

    test('length is the sum of segments', () {
      expect(line.lengthM, closeTo(2001.5, 1));
    });

    test('a point on the line splits it into along + remaining', () {
      final p = line.progressOf(const GeoPoint(54.0045, 27.0));
      expect(p.alongM, closeTo(500.4, 1));
      expect(p.remainingM, closeTo(1501.1, 1));
      expect(p.offRouteM, lessThan(0.5));
    });

    test('a point beside the line snaps to it and reports the offset', () {
      // ~65.5 m east of the line at 54.009 N.
      final p = line.progressOf(const GeoPoint(54.009, 27.001));
      expect(p.alongM, closeTo(1000.7, 1));
      expect(p.offRouteM, closeTo(65.4, 1));
    });

    test('points past the ends clamp to start and finish', () {
      expect(line.progressOf(const GeoPoint(53.99, 27.0)).alongM, 0);
      expect(line.progressOf(const GeoPoint(54.03, 27.0)).remainingM, closeTo(0, 1e-6));
    });
  });

  group('formatting', () {
    test('km uses a comma', () => expect(formatKm(12345), '12,3 км'));
    test('duration in hours and minutes',
        () => expect(formatDuration(13000, 4), '3 ч 15 мин'));
    test('short duration in minutes', () => expect(formatDuration(1000, 4), '15 мин'));
  });

  test('parses BRouter GeoJSON as lat/lon', () {
    const body = '{"type":"FeatureCollection","features":[{"type":"Feature",'
        '"properties":{"track-length":"100"},"geometry":{"type":"LineString",'
        '"coordinates":[[27.05,53.97,201.0],[27.06,53.98,200.0]]}}]}';
    final pts = BRouterClient.parseGeoJson(body);
    expect(pts.length, 2);
    expect(pts.first.lat, 53.97);
    expect(pts.first.lon, 27.05);
  });
}
