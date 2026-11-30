import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'adb_client.dart';
import 'mp4_recorder_parser.dart';
import 'os.dart';
import 'photo_gps_matcher.dart';
import 'preview_service.dart';
import 'settings.dart';

/// Legacy built-in naming modes (kept for backwards compatibility with older
/// settings files and quick tests; internally mapped to [RecordingTemplate]
/// patterns).
enum RecordingNameMode {
  /// Default: `2024-07-30 15-46.m4a` (with optional customizable prefix).
  dateTime,

  /// `12 Paź 2026.m4a` / `12 Oct 2026.m4a` (close to Pixel Recorder's style).
  readableDate,

  /// `12 Paź 2026 15-46.m4a` / `12 Oct 2026 15-46.m4a`.
  readableDateTime,

  /// `2024-07-30 15-46 - Band rehearsal.m4a` (appends the original title only
  /// when it is a custom user title, skipping undescriptive Recorder defaults).
  dateTimeWithCustomTitle,

  /// `2024-07-30 15-46 (51m).m4a`
  dateTimeWithDuration,

  /// Keep original filename (with optional prefix).
  original,
}

extension RecordingNameModeLabel on RecordingNameMode {
  String get pattern => switch (this) {
        RecordingNameMode.dateTime => '{YYYY}-{MM}-{DD} {HH}-{mm}',
        RecordingNameMode.readableDate => '{D} {MMM} {YYYY}',
        RecordingNameMode.readableDateTime => '{D} {MMM} {YYYY} {HH}-{mm}',
        RecordingNameMode.dateTimeWithCustomTitle =>
          '{YYYY}-{MM}-{DD} {HH}-{mm} - {title}',
        RecordingNameMode.dateTimeWithDuration =>
          '{YYYY}-{MM}-{DD} {HH}-{mm} ({duration})',
        RecordingNameMode.original => '{orig}',
      };

  String get label => switch (this) {
        RecordingNameMode.dateTime => 'Date & time (2024-07-30 15-46)',
        RecordingNameMode.readableDate => 'Pixel date (12 Oct 2026)',
        RecordingNameMode.readableDateTime => 'Pixel date & time',
        RecordingNameMode.dateTimeWithCustomTitle => 'Date & time + custom title',
        RecordingNameMode.dateTimeWithDuration => 'Date & time + duration',
        RecordingNameMode.original => 'Keep original name',
      };

  String get shortLabel => switch (this) {
        RecordingNameMode.dateTime => 'YYYY-MM-DD HH-mm',
        RecordingNameMode.readableDate => 'D MMM YYYY',
        RecordingNameMode.readableDateTime => 'D MMM YYYY HH-mm',
        RecordingNameMode.dateTimeWithCustomTitle => '+ Custom title',
        RecordingNameMode.dateTimeWithDuration => '+ Duration',
        RecordingNameMode.original => 'Original',
      };
}

/// A named filename template for exported voice recordings.
class RecordingTemplate {
  final String id;
  final String name;
  final String pattern;
  final bool builtIn;

  const RecordingTemplate({
    required this.id,
    required this.name,
    required this.pattern,
    this.builtIn = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'pattern': pattern,
      };

  static RecordingTemplate fromJson(Map<String, dynamic> j) =>
      RecordingTemplate(
        id: (j['id'] as String?) ?? '',
        name: (j['name'] as String?) ?? 'Custom',
        pattern: (j['pattern'] as String?) ?? RecordingNamer.defaultPattern,
      );
}

/// Persistent naming & export preferences for the Recordings tab.
class RecordingNamingOptions {
  String prefix;
  String templatePattern;

  /// Optional language code for `{MMM}` / `{MMMM}` month names (e.g. `'pl'`,
  /// `'en'`). Empty string means follow the app/system locale automatically.
  String monthLocale;

  /// User-saved custom filename templates.
  List<RecordingTemplate> savedTemplates;

  bool organizeByYearMonth;
  bool saveTranscriptTxt;

  /// Opt-in offline Photo-GPS place matching: checks nearby `DCIM/` camera
  /// photos' EXIF GPS headers and reverse-geocodes to a city name (`{place}`).
  bool guessPlaceFromPhotos;

