import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'adb_client.dart';
import 'mp4_recorder_parser.dart';
import 'os.dart';
import 'settings.dart';

/// How exported voice recordings are named on the computer.
enum RecordingNameMode {
  /// Default: `2024-07-30 15-46.m4a` (with optional customizable prefix).
  dateTime,

  /// `2024-07-30 15-46 - Band rehearsal.m4a` (appends the original title only
  /// when it is a custom user title, skipping undescriptive Recorder defaults).
  dateTimeWithCustomTitle,

  /// `2024-07-30 15-46 (51m).m4a`
  dateTimeWithDuration,

  /// Keep original filename (with optional prefix).
  original,
}

extension RecordingNameModeLabel on RecordingNameMode {
  String get label => switch (this) {
        RecordingNameMode.dateTime => 'Date & time (2024-07-30 15-46)',
        RecordingNameMode.dateTimeWithCustomTitle => 'Date & time + custom title',
        RecordingNameMode.dateTimeWithDuration => 'Date & time + duration',
        RecordingNameMode.original => 'Keep original name',
      };

  String get shortLabel => switch (this) {
        RecordingNameMode.dateTime => 'YYYY-MM-DD HH-mm',
        RecordingNameMode.dateTimeWithCustomTitle => '+ Custom title',
        RecordingNameMode.dateTimeWithDuration => '+ Duration',
        RecordingNameMode.original => 'Original',
      };
}

/// Persistent naming & export preferences for the Recordings tab.
class RecordingNamingOptions {
  String prefix;
  RecordingNameMode mode;
  bool organizeByYearMonth;
  bool saveTranscriptTxt;

  RecordingNamingOptions({
    this.prefix = '',
    this.mode = RecordingNameMode.dateTime,
    this.organizeByYearMonth = false,
    this.saveTranscriptTxt = true,
  });

  Map<String, dynamic> toJson() => {
        'prefix': prefix,
        'mode': mode.name,
        'organizeByYearMonth': organizeByYearMonth,
        'saveTranscriptTxt': saveTranscriptTxt,
      };

  static RecordingNamingOptions fromJson(Map<String, dynamic> j) =>
      RecordingNamingOptions(
        prefix: (j['prefix'] as String?) ?? '',
        mode: RecordingNameMode.values.asNameMap()[j['mode']] ??
            RecordingNameMode.dateTime,
        organizeByYearMonth: j['organizeByYearMonth'] as bool? ?? false,
        saveTranscriptTxt: j['saveTranscriptTxt'] as bool? ?? true,
      );
}

/// One discovered voice recording on the connected Android phone.
class RecordingEntry {
  final String devicePath;
  final String originalName;
  final String relativeSubdir;
  final int sizeBytes;
  final int durationMs;
  final DateTime recordedAt;
  final bool isPixelRecorder;

  const RecordingEntry({
    required this.devicePath,
    required this.originalName,
    this.relativeSubdir = '',
    required this.sizeBytes,
    required this.durationMs,
    required this.recordedAt,
    this.isPixelRecorder = false,
  });

  String get extension {
    final dot = originalName.lastIndexOf('.');
    return (dot > 0 && dot < originalName.length - 1)
        ? originalName.substring(dot)
        : '.m4a';
  }

  String get stem {
    final dot = originalName.lastIndexOf('.');
    return dot > 0 ? originalName.substring(0, dot) : originalName;
  }
}

/// Pure formatting, generic-title detection, and collision-free filename
/// builder for Pixel Recorder and Android voice recordings.
class RecordingNamer {
  static final _invalidFsChars = RegExp(r'[<>:"/\\|?*\x00-\x1F]');

  /// Sanitize a filename fragment safely for both Windows and macOS.
  static String sanitize(String raw) {
    final cleaned = raw
        .replaceAll('\u00A0', ' ')
        .replaceAll(_invalidFsChars, '-')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return cleaned.replaceAll(RegExp(r'[.\s]+$'), '');
  }

