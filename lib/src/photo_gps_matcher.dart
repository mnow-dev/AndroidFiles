import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

/// WGS84 geographic coordinates extracted from a photo's EXIF GPS tags.
class GeoCoords {
  final double latitude;
  final double longitude;

  const GeoCoords(this.latitude, this.longitude);

  @override
  String toString() =>
      'GeoCoords(${latitude.toStringAsFixed(4)}, ${longitude.toStringAsFixed(4)})';
}

/// Compact city record loaded from the bundled offline GeoNames dataset.
class GeoCity {
  final double lat;
  final double lon;
  final String name;
  final String countryCode;
  final int population;

  const GeoCity({
    required this.lat,
    required this.lon,
    required this.name,
    required this.countryCode,
    required this.population,
  });
}

/// Resolved offline city match for a GPS coordinate.
class GeoPlace {
  final String name;
  final String countryCode;
  final double distanceKm;

  const GeoPlace({
    required this.name,
    required this.countryCode,
    required this.distanceKm,
  });
}

/// A camera photo's device path and capture timestamp from MediaStore.
class PhotoTimestampEntry {
  final String devicePath;
  final DateTime takenAt;

  const PhotoTimestampEntry({
    required this.devicePath,
    required this.takenAt,
  });
}

/// A guessed recording location inferred from a nearby geotagged camera photo.
class PlaceGuess {
  final String place;
  final String countryCode;
  final double latitude;
  final double longitude;
  final Duration timeDelta;
  final String photoPath;

  const PlaceGuess({
    required this.place,
    required this.countryCode,
    required this.latitude,
    required this.longitude,
    required this.timeDelta,
    required this.photoPath,
  });

  /// Human-readable description of how close the matched photo was in time.
  String get deltaSummary {
    final mins = timeDelta.inMinutes.abs();
    if (mins < 1) return 'same minute';
    if (mins < 60) return '${mins}m away';
    final h = mins ~/ 60;
    final rem = mins % 60;
    return rem > 0 ? '${h}h ${rem}m away' : '${h}h away';
  }

  String get photoName => photoPath.split('/').last;
}

/// Pure-Dart EXIF GPS parser for JPEG headers (only needs the first ~64 KB of
/// a camera JPEG — no full file download required).
class ExifGpsParser {
  /// Extract WGS84 `(latitude, longitude)` from the EXIF APP1 segment of a
  /// JPEG byte slice, or return `null` if no valid GPS IFD is present.
  static GeoCoords? parseJpegBytes(Uint8List bytes) {
    if (bytes.length < 12 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
      return null;
    }

    var i = 2;
    while (i + 4 <= bytes.length) {
      // Skip padding 0xFF bytes.
      while (i < bytes.length && bytes[i] == 0xFF) {
        i++;
      }
      if (i >= bytes.length) break;
      final marker = bytes[i++];
      // Standalone markers without length
      if (marker == 0xD8 || marker == 0xD9 || marker == 0x01 ||
          (marker >= 0xD0 && marker <= 0xD7)) {
        continue;
      }
      // Start of scan — image data starts, no more EXIF headers.
      if (marker == 0xDA) break;
      if (i + 2 > bytes.length) break;
      final segLen = (bytes[i] << 8) | bytes[i + 1];
      if (segLen < 2) break;
      final segDataStart = i + 2;
      final segEnd = math.min(bytes.length, i + segLen);

      if (marker == 0xE1 &&
          segDataStart + 14 <= segEnd &&
          bytes[segDataStart] == 0x45 && // E
          bytes[segDataStart + 1] == 0x78 && // x
          bytes[segDataStart + 2] == 0x69 && // i
          bytes[segDataStart + 3] == 0x66 && // f
          bytes[segDataStart + 4] == 0x00 &&
          bytes[segDataStart + 5] == 0x00) {
        final tiff = Uint8List.sublistView(bytes, segDataStart + 6, segEnd);
        final coords = _parseTiffGps(tiff);
        if (coords != null) return coords;
      }

      i += segLen;
    }
    return null;
  }