  RecordingNamingOptions({
    this.prefix = '',
    String? templatePattern,
    RecordingNameMode? mode,
    this.monthLocale = '',
    List<RecordingTemplate>? savedTemplates,
    this.organizeByYearMonth = false,
    this.saveTranscriptTxt = true,
    this.guessPlaceFromPhotos = false,
  })  : templatePattern = (templatePattern != null && templatePattern.isNotEmpty)
            ? templatePattern
            : (mode ?? RecordingNameMode.dateTime).pattern,
        savedTemplates = savedTemplates ?? [];

  /// Maps [templatePattern] back to a built-in [RecordingNameMode] when it
  /// matches one, or [RecordingNameMode.dateTime] otherwise.
  RecordingNameMode get mode {
    for (final m in RecordingNameMode.values) {
      if (m.pattern == templatePattern) return m;
    }
    return RecordingNameMode.dateTime;
  }

  set mode(RecordingNameMode value) {
    templatePattern = value.pattern;
  }

  Map<String, dynamic> toJson() => {
        'prefix': prefix,
        'templatePattern': templatePattern,
        'mode': mode.name,
        if (monthLocale.isNotEmpty) 'monthLocale': monthLocale,
        if (savedTemplates.isNotEmpty)
          'savedTemplates': [for (final t in savedTemplates) t.toJson()],
        'organizeByYearMonth': organizeByYearMonth,
        'saveTranscriptTxt': saveTranscriptTxt,
        if (guessPlaceFromPhotos) 'guessPlaceFromPhotos': true,
      };

  static RecordingNamingOptions fromJson(Map<String, dynamic> j) {
    final legacyMode = RecordingNameMode.values.asNameMap()[j['mode']] ??
        RecordingNameMode.dateTime;
    final rawPattern = j['templatePattern'] as String?;
    final saved = <RecordingTemplate>[
      for (final t in (j['savedTemplates'] as List? ?? const []))
        if (t is Map<String, dynamic>) RecordingTemplate.fromJson(t),
    ];
    return RecordingNamingOptions(
      prefix: (j['prefix'] as String?) ?? '',
      templatePattern: (rawPattern != null && rawPattern.trim().isNotEmpty)
          ? rawPattern
          : legacyMode.pattern,
      monthLocale: (j['monthLocale'] as String?) ?? '',
      savedTemplates: saved,
      organizeByYearMonth: j['organizeByYearMonth'] as bool? ?? false,
      saveTranscriptTxt: j['saveTranscriptTxt'] as bool? ?? true,
      guessPlaceFromPhotos: j['guessPlaceFromPhotos'] as bool? ?? false,
    );
  }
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

/// Pure formatting, generic-title detection, template rendering, and
/// collision-free filename builder for Pixel Recorder and Android recordings.
class RecordingNamer {
  static const String defaultPattern = '{YYYY}-{MM}-{DD} {HH}-{mm}';

  static final _invalidFsChars = RegExp(r'[<>:"/\\|?*\x00-\x1F]');

  /// Built-in presets shown in the template picker.
  static const List<RecordingTemplate> builtInTemplates = [
    RecordingTemplate(
      id: 'iso_datetime',
      name: 'Date & time',
      pattern: '{YYYY}-{MM}-{DD} {HH}-{mm}',
      builtIn: true,
    ),
    RecordingTemplate(
      id: 'pixel_date',
      name: 'Pixel date',
      pattern: '{D} {MMM} {YYYY}',
      builtIn: true,
    ),
    RecordingTemplate(
      id: 'pixel_datetime',
      name: 'Pixel date & time',
      pattern: '{D} {MMM} {YYYY} {HH}-{mm}',
      builtIn: true,
    ),
    RecordingTemplate(
      id: 'datetime_title',
      name: 'Date & time + title',
      pattern: '{YYYY}-{MM}-{DD} {HH}-{mm} - {title}',
      builtIn: true,
    ),
    RecordingTemplate(
      id: 'datetime_duration',
      name: 'Date & time + duration',
      pattern: '{YYYY}-{MM}-{DD} {HH}-{mm} ({duration})',
      builtIn: true,
    ),
    RecordingTemplate(
      id: 'original',
      name: 'Keep original name',
      pattern: '{orig}',
      builtIn: true,
    ),
  ];