  /// Format duration compactly (`42s`, `12m`, `1h 24m`).
  static String formatDuration(int ms) {
    if (ms <= 0) return '—';
    final totalSec = (ms / 1000).round();
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) return m > 0 ? '${h}h ${m}m' : '${h}h';
    if (m > 0) return '${m}m ${s.toString().padLeft(2, '0')}s';
    return '${s}s';
  }

  /// Short duration tag for filenames (`42s`, `12m`, `1h24m`).
  static String shortDurationTag(int ms) {
    if (ms <= 0) return '';
    final totalSec = (ms / 1000).round();
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    if (h > 0) return m > 0 ? '${h}h${m}m' : '${h}h';
    if (m > 0) return '${m}m';
    return '${s}s';
  }

  /// Whether [stem] is an undescriptive auto-generated default title from
  /// Pixel Recorder or stock Android voice recorders (across English, Polish,
  /// German, French, Spanish, Italian, etc.):
  /// - `28 lis o 16_30`, `Czwartek o 12-07`
  /// - `Nov 28 at 4_30 PM`, `Monday at 14_05`
  /// - `My recording 2`, `Moje nagranie 4 - 17 sty 2024 20-01`
  /// - `Recording 12`, `Voice 001`, `2024-07-30_15-46`
  static bool isGenericTitle(String stem) {
    final s = stem.replaceAll('\u00A0', ' ').trim();
    if (s.isEmpty) return true;
    // Polish/English/etc. "<day/weekday> o/at/um/à/a <HH>[_:-]<mm>"
    if (RegExp(
      r'^.{2,24}\s+(?:o|at|um|à|a|alle|às)\s+\d{1,2}[_:\-.]\d{2}(?:\s*(?:AM|PM))?$',
      caseSensitive: false,
    ).hasMatch(s)) {
      return true;
    }
    // "My recording 2", "Moje nagranie 4 - ...", "Recording 12", "Voice 001"
    if (RegExp(
      r'^(?:my\s+recording|moje\s+nagranie|nagranie|recording|voice|memo|audio|aufnahme|enregistrement|grabaci[oó]n|registrazione)\b',
      caseSensitive: false,
    ).hasMatch(s)) {
      return true;
    }
    // Pure date/time string like "2024-07-30 15-46" or "20240730_154612"
    if (RegExp(r'^[\d\s_\-:.]+$').hasMatch(s)) return true;
    return false;
  }

  static String formatDateTime(DateTime dt, {bool includeSeconds = false}) {
    String two(int n) => n.toString().padLeft(2, '0');
    final base =
        '${dt.year}-${two(dt.month)}-${two(dt.day)} ${two(dt.hour)}-${two(dt.minute)}';
    return includeSeconds ? '$base-${two(dt.second)}' : base;
  }

  /// Apply an optional customizable prefix cleanly:
  /// - `prefix: "Warsaw"` + `"2024-07-30 15-46"` → `"Warsaw - 2024-07-30 15-46"`
  /// - `prefix: "Warsaw_"` + `"2024-07-30 15-46"` → `"Warsaw_2024-07-30 15-46"`
  /// - `prefix: "Warsaw "` + `"2024-07-30 15-46"` → `"Warsaw 2024-07-30 15-46"`
  static String applyPrefix(String rawPrefix, String body) {
    final cleaned = rawPrefix
        .replaceAll('\u00A0', ' ')
        .replaceAll(_invalidFsChars, '-');
    if (cleaned.trim().isEmpty) return body;
    final endsWithSep = cleaned.endsWith(' ') ||
        cleaned.endsWith('-') ||
        cleaned.endsWith('_');
    return endsWithSep ? '$cleaned$body' : '$cleaned - $body';
  }

  static String _baseStem(
    RecordingEntry entry,
    RecordingNamingOptions options, {
    bool includeSeconds = false,
  }) {
    final dt = formatDateTime(entry.recordedAt, includeSeconds: includeSeconds);
    final core = switch (options.mode) {
      RecordingNameMode.dateTime => dt,
      RecordingNameMode.dateTimeWithCustomTitle =>
        isGenericTitle(entry.stem)
            ? dt
            : '$dt - ${sanitize(entry.stem)}',
      RecordingNameMode.dateTimeWithDuration =>
        shortDurationTag(entry.durationMs).isEmpty
            ? dt
            : '$dt (${shortDurationTag(entry.durationMs)})',
      RecordingNameMode.original => sanitize(entry.stem),
    };
    return applyPrefix(options.prefix, core);
  }

  /// Compute collision-free target relative paths (POSIX `/` separated) for
  /// every recording in [entries], keyed by [RecordingEntry.devicePath].
  ///
  /// When two recordings share the exact same minute (e.g. `2024-07-30 15-46`),
  /// seconds are added automatically (`2024-07-30 15-46-18.m4a`); any remaining
  /// tie receives ` (2)`, ` (3)`, etc.
  static Map<String, String> buildTargetRelPaths(
    List<RecordingEntry> entries,
    RecordingNamingOptions options,
  ) {
    String folderPrefix(RecordingEntry e) {
      if (!options.organizeByYearMonth) return '';
      final m = e.recordedAt.month.toString().padLeft(2, '0');
      return '${e.recordedAt.year}/${e.recordedAt.year}-$m/';
    }

    // Pass 1: count minute-level collisions so only colliding items get seconds.
    final rawKeys = <String, String>{};
    final counts = <String, int>{};
    for (final e in entries) {
      final rel = '${folderPrefix(e)}${_baseStem(e, options)}${e.extension}';
      rawKeys[e.devicePath] = rel;
      final lower = rel.toLowerCase();
      counts[lower] = (counts[lower] ?? 0) + 1;
    }

    // Pass 2: disambiguate collisions cleanly.
    final used = <String>{};
    final result = <String, String>{};
    for (final e in entries) {
      final initial = rawKeys[e.devicePath]!;
      var candidate = initial;
      if ((counts[initial.toLowerCase()] ?? 0) > 1 &&
          options.mode != RecordingNameMode.original) {
        candidate =
            '${folderPrefix(e)}${_baseStem(e, options, includeSeconds: true)}${e.extension}';
      }
      if (!used.add(candidate.toLowerCase())) {
        final dot = candidate.lastIndexOf('.');
        final stem = dot > 0 ? candidate.substring(0, dot) : candidate;
        final ext = dot > 0 ? candidate.substring(dot) : '';
        var n = 2;
        while (!used.add('$stem ($n)$ext'.toLowerCase())) {
          n++;
        }
        candidate = '$stem ($n)$ext';
      }
      result[e.devicePath] = candidate;
    }
    return result;
  }
}

