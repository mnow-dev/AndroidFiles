import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:android_files/l10n/app_localizations.dart';
import 'package:android_files/src/adb_client.dart';
import 'package:android_files/src/app_controller.dart';
import 'package:android_files/src/models.dart';
import 'package:android_files/src/mp4_recorder_parser.dart';
import 'package:android_files/src/os.dart';
import 'package:android_files/src/photo_gps_matcher.dart';
import 'package:android_files/src/preview_service.dart';
import 'package:android_files/src/recordings_engine.dart';
import 'package:android_files/src/settings.dart';
import 'package:android_files/src/ui/macos/mac_recordings_view.dart';
import 'package:android_files/src/ui/macos/mac_sidebar.dart';
import 'package:android_files/src/ui/quick_look_dialog.dart';
import 'package:android_files/src/ui/win_recordings_view.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter_test/flutter_test.dart';

/// Build a valid minimal MP4/M4A file containing an `mvhd` creation timestamp
/// and a real Pixel Recorder `application/transcription_2` metadata track.
Uint8List _buildSyntheticPixelRecorderM4a({
  required DateTime creationUtc,
  required int durationMs,
  required List<Uint8List> transcriptSamples,
}) {
  Uint8List box(String type, List<int> payload) {
    final len = 8 + payload.length;
    final out = BytesBuilder();
    final hdr = ByteData(8)..setUint32(0, len, Endian.big);
    out.add(hdr.buffer.asUint8List(0, 4));
    out.add(latin1.encode(type));
    out.add(payload);
    return out.toBytes();
  }

  // ftyp (24 bytes)
  final ftyp = box('ftyp', [
    ...latin1.encode('mp42'),
    0, 0, 0, 0,
    ...latin1.encode('isom'),
    ...latin1.encode('mp42'),
  ]);

  // mvhd (version 0, 100 bytes payload)
  final mvhdPayload = Uint8List(100);
  final mvhdBd = ByteData.sublistView(mvhdPayload);
  final mp4Sec = (creationUtc.millisecondsSinceEpoch ~/ 1000) + 2082844800;
  mvhdBd.setUint32(4, mp4Sec, Endian.big);
  mvhdBd.setUint32(8, mp4Sec, Endian.big);
  mvhdBd.setUint32(12, 1000, Endian.big); // timescale = 1000 Hz
  mvhdBd.setUint32(16, durationMs, Endian.big);
  final mvhd = box('mvhd', mvhdPayload);

  // Build stsd for `application/transcription_2`
  final mimeBytes = latin1.encode('application/transcription_2\x00');
  final mettPayload = BytesBuilder()
    ..add(Uint8List(8))
    ..add(mimeBytes)
    ..add(mimeBytes);
  final mett = box('mett', mettPayload.toBytes());
  final stsdPayload = BytesBuilder()
    ..add([0, 0, 0, 0, 0, 0, 0, 1]) // version/flags + entry_count=1
    ..add(mett);
  final stsd = box('stsd', stsdPayload.toBytes());

  // stsc: 1 entry -> first_chunk=1, samples_per_chunk=transcriptSamples.length
  final stscPayload = ByteData(20)
    ..setUint32(4, 1, Endian.big)
    ..setUint32(8, 1, Endian.big)
    ..setUint32(12, transcriptSamples.length, Endian.big)
    ..setUint32(16, 1, Endian.big);
  final stsc = box('stsc', stscPayload.buffer.asUint8List());

  // stsz: variable sample sizes
  final stszPayload = ByteData(12 + 4 * transcriptSamples.length)
    ..setUint32(4, 0, Endian.big)
    ..setUint32(8, transcriptSamples.length, Endian.big);
  for (var i = 0; i < transcriptSamples.length; i++) {
    stszPayload.setUint32(12 + i * 4, transcriptSamples[i].length, Endian.big);
  }
  final stsz = box('stsz', stszPayload.buffer.asUint8List());

  // Build once with placeholder co64 to know exact moov size, then patch co64!
  Uint8List buildFile(int chunkOffset) {
    final co64Payload = ByteData(16)
      ..setUint32(4, 1, Endian.big)
      ..setUint64(8, chunkOffset, Endian.big);
    final co64 = box('co64', co64Payload.buffer.asUint8List());
    final stbl = box('stbl', [...stsd, ...stsc, ...co64, ...stsz]);
    final minf = box('minf', stbl);
    final mdia = box('mdia', minf);
    final trak = box('trak', mdia);
    final moov = box('moov', [...mvhd, ...trak]);
    final mdatData = BytesBuilder();
    for (final s in transcriptSamples) {
      mdatData.add(s);
    }
    final mdat = box('mdat', mdatData.toBytes());
    return (BytesBuilder()
          ..add(ftyp)
          ..add(moov)
          ..add(mdat))
        .toBytes();
  }

  final probe = buildFile(0);
  // mdat payload starts right after ftyp + moov + 8-byte mdat header
  final mdatLen = transcriptSamples.fold<int>(0, (s, b) => s + b.length);
  final chunkStart = probe.length - mdatLen;
  return buildFile(chunkStart);
}