  /// Tokens offered as clickable chips in the template editor.
  static const List<(String token, String hint)> availableTokens = [
    ('{D}', 'Day (5, 12)'),
    ('{DD}', 'Day 2-digit (05, 12)'),
    ('{MMM}', 'Short month (Paź / Oct)'),
    ('{MMMM}', 'Full month'),
    ('{MM}', 'Month 2-digit (07, 10)'),
    ('{YYYY}', 'Year (2026)'),
    ('{HH}', 'Hour 24h (15)'),
    ('{mm}', 'Minute (46)'),
    ('{ss}', 'Second (18)'),
    ('{title}', 'Custom title (skips generic)'),
    ('{place}', 'Guessed city from nearby photo GPS'),
    ('{duration}', 'Length (51m)'),
    ('{prefix}', 'Prefix box'),
    ('{orig}', 'Original filename'),
  ];

  /// Supported month-name locale choices (`''` = Auto).
  static const List<(String code, String label)> monthLocaleChoices = [
    ('', 'Auto'),
    ('en', 'English (Oct)'),
    ('pl', 'Polski (Paź)'),
    ('de', 'Deutsch (Okt)'),
    ('fr', 'Français (Oct)'),
    ('es', 'Español (Oct)'),
    ('it', 'Italiano (Ott)'),
    ('pt', 'Português (Out)'),
    ('uk', 'Українська (Жов)'),
    ('ja', '日本語 (10月)'),
    ('ko', '한국어 (10월)'),
    ('zh', '中文 (10月)'),
  ];

  static const Map<String, List<String>> _shortMonths = {
    'en': ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'],
    'pl': ['Sty', 'Lut', 'Mar', 'Kwi', 'Maj', 'Cze', 'Lip', 'Sie', 'Wrz', 'Paź', 'Lis', 'Gru'],
    'de': ['Jan', 'Feb', 'Mär', 'Apr', 'Mai', 'Jun', 'Jul', 'Aug', 'Sep', 'Okt', 'Nov', 'Dez'],
    'fr': ['Jan', 'Fév', 'Mar', 'Avr', 'Mai', 'Juin', 'Juil', 'Août', 'Sep', 'Oct', 'Nov', 'Déc'],
    'es': ['Ene', 'Feb', 'Mar', 'Abr', 'May', 'Jun', 'Jul', 'Ago', 'Sep', 'Oct', 'Nov', 'Dic'],
    'it': ['Gen', 'Feb', 'Mar', 'Apr', 'Mag', 'Giu', 'Lug', 'Ago', 'Set', 'Ott', 'Nov', 'Dic'],
    'pt': ['Jan', 'Fev', 'Mar', 'Abr', 'Mai', 'Jun', 'Jul', 'Ago', 'Set', 'Out', 'Nov', 'Dez'],
    'uk': ['Січ', 'Лют', 'Бер', 'Кві', 'Тра', 'Чер', 'Лип', 'Сер', 'Вер', 'Жов', 'Лис', 'Гру'],
    'ja': ['1月', '2月', '3月', '4月', '5月', '6月', '7月', '8月', '9月', '10月', '11月', '12月'],
    'ko': ['1월', '2월', '3월', '4월', '5월', '6월', '7월', '8월', '9월', '10월', '11월', '12월'],
    'zh': ['1月', '2月', '3月', '4月', '5月', '6月', '7月', '8月', '9月', '10月', '11月', '12月'],
  };

  static const Map<String, List<String>> _fullMonths = {
    'en': ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'],
    'pl': ['Styczeń', 'Luty', 'Marzec', 'Kwiecień', 'Maj', 'Czerwiec', 'Lipiec', 'Sierpień', 'Wrzesień', 'Październik', 'Listopad', 'Grudzień'],
    'de': ['Januar', 'Februar', 'März', 'April', 'Mai', 'Juni', 'Juli', 'August', 'September', 'Oktober', 'November', 'Dezember'],
    'fr': ['Janvier', 'Février', 'Mars', 'Avril', 'Mai', 'Juin', 'Juillet', 'Août', 'Septembre', 'Octobre', 'Novembre', 'Décembre'],
    'es': ['Enero', 'Febrero', 'Marzo', 'Abril', 'Mayo', 'Junio', 'Julio', 'Agosto', 'Septiembre', 'Octubre', 'Noviembre', 'Diciembre'],
    'it': ['Gennaio', 'Febbraio', 'Marzo', 'Aprile', 'Maggio', 'Giugno', 'Luglio', 'Agosto', 'Settembre', 'Ottobre', 'Novembre', 'Dicembre'],
    'pt': ['Janeiro', 'Fevereiro', 'Março', 'Abril', 'Maio', 'Junho', 'Julho', 'Agosto', 'Setembro', 'Outubro', 'Novembro', 'Dezembro'],
    'uk': ['Січень', 'Лютий', 'Березень', 'Квітень', 'Травень', 'Червень', 'Липень', 'Серпень', 'Вересень', 'Жовтень', 'Листопад', 'Грудень'],
    'ja': ['1月', '2月', '3月', '4月', '5月', '6月', '7月', '8月', '9月', '10月', '11月', '12月'],
    'ko': ['1월', '2월', '3월', '4월', '5월', '6월', '7월', '8월', '9월', '10월', '11월', '12월'],
    'zh': ['一月', '二月', '三月', '四月', '五月', '六月', '七月', '八月', '九月', '十月', '十一月', '十二月'],
  };