/// Manages discovery, naming preview, backed-up detection, and batch backup
/// (+ optional `.txt` transcript export) for Pixel/Android voice recordings.
class RecordingsController extends ChangeNotifier {
  final AdbClient adb;
  final Settings settings;
  final void Function(String) log;

  List<RecordingEntry> items = const [];
  final Set<String> selectedPaths = {};
  final Map<String, bool> backedUpMap = {};

  /// Custom destination override; when empty, defaults to `<dest>/Recordings`.
  String customDestination = '';

  bool scanning = false;
  bool backingUp = false;
  bool _cancelRequested = false;
  int doneCount = 0;
  int totalCount = 0;
  int transcriptsExported = 0;
  String statusText = '';
  String searchQuery = '';
  bool onlyNotBackedUp = false;

  RecordingsController({
    required this.adb,
    required this.settings,
    required this.log,
  });

  RecordingNamingOptions get options => settings.recordingNaming;
  bool get hasRecordings => items.isNotEmpty;
  bool get busy => scanning || backingUp;

  double get progress =>
      totalCount <= 0 ? 0 : (doneCount / totalCount).clamp(0.0, 1.0);

  String effectiveDestination(String mainBackupDest) {
    final custom = customDestination.trim();
    if (custom.isNotEmpty) return custom;
    final base = mainBackupDest.trim();
    if (base.isEmpty) return '';
    return localJoin(base, 'Recordings');
  }

  /// Target relative filenames for all discovered recordings under current
  /// [options].
  Map<String, String> get targetRelPaths =>
      RecordingNamer.buildTargetRelPaths(items, options);

  List<RecordingEntry> get filteredItems {
    final needle = searchQuery.trim().toLowerCase();
    final targets = targetRelPaths;
    return [
      for (final e in items)
        if ((!onlyNotBackedUp || backedUpMap[e.devicePath] != true) &&
            (needle.isEmpty ||
                e.originalName.toLowerCase().contains(needle) ||
                (targets[e.devicePath]?.toLowerCase().contains(needle) ??
                    false) ||
                e.relativeSubdir.toLowerCase().contains(needle)))
          e,
    ];
  }

