import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Tooltip;
import 'package:flutter/services.dart';

import '../../../l10n/app_localizations.dart';
import '../../app_controller.dart';
import '../../backup_engine.dart' show fmtBytes;
import '../../models.dart';
import '../../preview_service.dart';
import '../../tree_filter.dart';
import '../quick_look_dialog.dart';
import '../win_theme.dart' show formatShortModified;
import 'mac_dialogs.dart';
import 'mac_theme.dart';

/// Proposal A center pane: macOS Outline View of `/sdcard` with checkboxes,
/// aqua-blue folder icons, Select All header, Finder drop target for restore,
/// and subtle footer strip.
class MacTreePane extends StatefulWidget {
  final AppController app;
  const MacTreePane({super.key, required this.app});

  @override
  State<MacTreePane> createState() => _MacTreePaneState();
}

class _MacTreeItem {
  final RemoteEntry? entry;
  final String parentPath;
  final int depth;
  final bool isLoading;

  const _MacTreeItem.entry({
    required RemoteEntry this.entry,
    required this.parentPath,
    required this.depth,
  }) : isLoading = false;

  const _MacTreeItem.loading({
    required this.parentPath,
    required this.depth,
  })  : entry = null,
        isLoading = true;
}

class _MacTreePaneState extends State<MacTreePane> {
  static const double _rowExtent = 35.0;

  AppController get app => widget.app;
  final _scroll = ScrollController();
  final _treeFocus = FocusNode();
  final _searchFocus = FocusNode();
  final _searchController = TextEditingController();
  bool _dragging = false;
  bool _onlyUnbackedUp = false;
  String? _focusedPath;
  String? _lastTapPath;
  DateTime? _lastTapAt;
  List<_MacTreeItem> _visibleItems = const [];

  TreeFilter get _filter => TreeFilter(
        query: _searchController.text,
        onlyUnbackedUp: _onlyUnbackedUp,
      );

