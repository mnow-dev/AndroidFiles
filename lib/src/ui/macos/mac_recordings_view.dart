import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Tooltip;
import 'package:flutter/services.dart';

import '../../app_controller.dart';
import '../../backup_engine.dart' show fmtBytes;
import '../../models.dart';
import '../../os.dart';
import '../../photo_gps_matcher.dart';
import '../../preview_service.dart';
import '../../recordings_engine.dart';
import '../quick_look_dialog.dart';
import 'mac_theme.dart';

/// Native macOS HIG 2-pane workspace for Pixel / Android voice recordings:
/// spacious recording list on the left with inline color-highlighted guessed
/// places, paired with a calm Finder-style right inspector for templates,
/// offline Photo-GPS place guessing, and backup options.
class MacRecordingsView extends StatefulWidget {
  final AppController app;
  const MacRecordingsView({super.key, required this.app});

  @override
  State<MacRecordingsView> createState() => _MacRecordingsViewState();
}

class _MacRecordingsViewState extends State<MacRecordingsView> {
  static const double _rowExtent = 53.0;

  AppController get app => widget.app;
  final _scroll = ScrollController();
  final _focusNode = FocusNode();
  final _searchFocus = FocusNode();
  final _prefixFocus = FocusNode();
  final _patternFocus = FocusNode();
  late final TextEditingController _prefixCtrl =
      TextEditingController(text: app.recordings.options.prefix);
  late final TextEditingController _patternCtrl =
      TextEditingController(text: app.recordings.options.templatePattern);
  final _searchCtrl = TextEditingController();
  bool _editingTemplate = false;
  String? _focusedPath;
  String? _lastTapPath;
  DateTime? _lastTapAt;

  static Color _placeColor(bool dark) =>
      dark ? const Color(0xFF818CF8) : const Color(0xFF4F46E5);

  static Color _placeBg(bool dark) => dark
      ? const Color(0xFF312E81).withValues(alpha: 0.45)
      : const Color(0xFFEEF2FF);

