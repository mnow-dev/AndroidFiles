import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../backup_engine.dart' show fmtBytes;
import '../models.dart';
import '../os.dart';
import '../photo_gps_matcher.dart';
import '../preview_service.dart';
import '../recordings_engine.dart';
import 'quick_look_dialog.dart';
import 'win_theme.dart';

/// Windows 11 Hybrid Fluent 2-column Bento workspace for Pixel / Android voice
/// recordings: spacious file list on the left with color-highlighted Photo-GPS
/// place guesses, paired with clean right-side Bento cards for templates,
/// offline place matching, and backup options.
class WinRecordingsView extends StatefulWidget {
  final AppController app;
  const WinRecordingsView({super.key, required this.app});

  @override
  State<WinRecordingsView> createState() => _WinRecordingsViewState();
}

class _WinRecordingsViewState extends State<WinRecordingsView> {
  AppController get app => widget.app;
  final _scroll = ScrollController();
  final _focusNode = FocusNode();
  late final TextEditingController _prefixCtrl =
      TextEditingController(text: app.recordings.options.prefix);
  late final TextEditingController _patternCtrl =
      TextEditingController(text: app.recordings.options.templatePattern);
  final _searchCtrl = TextEditingController();
  bool _editingTemplate = false;
  String? _focusedPath;

  static Color _placeColor(bool dark) =>
      dark ? const Color(0xFF818CF8) : const Color(0xFF4F46E5);

  static Color _placeBg(bool dark) => dark
      ? const Color(0xFF312E81).withValues(alpha: 0.45)
      : const Color(0xFFEEF2FF);