  @override
  void dispose() {
    _scroll.dispose();
    _treeFocus.dispose();
    _searchFocus.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _openQuickLook(RemoteEntry target, String parentPath) {
    final siblings = (app.children[parentPath] ?? const <RemoteEntry>[])
        .where((e) => !e.isDir)
        .toList();
    if (siblings.isEmpty) return;
    final idx = siblings.indexWhere((e) => e.path == target.path);
    final items = [
      for (final e in siblings)
        PreviewItem(
          name: e.name,
          devicePath: e.path,
          size: e.size,
          modified: e.modified,
          backupStatus:
              app.entryBackupStatus[e.path] ?? EntryBackupStatus.unknown,
          isChecked: () => app.isSelected(e.path),
          onToggleChecked: () => app.toggleChecked(e),
          checkLabel: 'Include in backup',
        ),
    ];
    showQuickLookDialog(
      context,
      app: app,
      items: items,
      initialIndex: idx < 0 ? 0 : idx,
      macStyle: true,
    );
  }

  void _scrollToIndex(int index) {
    if (!_scroll.hasClients) return;
    final top = index * _rowExtent + 6.0;
    final bottom = top + _rowExtent;
    final pos = _scroll.position;
    final viewTop = pos.pixels;
    final viewBottom = viewTop + pos.viewportDimension;
    if (top < viewTop) {
      _scroll.jumpTo((top - 6.0).clamp(0.0, pos.maxScrollExtent));
    } else if (bottom > viewBottom) {
      _scroll.jumpTo(
        (bottom - pos.viewportDimension + 6.0).clamp(0.0, pos.maxScrollExtent),
      );
    }
  }

  void _handleRowTap(RemoteEntry e, String parentPath, {required bool canExpand}) {
    final now = DateTime.now();
    final isDouble = _lastTapPath == e.path &&
        _lastTapAt != null &&
        now.difference(_lastTapAt!).inMilliseconds <= 350;
    _lastTapPath = e.path;
    _lastTapAt = now;

    setState(() => _focusedPath = e.path);
    _treeFocus.requestFocus();

    if (e.isDir) {
      if (canExpand) {
        final open = app.expanded.contains(e.path);
        if (open) {
          app.collapse(e.path);
        } else {
          app.expand(e.path);
        }
      }
    } else if (isDouble) {
      _lastTapPath = null;
      _openQuickLook(e, parentPath);
    }
  }

  KeyEventResult _handleKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    // Never hijack typing/arrows while the search field has focus.
    if (_searchFocus.hasFocus) return KeyEventResult.ignored;

    final key = event.logicalKey;
    final items = _visibleItems;
    if (items.isEmpty) return KeyEventResult.ignored;

    int focusedIdx = _focusedPath == null
        ? -1
        : items.indexWhere((it) => it.entry?.path == _focusedPath);

    if (key == LogicalKeyboardKey.arrowDown) {
      var next = focusedIdx + 1;
      while (next < items.length && items[next].entry == null) {
        next++;
      }
      if (next < items.length) {
        setState(() => _focusedPath = items[next].entry!.path);
        _scrollToIndex(next);
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowUp) {
      var prev = focusedIdx < 0 ? items.length - 1 : focusedIdx - 1;
      while (prev >= 0 && items[prev].entry == null) {
        prev--;
      }
      if (prev >= 0) {
        setState(() => _focusedPath = items[prev].entry!.path);
        _scrollToIndex(prev);
      }
      return KeyEventResult.handled;
    }

    if (focusedIdx < 0 || items[focusedIdx].entry == null) {
      return KeyEventResult.ignored;
    }
    final cur = items[focusedIdx];
    final e = cur.entry!;

    if (key == LogicalKeyboardKey.arrowRight) {
      if (e.isDir && !app.isKnownEmpty(e.path)) {
        if (!app.expanded.contains(e.path)) {
          app.expand(e.path);
        } else if (focusedIdx + 1 < items.length &&
            items[focusedIdx + 1].entry != null &&
            items[focusedIdx + 1].parentPath == e.path) {
          setState(() => _focusedPath = items[focusedIdx + 1].entry!.path);
          _scrollToIndex(focusedIdx + 1);
        }
      }
      return KeyEventResult.handled;
    }

    if (key == LogicalKeyboardKey.arrowLeft) {
      if (e.isDir && app.expanded.contains(e.path)) {
        app.collapse(e.path);
      } else {
        final parentIdx =
            items.indexWhere((it) => it.entry?.path == cur.parentPath);
        if (parentIdx >= 0) {
          setState(() => _focusedPath = items[parentIdx].entry!.path);
          _scrollToIndex(parentIdx);
        }
      }
      return KeyEventResult.handled;
    }

    if (event is KeyDownEvent && key == LogicalKeyboardKey.space) {
      if (!e.isDir) {
        _openQuickLook(e, cur.parentPath);
      } else if (!app.isKnownEmpty(e.path)) {
        if (app.expanded.contains(e.path)) {
          app.collapse(e.path);
        } else {
          app.expand(e.path);
        }
      }
      return KeyEventResult.handled;
    }

    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      if (e.isDir && !app.isKnownEmpty(e.path)) {
        if (app.expanded.contains(e.path)) {
          app.collapse(e.path);
        } else {
          app.expand(e.path);
        }
      } else if (!e.isDir) {
        _openQuickLook(e, cur.parentPath);
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final l = AppLocalizations.of(context);

    if (app.adbMissing || app.adbDownloadProgress != null) {
      return _AdbBootstrapView(app: app);
    }

    if (app.selected == null) {
      return _DisconnectedView(
        onPairWireless: () => showMacWifiDialog(context, app),
      );
    }

    final rootItems = app.children[app.activeRootPath]?.length ?? 0;

    return Focus(
      focusNode: _treeFocus,
      onKeyEvent: _handleKey,
      child: DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (detail) {
          setState(() => _dragging = false);
          final paths = [for (final f in detail.files) f.path];
          if (paths.isNotEmpty) showMacRestoreDialog(context, app, paths);
        },
        child: LayoutBuilder(
        builder: (context, constraints) {
          final showModified = constraints.maxWidth >= 430;
          final showStatus = constraints.maxWidth >= 340;
          final filter = _filter;
          final items = <_MacTreeItem>[];
          _collectVisibleItems(
            app.activeRootPath,
            0,
            items,
            filter: filter,
          );
          _visibleItems = items;
          final isLoadingRoot = app.loading.contains(app.activeRootPath);
          return Container(
            color: _dragging ? p.greenSoft : p.windowBg,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Subheader bar: Device Folders (or active volume) | Select All
                Container(
                  height: 40,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    border:
                        Border(bottom: BorderSide(color: p.border, width: 1)),
                  ),
                  child: Row(
                    children: [
                      Text(
                        app.hasExternalStorage
                            ? app.activeVolume.label
                            : 'Device Folders',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: p.textPrimary,
                        ),
                      ),
                      const Spacer(),
                      if (app.canSelectAll)
                        Tooltip(
                          message: app.allSelected
                              ? l.deselectAllTooltip
                              : l.selectAllTooltip,
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              onTap: app.toggleAll,
                              child: Text(
                                app.allSelected ? l.deselectAll : l.selectAll,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w500,
                                  color: p.green,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                // Search & status filter strip
                Container(
                  height: 38,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: p.windowBg,
                    border: Border(
                      bottom: BorderSide(color: p.border, width: 0.75),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: CupertinoTextField(
                          controller: _searchController,
                          focusNode: _searchFocus,
                          onChanged: (_) => setState(() {}),
                          placeholder: 'Filter files or folders…',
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
                            vertical: 5,
                          ),
                          prefix: Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: Icon(
                              CupertinoIcons.search,
                              size: 14,
                              color: p.textTertiary,
                            ),
                          ),
                          suffix: _searchController.text.isEmpty
                              ? null
                              : GestureDetector(
                                  onTap: () {
                                    _searchController.clear();
                                    setState(() {});
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.only(right: 7),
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
                            border: Border.all(color: p.border, width: 0.75),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Tooltip(
                        message:
                            'Show only items not yet backed up, modified, or partial',
                        child: MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            onTap: () => setState(
                              () => _onlyUnbackedUp = !_onlyUnbackedUp,
                            ),
                            child: Container(
                              height: 26,
                              padding:
                                  const EdgeInsets.symmetric(horizontal: 10),
                              decoration: BoxDecoration(
                                color: _onlyUnbackedUp
                                    ? p.greenSoft
                                    : p.segTrack,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: _onlyUnbackedUp
                                      ? p.green.withValues(alpha: 0.55)
                                      : p.border,
                                  width: 0.75,
                                ),
                              ),
                              alignment: Alignment.center,
                              child: Text(
                                'Not backed up',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: _onlyUnbackedUp
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: _onlyUnbackedUp
                                      ? p.green
                                      : p.textSecondary,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // Column header row: Name | Last Modified | Backup Status
                if (showStatus)
                  Container(
                    height: 30,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: p.toolbarBg,
                      border: Border(
                        bottom: BorderSide(color: p.border, width: 0.75),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Name',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                        if (showModified)
                          SizedBox(
                            width: 92,
                            child: Text(
                              'Modified',
                              style: TextStyle(
                                fontSize: 11.5,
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
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: p.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: filter.isActive && items.isEmpty && !isLoadingRoot
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                CupertinoIcons.search,
                                size: 22,
                                color: p.textTertiary,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'No matching files or folders',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: p.textSecondary,
                                ),
                              ),
                              const SizedBox(height: 8),
                              MacPushButton(
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() => _onlyUnbackedUp = false);
                                },
                                child: const Text('Clear filter'),
                              ),
                            ],
                          ),
                        )
                      : CupertinoScrollbar(
                          controller: _scroll,
                          thumbVisibility: true,
                          child: ListView.builder(
                            controller: _scroll,
                            padding: const EdgeInsets.all(6),
                            itemExtent: _rowExtent,
                            itemCount: items.length,
                            itemBuilder: (ctx, i) {
                              final item = items[i];
                              if (item.isLoading) {
                                return Padding(
                                  padding: EdgeInsets.only(
                                    left: 14.0 + item.depth * 20.0,
                                  ),
                                  child: Row(
                                    children: [
                                      const CupertinoActivityIndicator(
                                        radius: 7,
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        AppLocalizations.of(ctx)
                                            .loadingEllipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          color: p.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              }
                              final e = item.entry!;
                              final canExpand =
                                  e.isDir && !app.isKnownEmpty(e.path);
                              return _MacTreeRow(
                                app: app,
                                entry: e,
                                depth: item.depth,
                                showModified: showModified,
                                showStatus: showStatus,
                                focused: _focusedPath == e.path,
                                onTapRow: () => _handleRowTap(
                                  e,
                                  item.parentPath,
                                  canExpand: canExpand,
                                ),
                                onQuickLook: !e.isDir
                                    ? () => _openQuickLook(e, item.parentPath)
                                    : null,
                              );
                            },
                          ),
                        ),
                ),
                // Bottom drop-zone & item count strip
                Container(
                  height: 32,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  decoration: BoxDecoration(
                    color: p.toolbarBg,
                    border:
                        Border(top: BorderSide(color: p.border, width: 1)),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          _dragging
                              ? 'Release to push files to phone…'
                              : 'Drop files from Finder here to push to phone',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: _dragging
                                ? FontWeight.w600
                                : FontWeight.w400,
                            color: _dragging ? p.green : p.textTertiary,
                          ),
                        ),
                      ),
                      if (filter.isActive) ...[
                        const SizedBox(width: 8),
                        Text(
                          '${items.length} matching',
                          style: TextStyle(
                            fontSize: 12,
                            color: p.green,
                            fontFeatures: tabularFigures,
                          ),
                        ),
                      ] else if (rootItems > 0) ...[
                        const SizedBox(width: 8),
                        Text(
                          '$rootItems items',
                          style: TextStyle(
                            fontSize: 12,
                            color: p.textTertiary,
                            fontFeatures: tabularFigures,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
      ),
    );
  }

  void _collectVisibleItems(
    String path,
    int depth,
    List<_MacTreeItem> out, {
    required TreeFilter filter,
    bool ancestorMatchedQuery = false,
  }) {
    if (!app.expanded.contains(path)) return;
    if (app.loading.contains(path)) {
      out.add(_MacTreeItem.loading(parentPath: path, depth: depth));
      return;
    }
    for (final e in app.children[path] ?? const <RemoteEntry>[]) {
      if (!filter.matches(
        e,
        statuses: app.entryBackupStatus,
        children: app.children,
        ancestorMatchedQuery: ancestorMatchedQuery,
      )) {
        continue;
      }
      out.add(_MacTreeItem.entry(entry: e, parentPath: path, depth: depth));
      if (e.isDir) {
        _collectVisibleItems(
          e.path,
          depth + 1,
          out,
          filter: filter,
          ancestorMatchedQuery:
              ancestorMatchedQuery || filter.nameMatchesQuery(e),
        );
      }
    }
  }
}

class _MacTreeRow extends StatefulWidget {
  final AppController app;
  final RemoteEntry entry;
  final int depth;
  final bool showModified;
  final bool showStatus;
  final bool focused;
  final VoidCallback onTapRow;
  final VoidCallback? onQuickLook;

  const _MacTreeRow({
    required this.app,
    required this.entry,
    required this.depth,
    required this.showModified,
    required this.showStatus,
    this.focused = false,
    required this.onTapRow,
    this.onQuickLook,
  });

  @override
  State<_MacTreeRow> createState() => _MacTreeRowState();
}

class _MacTreeRowState extends State<_MacTreeRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final e = widget.entry;
    final open = widget.app.expanded.contains(e.path);
    final knownEmpty = e.isDir && widget.app.isKnownEmpty(e.path);
    final selected = widget.app.isSelected(e.path);
    final explicitlyChecked = widget.app.checked.contains(e.path);
    final canExpand = e.isDir && !knownEmpty;
    final status = knownEmpty
        ? EntryBackupStatus.unknown
        : (widget.app.entryBackupStatus[e.path] ?? EntryBackupStatus.unknown);

    final rowBg = explicitlyChecked || widget.focused
        ? p.surfaceSelected
        : (_hovered ? p.surfaceHover : const Color(0x00000000));

    return MouseRegion(
      cursor: (canExpand || !e.isDir)
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTapRow,
        child: Container(
          height: 34,
          margin: const EdgeInsets.only(bottom: 1),
          padding: EdgeInsets.only(
            left: 8.0 + widget.depth * 20.0,
            right: 8,
          ),
          decoration: BoxDecoration(
            color: rowBg,
            borderRadius: BorderRadius.circular(6.5),
            border: widget.focused
                ? Border.all(
                    color: p.green.withValues(alpha: 0.55),
                    width: 1,
                  )
                : null,
          ),
          child: Row(
            children: [
              SizedBox(
                width: 16,
                child: canExpand
                    ? Icon(
                        open
                            ? CupertinoIcons.chevron_down
                            : CupertinoIcons.chevron_right,
                        size: 12.5,
                        color: p.textTertiary,
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              MacCheckbox(
                checked: selected,
                onTap: () => widget.app.toggleChecked(e),
              ),
              const SizedBox(width: 9),
              if (e.isDir)
                MacFolderIcon(dimmed: knownEmpty)
              else
                SizedBox(
                  width: 18,
                  child: Icon(
                    iconForPreviewKind(
                      PreviewService.classifyKind(e.name),
                      mac: true,
                    ),
                    size: 16,
                    color: p.textSecondary,
                  ),
                ),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  e.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    color: knownEmpty ? p.textTertiary : p.textPrimary,
                  ),
                ),
              ),
              if (!e.isDir && widget.onQuickLook != null && (_hovered || widget.focused)) ...[
                const SizedBox(width: 4),
                Tooltip(
                  message: 'Quick Look (Space)',
                  child: GestureDetector(
                    onTap: widget.onQuickLook,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      child: Icon(
                        CupertinoIcons.eye,
                        size: 15,
                        color: p.textSecondary,
                      ),
                    ),
                  ),
                ),
              ],
              if (!e.isDir) ...[
                const SizedBox(width: 8),
                Text(
                  fmtBytes(e.size),
                  style: TextStyle(
                    fontSize: 12,
                    color: p.textTertiary,
                    fontFeatures: tabularFigures,
                  ),
                ),
              ],
              if (widget.showModified) ...[
                const SizedBox(width: 8),
                SizedBox(
                  width: 92,
                  child: Text(
                    knownEmpty ? 'Empty' : formatShortModified(e.modified),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: knownEmpty ? p.textTertiary : p.textSecondary,
                      fontFeatures: tabularFigures,
                    ),
                  ),
                ),
              ],
              if (widget.showStatus)
                SizedBox(
                  width: 96,
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: _MacBackupStatusPill(status: status),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MacBackupStatusPill extends StatelessWidget {
  final EntryBackupStatus status;
  const _MacBackupStatusPill({required this.status});

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final dark = p.isDark;
    return switch (status) {
      EntryBackupStatus.backedUp => MacStatusPill(
          label: 'Backed up',
          color: dark ? const Color(0xFF7AF2A3) : const Color(0xFF0B5D2C),
          background: dark ? const Color(0xFF173624) : const Color(0xFFD6F5E3),
          borderColor: dark ? const Color(0xFF285E3D) : const Color(0xFFA3E4BF),
        ),
      EntryBackupStatus.modified => MacStatusPill(
          label: 'Modified',
          color: dark ? const Color(0xFFFFCA62) : const Color(0xFF8A4300),
          background: dark ? const Color(0xFF3A2A12) : const Color(0xFFFEECC8),
          borderColor: dark ? const Color(0xFF6B4D1E) : const Color(0xFFF6CE83),
        ),
      EntryBackupStatus.partial => MacStatusPill(
          label: 'Partial',
          color: dark ? const Color(0xFF99D1FF) : const Color(0xFF0D478A),
          background: dark ? const Color(0xFF1B334D) : const Color(0xFFD8EAFC),
          borderColor: dark ? const Color(0xFF2F567D) : const Color(0xFFA6CDF5),
        ),
      EntryBackupStatus.notBackedUp => MacStatusPill(
          label: 'Not backed up',
          color: dark ? const Color(0xFFC2C8D1) : const Color(0xFF3F4854),
          background: dark ? const Color(0xFF2E323A) : const Color(0xFFE8ECF1),
          borderColor: dark ? const Color(0xFF424854) : const Color(0xFFD0D7E0),
        ),
      EntryBackupStatus.checking => const Padding(
          padding: EdgeInsets.only(left: 4),
          child: CupertinoActivityIndicator(radius: 5.5),
        ),
      EntryBackupStatus.unknown => Text(
          '—',
          style: TextStyle(fontSize: 11, color: p.textTertiary),
        ),
    };
  }
}

class _DisconnectedView extends StatelessWidget {
  final VoidCallback onPairWireless;
  const _DisconnectedView({required this.onPairWireless});

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final l = AppLocalizations.of(context);
    return Container(
      color: p.windowBg,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 280),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 48,
              height: 48,
              decoration: BoxDecoration(
                color: p.segTrack,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(
                CupertinoIcons.device_phone_portrait,
                size: 24,
                color: p.textSecondary,
              ),
            ),
            const SizedBox(height: 14),
            Text(
              l.connectPhonePrompt,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                color: p.textPrimary,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 14),
            MacPushButton(
              onPressed: onPairWireless,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(CupertinoIcons.wifi, size: 13),
                  const SizedBox(width: 6),
                  Text(l.wirelessDebugging),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _AdbBootstrapView extends StatelessWidget {
  final AppController app;
  const _AdbBootstrapView({required this.app});

  @override
  Widget build(BuildContext context) {
    final p = MacPalette.of(context);
    final l = AppLocalizations.of(context);
    final progress = app.adbDownloadProgress;

    return Container(
      color: p.windowBg,
      alignment: Alignment.center,
      padding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 300),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (app.adbBootstrapError != null) ...[
              Icon(
                CupertinoIcons.exclamationmark_triangle,
                size: 26,
                color: p.amber,
              ),
              const SizedBox(height: 10),
              Text(
                l.adbDownloadFailed,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: p.textPrimary,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                app.adbBootstrapError!,
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 11.5, color: p.textSecondary),
              ),
              const SizedBox(height: 14),
              MacPrimaryButton(
                expand: false,
                height: 30,
                onPressed: app.downloadAdb,
                child: Text(l.retry),
              ),
            ] else if (progress != null) ...[
              Text(
                l.adbDownloading((progress * 100).round()),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  color: p.textPrimary,
                  fontFeatures: tabularFigures,
                ),
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: SizedBox(
                  height: 6,
                  child: Stack(
                    children: [
                      Container(color: p.segTrack),
                      FractionallySizedBox(
                        widthFactor: progress.clamp(0.0, 1.0),
                        child: Container(color: p.green),
                      ),
                    ],
                  ),
                ),
              ),
            ] else ...[
              const CupertinoActivityIndicator(radius: 10),
              const SizedBox(height: 10),
              Text(
                l.adbSettingUp,
                style: TextStyle(fontSize: 13, color: p.textSecondary),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