  /// Extract primary language code from a locale tag like `pl_PL` or `en-US`.
  static String normalizeLang(String? locale) {
    final raw = (locale ?? '').trim().toLowerCase();
    if (raw.isEmpty) return 'en';
    final lang = raw.split(RegExp(r'[_\-.]')).first;
    return _shortMonths.containsKey(lang) ? lang : 'en';
  }

  /// Localized short month name (e.g. `Paź` for Polish Oct, `Oct` for English).
  static String shortMonth(int month, {String? locale}) {
    final idx = (month - 1).clamp(0, 11);
    final list = _shortMonths[normalizeLang(locale)] ?? _shortMonths['en']!;
    return list[idx];
  }

  /// Localized full month name (e.g. `Październik`, `October`).
  static String fullMonth(int month, {String? locale}) {
    final idx = (month - 1).clamp(0, 11);
    final list = _fullMonths[normalizeLang(locale)] ?? _fullMonths['en']!;
    return list[idx];
  }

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

  /// Remove dangling separators or empty brackets around an optional token
  /// (`{title}`, `{duration}`, `{prefix}`) when its value is empty.
  static String _stripEmptyOptionalToken(String text, String token) {
    final esc = RegExp.escape(token);
    var out = text;
    // Bracketed: " ({duration})", " [{title}]", "({duration})"
    out = out.replaceAll(RegExp('\\s*[(\\[\\{]\\s*$esc\\s*[)\\]\\}]'), '');
    // Preceded by separator: " - {title}", "_{title}", "-{title}"
    out = out.replaceAll(RegExp('\\s*[-_–—]\\s*$esc'), '');
    // Followed by separator: "{prefix} - ", "{prefix}_", "{prefix}-"
    out = out.replaceAll(RegExp('$esc\\s*[-_–—]\\s*'), '');
    // Bare token
    out = out.replaceAll(token, '');
    return out;
  }