/// Build a valid minimal JPEG with an EXIF APP1 GPS IFD encoding `(lat, lon)`.
Uint8List _buildSyntheticGpsJpeg(
  double lat,
  double lon, {
  Endian endian = Endian.little,
}) {
  final latRef = lat < 0 ? 'S' : 'N';
  final lonRef = lon < 0 ? 'W' : 'E';
  final latAbs = lat.abs();
  final lonAbs = lon.abs();

  List<int> toDms(double v) {
    final deg = v.floor();
    final remM = (v - deg) * 60.0;
    final min = remM.floor();
    final secX100 = ((remM - min) * 60.0 * 100.0).round();
    return [deg, 1, min, 1, secX100, 100];
  }

  // TIFF layout:
  // 0..7:   header (II/MM, 42, ifd0=8)
  // 8..25:  IFD0 (count=1, tag 0x8825 -> gpsIfd=26, nextIfd=0)
  // 26..79: GPS IFD (count=4, 4*12=48 bytes, next=0 -> ends at 80)
  // 80..103: GPSLatitude (3 rationals = 24 bytes)
  // 104..127: GPSLongitude (3 rationals = 24 bytes)
  final tiff = Uint8List(128);
  final bd = ByteData.sublistView(tiff);
  if (endian == Endian.little) {
    tiff[0] = 0x49;
    tiff[1] = 0x49;
  } else {
    tiff[0] = 0x4D;
    tiff[1] = 0x4D;
  }
  bd.setUint16(2, 42, endian);
  bd.setUint32(4, 8, endian);

  // IFD0 at 8
  bd.setUint16(8, 1, endian);
  bd.setUint16(10, 0x8825, endian);
  bd.setUint16(12, 4, endian); // LONG
  bd.setUint32(14, 1, endian);
  bd.setUint32(18, 26, endian); // GPS IFD offset

  // GPS IFD at 26
  bd.setUint16(26, 4, endian);
  // Tag 1: GPSLatitudeRef
  bd.setUint16(28, 1, endian);
  bd.setUint16(30, 2, endian); // ASCII
  bd.setUint32(32, 2, endian);
  tiff[36] = latRef.codeUnitAt(0);
  // Tag 2: GPSLatitude
  bd.setUint16(40, 2, endian);
  bd.setUint16(42, 5, endian); // RATIONAL
  bd.setUint32(44, 3, endian);
  bd.setUint32(48, 80, endian);
  // Tag 3: GPSLongitudeRef
  bd.setUint16(52, 3, endian);
  bd.setUint16(54, 2, endian);
  bd.setUint32(56, 2, endian);
  tiff[60] = lonRef.codeUnitAt(0);
  // Tag 4: GPSLongitude
  bd.setUint16(64, 4, endian);
  bd.setUint16(66, 5, endian);
  bd.setUint32(68, 3, endian);
  bd.setUint32(72, 104, endian);

  final latDms = toDms(latAbs);
  final lonDms = toDms(lonAbs);
  for (var i = 0; i < 6; i++) {
    bd.setUint32(80 + i * 4, latDms[i], endian);
    bd.setUint32(104 + i * 4, lonDms[i], endian);
  }

  final app1Payload = [...latin1.encode('Exif\x00\x00'), ...tiff];
  final segLen = app1Payload.length + 2;
  return Uint8List.fromList([
    0xFF, 0xD8, // SOI
    0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF,
    ...app1Payload,
    0xFF, 0xD9, // EOI
  ]);
}