  static GeoCoords? _parseTiffGps(Uint8List tiff) {
    if (tiff.length < 8) return null;
    final Endian endian;
    if (tiff[0] == 0x49 && tiff[1] == 0x49) {
      endian = Endian.little;
    } else if (tiff[0] == 0x4D && tiff[1] == 0x4D) {
      endian = Endian.big;
    } else {
      return null;
    }

    final bd = ByteData.sublistView(tiff);
    if (bd.getUint16(2, endian) != 42) return null;
    final ifd0 = bd.getUint32(4, endian);
    if (ifd0 + 2 > tiff.length) return null;

    final entryCount = bd.getUint16(ifd0, endian);
    int? gpsIfdOffset;
    for (var n = 0; n < entryCount; n++) {
      final off = ifd0 + 2 + n * 12;
      if (off + 12 > tiff.length) break;
      final tag = bd.getUint16(off, endian);
      if (tag == 0x8825) {
        gpsIfdOffset = bd.getUint32(off + 8, endian);
        break;
      }
    }
    if (gpsIfdOffset == null || gpsIfdOffset + 2 > tiff.length) return null;

    final gpsCount = bd.getUint16(gpsIfdOffset, endian);
    String? latRef;
    String? lonRef;
    int? latOff;
    int? lonOff;

    for (var n = 0; n < gpsCount; n++) {
      final off = gpsIfdOffset + 2 + n * 12;
      if (off + 12 > tiff.length) break;
      final tag = bd.getUint16(off, endian);
      final type = bd.getUint16(off + 2, endian);
      final count = bd.getUint32(off + 4, endian);
      switch (tag) {
        case 1: // GPSLatitudeRef ('N' / 'S')
          if (type == 2 && count >= 1) {
            latRef = String.fromCharCode(tiff[off + 8]).toUpperCase();
          }
        case 2: // GPSLatitude (3 RATIONALs = 24 bytes)
          if (type == 5 && count == 3) {
            latOff = bd.getUint32(off + 8, endian);
          }
        case 3: // GPSLongitudeRef ('E' / 'W')
          if (type == 2 && count >= 1) {
            lonRef = String.fromCharCode(tiff[off + 8]).toUpperCase();
          }
        case 4: // GPSLongitude (3 RATIONALs = 24 bytes)
          if (type == 5 && count == 3) {
            lonOff = bd.getUint32(off + 8, endian);
          }
      }
    }

    if (latOff == null || lonOff == null || latRef == null || lonRef == null) {
      return null;
    }
    final latAbs = _readDms(bd, tiff.length, latOff, endian);
    final lonAbs = _readDms(bd, tiff.length, lonOff, endian);
    if (latAbs == null || lonAbs == null) return null;

    final lat = latRef == 'S' ? -latAbs : latAbs;
    final lon = lonRef == 'W' ? -lonAbs : lonAbs;
    if (lat.isNaN || lon.isNaN || lat.abs() > 90 || lon.abs() > 180) {
      return null;
    }
    // Filter out unset (0.0, 0.0) GPS tags.
    if (lat.abs() < 0.0001 && lon.abs() < 0.0001) return null;
    return GeoCoords(lat, lon);
  }

  static double? _readDms(ByteData bd, int len, int off, Endian endian) {
    if (off < 0 || off + 24 > len) return null;
    double? rat(int pos) {
      final num = bd.getUint32(pos, endian);
      final den = bd.getUint32(pos + 4, endian);
      if (den == 0) return null;
      return num / den;
    }

    final d = rat(off);
    final m = rat(off + 8);
    final s = rat(off + 16);
    if (d == null || m == null || s == null) return null;
    return d + (m / 60.0) + (s / 3600.0);
  }
}

/// Fast offline reverse geocoder backed by a compact latitude-sorted GeoNames
/// cities asset (`assets/geo_cities.tsv.gz`, ~31.8k world cities ≥ 15k pop).
class OfflineGeocoder {
  final List<GeoCity> _cities;

  static OfflineGeocoder? _cachedBundled;

  OfflineGeocoder._(this._cities);

  factory OfflineGeocoder.fromCities(List<GeoCity> cities) {
    final copy = List<GeoCity>.of(cities)
      ..sort((a, b) => a.lat.compareTo(b.lat));
    return OfflineGeocoder._(copy);
  }

  factory OfflineGeocoder.fromGzipTsvBytes(Uint8List gzipBytes) {
    final decoded = utf8.decode(gzip.decode(gzipBytes));
    final cities = <GeoCity>[];
    for (final line in decoded.split('\n')) {
      if (line.isEmpty) continue;
      final parts = line.split('\t');
      if (parts.length < 5) continue;
      final latE4 = int.tryParse(parts[0]);
      final lonE4 = int.tryParse(parts[1]);
      final pop = int.tryParse(parts[4]) ?? 0;
      if (latE4 == null || lonE4 == null) continue;
      cities.add(
        GeoCity(
          lat: latE4 / 10000.0,
          lon: lonE4 / 10000.0,
          name: parts[2],
          countryCode: parts[3],
          population: pop,
        ),
      );
    }
    return OfflineGeocoder._(cities);
  }

