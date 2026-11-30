import 'package:file_picker/file_picker.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Tooltip;
import 'package:flutter/services.dart';

import '../../app_controller.dart';
import '../../backup_engine.dart' show fmtBytes;
import '../../models.dart';
import '../../os.dart';
import '../../preview_service.dart';
import '../../recordings_engine.dart';
import '../quick_look_dialog.dart';
import 'mac_theme.dart';

/// Native macOS HIG workspace for backing up Pixel / Android voice recordings
/// with clean datetime naming (`2024-07-30 15-46.m4a`), customizable prefix,
/// embedded transcript Quick Look preview, and optional `.txt` export.
class MacRecordingsView extends StatefulWidget {
  final AppController app;
  const MacRecordingsView({super.key, required this.app});

  @override
  State<MacRecordingsView> createState() => _MacRecordingsViewState();
}

class _MacRecordingsViewState extends State<MacRecordingsView> {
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
    final sample = rec.items.isNotEmpty ? rec.items.first : null;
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
                      vertical: 7,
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
                              const SizedBox(height: 1),
                              Text(
                                '$example   ·   ${t.pattern}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: p.textTertiary,
                                  fontFamily: macMonoFont,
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
                          const SizedBox(width: 6),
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
              maxWidth: 460,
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
                          'BUILT-IN PRESETS',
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
                        const SizedBox(height: 8),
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
                    setState(() => _editingTemplate = true);
                  },
                  child: const Text('Customize…'),
                ),
                MacPushButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: const Text('Close'),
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
        final preview = RecordingNamer.previewPattern(
          pat,
          prefix: rec.options.prefix,
          monthLocale: rec.options.monthLocale,
          fallbackLocale: rec.effectiveLocale,
          sample: rec.items.isNotEmpty ? rec.items.first : null,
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
                'Pattern: $pat',
                style: TextStyle(
                  fontSize: 11,
                  fontFamily: macMonoFont,
                  color: p.textSecondary,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                'Preview: $preview',
                style: TextStyle(
                  fontSize: 11,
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
    final p = MacPalette.of(context);
    final rec = app.recordings;
    final opts = rec.options;
    final visible = rec.filteredItems;
    final targets = rec.targetRelPaths;
    final totalBytes = rec.items.fold<int>(0, (s, e) => s + e.sizeBytes);
    final unbackedCount =
        rec.items.where((e) => rec.backedUpMap[e.devicePath] != true).length;
    final dest = rec.effectiveDestination(app.destination.text);
    final countToBackup = rec.selectedPaths.isNotEmpty
        ? rec.selectedPaths.length
        : unbackedCount;
    final canBackup =
        app.selected != null && dest.isNotEmpty && countToBackup > 0 && !rec.busy;
    final allVisibleSelected = visible.isNotEmpty &&
        visible.every((e) => rec.selectedPaths.contains(e.devicePath));

    return Focus(
      focusNode: _focusNode,
      onKeyEvent: _handleKey,
      child: Container(
        color: p.windowBg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Header
            Container(
              padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
              decoration: BoxDecoration(
                color: p.toolbarBg,
                border: Border(bottom: BorderSide(color: p.border, width: 1)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Recordings',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: p.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${rec.items.length} recordings · ${fmtBytes(totalBytes)}'
                          '${unbackedCount > 0 ? ' · $unbackedCount not backed up' : ' · all backed up'}',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: p.textSecondary,
                            fontFeatures: tabularFigures,
                          ),
                        ),
                      ],
                    ),
                  ),
                  MacPushButton(
                    onPressed: app.selected != null && !rec.busy
                        ? () => rec.discover(
                              app.selected!.serial,
                              mainBackupDest: app.destination.text,
                            )
                        : null,
                    child: const Text('Refresh'),
                  ),
                  const SizedBox(width: 8),
                  if (rec.backingUp)
                    MacPushButton(
                      onPressed: rec.cancel,
                      child: const Text('Cancel'),
                    )
                  else
                    MacPrimaryButton(
                      expand: false,
                      height: 28,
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
              ),
            ),

            // Naming + template + destination controls
            Container(
              padding: const EdgeInsets.fromLTRB(18, 10, 18, 10),
              decoration: BoxDecoration(
                color: p.inspectorBg,
                border: Border(bottom: BorderSide(color: p.border, width: 0.75)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'Template:',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: p.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                          MacPushButton(
                            onPressed: _showTemplatePicker,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                ConstrainedBox(
                                  constraints:
                                      const BoxConstraints(maxWidth: 210),
                                  child: Text(
                                    () {
                                      final active = rec.activeTemplate;
                                      final sample =
                                          RecordingNamer.previewPattern(
                                        opts.templatePattern,
                                        prefix: '',
                                        monthLocale: opts.monthLocale,
                                        fallbackLocale: rec.effectiveLocale,
                                        sample: rec.items.isNotEmpty
                                            ? rec.items.first
                                            : null,
                                      );
                                      final label = active?.name ?? 'Custom';
                                      return '$label ($sample)';
                                    }(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                const SizedBox(width: 5),
                                Icon(
                                  CupertinoIcons.chevron_up_chevron_down,
                                  size: 10.5,
                                  color: p.textSecondary,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      _MacTogglePill(
                        label: _editingTemplate ? 'Hide editor' : 'Edit template',
                        active: _editingTemplate,
                        onTap: () {
                          if (!_editingTemplate &&
                              _patternCtrl.text != opts.templatePattern) {
                            _patternCtrl.text = opts.templatePattern;
                          }
                          setState(() => _editingTemplate = !_editingTemplate);
                        },
                      ),
                      if (opts.templatePattern.contains('{MMM}') ||
                          opts.templatePattern.contains('{MMMM}'))
                        Tooltip(
                          message: 'Language for month names ({MMM} / {MMMM})',
                          child: MacPushButton(
                            onPressed: _showMonthLocalePicker,
                            child: Text(
                              opts.monthLocale.isEmpty
                                  ? 'Month: Auto'
                                  : 'Month: ${opts.monthLocale.toUpperCase()}',
                            ),
                          ),
                        ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'Prefix:',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: p.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                          SizedBox(
                            width: 155,
                            child: CupertinoTextField(
                              controller: _prefixCtrl,
                              onChanged: (v) => rec.updateOptions(
                                prefix: v,
                                mainBackupDest: app.destination.text,
                              ),
                              placeholder: 'Optional (e.g. Warsaw)',
                              placeholderStyle: TextStyle(
                                fontSize: 11.5,
                                color: p.textTertiary,
                              ),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: p.textPrimary,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: p.controlBg,
                                borderRadius: BorderRadius.circular(6),
                                border:
                                    Border.all(color: p.border, width: 0.75),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  if (_editingTemplate) ...[
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: p.windowBg,
                        borderRadius: BorderRadius.circular(7),
                        border: Border.all(color: p.border, width: 0.75),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: CupertinoTextField(
                                  controller: _patternCtrl,
                                  onChanged: (v) => rec.updateOptions(
                                    templatePattern: v,
                                    mainBackupDest: app.destination.text,
                                  ),
                                  placeholder: '{D} {MMM} {YYYY} {HH}-{mm}',
                                  placeholderStyle: TextStyle(
                                    fontSize: 11.5,
                                    fontFamily: macMonoFont,
                                    color: p.textTertiary,
                                  ),
                                  style: TextStyle(
                                    fontSize: 11.5,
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
                                    border:
                                        Border.all(color: p.border, width: 0.75),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              MacPushButton(
                                onPressed: _showSaveTemplateDialog,
                                child: const Text('Save template…'),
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
                          const SizedBox(height: 7),
                          Wrap(
                            spacing: 5,
                            runSpacing: 5,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                'Insert:',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  color: p.textTertiary,
                                ),
                              ),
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
                                          horizontal: 6,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: p.segTrack,
                                          borderRadius:
                                              BorderRadius.circular(4),
                                          border: Border.all(
                                            color: p.border,
                                            width: 0.75,
                                          ),
                                        ),
                                        child: Text(
                                          tok,
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontFamily: macMonoFont,
                                            color: p.textPrimary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Icon(
                        CupertinoIcons.folder,
                        size: 13,
                        color: p.textTertiary,
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          dest.isEmpty ? 'No backup destination set' : dest,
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
                      const SizedBox(width: 10),
                      _MacTogglePill(
                        label: 'YYYY/MM folders',
                        active: opts.organizeByYearMonth,
                        onTap: () => rec.updateOptions(
                          organizeByYearMonth: !opts.organizeByYearMonth,
                          mainBackupDest: app.destination.text,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message:
                            'Extract embedded Pixel Recorder transcripts as .txt files alongside .m4a',
                        child: _MacTogglePill(
                          label: 'Save .txt transcripts',
                          active: opts.saveTranscriptTxt,
                          onTap: () => rec.updateOptions(
                            saveTranscriptTxt: !opts.saveTranscriptTxt,
                            mainBackupDest: app.destination.text,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),

            // Progress bar while backing up
            if (rec.backingUp)
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                decoration: BoxDecoration(
                  color: p.greenSoft,
                  border:
                      Border(bottom: BorderSide(color: p.border, width: 0.75)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            rec.statusText,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w500,
                              color: p.textPrimary,
                            ),
                          ),
                        ),
                        Text(
                          '${rec.doneCount} / ${rec.totalCount}',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: p.green,
                            fontFeatures: tabularFigures,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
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
                  ],
                ),
              ),

            // Search & filter bar
            Container(
              height: 36,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                border:
                    Border(bottom: BorderSide(color: p.border, width: 0.75)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: CupertinoTextField(
                      controller: _searchCtrl,
                      onChanged: (v) {
                        rec.searchQuery = v;
                        setState(() {});
                      },
                      placeholder: 'Filter recordings by date or name…',
                      placeholderStyle: TextStyle(
                        fontSize: 11.5,
                        color: p.textTertiary,
                      ),
                      style: TextStyle(fontSize: 11.5, color: p.textPrimary),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      prefix: Padding(
                        padding: const EdgeInsets.only(left: 7),
                        child: Icon(
                          CupertinoIcons.search,
                          size: 12.5,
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
                                padding: const EdgeInsets.only(right: 6),
                                child: Icon(
                                  CupertinoIcons.clear_thick_circled,
                                  size: 13,
                                  color: p.textTertiary,
                                ),
                              ),
                            ),
                      decoration: BoxDecoration(
                        color: p.controlBg,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: p.border, width: 0.75),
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
                  const SizedBox(width: 10),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: rec.selectAllVisible,
                      child: Text(
                        allVisibleSelected ? 'Deselect all' : 'Select all',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w500,
                          color: p.green,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Column headers
            Container(
              height: 26,
              padding: const EdgeInsets.symmetric(horizontal: 14),
              decoration: BoxDecoration(
                color: p.toolbarBg,
                border:
                    Border(bottom: BorderSide(color: p.border, width: 0.75)),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      'Export Filename  (original name below)',
                      style: TextStyle(
                        fontSize: 10.5,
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
                        fontSize: 10.5,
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
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: p.textTertiary,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 96,
                    child: Text(
                      'Backup',
                      style: TextStyle(
                        fontSize: 10.5,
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
                        style: TextStyle(fontSize: 12.5, color: p.textSecondary),
                      ),
                    )
                  : CupertinoScrollbar(
                      controller: _scroll,
                      thumbVisibility: true,
                      child: ListView.builder(
                        controller: _scroll,
                        padding: const EdgeInsets.all(6),
                        itemCount: visible.length,
                        itemBuilder: (ctx, i) {
                          final e = visible[i];
                          final targetName =
                              targets[e.devicePath] ?? e.originalName;
                          final backedUp = rec.backedUpMap[e.devicePath] == true;
                          return _MacRecordingRow(
                            entry: e,
                            targetName: targetName,
                            backedUp: backedUp,
                            selected: rec.selectedPaths.contains(e.devicePath),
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
            ),

            // Footer hint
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
                      'Press Space or double-click any recording for Quick Look audio + embedded transcript',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: p.textTertiary),
                    ),
                  ),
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
          height: 24,
          padding: const EdgeInsets.symmetric(horizontal: 9),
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
              fontSize: 11,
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
  final bool backedUp;
  final bool selected;
  final bool focused;
  final VoidCallback onToggleCheck;
  final VoidCallback onFocus;
  final VoidCallback onQuickLook;

  const _MacRecordingRow({
    required this.entry,
    required this.targetName,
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

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onFocus,
        onDoubleTap: widget.onQuickLook,
        child: Container(
          height: 42,
          margin: const EdgeInsets.only(bottom: 1),
          padding: const EdgeInsets.symmetric(horizontal: 8),
          decoration: BoxDecoration(
            color: rowBg,
            borderRadius: BorderRadius.circular(6),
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
              const SizedBox(width: 8),
              Icon(
                CupertinoIcons.mic_fill,
                size: 14,
                color: widget.entry.isPixelRecorder ? p.green : p.textSecondary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      widget.targetName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: p.textPrimary,
                      ),
                    ),
                    Text(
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
                  ],
                ),
              ),
              if (_hovered || widget.focused) ...[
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
                        size: 14,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                ),
              ],
              SizedBox(
                width: 72,
                child: Text(
                  RecordingNamer.formatDuration(widget.entry.durationMs),
                  style: TextStyle(
                    fontSize: 11.5,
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
                    fontSize: 11.5,
                    color: p.textTertiary,
                    fontFeatures: tabularFigures,
                  ),
                ),
              ),
              SizedBox(
                width: 96,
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
                          borderColor: dark
                              ? const Color(0xFF285E3D)
                              : const Color(0xFFA3E4BF),
                        )
                      : MacStatusPill(
                          label: 'Not backed up',
                          color: dark
                              ? const Color(0xFFC2C8D1)
                              : const Color(0xFF3F4854),
                          background: dark
                              ? const Color(0xFF2E323A)
                              : const Color(0xFFE8ECF1),
                          borderColor: dark
                              ? const Color(0xFF424854)
                              : const Color(0xFFD0D7E0),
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