  int get selectedBytes => items
      .where((e) => selectedPaths.contains(e.devicePath))
      .fold<int>(0, (sum, e) => sum + e.sizeBytes);

  void reset() {
    items = const [];
    selectedPaths.clear();
    backedUpMap.clear();
    scanning = false;
    backingUp = false;
    statusText = '';
    notifyListeners();
  }

  void updateOptions({
    String? prefix,
    RecordingNameMode? mode,
    bool? organizeByYearMonth,
    bool? saveTranscriptTxt,
    String mainBackupDest = '',
  }) {
    if (prefix != null) options.prefix = prefix;
    if (mode != null) options.mode = mode;
    if (organizeByYearMonth != null) {
      options.organizeByYearMonth = organizeByYearMonth;
    }
    if (saveTranscriptTxt != null) {
      options.saveTranscriptTxt = saveTranscriptTxt;
    }
    unawaited(settings.save());
    unawaited(refreshBackedUpStatus(mainBackupDest));
    notifyListeners();
  }

  void toggleSelected(String devicePath) {
    if (!selectedPaths.remove(devicePath)) {
      selectedPaths.add(devicePath);
    }
    notifyListeners();
  }

  void selectAllVisible() {
    final visible = filteredItems;
    final allSelected =
        visible.isNotEmpty && visible.every((e) => selectedPaths.contains(e.devicePath));
    if (allSelected) {
      for (final e in visible) {
        selectedPaths.remove(e.devicePath);
      }
    } else {
      for (final e in visible) {
        selectedPaths.add(e.devicePath);
      }
    }
    notifyListeners();
  }

  void selectNotBackedUp() {
    selectedPaths
      ..clear()
      ..addAll(items
          .where((e) => backedUpMap[e.devicePath] != true)
          .map((e) => e.devicePath));
    notifyListeners();
  }

  void cancel() {
    if (!backingUp) return;
    _cancelRequested = true;
    statusText = 'Cancelling…';
    notifyListeners();
  }