  /// Load and cache the bundled world-cities dataset once.
  static Future<OfflineGeocoder> loadBundled() async {
    if (_cachedBundled != null) return _cachedBundled!;
    try {
      final data = await rootBundle.load('assets/geo_cities.tsv.gz');
      final bytes = data.buffer.asUint8List(
        data.offsetInBytes,
        data.lengthInBytes,
      );
      _cachedBundled = OfflineGeocoder.fromGzipTsvBytes(bytes);
      return _cachedBundled!;
    } catch (_) {
      return OfflineGeocoder._(const []);
    }
  }

  bool get isEmpty => _cities.isEmpty;

  /// Resolve `(lat, lon)` to the nearest recognizable city within
  /// [maxDistanceKm]. Applies a gentle metro-city preference within 12 km so
  /// photos taken in a major city's borough (e.g. Mokotów → Warsaw, Shibuya →
  /// Tokyo) resolve to the main city name, while standalone towns resolve to
  /// themselves.
  GeoPlace? lookup(
    double lat,
    double lon, {
    double maxDistanceKm = 45.0,
  }) {
    if (_cities.isEmpty) return null;
    final latWindow = maxDistanceKm / 111.0;
    final minLat = lat - latWindow;
    final maxLat = lat + latWindow;

    // Binary search for first city with city.lat >= minLat.
    var lo = 0;
    var hi = _cities.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_cities[mid].lat < minLat) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    final cosLat = math.cos(lat * math.pi / 180.0);
    GeoCity? bestNearest;
    double bestNearestKm = double.infinity;
    GeoCity? bestMetro;
    double bestMetroKm = double.infinity;

    for (var i = lo; i < _cities.length; i++) {
      final c = _cities[i];
      if (c.lat > maxLat) break;
      final dLatKm = (c.lat - lat) * 111.32;
      var dLon = c.lon - lon;
      if (dLon > 180) dLon -= 360;
      if (dLon < -180) dLon += 360;
      final dLonKm = dLon * 111.32 * cosLat;
      final km = math.sqrt(dLatKm * dLatKm + dLonKm * dLonKm);
      if (km > maxDistanceKm) continue;

      if (km < bestNearestKm) {
        bestNearestKm = km;
        bestNearest = c;
      }
      // Within typical metro radius (~12 km), prefer a major city (>= 450k
      // pop) over an inner borough/district (e.g. Mokotów -> Warsaw, Shibuya ->
      // Tokyo, Grzegórzki -> Kraków).
      if (km <= 12.0 && c.population >= 450000) {
        if (bestMetro == null ||
            c.population > bestMetro.population * 2 ||
            (km < bestMetroKm && bestMetro.population <= c.population * 2)) {
          bestMetro = c;
          bestMetroKm = km;
        }
      }
    }

    final chosen = bestMetro ?? bestNearest;
    final chosenKm = bestMetro != null ? bestMetroKm : bestNearestKm;
    if (chosen == null) return null;
    return GeoPlace(
      name: chosen.name,
      countryCode: chosen.countryCode,
      distanceKm: chosenKm,
    );
  }
}

/// Helper for matching recording timestamps against a sorted list of camera
/// photos within a configurable time window.
class PhotoGpsMatcher {
  /// Return up to [maxCandidates] closest photos to [target] within
  /// [maxWindow], sorted by ascending `|photo.takenAt - target|`.
  static List<PhotoTimestampEntry> findCandidatePhotos(
    DateTime target,
    List<PhotoTimestampEntry> sortedPhotos, {
    Duration maxWindow = const Duration(hours: 4),
    int maxCandidates = 4,
  }) {
    if (sortedPhotos.isEmpty) return const [];
    final targetMs = target.millisecondsSinceEpoch;
    final windowMs = maxWindow.inMilliseconds;

    // Binary search for insertion index of targetMs.
    var lo = 0;
    var hi = sortedPhotos.length;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (sortedPhotos[mid].takenAt.millisecondsSinceEpoch < targetMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }

    final candidates = <(int deltaMs, PhotoTimestampEntry entry)>[];
    // Scan outward left and right from `lo` while within `windowMs`.
    for (var i = lo; i < sortedPhotos.length; i++) {
      final delta =
          (sortedPhotos[i].takenAt.millisecondsSinceEpoch - targetMs).abs();
      if (delta > windowMs) break;
      candidates.add((delta, sortedPhotos[i]));
      if (candidates.length >= maxCandidates * 4) break;
    }
    for (var i = lo - 1; i >= 0; i--) {
      final delta =
          (sortedPhotos[i].takenAt.millisecondsSinceEpoch - targetMs).abs();
      if (delta > windowMs) break;
      candidates.add((delta, sortedPhotos[i]));
      if (candidates.length >= maxCandidates * 8) break;
    }

    candidates.sort((a, b) => a.$1.compareTo(b.$1));
    return [
      for (final c in candidates.take(maxCandidates)) c.$2,
    ];
  }
}