class _FakeRecorderAdb extends AdbClient {
  final Uint8List sampleM4a;
  final List<RecordingEntry> fakeEntries;
  final List<PhotoTimestampEntry> fakePhotos;
  final Map<String, Uint8List> fakeHeads;

  _FakeRecorderAdb(
    this.sampleM4a,
    this.fakeEntries, {
    this.fakePhotos = const [],
    this.fakeHeads = const {},
  }) : super('adb');

  @override
  Future<List<RecordingEntry>> listRecordings(String serial) async =>
      List.of(fakeEntries);

  @override
  Future<List<PhotoTimestampEntry>> listCameraPhotoTimestamps(
    String serial,
  ) async =>
      List.of(fakePhotos);

  @override
  Future<Uint8List> readFileHead(
    String serial,
    String path, {
    int maxBytes = 524288,
  }) async =>
      fakeHeads[path] ?? Uint8List(0);

  @override
  Future<void> pullFile(
    String serial,
    String devicePath,
    String localPath,
  ) async {
    final f = File(localPath);
    await f.parent.create(recursive: true);
    await f.writeAsBytes(sampleM4a, flush: true);
  }
}

void main() {
  // Real Pixel Recorder `application/transcription_2` wire bytes captured from
  // a Pixel 8 (`"The shape that I do and keep going."`, en-US, start 80360ms).
  final realPixelSample = Uint8List.fromList([
    0x00, 0x00, 0x00, 0xc5, 0x0a, 0x19, 0x0a, 0x03, 0x54, 0x68, 0x65, 0x12,
    0x04, 0x0a, 0x54, 0x68, 0x65, 0x18, 0xe8, 0xf3, 0x04, 0x20, 0x9c, 0xf5,
    0x04, 0x3a, 0x04, 0x08, 0x00, 0x10, 0x00, 0x0a, 0x15, 0x0a, 0x05, 0x73,
    0x68, 0x61, 0x70, 0x65, 0x18, 0x9c, 0xf5, 0x04, 0x20, 0x84, 0xf8, 0x04,
    0x3a, 0x04, 0x08, 0x00, 0x10, 0x00, 0x0a, 0x14, 0x0a, 0x04, 0x74, 0x68,
    0x61, 0x74, 0x18, 0x84, 0xf8, 0x04, 0x20, 0xb8, 0xf9, 0x04, 0x3a, 0x04,
    0x08, 0x00, 0x10, 0x00, 0x0a, 0x11, 0x0a, 0x01, 0x49, 0x18, 0xb8, 0xf9,
    0x04, 0x20, 0xb0, 0xfa, 0x04, 0x3a, 0x04, 0x08, 0x00, 0x10, 0x00, 0x0a,
    0x12, 0x0a, 0x02, 0x64, 0x6f, 0x18, 0xb0, 0xfa, 0x04, 0x20, 0xa8, 0xfb,
    0x04, 0x3a, 0x04, 0x08, 0x00, 0x10, 0x00, 0x0a, 0x13, 0x0a, 0x03, 0x61,
    0x6e, 0x64, 0x18, 0xa8, 0xfb, 0x04, 0x20, 0xf8, 0x80, 0x05, 0x3a, 0x04,
    0x08, 0x00, 0x10, 0x00, 0x0a, 0x14, 0x0a, 0x04, 0x6b, 0x65, 0x65, 0x70,
    0x18, 0xf8, 0x80, 0x05, 0x20, 0xa4, 0x83, 0x05, 0x3a, 0x04, 0x08, 0x00,
    0x10, 0x00, 0x0a, 0x1d, 0x0a, 0x05, 0x67, 0x6f, 0x69, 0x6e, 0x67, 0x12,
    0x06, 0x67, 0x6f, 0x69, 0x6e, 0x67, 0x2e, 0x18, 0xa4, 0x83, 0x05, 0x20,
    0xf8, 0xbc, 0x05, 0x3a, 0x04, 0x08, 0x00, 0x10, 0x00, 0x15, 0x00, 0x00,
    0x00, 0x00, 0x1a, 0x05, 0x65, 0x6e, 0x2d, 0x55, 0x53,
  ]);

  group('Mp4RecorderParser', () {
    test('decodes mvhd creation time, duration, and Pixel Recorder transcript',
        () async {
      final created = DateTime.utc(2024, 7, 30, 13, 46, 12);
      final bytes = _buildSyntheticPixelRecorderM4a(
        creationUtc: created,
        durationMs: 92400,
        transcriptSamples: [realPixelSample],
      );

      final meta = Mp4RecorderParser.parseBytes(bytes);
      expect(meta.creationTimeUtc, created);
      expect(meta.durationMs, 92400);
      expect(meta.language, 'en-US');
      expect(meta.hasTranscript, isTrue);
      expect(
        meta.formattedTranscript(),
        '[01:20] The shape that I do and keep going.',
      );

      // Verify file-seeking path matches in-memory parsing.
      final tmp = await Directory.systemTemp.createTemp('af_mp4_test_');
      addTearDown(() => tmp.delete(recursive: true));
      final f = File(localJoin(tmp.path, 'sample.m4a'));
      await f.writeAsBytes(bytes, flush: true);
      final fileMeta = await Mp4RecorderParser.parseFile(f);
      expect(fileMeta.formattedTranscript(), meta.formattedTranscript());
      expect(fileMeta.language, 'en-US');
    });
  });

  group('RecordingNamer & MediaStore parsing', () {
    test('formats default "2024-07-30 15-46.m4a", customizable prefix, and collisions',
        () {
      final entries = [
        RecordingEntry(
          devicePath: '/sdcard/Recordings/28 lis o\u00A015_46.m4a',
          originalName: '28 lis o\u00A015_46.m4a',
          sizeBytes: 1000,
          durationMs: 125000,
          recordedAt: DateTime(2024, 7, 30, 15, 46, 10),
          isPixelRecorder: true,
        ),
        RecordingEntry(
          devicePath: '/sdcard/Recordings/Band rehearsal.m4a',
          originalName: 'Band rehearsal.m4a',
          sizeBytes: 2000,
          durationMs: 3600000,
          recordedAt: DateTime(2024, 7, 30, 16, 5, 0),
          isPixelRecorder: true,
        ),
      ];

      final defaultNames = RecordingNamer.buildTargetRelPaths(
        entries,
        RecordingNamingOptions(),
      );
      expect(
        defaultNames[entries[0].devicePath],
        '2024-07-30 15-46.m4a',
      );
      expect(
        defaultNames[entries[1].devicePath],
        '2024-07-30 16-05.m4a',
      );

      final prefixed = RecordingNamer.buildTargetRelPaths(
        entries,
        RecordingNamingOptions(
          prefix: 'Warsaw',
          mode: RecordingNameMode.dateTimeWithCustomTitle,
          organizeByYearMonth: true,
        ),
      );
      // Generic Polish default stripped; custom title preserved!
      expect(
        prefixed[entries[0].devicePath],
        '2024/2024-07/Warsaw - 2024-07-30 15-46.m4a',
      );
      expect(
        prefixed[entries[1].devicePath],
        '2024/2024-07/Warsaw - 2024-07-30 16-05 - Band rehearsal.m4a',
      );

      // Prefix ending with underscore does not double-add " - "
      expect(
        RecordingNamer.applyPrefix('Rec_', '2024-07-30 15-46'),
        'Rec_2024-07-30 15-46',
      );

      // Same-minute collision automatically adds seconds
      final sameMin = [
        entries[0],
        RecordingEntry(
          devicePath: '/sdcard/Recordings/second.m4a',
          originalName: 'second.m4a',
          sizeBytes: 500,
          durationMs: 10000,
          recordedAt: DateTime(2024, 7, 30, 15, 46, 42),
        ),
      ];
      final disambiguated = RecordingNamer.buildTargetRelPaths(
        sameMin,
        RecordingNamingOptions(),
      );
      expect(disambiguated[sameMin[0].devicePath], '2024-07-30 15-46-10.m4a');
      expect(disambiguated[sameMin[1].devicePath], '2024-07-30 15-46-42.m4a');
    });

    test('supports localized Pixel-like date templates ("12 Paź 2026") and custom saved templates',
        () async {
      final entries = [
        RecordingEntry(
          devicePath: '/sdcard/Recordings/a.m4a',
          originalName: '12 paź o\u00A009_15.m4a',
          sizeBytes: 1000,
          durationMs: 3060000,
          recordedAt: DateTime(2026, 10, 12, 9, 15, 0),
          isPixelRecorder: true,
        ),
        RecordingEntry(
          devicePath: '/sdcard/Recordings/b.m4a',
          originalName: '12 paź o\u00A016_30.m4a',
          sizeBytes: 1200,
          durationMs: 42000,
          recordedAt: DateTime(2026, 10, 12, 16, 30, 0),
          isPixelRecorder: true,
        ),
        RecordingEntry(
          devicePath: '/sdcard/Recordings/c.m4a',
          originalName: 'Band rehearsal.m4a',
          sizeBytes: 2000,
          durationMs: 600000,
          recordedAt: DateTime(2026, 10, 13, 19, 0, 0),
          isPixelRecorder: true,
        ),
      ];

      // Polish Pixel date template: solo date stays "13 Paź 2026.m4a", same-day
      // collisions automatically append HH-mm!
      final plDates = RecordingNamer.buildTargetRelPaths(
        entries,
        RecordingNamingOptions(
          templatePattern: '{D} {MMM} {YYYY}',
          monthLocale: 'pl',
        ),
      );
      expect(plDates[entries[0].devicePath], '12 Paź 2026 09-15.m4a');
      expect(plDates[entries[1].devicePath], '12 Paź 2026 16-30.m4a');
      expect(plDates[entries[2].devicePath], '13 Paź 2026.m4a');

      // English locale renders "13 Oct 2026.m4a"
      final enDates = RecordingNamer.buildTargetRelPaths(
        [entries[2]],
        RecordingNamingOptions(
          templatePattern: '{D} {MMM} {YYYY}',
          monthLocale: 'en',
        ),
      );
      expect(enDates[entries[2].devicePath], '13 Oct 2026.m4a');

      // Custom pattern with explicit {prefix}, {title}, and {duration} strips
      // dangling separators when optional tokens are empty.
      final customOpts = RecordingNamingOptions(
        prefix: '',
        templatePattern: '{prefix} - {D} {MMM} {YYYY} - {title} ({duration})',
        monthLocale: 'pl',
      );
      final customNames = RecordingNamer.buildTargetRelPaths(
        [entries[0], entries[2]],
        customOpts,
      );
      expect(customNames[entries[0].devicePath], '12 Paź 2026 (51m).m4a');
      expect(
        customNames[entries[2].devicePath],
        '13 Paź 2026 - Band rehearsal (10m).m4a',
      );

      // Persist & reload custom saved templates in Settings JSON.
      final tmp = await Directory.systemTemp.createTemp('af_rec_tpl_');
      addTearDown(() => tmp.delete(recursive: true));
      final storage = File(localJoin(tmp.path, 'settings.json'));
      final settings = Settings(adbPath: 'adb', storageFile: storage);
      final rec = RecordingsController(
        adb: AdbClient('adb'),
        settings: settings,
        log: (_) {},
      );
      final saved = rec.saveTemplate('Polish Pixel', '{D} {MMM} {YYYY}');
      rec.updateOptions(monthLocale: 'pl');
      await settings.save();

      final raw = jsonDecode(await storage.readAsString()) as Map<String, dynamic>;
      final reloaded = RecordingNamingOptions.fromJson(
        raw['recordingNaming'] as Map<String, dynamic>,
      );
      expect(reloaded.templatePattern, '{D} {MMM} {YYYY}');
      expect(reloaded.monthLocale, 'pl');
      expect(reloaded.savedTemplates.length, 1);
      expect(reloaded.savedTemplates.first.name, 'Polish Pixel');
      expect(reloaded.savedTemplates.first.id, saved.id);

      rec.deleteTemplate(saved.id);
      await settings.save();
      expect(settings.recordingNaming.savedTemplates, isEmpty);
    });

    test('parseMediaStoreRecordings reads Pixel Recorder rows and datetaken',
        () {
      const raw =
          'Row: 0 _data=/storage/emulated/0/Recordings/28 lis o\u00A016_30.m4a, '
          '_display_name=28 lis o\u00A016_30.m4a, relative_path=Recordings/, '
          '_size=19260706, duration=3088800, datetaken=1722347160000, '
          'inferred_date=1722347160000, date_modified=1790000000, '
          'is_recording=1, owner_package_name=com.google.android.apps.recorder';
      final parsed = AdbClient.parseMediaStoreRecordings(raw);
      expect(parsed.length, 1);
      expect(parsed.first.devicePath, '/sdcard/Recordings/28 lis o\u00A016_30.m4a');
      expect(parsed.first.isPixelRecorder, isTrue);
      expect(parsed.first.durationMs, 3088800);
      expect(
        parsed.first.recordedAt.millisecondsSinceEpoch,
        1722347160000,
      );
    });
  });

  group('RecordingsController end-to-end backup + transcript export', () {
    test('backs up with datetime name + prefix and writes embedded .txt transcript',
        () async {
      final tmp = await Directory.systemTemp.createTemp('af_rec_backup_');
      addTearDown(() => tmp.delete(recursive: true));

      final m4aBytes = _buildSyntheticPixelRecorderM4a(
        creationUtc: DateTime.utc(2024, 7, 30, 13, 46, 0),
        durationMs: 92400,
        transcriptSamples: [realPixelSample],
      );
      final recEntry = RecordingEntry(
        devicePath: '/sdcard/Recordings/Czwartek o\u00A015-46.m4a',
        originalName: 'Czwartek o\u00A015-46.m4a',
        sizeBytes: m4aBytes.length,
        durationMs: 92400,
        recordedAt: DateTime(2024, 7, 30, 15, 46, 0),
        isPixelRecorder: true,
      );

      final adb = _FakeRecorderAdb(m4aBytes, [recEntry]);
      final settings = Settings(adbPath: 'adb');
      final controller =
          RecordingsController(adb: adb, settings: settings, log: (_) {});

      await controller.discover('ABC123', mainBackupDest: tmp.path);
      expect(controller.hasRecordings, isTrue);
      controller.updateOptions(
        prefix: 'Studio',
        saveTranscriptTxt: true,
        mainBackupDest: tmp.path,
      );

      await controller.backupSelected('ABC123', mainBackupDest: tmp.path);

      final outAudio = File(
        localJoin(tmp.path, 'Recordings/Studio - 2024-07-30 15-46.m4a'),
      );
      final outTxt = File(
        localJoin(tmp.path, 'Recordings/Studio - 2024-07-30 15-46.txt'),
      );
      expect(await outAudio.exists(), isTrue);
      expect(await outTxt.exists(), isTrue);
      expect(
        (await outTxt.readAsString()).trim(),
        '[01:20] The shape that I do and keep going.',
      );
      expect(controller.backedUpMap[recEntry.devicePath], isTrue);
    });
  });

  group('Conditional Recordings tab & Quick Look transcript UI', () {
    testWidgets('MacSidebar hides Recordings tab until recordings exist',
        (tester) async {
      final app = AppController(Settings(adbPath: 'adb'), startPolling: false);
      addTearDown(app.dispose);

      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SizedBox(
            width: 240,
            height: 600,
            child: MacSidebar(
              app: app,
              mode: MacWorkspaceMode.backup,
              onModeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Recordings'), findsNothing);

      app.recordings.items = [
        RecordingEntry(
          devicePath: '/sdcard/Recordings/a.m4a',
          originalName: 'a.m4a',
          sizeBytes: 1000,
          durationMs: 12000,
          recordedAt: DateTime(2024, 7, 30, 15, 46),
        ),
      ];
      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SizedBox(
            width: 240,
            height: 600,
            child: MacSidebar(
              app: app,
              mode: MacWorkspaceMode.backup,
              onModeChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Recordings'), findsOneWidget);
    });

    testWidgets('MacRecordingsView and WinRecordingsView update live filename preview with prefix',
        (tester) async {
      final app = AppController(Settings(adbPath: 'adb'), startPolling: false);
      addTearDown(app.dispose);
      app.selected = const AdbDevice(serial: 'ABC', state: 'device', model: 'Pixel 8');
      app.recordings.items = [
        RecordingEntry(
          devicePath: '/sdcard/Recordings/Czwartek o\u00A015-46.m4a',
          originalName: 'Czwartek o\u00A015-46.m4a',
          sizeBytes: 120000,
          durationMs: 65000,
          recordedAt: DateTime(2024, 7, 30, 15, 46),
          isPixelRecorder: true,
        ),
      ];

      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SizedBox(width: 1100, height: 640, child: MacRecordingsView(app: app)),
        ),
      );
      await tester.pump();
      expect(find.text('2024-07-30 15-46.m4a'), findsAtLeastNWidgets(1));

      // Prefix field lives in the right-hand inspector
      final prefixField = find.widgetWithText(
        CupertinoTextField,
        'Optional (e.g. Warsaw)',
      );
      await tester.enterText(prefixField, 'Warsaw');
      await tester.pump();
      expect(find.text('Warsaw - 2024-07-30 15-46.m4a'), findsAtLeastNWidgets(1));

      // Open template editor and switch to Pixel-style localized date template
      await tester.tap(find.text('Edit template'));
      await tester.pump();
      expect(find.text('Save template…'), findsOneWidget);
      app.recordings.updateOptions(
        prefix: '',
        templatePattern: '{D} {MMM} {YYYY}',
        monthLocale: 'pl',
        guessPlaceFromPhotos: true,
      );
      app.recordings.placeGuesses[app.recordings.items.first.devicePath] =
          const PlaceGuess(
        place: 'Tokyo',
        countryCode: 'JP',
        latitude: 35.6684,
        longitude: 139.7049,
        timeDelta: Duration(minutes: 14),
        photoPath: '/sdcard/DCIM/Camera/PXL_20240730.jpg',
      );
      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SizedBox(width: 1100, height: 640, child: MacRecordingsView(app: app)),
        ),
      );
      await tester.pump();
      // Guessed place renders as highlighted RichText + location pill in list
      expect(find.textContaining('Tokyo · 14m away'), findsOneWidget);

      await tester.pumpWidget(
        FluentApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: SizedBox(width: 1100, height: 640, child: WinRecordingsView(app: app)),
        ),
      );
      await tester.pump();
      expect(find.textContaining('Tokyo · 14m away'), findsOneWidget);
    });

    test('Photo-GPS EXIF parser, bundled offline geocoder, and place matching',
        () async {
      // 1. EXIF GPS parser works for both little-endian & big-endian JPEGs.
      final tokyoJpeg = _buildSyntheticGpsJpeg(35.6684, 139.7049);
      final warsawJpeg = _buildSyntheticGpsJpeg(
        52.1950,
        21.0200,
        endian: Endian.big,
      );
      final c1 = ExifGpsParser.parseJpegBytes(tokyoJpeg)!;
      expect(c1.latitude, closeTo(35.6684, 0.001));
      expect(c1.longitude, closeTo(139.7049, 0.001));
      final c2 = ExifGpsParser.parseJpegBytes(warsawJpeg)!;
      expect(c2.latitude, closeTo(52.1950, 0.001));
      expect(c2.longitude, closeTo(21.0200, 0.001));

      // 2. Bundled offline cities asset resolves real coordinates accurately.
      final gzBytes = await File('assets/geo_cities.tsv.gz').readAsBytes();
      final geocoder = OfflineGeocoder.fromGzipTsvBytes(gzBytes);
      expect(geocoder.lookup(35.6684, 139.7049)?.name, 'Tokyo');
      expect(geocoder.lookup(52.1950, 21.0200)?.name, 'Warsaw');
      expect(geocoder.lookup(50.0647, 19.9450)?.name, 'Kraków');
      expect(geocoder.lookup(49.2992, 19.9496)?.name, 'Zakopane');

      // 3. End-to-end RecordingsController place matching & filename segments.
      final recTime = DateTime(2026, 4, 3, 12, 0, 0);
      final entry = RecordingEntry(
        devicePath: '/sdcard/Recordings/3 kwi o 12_00.m4a',
        originalName: '3 kwi o 12_00.m4a',
        sizeBytes: 5000,
        durationMs: 120000,
        recordedAt: recTime,
        isPixelRecorder: true,
      );
      final photoPath = '/sdcard/DCIM/Camera/PXL_20260403_121500.jpg';
      final adb = _FakeRecorderAdb(
        Uint8List(0),
        [entry],
        fakePhotos: [
          PhotoTimestampEntry(
            devicePath: photoPath,
            takenAt: recTime.add(const Duration(minutes: 15)),
          ),
        ],
        fakeHeads: {photoPath: tokyoJpeg},
      );
      final settings = Settings(adbPath: 'adb');
      final controller = RecordingsController(
        adb: adb,
        settings: settings,
        log: (_) {},
      )..geocoderOverride = geocoder;

      await controller.discover('ABC123');
      controller.updateOptions(
        templatePattern: '{D} {MMM} {YYYY}',
        monthLocale: 'pl',
        guessPlaceFromPhotos: true,
      );
      await controller.matchPlacesFromPhotos('ABC123', force: true);

      expect(controller.placeGuesses[entry.devicePath]?.place, 'Tokyo');
      final targets = controller.targetRelPaths;
      expect(targets[entry.devicePath], '3 Kwi 2026 - Tokyo.m4a');

      final segs = RecordingNamer.splitPlaceSegments(
        targets[entry.devicePath]!,
        'Tokyo',
      );
      expect(segs.length, 3);
      expect(segs[0], (text: '3 Kwi 2026 - ', isPlace: false));
      expect(segs[1], (text: 'Tokyo', isPlace: true));
      expect(segs[2], (text: '.m4a', isPlace: false));

      // Turning place guessing OFF cleanly removes the guessed city.
      controller.updateOptions(guessPlaceFromPhotos: false);
      expect(controller.targetRelPaths[entry.devicePath], '3 Kwi 2026.m4a');
    });

    testWidgets('QuickLookDialog displays embedded Pixel Recorder transcript',
        (tester) async {
      final tmp = Directory.systemTemp.createTempSync('af_ql_tr_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final m4aBytes = _buildSyntheticPixelRecorderM4a(
        creationUtc: DateTime.utc(2024, 7, 30, 13, 46, 0),
        durationMs: 92400,
        transcriptSamples: [realPixelSample],
      );
      final recDir = Directory(localJoin(tmp.path, 'Recordings'))
        ..createSync(recursive: true);
      File(localJoin(recDir.path, 'rec.m4a')).writeAsBytesSync(m4aBytes);

      final app = AppController(
        Settings(adbPath: 'adb', lastDestination: tmp.path),
        startPolling: false,
      );
      addTearDown(app.dispose);
      app.selected = const AdbDevice(serial: 'ABC', state: 'device', model: 'Pixel 8');

      final item = PreviewItem(
        name: 'rec.m4a',
        devicePath: '/sdcard/Recordings/rec.m4a',
        size: m4aBytes.length,
        modified: '2024-07-30 15:46',
      );

      await tester.pumpWidget(
        CupertinoApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: QuickLookStandaloneView(
            app: app,
            items: [item],
            initialIndex: 0,
            macStyle: true,
          ),
        ),
      );

      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
        if (find.textContaining('The shape that I do').evaluate().isNotEmpty) {
          break;
        }
      }

      expect(
        find.text('Embedded Pixel Recorder transcript (en-US)'),
        findsOneWidget,
      );
      expect(
        find.textContaining('[01:20] The shape that I do and keep going.'),
        findsOneWidget,
      );
    });
  });
}