  /// Render [pattern] for [entry] without extension.
  static String renderStem(
    RecordingEntry entry,
    RecordingNamingOptions options, {
    String? fallbackLocale,
    String? guessedPlace,
    bool appendTime = false,
    bool appendSeconds = false,
  }) {
    String two(int n) => n.toString().padLeft(2, '0');
    final dt = entry.recordedAt;
    final rawPattern = options.templatePattern.trim().isEmpty
        ? defaultPattern
        : options.templatePattern;
    final lang = options.monthLocale.isNotEmpty
        ? options.monthLocale
        : (fallbackLocale ?? Platform.localeName);

    final hasExplicitPrefix = rawPattern.contains('{prefix}');
    final cleanPrefix = options.prefix
        .replaceAll('\u00A0', ' ')
        .replaceAll(_invalidFsChars, '-')
        .trim();
    final customTitle =
        isGenericTitle(entry.stem) ? '' : sanitize(entry.stem);
    final cleanPlace =
        options.guessPlaceFromPhotos ? sanitize(guessedPlace ?? '') : '';
    final durTag = shortDurationTag(entry.durationMs);
    final origStem = sanitize(entry.stem);

    var rendered = rawPattern;
    final autoAppendPlace = options.guessPlaceFromPhotos &&
        cleanPlace.isNotEmpty &&
        !rendered.contains('{place}') &&
        rendered.trim() != '{orig}';

    // Inject time cleanly for date-only collision disambiguation BEFORE any
    // trailing ` - {place}` suffix so `12 Paź 2026 09-15 - Tokyo` reads nicely.
    var injectedTime = false;
    var injectedSeconds = false;
    if (appendTime &&
        !rendered.contains('{HH}') &&
        !rendered.contains('{mm}')) {
      final timeTok = appendSeconds ? '{HH}-{mm}-{ss}' : '{HH}-{mm}';
      if (rendered.contains('{YYYY}')) {
        rendered = rendered.replaceFirst('{YYYY}', '{YYYY} $timeTok');
      } else {
        rendered = '$rendered $timeTok';
      }
      injectedTime = true;
      if (appendSeconds) injectedSeconds = true;
    } else if (appendSeconds &&
        !rendered.contains('{ss}') &&
        rendered.contains('{mm}')) {
      rendered = rendered.replaceFirst('{mm}', '{mm}-{ss}');
      injectedSeconds = true;
    }

    if (autoAppendPlace) {
      rendered = '$rendered - {place}';
    }

    // Strip empty optional tokens cleanly along with their surrounding glue.
    if (customTitle.isEmpty && rendered.contains('{title}')) {
      rendered = _stripEmptyOptionalToken(rendered, '{title}');
    }
    if (cleanPlace.isEmpty && rendered.contains('{place}')) {
      rendered = _stripEmptyOptionalToken(rendered, '{place}');
    }
    if (durTag.isEmpty && rendered.contains('{duration}')) {
      rendered = _stripEmptyOptionalToken(rendered, '{duration}');
    }
    if (cleanPrefix.isEmpty && hasExplicitPrefix) {
      rendered = _stripEmptyOptionalToken(rendered, '{prefix}');
    }

    final replacements = <String, String>{
      '{YYYY}': dt.year.toString().padLeft(4, '0'),
      '{YY}': (dt.year % 100).toString().padLeft(2, '0'),
      '{MMMM}': fullMonth(dt.month, locale: lang),
      '{MMM}': shortMonth(dt.month, locale: lang),
      '{MM}': two(dt.month),
      '{M}': '${dt.month}',
      '{DD}': two(dt.day),
      '{D}': '${dt.day}',
      '{HH}': two(dt.hour),
      '{mm}': two(dt.minute),
      '{ss}': two(dt.second),
      '{title}': customTitle,
      '{place}': cleanPlace,
      '{duration}': durTag,
      '{prefix}': cleanPrefix,
      '{orig}': origStem,
    };
    for (final kv in replacements.entries) {
      rendered = rendered.replaceAll(kv.key, kv.value);
    }

    var body = sanitize(rendered);
    if (body.isEmpty) {
      body = origStem.isNotEmpty ? origStem : formatDateTime(dt);
    }

    if (appendTime && !injectedTime && !rawPattern.contains('{HH}') && !rawPattern.contains('{mm}')) {
      final t = appendSeconds
          ? '${two(dt.hour)}-${two(dt.minute)}-${two(dt.second)}'
          : '${two(dt.hour)}-${two(dt.minute)}';
      body = '$body $t';
    } else if (appendSeconds && !injectedSeconds && !rawPattern.contains('{ss}')) {
      body = '$body-${two(dt.second)}';
    }

    if (!hasExplicitPrefix) {
      body = applyPrefix(options.prefix, body);
    }
    return body;
  }

  /// Split [filename] into styled segments so UI previews can highlight the
  /// guessed `{place}` portion in a distinct color.
  static List<({String text, bool isPlace})> splitPlaceSegments(
    String filename,
    String? guessedPlace,
  ) {
    final clean = sanitize(guessedPlace ?? '');
    if (clean.isEmpty) return [(text: filename, isPlace: false)];
    final idx = filename.lastIndexOf(clean);
    if (idx < 0) return [(text: filename, isPlace: false)];
    return [
      if (idx > 0) (text: filename.substring(0, idx), isPlace: false),
      (text: filename.substring(idx, idx + clean.length), isPlace: true),
      if (idx + clean.length < filename.length)
        (text: filename.substring(idx + clean.length), isPlace: false),
    ];
  }