  @override
  void dispose() {
    _scroll.dispose();
    _focusNode.dispose();
    _prefixCtrl.dispose();
    _patternCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _openQuickLook(RecordingEntry target, List<RecordingEntry> list) {
    final targets = app.recordings.targetRelPaths;
    final dest = app.recordings.effectiveDestination(app.destination.text);
    final idx = list.indexWhere((e) => e.devicePath == target.devicePath);
    final items = [
      for (final e in list)
        () {
          final rel = targets[e.devicePath] ?? e.originalName;
          final baseName = rel.split('/').last;
          return PreviewItem(
            name: baseName,
            devicePath: e.devicePath,
            size: e.sizeBytes,
            modified: RecordingNamer.formatDateTime(e.recordedAt),
            backupStatus: app.recordings.backedUpMap[e.devicePath] == true
                ? EntryBackupStatus.backedUp
                : EntryBackupStatus.notBackedUp,
            kind: PreviewKind.audio,
            isChecked: () => app.recordings.selectedPaths.contains(e.devicePath),
            onToggleChecked: () => app.recordings.toggleSelected(e.devicePath),
            checkLabel: 'Include in backup',
            localBackupPath: dest.isNotEmpty ? localJoin(dest, rel) : null,
          );
        }(),
    ];
    showQuickLookDialog(
      context,
      app: app,
      items: items,
      initialIndex: idx < 0 ? 0 : idx,
      macStyle: false,
    );
  }

  void _applyTemplatePattern(String pattern) {
    _patternCtrl.text = pattern;
    _patternCtrl.selection = TextSelection.collapsed(offset: pattern.length);
    app.recordings.updateOptions(
      templatePattern: pattern,
      mainBackupDest: app.destination.text,
    );
  }

  void _insertToken(String token) {
    final text = _patternCtrl.text;
    final sel = _patternCtrl.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final needsSpace = start > 0 &&
        !text.substring(0, start).endsWith(' ') &&
        !text.substring(0, start).endsWith('-') &&
        !text.substring(0, start).endsWith('_') &&
        !text.substring(0, start).endsWith('(');
    final insertion = needsSpace ? ' $token' : token;
    final next = text.replaceRange(start, end, insertion);
    _patternCtrl.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    app.recordings.updateOptions(
      templatePattern: next,
      mainBackupDest: app.destination.text,
    );
  }

  RecordingEntry? _previewEntry(RecordingsController rec) {
    if (_focusedPath != null) {
      final hit =
          rec.items.where((e) => e.devicePath == _focusedPath).firstOrNull;
      if (hit != null) return hit;
    }
    if (rec.options.guessPlaceFromPhotos && rec.placeGuesses.isNotEmpty) {
      final matched = rec.items
          .where((e) => rec.placeGuesses.containsKey(e.devicePath))
          .firstOrNull;
      if (matched != null) return matched;
    }
    return rec.items.isNotEmpty ? rec.items.first : null;
  }

  Future<void> _showSaveTemplateDialog() async {
    final rec = app.recordings;
    final pat = _patternCtrl.text.trim();
    if (pat.isEmpty) return;
    final nameCtrl = TextEditingController(
      text: rec.activeTemplate?.builtIn == false
          ? rec.activeTemplate!.name
          : '',
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final p = WinPalette.of(ctx);
        final sample = _previewEntry(rec);
        final preview = RecordingNamer.previewPattern(
          pat,
          prefix: rec.options.prefix,
          monthLocale: rec.options.monthLocale,
          fallbackLocale: rec.effectiveLocale,
          guessPlaceFromPhotos: rec.options.guessPlaceFromPhotos,
          guessedPlace: sample != null
              ? rec.placeGuesses[sample.devicePath]?.place
              : null,
          sample: sample,
        );
        return ContentDialog(
          title: const Text('Save Filename Template'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('Template name'),
              const SizedBox(height: 6),
              TextBox(
                controller: nameCtrl,
                placeholder: 'e.g. Polish Pixel Date',
                autofocus: true,
              ),
              const SizedBox(height: 10),
              Text(
                pat,
                style: TextStyle(
                  fontSize: 11.5,
                  fontFamily: winMonoFont,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                preview,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: p.accentSoftFg,
                ),
              ),
            ],
          ),
          actions: [
            Button(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () {
                rec.saveTemplate(
                  nameCtrl.text,
                  pat,
                  mainBackupDest: app.destination.text,
                );
                Navigator.pop(ctx);
              },
              child: const Text('Save'),
            ),
          ],
        );
      },
    );
    nameCtrl.dispose();
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.space && _focusedPath != null) {
      final list = app.recordings.filteredItems;
      final hit = list.where((e) => e.devicePath == _focusedPath).firstOrNull;
      if (hit != null) {
        _openQuickLook(hit, list);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  Future<void> _pickDestination() async {
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: 'Choose destination folder for recordings',
    );
    if (dir != null) {
      app.recordings.customDestination = dir;
      await app.recordings.refreshBackedUpStatus(app.destination.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app.recordings,
      builder: (context, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final p = WinPalette.of(context);
    final rec = app.recordings;
    final opts = rec.options;
    final visible = rec.filteredItems;
    final targets = rec.targetRelPaths;
    final totalBytes = rec.items.fold<int>(0, (s, e) => s + e.sizeBytes);
    final unbackedCount =
        rec.items.where((e) => rec.backedUpMap[e.devicePath] != true).length;
    final unbackedBytes = rec.items
        .where((e) => rec.backedUpMap[e.devicePath] != true)
        .fold<int>(0, (s, e) => s + e.sizeBytes);
    final dest = rec.effectiveDestination(app.destination.text);
    final countToBackup = rec.selectedPaths.isNotEmpty
        ? rec.selectedPaths.length
        : unbackedCount;
    final bytesToBackup =
        rec.selectedPaths.isNotEmpty ? rec.selectedBytes : unbackedBytes;
    final canBackup =
        app.selected != null && dest.isNotEmpty && countToBackup > 0 && !rec.busy;
    final allVisibleSelected = visible.isNotEmpty &&
        visible.every((e) => rec.selectedPaths.contains(e.devicePath));
    final isDark = FluentTheme.of(context).brightness == Brightness.dark;
    final placeColor = _placeColor(isDark);
    final placeBg = _placeBg(isDark);

    return Focus(
      focusNode: _focusNode,
      onKeyEvent: _handleKey,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // === LEFT BENTO CARD: Recordings list ===
            Expanded(
              child: WinBentoCard(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Clean title header + slim search bar (matches TreePanel)
                    Container(
                      height: 40,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: p.borderSoft)),
                      ),
                      child: Row(
                        children: [
                          Text(
                            'Recordings',
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: p.textPrimary,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              '${rec.items.length} · ${fmtBytes(totalBytes)}'
                              '${unbackedCount > 0 ? ' · $unbackedCount new' : ' · all backed up'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                color: p.textTertiary,
                                fontFeatures: winTabularFigures,
                              ),
                            ),
                          ),
                          Tooltip(
                            message: 'Rescan phone recordings',
                            child: IconButton(
                              icon: const Icon(FluentIcons.refresh, size: 13),
                              onPressed: app.selected != null && !rec.busy
                                  ? () => rec.discover(
                                        app.selected!.serial,
                                        mainBackupDest: app.destination.text,
                                      )
                                  : null,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Container(
                      height: 38,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        border: Border(bottom: BorderSide(color: p.borderSoft)),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 28,
                              child: TextBox(
                                controller: _searchCtrl,
                                placeholder: 'Filter by name, date, or place…',
                                style: const TextStyle(fontSize: 12),
                                prefix: Padding(
                                  padding: const EdgeInsets.only(left: 8),
                                  child: Icon(
                                    FluentIcons.search,
                                    size: 12,
                                    color: p.textTertiary,
                                  ),
                                ),
                                onChanged: (v) {
                                  rec.searchQuery = v;
                                  setState(() {});
                                },
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: () {
                                rec.onlyNotBackedUp = !rec.onlyNotBackedUp;
                                setState(() {});
                              },
                              child: Container(
                                height: 26,
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 10),
                                decoration: BoxDecoration(
                                  color: rec.onlyNotBackedUp
                                      ? p.accentSoft
                                      : p.cardSubBg,
                                  borderRadius: BorderRadius.circular(999),
                                  border: Border.all(
                                    color: rec.onlyNotBackedUp
                                        ? p.accent
                                        : p.border,
                                  ),
                                ),
                                alignment: Alignment.center,
                                child: Text(
                                  'Not backed up',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: rec.onlyNotBackedUp
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: rec.onlyNotBackedUp
                                        ? p.accentSoftFg
                                        : p.textSecondary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    // Column header
                    Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: p.cardSubBg,
                        border: Border(bottom: BorderSide(color: p.borderSoft)),
                      ),
                      child: Row(
                        children: [
                          Checkbox(
                            checked: allVisibleSelected,
                            onChanged: (_) => rec.selectAllVisible(),
                          ),
                          const SizedBox(width: 28),
                          Expanded(
                            child: Text(
                              'Export Filename',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 72,
                            child: Text(
                              'Duration',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 68,
                            child: Text(
                              'Size',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 100,
                            child: Text(
                              'Status',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                    Expanded(
                      child: visible.isEmpty
                          ? Center(
                              child: Text(
                                rec.scanning
                                    ? 'Scanning recordings…'
                                    : 'No matching recordings',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: p.textSecondary,
                                ),
                              ),
                            )
                          : ListView.builder(
                              controller: _scroll,
                              itemCount: visible.length,
                              itemBuilder: (ctx, i) {
                                final e = visible[i];
                                final targetName =
                                    targets[e.devicePath] ?? e.originalName;
                                final backedUp =
                                    rec.backedUpMap[e.devicePath] == true;
                                final guess = opts.guessPlaceFromPhotos
                                    ? rec.placeGuesses[e.devicePath]
                                    : null;
                                return _WinRecordingRow(
                                  entry: e,
                                  targetName: targetName,
                                  placeGuess: guess,
                                  placeColor: placeColor,
                                  placeBg: placeBg,
                                  backedUp: backedUp,
                                  selected:
                                      rec.selectedPaths.contains(e.devicePath),
                                  focused: _focusedPath == e.devicePath,
                                  onToggleCheck: () =>
                                      rec.toggleSelected(e.devicePath),
                                  onFocus: () {
                                    setState(() => _focusedPath = e.devicePath);
                                    _focusNode.requestFocus();
                                  },
                                  onQuickLook: () => _openQuickLook(e, visible),
                                );
                              },
                            ),
                    ),

                    Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      decoration: BoxDecoration(
                        color: p.cardSubBg,
                        border: Border(top: BorderSide(color: p.borderSoft)),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Space or double-click for Quick Look + embedded transcript',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: p.textTertiary,
                              ),
                            ),
                          ),
                          if (opts.guessPlaceFromPhotos &&
                              rec.placeGuesses.isNotEmpty) ...[
                            Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: placeColor,
                                shape: BoxShape.circle,
                              ),
                            ),
                            const SizedBox(width: 5),
                            Text(
                              '${rec.placeGuesses.length} guessed',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: placeColor,
                                fontFeatures: winTabularFigures,
                              ),
                            ),
                            const SizedBox(width: 10),
                          ],
                          Text(
                            '${visible.length} shown',
                            style: TextStyle(
                              fontSize: 11,
                              color: p.textTertiary,
                              fontFeatures: winTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(width: 12),

            // === RIGHT BENTO INSPECTOR COLUMN ===
            SizedBox(
              width: 308,
              child: ListView(
                children: [
                  // --- CARD 1: FILENAME TEMPLATE ---
                  WinBentoCard(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'FILENAME TEMPLATE',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.5,
                            color: p.textTertiary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        ComboBox<String>(
                          value: rec.activeTemplate?.id,
                          placeholder: Text(
                            'Custom (${opts.templatePattern})',
                            overflow: TextOverflow.ellipsis,
                          ),
                          isExpanded: true,
                          items: [
                            for (final t in rec.allTemplates)
                              ComboBoxItem<String>(
                                value: t.id,
                                child: Text(
                                  t.name,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                          onChanged: (id) {
                            final hit = rec.allTemplates
                                .where((t) => t.id == id)
                                .firstOrNull;
                            if (hit != null) _applyTemplatePattern(hit.pattern);
                          },
                        ),
                        const SizedBox(height: 8),

                        // Live preview box
                        Builder(
                          builder: (_) {
                            final sample = _previewEntry(rec);
                            final sampleRel = sample != null
                                ? (targets[sample.devicePath] ??
                                    sample.originalName)
                                : RecordingNamer.previewPattern(
                                    opts.templatePattern,
                                    prefix: opts.prefix,
                                    monthLocale: opts.monthLocale,
                                    fallbackLocale: rec.effectiveLocale,
                                  );
                            final samplePlace =
                                sample != null && opts.guessPlaceFromPhotos
                                    ? rec.placeGuesses[sample.devicePath]?.place
                                    : null;
                            return Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: p.cardSubBg,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: p.borderSoft),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'PREVIEW',
                                    style: TextStyle(
                                      fontSize: 9.5,
                                      fontWeight: FontWeight.w600,
                                      letterSpacing: 0.45,
                                      color: p.textTertiary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  _WinHighlightedFilename(
                                    filename: sampleRel,
                                    guessedPlace: samplePlace,
                                    baseStyle: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w500,
                                      color: p.textPrimary,
                                    ),
                                    placeColor: placeColor,
                                    placeBg: placeBg,
                                    maxLines: 2,
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                        const SizedBox(height: 8),
                        Text(
                          'Prefix',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: p.textSecondary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        SizedBox(
                          height: 30,
                          child: TextBox(
                            controller: _prefixCtrl,
                            placeholder: 'Optional (e.g. Warsaw)',
                            style: const TextStyle(fontSize: 12),
                            onChanged: (v) => rec.updateOptions(
                              prefix: v,
                              mainBackupDest: app.destination.text,
                            ),
                          ),
                        ),
                        if (opts.templatePattern.contains('{MMM}') ||
                            opts.templatePattern.contains('{MMMM}')) ...[
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Text(
                                'Month names',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: p.textSecondary,
                                ),
                              ),
                              const Spacer(),
                              SizedBox(
                                width: 138,
                                child: ComboBox<String>(
                                  value: opts.monthLocale,
                                  isExpanded: true,
                                  items: [
                                    for (final (code, label)
                                        in RecordingNamer.monthLocaleChoices)
                                      ComboBoxItem<String>(
                                        value: code,
                                        child: Text(
                                          code.isEmpty ? 'Auto' : label,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                  ],
                                  onChanged: (code) {
                                    if (code != null) {
                                      rec.updateOptions(
                                        monthLocale: code,
                                        mainBackupDest: app.destination.text,
                                      );
                                    }
                                  },
                                ),
                              ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 8),
                        HyperlinkButton(
                          onPressed: () {
                            if (!_editingTemplate &&
                                _patternCtrl.text != opts.templatePattern) {
                              _patternCtrl.text = opts.templatePattern;
                            }
                            setState(
                                () => _editingTemplate = !_editingTemplate);
                          },
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              _editingTemplate
                                  ? 'Hide template editor'
                                  : 'Edit template',
                              style: TextStyle(
                                fontSize: 11.5,
                                color: p.accentSoftFg,
                              ),
                            ),
                          ),
                        ),
                        if (_editingTemplate) ...[
                          const SizedBox(height: 6),
                          SizedBox(
                            height: 30,
                            child: TextBox(
                              controller: _patternCtrl,
                              placeholder: '{D} {MMM} {YYYY}',
                              style: const TextStyle(
                                fontSize: 11.5,
                                fontFamily: winMonoFont,
                              ),
                              onChanged: (v) => rec.updateOptions(
                                templatePattern: v,
                                mainBackupDest: app.destination.text,
                              ),
                            ),
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 4,
                            runSpacing: 4,
                            children: [
                              for (final (tok, hint)
                                  in RecordingNamer.availableTokens)
                                Tooltip(
                                  message: hint,
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    child: GestureDetector(
                                      onTap: () => _insertToken(tok),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 5,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: tok == '{place}'
                                              ? placeBg
                                              : p.cardSubBg,
                                          borderRadius:
                                              BorderRadius.circular(4),
                                          border: Border.all(
                                            color: tok == '{place}'
                                                ? placeColor.withValues(
                                                    alpha: 0.45,
                                                  )
                                                : p.border,
                                          ),
                                        ),
                                        child: Text(
                                          tok,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontFamily: winMonoFont,
                                            color: tok == '{place}'
                                                ? placeColor
                                                : p.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: Button(
                                  onPressed: _showSaveTemplateDialog,
                                  child: const Text('Save template…'),
                                ),
                              ),
                              if (rec.activeTemplate != null &&
                                  !rec.activeTemplate!.builtIn) ...[
                                const SizedBox(width: 6),
                                Button(
                                  onPressed: () => rec.deleteTemplate(
                                    rec.activeTemplate!.id,
                                    mainBackupDest: app.destination.text,
                                  ),
                                  child: const Text('Delete'),
                                ),
                              ],
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  // --- CARD 2: SMART PLACE MATCHING ---
                  WinBentoCard(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'PLACE MATCHING',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.5,
                            color: p.textTertiary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Guess place from photos',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                            ToggleSwitch(
                              checked: opts.guessPlaceFromPhotos,
                              onChanged: (v) => rec.updateOptions(
                                guessPlaceFromPhotos: v,
                                serial: app.selected?.serial,
                                mainBackupDest: app.destination.text,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: placeColor,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                'Offline EXIF GPS lookup from nearby camera photos. Guessed places appear highlighted.',
                                style: TextStyle(
                                  fontSize: 11,
                                  height: 1.35,
                                  color: p.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ),
                        if (opts.guessPlaceFromPhotos) ...[
                          const SizedBox(height: 8),
                          if (rec.matchingPlaces) ...[
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    'Matching camera photos…',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: placeColor,
                                    ),
                                  ),
                                ),
                                Text(
                                  '${rec.placeMatchDone}/${rec.placeMatchTotal}',
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: p.textTertiary,
                                    fontFeatures: winTabularFigures,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            ProgressBar(
                              value: rec.placeMatchTotal <= 0
                                  ? null
                                  : (rec.placeMatchDone / rec.placeMatchTotal) *
                                      100,
                            ),
                          ] else
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    rec.placeGuesses.isEmpty
                                        ? 'No nearby geotagged photos found'
                                        : 'Matched ${rec.placeGuesses.length} of ${rec.items.length}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: rec.placeGuesses.isEmpty
                                          ? p.textTertiary
                                          : placeColor,
                                    ),
                                  ),
                                ),
                                if (app.selected != null)
                                  HyperlinkButton(
                                    onPressed: () => rec.matchPlacesFromPhotos(
                                      app.selected!.serial,
                                      mainBackupDest: app.destination.text,
                                      force: true,
                                    ),
                                    child: const Text('Rescan'),
                                  ),
                              ],
                            ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  // --- CARD 3: BACKUP TARGET ---
                  WinBentoCard(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'BACKUP TARGET',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.5,
                            color: p.textTertiary,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Icon(
                              FluentIcons.folder,
                              size: 13,
                              color: p.textTertiary,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                dest.isEmpty ? 'No destination set' : dest,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontFamily: winMonoFont,
                                  color: dest.isEmpty
                                      ? p.warnFg
                                      : p.textSecondary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Button(
                              onPressed: _pickDestination,
                              child: const Text('Browse…'),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Organize by YYYY/MM',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                            ToggleSwitch(
                              checked: opts.organizeByYearMonth,
                              onChanged: (v) => rec.updateOptions(
                                organizeByYearMonth: v,
                                mainBackupDest: app.destination.text,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'Save .txt transcripts',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                            ToggleSwitch(
                              checked: opts.saveTranscriptTxt,
                              onChanged: (v) => rec.updateOptions(
                                saveTranscriptTxt: v,
                                mainBackupDest: app.destination.text,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        if (rec.backingUp) ...[
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  rec.statusText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    color: p.textPrimary,
                                  ),
                                ),
                              ),
                              Text(
                                '${rec.doneCount}/${rec.totalCount}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: p.accentSoftFg,
                                  fontFeatures: winTabularFigures,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          ProgressBar(value: rec.progress * 100),
                          const SizedBox(height: 8),
                          Button(
                            onPressed: rec.cancel,
                            child: const Text('Cancel'),
                          ),
                        ] else ...[
                          if (countToBackup > 0)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Text(
                                rec.selectedPaths.isNotEmpty
                                    ? '${rec.selectedPaths.length} selected · ${fmtBytes(bytesToBackup)}'
                                    : '$unbackedCount new · ${fmtBytes(bytesToBackup)}',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: p.textSecondary,
                                  fontFeatures: winTabularFigures,
                                ),
                              ),
                            ),
                          FilledButton(
                            onPressed: canBackup
                                ? () => rec.backupSelected(
                                      app.selected!.serial,
                                      mainBackupDest: app.destination.text,
                                    )
                                : null,
                            child: Text(
                              rec.selectedPaths.isNotEmpty
                                  ? 'Back up ${rec.selectedPaths.length} selected'
                                  : (unbackedCount > 0
                                      ? 'Back up $unbackedCount new'
                                      : 'All backed up'),
                            ),
                          ),
                        ],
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
  }
}

class _WinHighlightedFilename extends StatelessWidget {
  final String filename;
  final String? guessedPlace;
  final TextStyle baseStyle;
  final Color placeColor;
  final Color placeBg;
  final int maxLines;

  const _WinHighlightedFilename({
    required this.filename,
    required this.guessedPlace,
    required this.baseStyle,
    required this.placeColor,
    required this.placeBg,
    this.maxLines = 1,
  });

  @override
  Widget build(BuildContext context) {
    final segments = RecordingNamer.splitPlaceSegments(filename, guessedPlace);
    if (segments.length == 1 && !segments.first.isPlace) {
      return Text(
        filename,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: baseStyle,
      );
    }
    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: [
          for (final seg in segments)
            if (seg.isPlace)
              TextSpan(
                text: seg.text,
                style: baseStyle.copyWith(
                  color: placeColor,
                  fontWeight: FontWeight.w600,
                  backgroundColor: placeBg,
                ),
              )
            else
              TextSpan(text: seg.text),
        ],
      ),
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
    );
  }
}

class _WinRecordingRow extends StatefulWidget {
  final RecordingEntry entry;
  final String targetName;
  final PlaceGuess? placeGuess;
  final Color placeColor;
  final Color placeBg;
  final bool backedUp;
  final bool selected;
  final bool focused;
  final VoidCallback onToggleCheck;
  final VoidCallback onFocus;
  final VoidCallback onQuickLook;

  const _WinRecordingRow({
    required this.entry,
    required this.targetName,
    required this.placeGuess,
    required this.placeColor,
    required this.placeBg,
    required this.backedUp,
    required this.selected,
    required this.focused,
    required this.onToggleCheck,
    required this.onFocus,
    required this.onQuickLook,
  });

  @override
  State<_WinRecordingRow> createState() => _WinRecordingRowState();
}

class _WinRecordingRowState extends State<_WinRecordingRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = WinPalette.of(context);
    final rowBg = widget.selected || widget.focused
        ? p.rowSelectedBg
        : (_hovered ? p.rowHoverBg : const Color(0x00000000));
    final guess = widget.placeGuess;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onFocus,
        onDoubleTap: widget.onQuickLook,
        child: Container(
          height: 48,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: rowBg,
            border: Border(
              bottom: BorderSide(
                color: widget.focused ? p.accent : p.borderSoft,
                width: widget.focused ? 1.25 : 0.75,
              ),
            ),
          ),
          child: Row(
            children: [
              Checkbox(
                checked: widget.selected,
                onChanged: (_) => widget.onToggleCheck(),
              ),
              const SizedBox(width: 8),
              Icon(
                FluentIcons.microphone,
                size: 13.5,
                color: widget.entry.isPixelRecorder ? p.accent : p.textTertiary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _WinHighlightedFilename(
                      filename: widget.targetName,
                      guessedPlace: guess?.place,
                      baseStyle: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
                      placeColor: widget.placeColor,
                      placeBg: widget.placeBg,
                    ),
                    const SizedBox(height: 1),
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            widget.entry.relativeSubdir.isEmpty
                                ? widget.entry.originalName
                                : '${widget.entry.relativeSubdir}/${widget.entry.originalName}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        if (guess != null) ...[
                          const SizedBox(width: 6),
                          Flexible(
                            child: Tooltip(
                              message:
                                  'Guessed from ${guess.photoName} (${guess.deltaSummary})',
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: widget.placeBg,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      FluentIcons.map_pin,
                                      size: 9,
                                      color: widget.placeColor,
                                    ),
                                    const SizedBox(width: 3),
                                    Flexible(
                                      child: Text(
                                        '${guess.place} · ${guess.deltaSummary}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 9.5,
                                          fontWeight: FontWeight.w600,
                                          color: widget.placeColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              if (_hovered || widget.focused)
                Tooltip(
                  message: 'Quick Look + Transcript (Space)',
                  child: IconButton(
                    icon: Icon(
                      FluentIcons.view,
                      size: 13.5,
                      color: p.textSecondary,
                    ),
                    onPressed: widget.onQuickLook,
                  ),
                ),
              SizedBox(
                width: 72,
                child: Text(
                  RecordingNamer.formatDuration(widget.entry.durationMs),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: p.textSecondary,
                    fontFeatures: winTabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 68,
                child: Text(
                  fmtBytes(widget.entry.sizeBytes),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: p.textTertiary,
                    fontFeatures: winTabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 100,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: buildBackupStatusBadge(
                    context,
                    widget.backedUp
                        ? EntryBackupStatus.backedUp
                        : EntryBackupStatus.notBackedUp,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
