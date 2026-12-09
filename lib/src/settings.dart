import 'dart:convert';
import 'dart:io';

import 'adb_installer.dart';
import 'manifest.dart';
import 'models.dart';
import 'os.dart';
import 'recordings_engine.dart' show RecordingNamingOptions;
import 'sync_engine.dart' show SyncPair;

/// A saved backup configuration for one-click re-runs.
class Profile {
  String name;
  List<String> paths;
  String destination;
  BackupLayout layout;
  bool incremental;

  /// "HH:MM" when a daily Task Scheduler run is registered (display cache;
  /// schtasks is the source of truth).
  String? scheduleTime;

  /// Storage root path active when the profile was saved (e.g. `/sdcard` or
  /// `/storage/1A2B-3C4D`). Null defaults to `/sdcard` for older profiles.
  String? rootPath;

  Profile({
    required this.name,
    required this.paths,
    required this.destination,
    this.layout = BackupLayout.mirror,
    this.incremental = true,
    this.scheduleTime,
    this.rootPath,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'paths': paths,
        'destination': destination,
        'layout': layout.name,
        'incremental': incremental,
        if (scheduleTime != null) 'scheduleTime': scheduleTime,
        if (rootPath != null && rootPath != '/sdcard') 'rootPath': rootPath,
      };

  static Profile fromJson(Map<String, dynamic> j) => Profile(
        name: j['name'] as String,
        paths: (j['paths'] as List).cast<String>(),
        destination: j['destination'] as String? ?? '',
        layout: BackupLayout.values.asNameMap()[j['layout']] ?? BackupLayout.mirror,
        incremental: j['incremental'] as bool? ?? true,
        scheduleTime: j['scheduleTime'] as String?,
        rootPath: j['rootPath'] as String?,
      );
}

/// Tiny JSON-file settings store (%APPDATA%\AndroidFiles\settings.json on
/// Windows, ~/Library/Application Support/AndroidFiles/settings.json on macOS).
class Settings {
  String adbPath;
  String lastDestination;

  /// Serial of the last device that was selected; re-selected on launch when
  /// it's connected again (handy with more than one phone). USB serials are
  /// stable; wireless ip:port ones change per boot, so they simply won't match.
  String lastDeviceSerial;

  /// Version an in-place update was started for, set just before the app
  /// exits to let it apply. The apply runs after we are gone, so if the next
  /// launch is still older than this, it failed and the user must be told.
  String pendingUpdate;

  BackupLayout layout;
  bool incremental;
  String driveExePath;
  String driveMountPoint;

  /// Explorer drive writes through to the phone. Opt-in and risky —
  /// guarded by a warning in the settings dialog.
  bool driveWritable;

  /// 'light' | 'dark' | 'system'
  String themeMode;

  /// Interface text/density scale: 'compact' (0.92x) | 'default' (1.0x) | 'large' (1.12x).
  String uiScale;

  /// UI language code (e.g. 'en', 'es'); empty = follow the system locale.
  String locale;
  bool showLog;

  /// Fraction of the window width given to the folder tree (drag to resize).
  double splitRatio;

  /// Check GitHub Releases for a newer version on launch. On by default; the
  /// only thing it sends is an unauthenticated GET to a public endpoint.
  bool checkForUpdates;

  /// Skip known clutter (caches/system files, see [clutterPatterns]) during
  /// backups. Off by default so a backup is complete unless the user opts in.
  bool skipClutter;

  /// Run a deep (md5) verify automatically after each backup.
  bool autoVerify;

  /// Glob patterns pruned when [skipClutter] is on; user-editable in Settings.
  List<String> clutterPatterns;

  /// Concurrent tar streams for wireless transfers (1 = off, max 16). One
  /// stream over Wi-Fi idles waiting on acks; 8 measured ~3.5x faster and is
  /// where the gain plateaus. USB transfers ignore this — see
  /// BackupEngine._streamCount.
  int parallelStreams;

  final List<Profile> profiles;

  /// Selective folder sync pairs (computer ↔ phone).
  final List<SyncPair> syncPairs;

  /// Naming & export options for the conditional Recordings tab.
  RecordingNamingOptions recordingNaming;

  /// Optional override file for tests; when null, saves go to `appDataDir()`.
  final File? storageFile;

  /// Prevents concurrent `save()` calls from racing on disk.
  Future<void> _saveChain = Future.value();

  Settings({
    required this.adbPath,
    this.lastDestination = '',
    this.lastDeviceSerial = '',
    this.pendingUpdate = '',
    this.layout = BackupLayout.mirror,
    this.incremental = true,
    String? driveExePath,
    this.driveMountPoint = 'P:',
    this.driveWritable = false,
    this.themeMode = 'light',
    this.uiScale = 'default',
    this.locale = '',
    this.showLog = false,
    this.splitRatio = 0.4,
    this.checkForUpdates = true,
    this.skipClutter = false,
    this.autoVerify = false,
    this.parallelStreams = 8,
    List<String>? clutterPatterns,
    List<Profile>? profiles,
    List<SyncPair>? syncPairs,
    RecordingNamingOptions? recordingNaming,
    this.storageFile,
  })  : driveExePath = driveExePath ?? defaultDriveExePath(),
        clutterPatterns = clutterPatterns ?? List.of(defaultClutterPatterns),
        profiles = profiles ?? [],
        syncPairs = syncPairs ?? [],
        recordingNaming = recordingNaming ?? RecordingNamingOptions();

