import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';

import '../app_controller.dart';
import '../backup_engine.dart' show fmtBytes;
import '../models.dart';
import '../preview_service.dart';
import '../recordings_engine.dart';
import 'quick_look_dialog.dart';
import 'win_theme.dart';

/// Windows 11 Hybrid Fluent workspace for backing up Pixel / Android voice
/// recordings with clean datetime naming (`2024-07-30 15-46.m4a`), customizable
/// prefix, Quick Look embedded transcript preview, and optional `.txt` export.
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
  final _searchCtrl = TextEditingController();
  String? _focusedPath;

  @override
  void dispose() {
    _scroll.dispose();
    _focusNode.dispose();
    _prefixCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _openQuickLook(RecordingEntry target, List<RecordingEntry> list) {
    final targets = app.recordings.targetRelPaths;
    final idx = list.indexWhere((e) => e.devicePath == target.devicePath);
    final items = [
      for (final e in list)
        PreviewItem(
          name: targets[e.devicePath] ?? e.originalName,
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
        ),
    ];
    showQuickLookDialog(
      context,
      app: app,
      items: items,
      initialIndex: idx < 0 ? 0 : idx,
      macStyle: false,
    );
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
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: WinBentoCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header
              Container(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: p.borderSoft)),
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
                              fontFeatures: winTabularFigures,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Button(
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
                      Button(
                        onPressed: rec.cancel,
                        child: const Text('Cancel'),
                      )
                    else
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
                ),
              ),

              // Naming + destination controls
              Container(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 10),
                decoration: BoxDecoration(
                  color: p.cardSubBg,
                  border: Border(bottom: BorderSide(color: p.borderSoft)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Prefix:',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            SizedBox(
                              width: 175,
                              height: 28,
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
                          ],
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'Format:',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: p.textSecondary,
                              ),
                            ),
                            const SizedBox(width: 8),
                            SizedBox(
                              width: 215,
                              child: ComboBox<RecordingNameMode>(
                                value: opts.mode,
                                isExpanded: true,
                                items: [
                                  for (final m in RecordingNameMode.values)
                                    ComboBoxItem(value: m, child: Text(m.label)),
                                ],
                                onChanged: (m) {
                                  if (m != null) {
                                    rec.updateOptions(
                                      mode: m,
                                      mainBackupDest: app.destination.text,
                                    );
                                  }
                                },
                              ),
                            ),
                          ],
                        ),
                        Checkbox(
                          checked: opts.organizeByYearMonth,
                          onChanged: (v) => rec.updateOptions(
                            organizeByYearMonth: v ?? false,
                            mainBackupDest: app.destination.text,
                          ),
                          content: const Text('YYYY/MM folders'),
                        ),
                        Checkbox(
                          checked: opts.saveTranscriptTxt,
                          onChanged: (v) => rec.updateOptions(
                            saveTranscriptTxt: v ?? true,
                            mainBackupDest: app.destination.text,
                          ),
                          content: const Text('Save .txt transcripts'),
                        ),
                      ],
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
                            dest.isEmpty ? 'No backup destination set' : dest,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFamily: winMonoFont,
                              color: dest.isEmpty ? p.warnFg : p.textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Button(
                          onPressed: _pickDestination,
                          child: const Text('Browse…'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              if (rec.backingUp)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  color: p.accentSoft,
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
                                fontWeight: FontWeight.w600,
                                color: p.textPrimary,
                              ),
                            ),
                          ),
                          Text(
                            '${rec.doneCount} / ${rec.totalCount}',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.accentSoftFg,
                              fontFeatures: winTabularFigures,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      ProgressBar(value: rec.progress * 100),
                    ],
                  ),
                ),

              // Search & filter bar
              Container(
                height: 38,
                padding: const EdgeInsets.symmetric(horizontal: 14),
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
                          placeholder: 'Filter recordings by date or name…',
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
                          padding: const EdgeInsets.symmetric(horizontal: 10),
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
                    const SizedBox(width: 8),
                    HyperlinkButton(
                      onPressed: rec.selectAllVisible,
                      child: Text(
                        allVisibleSelected ? 'Deselect all' : 'Select all',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: p.accentSoftFg,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Column header
              Container(
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  color: p.cardSubBg,
                  border: Border(bottom: BorderSide(color: p.borderSoft)),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Export Filename (original name below)',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: p.textSecondary,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 78,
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
                      width: 72,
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
                      width: 114,
                      child: Text(
                        'Backup Status',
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
                          final backedUp = rec.backedUpMap[e.devicePath] == true;
                          return _WinRecordingRow(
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
                        'Press Space or double-click any recording for Quick Look + embedded transcript',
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
    );
  }
}

class _WinRecordingRow extends StatefulWidget {
  final RecordingEntry entry;
  final String targetName;
  final bool backedUp;
  final bool selected;
  final bool focused;
  final VoidCallback onToggleCheck;
  final VoidCallback onFocus;
  final VoidCallback onQuickLook;

  const _WinRecordingRow({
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

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onFocus,
        onDoubleTap: widget.onQuickLook,
        child: Container(
          height: 44,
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
                size: 14,
                color: widget.entry.isPixelRecorder ? p.accent : p.textSecondary,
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
                      style: TextStyle(fontSize: 10.5, color: p.textTertiary),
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
                width: 78,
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
                width: 72,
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
                width: 114,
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