  /// Discover recordings on [serial] (called automatically on connect).
  Future<void> discover(String serial, {String mainBackupDest = ''}) async {
    if (scanning) return;
    scanning = true;
    notifyListeners();
    try {
      final found = await adb.listRecordings(serial);
      // Sort newest recordings first.
      found.sort((a, b) => b.recordedAt.compareTo(a.recordedAt));
      items = found;
      // Prune stale selections; auto-select unbacked items on first discovery.
      final validPaths = {for (final e in found) e.devicePath};
      selectedPaths.removeWhere((p) => !validPaths.contains(p));
      await refreshBackedUpStatus(mainBackupDest);
      if (found.isNotEmpty) {
        log('Discovered ${found.length} voice recording(s) on phone');
      }
    } catch (e) {
      log('Recording discovery error: $e');
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  /// Check which discovered recordings already exist in the backup folder
  /// (matches either the formatted target filename OR an existing file with the
  /// exact same size and recording timestamp).
  Future<void> refreshBackedUpStatus(String mainBackupDest) async {
    backedUpMap.clear();
    final dest = effectiveDestination(mainBackupDest);
    if (dest.isEmpty || unmountedVolume(dest) != null) {
      notifyListeners();
      return;
    }
    final dir = Directory(dest);
    if (!await dir.exists()) {
      notifyListeners();
      return;
    }
    final targets = targetRelPaths;
    // Build a quick index of existing audio files in dest by (size, mtimeSec).
    final existingBySizeMtime = <String>{};
    try {
      await for (final entity
          in dir.list(recursive: true, followLinks: false)) {
        if (entity is! File) continue;
        final st = await entity.stat();
        final sec = st.modified.millisecondsSinceEpoch ~/ 1000;
        existingBySizeMtime.add('${st.size}|$sec');
      }
    } catch (_) {}

    for (final e in items) {
      final rel = targets[e.devicePath];
      var found = false;
      if (rel != null) {
        final localPath = localJoin(dest, rel);
        final st = await FileStat.stat(localPath);
        if (st.type == FileSystemEntityType.file &&
            (e.sizeBytes <= 0 || st.size == e.sizeBytes)) {
          found = true;
        }
      }
      if (!found && e.sizeBytes > 0) {
        final sec = e.recordedAt.millisecondsSinceEpoch ~/ 1000;
        for (var delta = -2; delta <= 2; delta++) {
          if (existingBySizeMtime.contains('${e.sizeBytes}|${sec + delta}')) {
            found = true;
            break;
          }
        }
      }
      backedUpMap[e.devicePath] = found;
    }
    notifyListeners();
  }

  /// Back up selected recordings (or all unbacked recordings if none are
  /// explicitly ticked) to [mainBackupDest] (or [customDestination]).
  Future<void> backupSelected(
    String serial, {
    required String mainBackupDest,
  }) async {
    if (backingUp) return;
    final dest = effectiveDestination(mainBackupDest);
    if (dest.isEmpty) {
      log('Choose a backup destination before backing up recordings');
      return;
    }
    final unmounted = unmountedVolume(dest);
    if (unmounted != null) {
      log('Drive "$unmounted" is not connected — recordings backup skipped');
      return;
    }

    final toRun = selectedPaths.isNotEmpty
        ? items.where((e) => selectedPaths.contains(e.devicePath)).toList()
        : items.where((e) => backedUpMap[e.devicePath] != true).toList();
    if (toRun.isEmpty) return;

    final targets = targetRelPaths;
    backingUp = true;
    _cancelRequested = false;
    doneCount = 0;
    totalCount = toRun.length;
    transcriptsExported = 0;
    statusText = 'Preparing recordings backup…';
    notifyListeners();

    final isWireless = AdbClient.isWireless(serial);
    if (isWireless) unawaited(adb.setWifiHighPerf(serial, true));

    var copied = 0;
    var skipped = 0;
    var failed = 0;

    try {
      await Directory(dest).create(recursive: true);
      for (final entry in toRun) {
        if (_cancelRequested) break;
        final rel = targets[entry.devicePath] ?? entry.originalName;
        final localPath = localJoin(dest, rel);
        final localFile = File(localPath);
        statusText = 'Backing up $rel';
        notifyListeners();

        try {
          if (await localFile.exists()) {
            final st = await localFile.stat();
            if (entry.sizeBytes > 0 && st.size == entry.sizeBytes) {
              skipped++;
              backedUpMap[entry.devicePath] = true;
              doneCount++;
              notifyListeners();
              continue;
            }
          }
          await localFile.parent.create(recursive: true);
          await adb.pullFile(serial, entry.devicePath, localPath);
          // Preserve exact original recording timestamp on the local file so
          // Finder / Explorer sorts chronologically!
          try {
            await localFile.setLastModified(entry.recordedAt);
          } catch (_) {}

          // Optionally extract & save embedded Pixel Recorder transcript as .txt
          if (options.saveTranscriptTxt &&
              entry.extension.toLowerCase() == '.m4a') {
            final meta = await Mp4RecorderParser.parseFile(localFile);
            if (meta.hasTranscript) {
              final dot = localPath.lastIndexOf('.');
              final txtPath =
                  '${dot > 0 ? localPath.substring(0, dot) : localPath}.txt';
              await File(txtPath).writeAsString(
                '${meta.formattedTranscript()}\n',
                flush: true,
              );
              try {
                await File(txtPath).setLastModified(entry.recordedAt);
              } catch (_) {}
              transcriptsExported++;
            }
          }

          copied++;
          backedUpMap[entry.devicePath] = true;
        } catch (e) {
          failed++;
          log('Recording backup failed for ${entry.originalName}: $e');
        }
        doneCount++;
        notifyListeners();
      }
      log('Recordings backup finished: $copied backed up, $skipped already present'
          '${transcriptsExported > 0 ? ', $transcriptsExported transcript(s) saved' : ''}'
          '${failed > 0 ? ', $failed failed' : ''}');
    } finally {
      if (isWireless) unawaited(adb.setWifiHighPerf(serial, false));
      backingUp = false;
      statusText = '';
      notifyListeners();
    }
  }
}