  /// Preview a template pattern against [sample] (or a representative date).
  static String previewPattern(
    String pattern, {
    String prefix = '',
    String monthLocale = '',
    String? fallbackLocale,
    bool guessPlaceFromPhotos = false,
    String? guessedPlace,
    RecordingEntry? sample,
  }) {
    final entry = sample ??
        RecordingEntry(
          devicePath: '/sdcard/Recordings/sample.m4a',
          originalName: '12 paź o 15_46.m4a',
          sizeBytes: 1024,
          durationMs: 51 * 60 * 1000,
          recordedAt: DateTime(2026, 10, 12, 15, 46, 18),
          isPixelRecorder: true,
        );
    final opts = RecordingNamingOptions(
      prefix: prefix,
      templatePattern: pattern,
      monthLocale: monthLocale,
      guessPlaceFromPhotos: guessPlaceFromPhotos,
    );
    return '${renderStem(entry, opts, fallbackLocale: fallbackLocale, guessedPlace: guessedPlace)}${entry.extension}';
  }

  /// Compute collision-free target relative paths (POSIX `/` separated) for
  /// every recording in [entries], keyed by [RecordingEntry.devicePath].
  ///
  /// - Date-only templates (like `{D} {MMM} {YYYY}`) automatically append
  ///   `HH-mm` only for recordings sharing the same day.
  /// - Minute-level collisions automatically inject `-ss`.
  /// - Any remaining tie receives ` (2)`, ` (3)`, etc.
  static Map<String, String> buildTargetRelPaths(
    List<RecordingEntry> entries,
    RecordingNamingOptions options, {
    String? fallbackLocale,
    Map<String, PlaceGuess>? placeGuesses,
  }) {
    String folderPrefix(RecordingEntry e) {
      if (!options.organizeByYearMonth) return '';
      final m = e.recordedAt.month.toString().padLeft(2, '0');
      return '${e.recordedAt.year}/${e.recordedAt.year}-$m/';
    }

    String? placeFor(RecordingEntry e) => placeGuesses?[e.devicePath]?.place;

    final pat = options.templatePattern.trim().isEmpty
        ? defaultPattern
        : options.templatePattern;
    final isOriginalOnly = pat.trim() == '{orig}';
    final hasTime = pat.contains('{HH}') || pat.contains('{mm}');

    // Pass 1: base stems
    final pass1 = <String, String>{};
    final counts1 = <String, int>{};
    for (final e in entries) {
      final stem = renderStem(
        e,
        options,
        fallbackLocale: fallbackLocale,
        guessedPlace: placeFor(e),
      );
      final rel = '${folderPrefix(e)}$stem${e.extension}';
      pass1[e.devicePath] = rel;
      final lower = rel.toLowerCase();
      counts1[lower] = (counts1[lower] ?? 0) + 1;
    }

    // Pass 1b (for date-only templates): disambiguate same-day ties with HH-mm
    // and check whether any minute-level ties remain.
    final pass2 = <String, String>{};
    final counts2 = <String, int>{};
    for (final e in entries) {
      final initial = pass1[e.devicePath]!;
      var rel = initial;
      if ((counts1[initial.toLowerCase()] ?? 0) > 1 &&
          !isOriginalOnly &&
          !hasTime) {
        final stem = renderStem(
          e,
          options,
          fallbackLocale: fallbackLocale,
          guessedPlace: placeFor(e),
          appendTime: true,
        );
        rel = '${folderPrefix(e)}$stem${e.extension}';
      }
      pass2[e.devicePath] = rel;
      final lower = rel.toLowerCase();
      counts2[lower] = (counts2[lower] ?? 0) + 1;
    }

    // Pass 2: disambiguate remaining minute-level ties with seconds, then (2)..
    final used = <String>{};
    final result = <String, String>{};
    for (final e in entries) {
      final initial = pass2[e.devicePath]!;
      var candidate = initial;
      if ((counts2[initial.toLowerCase()] ?? 0) > 1 && !isOriginalOnly) {
        final stem = renderStem(
          e,
          options,
          fallbackLocale: fallbackLocale,
          guessedPlace: placeFor(e),
          appendTime: !hasTime,
          appendSeconds: true,
        );
        candidate = '${folderPrefix(e)}$stem${e.extension}';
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

  /// Guessed places inferred from nearby camera photos' EXIF GPS headers,
  /// keyed by [RecordingEntry.devicePath].
  final Map<String, PlaceGuess> placeGuesses = {};

  /// Injectable geocoder override for unit tests.
  OfflineGeocoder? geocoderOverride;

  /// Custom destination override; when empty, defaults to `<dest>/Recordings`.
  String customDestination = '';

  bool scanning = false;
  bool backingUp = false;
  bool matchingPlaces = false;
  int placeMatchDone = 0;
  int placeMatchTotal = 0;
  int _placeMatchToken = 0;
  bool _placeMatchCompletedOnce = false;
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

  String get effectiveLocale => options.monthLocale.isNotEmpty
      ? options.monthLocale
      : (settings.locale.isNotEmpty ? settings.locale : Platform.localeName);

  /// Built-in presets followed by any user-saved custom templates.
  List<RecordingTemplate> get allTemplates => [
        ...RecordingNamer.builtInTemplates,
        ...options.savedTemplates,
      ];

  /// The template matching the active [RecordingNamingOptions.templatePattern],
  /// or `null` if the user has edited an unsaved custom pattern.
  RecordingTemplate? get activeTemplate {
    for (final t in allTemplates) {
      if (t.pattern == options.templatePattern) return t;
    }
    return null;
  }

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
  Map<String, String> get targetRelPaths => RecordingNamer.buildTargetRelPaths(
        items,
        options,
        fallbackLocale: effectiveLocale,
        placeGuesses: options.guessPlaceFromPhotos ? placeGuesses : null,
      );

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
                (options.guessPlaceFromPhotos &&
                    (placeGuesses[e.devicePath]
                            ?.place
                            .toLowerCase()
                            .contains(needle) ??
                        false)) ||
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
    placeGuesses.clear();
    _placeMatchToken++;
    _placeMatchCompletedOnce = false;
    matchingPlaces = false;
    placeMatchDone = 0;
    placeMatchTotal = 0;
    scanning = false;
    backingUp = false;
    statusText = '';
    notifyListeners();
  }

  void updateOptions({
    String? prefix,
    RecordingNameMode? mode,
    String? templatePattern,
    String? monthLocale,
    bool? organizeByYearMonth,
    bool? saveTranscriptTxt,
    bool? guessPlaceFromPhotos,
    String? serial,
    String mainBackupDest = '',
  }) {
    if (prefix != null) options.prefix = prefix;
    if (mode != null) options.mode = mode;
    if (templatePattern != null) options.templatePattern = templatePattern;
    if (monthLocale != null) options.monthLocale = monthLocale;
    if (organizeByYearMonth != null) {
      options.organizeByYearMonth = organizeByYearMonth;
    }
    if (saveTranscriptTxt != null) {
      options.saveTranscriptTxt = saveTranscriptTxt;
    }
    if (guessPlaceFromPhotos != null) {
      options.guessPlaceFromPhotos = guessPlaceFromPhotos;
      if (!guessPlaceFromPhotos) {
        _placeMatchToken++;
        matchingPlaces = false;
      } else if (serial != null &&
          items.isNotEmpty &&
          !matchingPlaces &&
          !_placeMatchCompletedOnce) {
        unawaited(
          matchPlacesFromPhotos(serial, mainBackupDest: mainBackupDest),
        );
      }
    }
    unawaited(settings.save());
    unawaited(refreshBackedUpStatus(mainBackupDest));
    notifyListeners();
  }

  /// Save (or update by name) a custom filename template and activate it.
  RecordingTemplate saveTemplate(
    String rawName,
    String rawPattern, {
    String mainBackupDest = '',
  }) {
    final name = rawName.trim().isEmpty ? 'Custom template' : rawName.trim();
    final pattern = rawPattern.trim().isEmpty
        ? RecordingNamer.defaultPattern
        : rawPattern.trim();
    final existingIdx = options.savedTemplates
        .indexWhere((t) => t.name.toLowerCase() == name.toLowerCase());
    final saved = RecordingTemplate(
      id: existingIdx >= 0
          ? options.savedTemplates[existingIdx].id
          : 'custom_${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      pattern: pattern,
    );
    if (existingIdx >= 0) {
      options.savedTemplates[existingIdx] = saved;
    } else {
      options.savedTemplates.add(saved);
    }
    options.templatePattern = pattern;
    unawaited(settings.save());
    unawaited(refreshBackedUpStatus(mainBackupDest));
    notifyListeners();
    return saved;
  }

  /// Delete a user-saved template by [id].
  void deleteTemplate(String id, {String mainBackupDest = ''}) {
    options.savedTemplates.removeWhere((t) => t.id == id);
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
        if (options.guessPlaceFromPhotos) {
          unawaited(
            matchPlacesFromPhotos(
              serial,
              mainBackupDest: mainBackupDest,
              force: true,
            ),
          );
        }
      }
    } catch (e) {
      log('Recording discovery error: $e');
    } finally {
      scanning = false;
      notifyListeners();
    }
  }