  @override
  void dispose() {
    _scroll.dispose();
    _focusNode.dispose();
    _searchFocus.dispose();
    _prefixFocus.dispose();
    _patternFocus.dispose();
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
      macStyle: true,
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

  Future<void> _showTemplatePicker() async {
    final rec = app.recordings;
    final sample = _previewEntry(rec);
    final sampleGuess =
        sample != null && rec.options.guessPlaceFromPhotos
            ? rec.placeGuesses[sample.devicePath]?.place
            : null;
    await showCupertinoDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        final p = MacPalette.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final builtIns = RecordingNamer.builtInTemplates;
            final saved = rec.options.savedTemplates;
            final activePat = rec.options.templatePattern;

            Widget templateTile(RecordingTemplate t) {
              final active = t.pattern == activePat;
              final example = RecordingNamer.previewPattern(
                t.pattern,
                prefix: rec.options.prefix,
                monthLocale: rec.options.monthLocale,
                fallbackLocale: rec.effectiveLocale,
                guessPlaceFromPhotos: rec.options.guessPlaceFromPhotos,
                guessedPlace: sampleGuess,
                sample: sample,
              );
              return MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () {
                    _applyTemplatePattern(t.pattern);
                    Navigator.pop(ctx);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    margin: const EdgeInsets.only(bottom: 2),
                    decoration: BoxDecoration(
                      color: active
                          ? p.surfaceSelected
                          : const Color(0x00000000),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                t.name,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: active
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: p.textPrimary,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                example,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: p.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (active)
                          Icon(
                            CupertinoIcons.checkmark,
                            size: 13,
                            color: p.green,
                          ),
                        if (!t.builtIn) ...[
                          const SizedBox(width: 8),
                          GestureDetector(
                            onTap: () {
                              rec.deleteTemplate(
                                t.id,
                                mainBackupDest: app.destination.text,
                              );
                              setDialogState(() {});
                            },
                            child: Tooltip(
                              message: 'Delete template',
                              child: Icon(
                                CupertinoIcons.trash,
                                size: 13,
                                color: p.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              );
            }

            return MacDialogFrame(
              title: 'Filename Templates',
              maxWidth: 420,
              content: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 360),
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(left: 4, bottom: 4),
                        child: Text(
                          'PRESETS',
                          style: TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w600,
                            letterSpacing: 0.5,
                            color: p.textTertiary,
                          ),
                        ),
                      ),
                      for (final t in builtIns) templateTile(t),
                      if (saved.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Padding(
                          padding: const EdgeInsets.only(left: 4, bottom: 4),
                          child: Text(
                            'SAVED TEMPLATES',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.w600,
                              letterSpacing: 0.5,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        for (final t in saved) templateTile(t),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                MacPushButton(
                  onPressed: () {
                    Navigator.pop(ctx);
                    if (_patternCtrl.text != rec.options.templatePattern) {
                      _patternCtrl.text = rec.options.templatePattern;
                    }
                    setState(() => _editingTemplate = true);
                  },
                  child: const Text('Customize…'),
                ),
                MacPushButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Done'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showMonthLocalePicker() async {
    final rec = app.recordings;
    await showCupertinoDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        final p = MacPalette.of(ctx);
        return MacDialogFrame(
          title: 'Month Name Language',
          maxWidth: 300,
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 300),
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final (code, label) in RecordingNamer.monthLocaleChoices)
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () {
                        rec.updateOptions(
                          monthLocale: code,
                          mainBackupDest: app.destination.text,
                        );
                        Navigator.pop(ctx);
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7,
                        ),
                        decoration: BoxDecoration(
                          color: rec.options.monthLocale == code
                              ? p.surfaceSelected
                              : const Color(0x00000000),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: rec.options.monthLocale == code
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                            if (rec.options.monthLocale == code)
                              Icon(
                                CupertinoIcons.checkmark,
                                size: 13,
                                color: p.green,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            MacPushButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
          ],
        );
      },
    );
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
    await showCupertinoDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        final p = MacPalette.of(ctx);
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
        return MacDialogFrame(
          title: 'Save Filename Template',
          maxWidth: 380,
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Template name',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(height: 5),
              MacTextField(
                controller: nameCtrl,
                placeholder: 'e.g. Polish Pixel Date',
                autofocus: true,
              ),
              const SizedBox(height: 10),
              Text(
                pat,
                style: TextStyle(
                  fontSize: 11,
                  fontFamily: macMonoFont,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                preview,
                style: TextStyle(
                  fontSize: 11.5,
                  color: p.green,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
          actions: [
            MacPushButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            MacPrimaryButton(
              expand: false,
              height: 26,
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

  void _scrollToIndex(int index) {
    if (!_scroll.hasClients) return;
    final top = index * _rowExtent + 6.0;
    final bottom = top + _rowExtent;
    final pos = _scroll.position;
    if (top < pos.pixels) {
      _scroll.jumpTo((top - 6.0).clamp(0.0, pos.maxScrollExtent));
    } else if (bottom > pos.pixels + pos.viewportDimension) {
      _scroll.jumpTo(
        (bottom - pos.viewportDimension + 6.0).clamp(0.0, pos.maxScrollExtent),
      );
    }
  }

  void _handleRowTap(RecordingEntry e, List<RecordingEntry> list) {
    final now = DateTime.now();
    final isDouble = _lastTapPath == e.devicePath &&
        _lastTapAt != null &&
        now.difference(_lastTapAt!).inMilliseconds <= 350;
    _lastTapPath = e.devicePath;
    _lastTapAt = now;
    setState(() => _focusedPath = e.devicePath);
    _focusNode.requestFocus();
    if (isDouble) {
      _lastTapPath = null;
      _openQuickLook(e, list);
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_searchFocus.hasFocus ||
        _prefixFocus.hasFocus ||
        _patternFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    final list = app.recordings.filteredItems;
    if (list.isEmpty) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final curIdx = _focusedPath == null
        ? -1
        : list.indexWhere((e) => e.devicePath == _focusedPath);

    if (key == LogicalKeyboardKey.arrowDown) {
      final next = (curIdx + 1).clamp(0, list.length - 1);
      setState(() => _focusedPath = list[next].devicePath);
      _scrollToIndex(next);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      final prev = curIdx < 0 ? list.length - 1 : (curIdx - 1).clamp(0, list.length - 1);
      setState(() => _focusedPath = list[prev].devicePath);
      _scrollToIndex(prev);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.space ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        curIdx >= 0) {
      _openQuickLook(list[curIdx], list);
      return KeyEventResult.handled;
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
    final p = MacPalette.of(context);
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
    final placeColor = _placeColor(p.isDark);
    final placeBg = _placeBg(p.isDark);

    return Focus(
      focusNode: _focusNode,
      onKeyEvent: _handleKey,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // === LEFT PANE: Clean, spacious recordings list ===
          Expanded(
            child: Container(
              color: p.windowBg,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Calm title header + slim search bar (matches MacTreePane)
                  Container(
                    height: 40,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: p.toolbarBg,
                      border: Border(
                        bottom: BorderSide(color: p.border, width: 0.75),
                      ),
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
                              fontSize: 12.5,
                              color: p.textTertiary,
                              fontFeatures: tabularFigures,
                            ),
                          ),
                        ),
                        Tooltip(
                          message: 'Rescan phone recordings',
                          child: MacPushButton(
                            onPressed: app.selected != null && !rec.busy
                                ? () => rec.discover(
                                      app.selected!.serial,
                                      mainBackupDest: app.destination.text,
                                    )
                                : null,
                            child: Icon(
                              CupertinoIcons.refresh,
                              size: 14.5,
                              color: p.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: p.windowBg,
                      border: Border(
                        bottom: BorderSide(color: p.border, width: 0.75),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: SizedBox(
                            height: 28,
                            child: CupertinoTextField(
                              controller: _searchCtrl,
                              focusNode: _searchFocus,
                              onChanged: (v) {
                                rec.searchQuery = v;
                                setState(() {});
                              },
                              placeholder: 'Filter by name, date, or place…',
                              placeholderStyle: TextStyle(
                                fontSize: 12.5,
                                color: p.textTertiary,
                              ),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: p.textPrimary,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 4,
                              ),
                              prefix: Padding(
                                padding: const EdgeInsets.only(left: 8),
                                child: Icon(
                                  CupertinoIcons.search,
                                  size: 14,
                                  color: p.textTertiary,
                                ),
                              ),
                              suffix: _searchCtrl.text.isEmpty
                                  ? null
                                  : GestureDetector(
                                      onTap: () {
                                        _searchCtrl.clear();
                                        rec.searchQuery = '';
                                        setState(() {});
                                      },
                                      child: Padding(
                                        padding:
                                            const EdgeInsets.only(right: 7),
                                        child: Icon(
                                          CupertinoIcons.clear_thick_circled,
                                          size: 14,
                                          color: p.textTertiary,
                                        ),
                                      ),
                                    ),
                              decoration: BoxDecoration(
                                color: p.controlBg,
                                borderRadius: BorderRadius.circular(6),
                                border:
                                    Border.all(color: p.border, width: 0.75),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        _MacTogglePill(
                          label: 'Not backed up',
                          active: rec.onlyNotBackedUp,
                          onTap: () {
                            rec.onlyNotBackedUp = !rec.onlyNotBackedUp;
                            setState(() {});
                          },
                        ),
                      ],
                    ),
                  ),

                  // Table column header
                  Container(
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: p.surfaceHover.withValues(alpha: 0.45),
                      border: Border(
                        bottom: BorderSide(color: p.border, width: 0.75),
                      ),
                    ),
                    child: Row(
                      children: [
                        MacCheckbox(
                          checked: allVisibleSelected,
                          onTap: rec.selectAllVisible,
                        ),
                        const SizedBox(width: 30),
                        Expanded(
                          child: Text(
                            'Export Filename',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 72,
                          child: Text(
                            'Duration',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 68,
                          child: Text(
                            'Size',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        SizedBox(
                          width: 88,
                          child: Text(
                            'Status',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),

                  // Recordings list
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
                        : CupertinoScrollbar(
                            controller: _scroll,
                            thumbVisibility: true,
                            child: ListView.builder(
                              controller: _scroll,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 6,
                              ),
                              itemExtent: _rowExtent,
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
                                return _MacRecordingRow(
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
                                  onFocus: () => _handleRowTap(e, visible),
                                  onQuickLook: () => _openQuickLook(e, visible),
                                );
                              },
                            ),
                          ),
                  ),

                  // Slim footer
                  Container(
                    height: 28,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: p.toolbarBg,
                      border: Border(top: BorderSide(color: p.border, width: 1)),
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
                              fontWeight: FontWeight.w500,
                              color: placeColor,
                              fontFeatures: tabularFigures,
                            ),
                          ),
                          const SizedBox(width: 10),
                        ],
                        Text(
                          '${visible.length} shown',
                          style: TextStyle(
                            fontSize: 11,
                            color: p.textTertiary,
                            fontFeatures: tabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Divider
          Container(width: 1, color: p.border),

          // === RIGHT INSPECTOR PANE (matches MacInspectorPane) ===
          SizedBox(
            width: 312,
            child: Container(
              color: p.inspectorBg,
              child: ListView(
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 16),
                children: [
                  // --- CARD 1: FILENAME TEMPLATE ---
                  _MacInspectorCard(
                    children: [
                      _sectionHeader(p, 'FILENAME TEMPLATE'),
                      const SizedBox(height: 8),
                      // Template selector button
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: _showTemplatePicker,
                          child: Container(
                            height: 32,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              color: p.controlBg,
                              borderRadius: BorderRadius.circular(7),
                              border: Border.all(color: p.border, width: 0.8),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    rec.activeTemplate?.name ??
                                        'Custom template',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w500,
                                      color: p.textPrimary,
                                    ),
                                  ),
                                ),
                                Icon(
                                  CupertinoIcons.chevron_up_chevron_down,
                                  size: 12,
                                  color: p.textSecondary,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),

                      // Live preview box with highlighted guessed place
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
                              color: p.windowBg,
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(color: p.border, width: 0.75),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'PREVIEW',
                                  style: TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.45,
                                    color: p.textTertiary,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                _HighlightedFilenameText(
                                  filename: sampleRel,
                                  guessedPlace: samplePlace,
                                  baseStyle: TextStyle(
                                    fontSize: 12.5,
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
                      const SizedBox(height: 9),

                      // Prefix field
                      Text(
                        'Prefix',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w500,
                          color: p.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      CupertinoTextField(
                        controller: _prefixCtrl,
                        focusNode: _prefixFocus,
                        onChanged: (v) => rec.updateOptions(
                          prefix: v,
                          mainBackupDest: app.destination.text,
                        ),
                        placeholder: 'Optional (e.g. Warsaw)',
                        placeholderStyle: TextStyle(
                          fontSize: 12.5,
                          color: p.textTertiary,
                        ),
                        style: TextStyle(
                          fontSize: 12.5,
                          color: p.textPrimary,
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 9,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: p.controlBg,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: p.border, width: 0.75),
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
                                fontSize: 12.5,
                                color: p.textSecondary,
                              ),
                            ),
                            const Spacer(),
                            MacPushButton(
                              onPressed: _showMonthLocalePicker,
                              child: Text(
                                opts.monthLocale.isEmpty
                                    ? 'Auto'
                                    : opts.monthLocale.toUpperCase(),
                              ),
                            ),
                          ],
                        ),
                      ],

                      const SizedBox(height: 8),
                      // Disclosure toggle for custom pattern editor
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          onTap: () {
                            if (!_editingTemplate &&
                                _patternCtrl.text != opts.templatePattern) {
                              _patternCtrl.text = opts.templatePattern;
                            }
                            setState(
                                () => _editingTemplate = !_editingTemplate);
                          },
                          child: Row(
                            children: [
                              Icon(
                                _editingTemplate
                                    ? CupertinoIcons.chevron_down
                                    : CupertinoIcons.chevron_right,
                                size: 11,
                                color: p.textSecondary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                'Edit template',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: p.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                      if (_editingTemplate) ...[
                        const SizedBox(height: 8),
                        CupertinoTextField(
                          controller: _patternCtrl,
                          focusNode: _patternFocus,
                          onChanged: (v) => rec.updateOptions(
                            templatePattern: v,
                            mainBackupDest: app.destination.text,
                          ),
                          placeholder: '{D} {MMM} {YYYY}',
                          placeholderStyle: TextStyle(
                            fontSize: 11,
                            fontFamily: macMonoFont,
                            color: p.textTertiary,
                          ),
                          style: TextStyle(
                            fontSize: 11,
                            fontFamily: macMonoFont,
                            color: p.textPrimary,
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 5,
                          ),
                          decoration: BoxDecoration(
                            color: p.controlBg,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(color: p.border, width: 0.75),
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
                                            : p.segTrack,
                                        borderRadius: BorderRadius.circular(4),
                                        border: Border.all(
                                          color: tok == '{place}'
                                              ? placeColor.withValues(
                                                  alpha: 0.45,
                                                )
                                              : p.border,
                                          width: 0.75,
                                        ),
                                      ),
                                      child: Text(
                                        tok,
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontFamily: macMonoFont,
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
                              child: MacPushButton(
                                onPressed: _showSaveTemplateDialog,
                                child: const Text('Save template…'),
                              ),
                            ),
                            if (rec.activeTemplate != null &&
                                !rec.activeTemplate!.builtIn) ...[
                              const SizedBox(width: 6),
                              MacPushButton(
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
                  const SizedBox(height: 10),

                  // --- CARD 2: SMART PLACE MATCHING (Photo GPS) ---
                  _MacInspectorCard(
                    children: [
                      _sectionHeader(p, 'PLACE MATCHING'),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Guess place from photos',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          MacSwitch(
                            value: opts.guessPlaceFromPhotos,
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
                                fontSize: 10.5,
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
                                    color: placeColor,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              Text(
                                '${rec.placeMatchDone}/${rec.placeMatchTotal}',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: p.textTertiary,
                                  fontFeatures: tabularFigures,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(999),
                            child: SizedBox(
                              height: 4,
                              child: Stack(
                                children: [
                                  Container(color: p.segTrack),
                                  FractionallySizedBox(
                                    widthFactor: rec.placeMatchTotal <= 0
                                        ? 0
                                        : (rec.placeMatchDone /
                                                rec.placeMatchTotal)
                                            .clamp(0.0, 1.0),
                                    child: Container(color: placeColor),
                                  ),
                                ],
                              ),
                            ),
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
                                    color: rec.placeGuesses.isEmpty
                                        ? p.textTertiary
                                        : placeColor,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              if (app.selected != null)
                                MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    onTap: () => rec.matchPlacesFromPhotos(
                                      app.selected!.serial,
                                      mainBackupDest: app.destination.text,
                                      force: true,
                                    ),
                                    child: Text(
                                      'Rescan',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w500,
                                        color: p.green,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),

                  // --- CARD 3: BACKUP TARGET & ACTION ---
                  _MacInspectorCard(
                    children: [
                      _sectionHeader(p, 'BACKUP TARGET'),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          const MacFolderIcon(width: 14, height: 11.5),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              dest.isEmpty ? 'No destination set' : dest,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                fontFamily: macMonoFont,
                                color: dest.isEmpty ? p.amber : p.textSecondary,
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          MacPushButton(
                            onPressed: _pickDestination,
                            child: const Text('Choose…'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Container(height: 0.75, color: p.border),
                      const SizedBox(height: 8),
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
                          MacSwitch(
                            value: opts.organizeByYearMonth,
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
                            child: Tooltip(
                              message:
                                  'Extract embedded Pixel Recorder transcripts as .txt files',
                              child: Text(
                                'Save .txt transcripts',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                          ),
                          MacSwitch(
                            value: opts.saveTranscriptTxt,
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
                                  fontWeight: FontWeight.w500,
                                  color: p.textPrimary,
                                ),
                              ),
                            ),
                            Text(
                              '${rec.doneCount}/${rec.totalCount}',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: p.green,
                                fontFeatures: tabularFigures,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(999),
                          child: SizedBox(
                            height: 5,
                            child: Stack(
                              children: [
                                Container(color: p.segTrack),
                                FractionallySizedBox(
                                  widthFactor: rec.progress,
                                  child: Container(color: p.green),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 8),
                        MacPushButton(
                          onPressed: rec.cancel,
                          child: const Center(child: Text('Cancel')),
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
                                fontFeatures: tabularFigures,
                              ),
                            ),
                          ),
                        MacPrimaryButton(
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
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _sectionHeader(MacPalette p, String label) => Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.55,
          color: p.textTertiary,
        ),
      );
}

class _MacInspectorCard extends StatelessWidget {
  final List<Widget> children;
  const _MacInspectorCard({required this.children});

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border, width: 0.8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    );
  }
}

/// Renders an export filename with any Photo-GPS guessed `{place}` portion
/// highlighted in a distinct accent color + subtle tinted pill so guesses stand
/// out immediately at a glance.
class _HighlightedFilenameText extends StatelessWidget {
  final String filename;
  final String? guessedPlace;
  final TextStyle baseStyle;
  final Color placeColor;
  final Color placeBg;
  final int maxLines;

  const _HighlightedFilenameText({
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

class _MacTogglePill extends StatelessWidget {
  final String label;
  final bool active;
  final VoidCallback onTap;

  const _MacTogglePill({
    required this.label,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 26,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: active ? p.greenSoft : p.segTrack,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: active ? p.green.withValues(alpha: 0.55) : p.border,
              width: 0.75,
            ),
          ),
          alignment: Alignment.center,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: active ? FontWeight.w600 : FontWeight.w500,
              color: active ? p.green : p.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

class _MacRecordingRow extends StatefulWidget {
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

  const _MacRecordingRow({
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
  State<_MacRecordingRow> createState() => _MacRecordingRowState();
}

class _MacRecordingRowState extends State<_MacRecordingRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final dark = p.isDark;
    final rowBg = widget.selected || widget.focused
        ? p.surfaceSelected
        : (_hovered ? p.surfaceHover : const Color(0x00000000));
    final guess = widget.placeGuess;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onFocus,
        child: Container(
          height: 52,
          margin: const EdgeInsets.only(bottom: 1),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: rowBg,
            borderRadius: BorderRadius.circular(6.5),
            border: widget.focused
                ? Border.all(color: p.green.withValues(alpha: 0.55), width: 1)
                : null,
          ),
          child: Row(
            children: [
              MacCheckbox(
                checked: widget.selected,
                onTap: widget.onToggleCheck,
              ),
              const SizedBox(width: 9),
              Icon(
                CupertinoIcons.mic_fill,
                size: 16,
                color: widget.entry.isPixelRecorder ? p.green : p.textTertiary,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _HighlightedFilenameText(
                      filename: widget.targetName,
                      guessedPlace: guess?.place,
                      baseStyle: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
                      placeColor: widget.placeColor,
                      placeBg: widget.placeBg,
                    ),
                    const SizedBox(height: 2),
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
                              fontSize: 11.5,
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
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: widget.placeBg,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      CupertinoIcons.location_solid,
                                      size: 10.5,
                                      color: widget.placeColor,
                                    ),
                                    const SizedBox(width: 3),
                                    Flexible(
                                      child: Text(
                                        '${guess.place} · ${guess.deltaSummary}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w500,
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
                  child: GestureDetector(
                    onTap: widget.onQuickLook,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      child: Icon(
                        CupertinoIcons.eye,
                        size: 16,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                ),
              SizedBox(
                width: 72,
                child: Text(
                  RecordingNamer.formatDuration(widget.entry.durationMs),
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textSecondary,
                    fontFeatures: tabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 68,
                child: Text(
                  fmtBytes(widget.entry.sizeBytes),
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textTertiary,
                    fontFeatures: tabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 88,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: widget.backedUp
                      ? MacStatusPill(
                          label: 'Backed up',
                          color: dark
                              ? const Color(0xFF7AF2A3)
                              : const Color(0xFF0B5D2C),
                          background: dark
                              ? const Color(0xFF173624)
                              : const Color(0xFFD6F5E3),
                        )
                      : MacStatusPill(
                          label: 'New',
                          color: dark
                              ? const Color(0xFFFCD34D)
                              : const Color(0xFF92400E),
                          background: dark
                              ? const Color(0xFF3A2A0E)
                              : const Color(0xFFFEF3C7),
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