  /// In a shipped package AdbDrive.exe sits in drive\ next to the app exe. In
  /// development it lives in the repo's drive\publish, which `flutter run`
  /// finds via the working directory — never hardcode a path here, it ends up
  /// written into every user's settings.json.
  static String defaultDriveExePath() {
    if (!Platform.isWindows) return ''; // WinFsp drive host: Windows-only
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final shipped = '$exeDir\\drive\\AdbDrive.exe';
    if (File(shipped).existsSync()) return shipped;
    final dev = '${Directory.current.path}\\drive\\publish\\AdbDrive.exe';
    if (File(dev).existsSync()) return dev;
    // Nothing found: name the shipped location so the "not found" message in
    // DriveManager points somewhere meaningful.
    return shipped;
  }

  static File _file() => File(localJoin(appDataDir(), 'settings.json'));

  static Future<Settings> load() async {
    var adbPath = 'adb';
    for (final candidate in [
      if (Platform.isWindows) r'D:\Dev\tools\platform-tools\adb.exe',
      ...AdbInstaller.knownLocations,
    ]) {
      if (await File(candidate).exists()) {
        adbPath = candidate;
        break;
      }
    }
    final settings = Settings(adbPath: adbPath);
    try {
      final f = _file();
      if (await f.exists()) {
        final json = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        final saved = json['adbPath'] as String?;
        if (saved != null && await File(saved).exists()) settings.adbPath = saved;
        settings.lastDestination = json['lastDestination'] as String? ?? '';
        settings.lastDeviceSerial = json['lastDeviceSerial'] as String? ?? '';
        settings.pendingUpdate = json['pendingUpdate'] as String? ?? '';
        settings.layout =
            BackupLayout.values.asNameMap()[json['layout']] ?? BackupLayout.mirror;
        settings.incremental = json['incremental'] as bool? ?? true;
        settings.driveExePath =
            json['driveExePath'] as String? ?? settings.driveExePath;
        settings.driveMountPoint =
            json['driveMountPoint'] as String? ?? settings.driveMountPoint;
        settings.driveWritable = json['driveWritable'] as bool? ?? false;
        settings.themeMode = json['themeMode'] as String? ?? 'light';
        settings.uiScale = json['uiScale'] as String? ?? 'default';
        settings.locale = json['locale'] as String? ?? '';
        settings.showLog = json['showLog'] as bool? ?? false;
        settings.splitRatio =
            (json['splitRatio'] as num?)?.toDouble().clamp(0.15, 0.85) ?? 0.4;
        settings.checkForUpdates = json['checkForUpdates'] as bool? ?? true;
        settings.skipClutter = json['skipClutter'] as bool? ?? false;
        settings.autoVerify = json['autoVerify'] as bool? ?? false;
        settings.parallelStreams =
            ((json['parallelStreams'] as num?)?.toInt() ?? 8).clamp(1, 16);
        final cp = json['clutterPatterns'];
        if (cp is List) settings.clutterPatterns = cp.cast<String>();
        for (final p in (json['profiles'] as List? ?? const [])) {
          settings.profiles.add(Profile.fromJson(p as Map<String, dynamic>));
        }
        for (final s in (json['syncPairs'] as List? ?? const [])) {
          settings.syncPairs.add(SyncPair.fromJson(s as Map<String, dynamic>));
        }
        final rn = json['recordingNaming'];
        if (rn is Map<String, dynamic>) {
          settings.recordingNaming = RecordingNamingOptions.fromJson(rn);
        }
      }
    } catch (_) {
      // Corrupt settings are not worth failing startup over.
    }
    return settings;
  }

  Future<void> save() {
    // Never let unit/widget tests clobber the user's real settings.json!
    if (storageFile == null &&
        Platform.environment.containsKey('FLUTTER_TEST')) {
      return Future.value();
    }
    final payload = jsonEncode({
      'adbPath': adbPath,
      'lastDestination': lastDestination,
      'lastDeviceSerial': lastDeviceSerial,
      'pendingUpdate': pendingUpdate,
      'layout': layout.name,
      'incremental': incremental,
      'driveExePath': driveExePath,
      'driveMountPoint': driveMountPoint,
      'driveWritable': driveWritable,
      'themeMode': themeMode,
      'uiScale': uiScale,
      'locale': locale,
      'showLog': showLog,
      'splitRatio': splitRatio,
      'checkForUpdates': checkForUpdates,
      'skipClutter': skipClutter,
      'autoVerify': autoVerify,
      'parallelStreams': parallelStreams,
      'clutterPatterns': clutterPatterns,
      'profiles': [for (final p in profiles) p.toJson()],
      'syncPairs': [for (final s in syncPairs) s.toJson()],
      'recordingNaming': recordingNaming.toJson(),
    });
    final f = storageFile ?? _file();
    _saveChain = _saveChain.catchError((_) {}).then((_) async {
      await f.parent.create(recursive: true);
      final tmp = File('${f.path}.tmp');
      await tmp.writeAsString(payload, flush: true);
      await tmp.rename(f.path);
    });
    return _saveChain;
  }
}