  /// Match each recording's timestamp against nearby `DCIM/` camera photos'
  /// EXIF GPS headers and reverse-geocode offline to city names.
  Future<void> matchPlacesFromPhotos(
    String serial, {
    String mainBackupDest = '',
    bool force = false,
  }) async {
    if (items.isEmpty) return;
    if (matchingPlaces && !force) return;
    final token = ++_placeMatchToken;
    matchingPlaces = true;
    placeMatchDone = 0;
    placeMatchTotal = items.length;
    if (force) placeGuesses.clear();
    notifyListeners();

    try {
      final geocoder = geocoderOverride ?? await OfflineGeocoder.loadBundled();
      if (token != _placeMatchToken) return;
      if (geocoder.isEmpty) {
        log('Offline city index unavailable for place matching');
        return;
      }

      final photos = await adb.listCameraPhotoTimestamps(serial);
      if (token != _placeMatchToken) return;
      if (photos.isEmpty) {
        _placeMatchCompletedOnce = true;
        return;
      }

      // Cache EXIF GPS per unique photo path so adjacent recordings reuse work.
      final gpsCache = <String, GeoCoords?>{};
      Future<GeoCoords?> readPhotoGps(PhotoTimestampEntry photo) async {
        if (gpsCache.containsKey(photo.devicePath)) {
          return gpsCache[photo.devicePath];
        }
        try {
          // Fast path: check local backup copy first (<0.2ms, zero ADB traffic).
          Uint8List? head;
          final localCopy = await PreviewService.resolveLocalBackupFile(
            photo.devicePath,
            0,
            mainBackupDest,
          );
          if (localCopy != null) {
            final raf = await localCopy.open();
            try {
              head = await raf.read(65536);
            } finally {
              await raf.close();
            }
          } else {
            head = await adb.readFileHead(
              serial,
              photo.devicePath,
              maxBytes: 65536,
            );
          }
          final coords = ExifGpsParser.parseJpegBytes(head);
          gpsCache[photo.devicePath] = coords;
          return coords;
        } catch (_) {
          gpsCache[photo.devicePath] = null;
          return null;
        }
      }

      final snapshot = List<RecordingEntry>.of(items);
      var nextIdx = 0;
      const workerCount = 4;

      Future<void> worker() async {
        while (true) {
          if (token != _placeMatchToken) return;
          final idx = nextIdx++;
          if (idx >= snapshot.length) return;
          final rec = snapshot[idx];
          final candidates = PhotoGpsMatcher.findCandidatePhotos(
            rec.recordedAt,
            photos,
            maxWindow: const Duration(hours: 4),
            maxCandidates: 4,
          );
          for (final photo in candidates) {
            if (token != _placeMatchToken) return;
            final coords = await readPhotoGps(photo);
            if (coords == null) continue;
            final place = geocoder.lookup(coords.latitude, coords.longitude);
            if (place != null) {
              placeGuesses[rec.devicePath] = PlaceGuess(
                place: place.name,
                countryCode: place.countryCode,
                latitude: coords.latitude,
                longitude: coords.longitude,
                timeDelta: rec.recordedAt.difference(photo.takenAt).abs(),
                photoPath: photo.devicePath,
              );
              break;
            }
          }
          placeMatchDone++;
          if (placeMatchDone % 4 == 0 || placeMatchDone == snapshot.length) {
            notifyListeners();
          }
        }
      }

      await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);
      if (token != _placeMatchToken) return;
      _placeMatchCompletedOnce = true;
      log(
        'Matched ${placeGuesses.length} of ${snapshot.length} recording(s) to nearby photo GPS',
      );
      await refreshBackedUpStatus(mainBackupDest);
    } catch (e) {
      log('Photo-GPS place matching error: $e');
    } finally {
      if (token == _placeMatchToken) {
        matchingPlaces = false;
        notifyListeners();
      }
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
