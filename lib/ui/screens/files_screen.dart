import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../ai/stt_types.dart';
import '../../ai/transcript_segment.dart';
import '../../protocol/models.dart';
import '../../state/recorder_controller.dart';
import '../action_format.dart';
import '../recording_navigation.dart';
import '../../theme/app_theme.dart';
import '../../wifi/wifi_export_service.dart';
import '../widgets/widgets.dart';

/// On-device + local export file list (embedded in Home when not live recording).
///
/// Two tabs: **已导出** (local) and **设备端** (on-device inventory).
class FilesBody extends StatefulWidget {
  const FilesBody({
    super.key,
    this.padding = const EdgeInsets.fromLTRB(20, 8, 20, 0),
  });

  final EdgeInsets padding;

  /// Display cleanup: Soniox `<end>` → newline (see [normalizeSttText]).
  static String cleanTranscript(String raw) => normalizeSttText(raw);

  static String formatDuration(Duration? duration) {
    if (duration == null) return '--:--';
    final seconds = duration.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainingSeconds = seconds % 60;
    final minuteText = minutes.toString().padLeft(2, '0');
    final secondText = remainingSeconds.toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:$minuteText:$secondText'
        : '$minuteText:$secondText';
  }

  @override
  State<FilesBody> createState() => _FilesBodyState();
}

class _FilesBodyState extends State<FilesBody>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _tabs.addListener(() {
      if (!_tabs.indexIsChanging) setState(() {});
    });
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final exporting = c.isExporting || c.needsWifiJoin;
    final busy =
        c.phase == AppPhase.busy || exporting || c.downloadingFileId != null;
    final localPaths = c.exportedPaths.toList();
    final localCount = c.exportedPaths.length;
    final deviceCount = c.files.length;

    return Padding(
      padding: widget.padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _ExportBanner(controller: c),
          if (c.errorMessage != null) ...[
            const SizedBox(height: 12),
            SurfaceCard(
              borderColor: AppColors.coral.withValues(alpha: 0.4),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.error_outline,
                    color: AppColors.coral,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      c.errorMessage!,
                      style: TextStyle(
                        color: AppColors.coral,
                        fontSize: 12,
                        height: 1.35,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 8),
          Container(
            height: 48,
            padding: const EdgeInsets.all(4),
            decoration: PillSegments.trackDecoration,
            child: TabBar(
              controller: _tabs,
              dividerColor: Colors.transparent,
              indicatorSize: TabBarIndicatorSize.tab,
              indicator: PillSegments.thumbDecoration,
              splashBorderRadius: BorderRadius.circular(999),
              labelColor: AppColors.textPrimary,
              unselectedLabelColor: AppColors.textSecondary,
              labelStyle: Theme.of(
                context,
              ).textTheme.labelLarge?.copyWith(fontSize: 14),
              unselectedLabelStyle: Theme.of(
                context,
              ).textTheme.labelLarge?.copyWith(fontSize: 14),
              tabs: [
                Tab(text: localCount > 0 ? 'Local ($localCount)' : 'Local'),
                Tab(text: deviceCount > 0 ? 'Device ($deviceCount)' : 'Device'),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Expanded(
            child: TabBarView(
              controller: _tabs,
              children: [
                // ── 已导出（本地） ─────────────────────────────────
                _LocalExportsTab(paths: localPaths),
                // ── 设备端 ────────────────────────────────────────
                _DeviceFilesTab(busy: busy),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _LocalExportsTab extends StatefulWidget {
  const _LocalExportsTab({required this.paths});

  final List<String> paths;

  @override
  State<_LocalExportsTab> createState() => _LocalExportsTabState();
}

class _LocalExportsTabState extends State<_LocalExportsTab> {
  final Set<String> _selected = {};
  bool _selecting = false;
  bool _saving = false;
  bool _deleting = false;
  final TextEditingController _search = TextEditingController();
  Timer? _debounce;
  String _query = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      setState(() => _query = value.trim());
    });
  }

  void _toggleSelecting() {
    setState(() {
      _selecting = !_selecting;
      if (!_selecting) _selected.clear();
    });
  }

  Future<void> _saveSelected(BuildContext context) async {
    if (_selected.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths(_selected);
      if (!context.mounted) return;
      if (paths.isEmpty) throw StateError('Selected files do not exist');

      final box = context.findRenderObject() as RenderBox?;
      final origin = box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size;
      final result = await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: 'Save or share recordings',
          subject: 'Recording export',
          sharePositionOrigin: origin,
        ),
      );
      if (!mounted) return;
      if (result.status == ShareResultStatus.success) {
        setState(() {
          _selecting = false;
          _selected.clear();
        });
      }
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not open the share menu. Please try again.')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _deleteSelected(BuildContext context) async {
    if (_selected.isEmpty || _saving || _deleting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete selected recordings?'),
        content: Text('Permanently delete the ${_selected.length} selected local recordings. This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('Delete', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    setState(() => _deleting = true);
    final result = await context.read<RecorderController>().deleteLocalExports(
      _selected,
    );
    if (!context.mounted) return;
    setState(() {
      _deleting = false;
      _selecting = false;
      _selected.clear();
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          result.failed.isEmpty
              ? 'Deleted ${result.deleted} recordings'
              : 'Deleted ${result.deleted} recordings, ${result.failed.length} failed',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    bool selectable(String path) => !c
        .recordingView(
          RecordingReference(fileId: c.fileIdFromPath(path), path: path),
        )
        .audioLocked;
    _selected.removeWhere(
      (path) => !widget.paths.contains(path) || !selectable(path),
    );
    final selectablePaths = widget.paths.where(selectable).toList();
    final searching = _query.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: TextField(
            key: const ValueKey('library-search'),
            controller: _search,
            textAlignVertical: TextAlignVertical.center,
            onChanged: _onSearchChanged,
            textInputAction: TextInputAction.search,
            onTapOutside: (_) => FocusManager.instance.primaryFocus?.unfocus(),
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Search recordings',
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear search',
                      onPressed: () {
                        _search.clear();
                        setState(() => _query = '');
                      },
                      icon: Icon(
                        Icons.clear_rounded,
                        size: 18,
                        color: AppColors.textSecondary,
                      ),
                    ),
              // White here: the field sits on the grey page, not on a card.
              fillColor: AppColors.bgCard,
            ),
          ),
        ),
        if (_selecting && !searching)
          _SelectionToolbar(
            count: _selected.length,
            allSelected:
                selectablePaths.isNotEmpty &&
                _selected.length == selectablePaths.length,
            saving: _saving,
            saveLabel: _saving ? 'Saving…' : 'Save selected',
            onSelectAll: _saving || _deleting || selectablePaths.isEmpty
                ? null
                : () => setState(() => _selected.addAll(selectablePaths)),
            onClear: _saving || _deleting || _selected.isEmpty
                ? null
                : () => setState(_selected.clear),
            onCancel: _saving || _deleting ? null : _toggleSelecting,
            onSave: _selected.isEmpty || _saving || _deleting
                ? null
                : () => _saveSelected(context),
            onDelete: _selected.isEmpty || _saving || _deleting
                ? null
                : () => _deleteSelected(context),
            deleting: _deleting,
          ),
        Expanded(
          child: RefreshIndicator(
            key: const ValueKey('local-recordings-refresh'),
            onRefresh: c.refreshLocalFiles,
            notificationPredicate: (notification) =>
                !_selecting &&
                !_saving &&
                !_deleting &&
                !c.isLiveSession &&
                !c.isExporting &&
                !c.needsWifiJoin &&
                notification.depth == 0 &&
                notification.metrics.axis == Axis.vertical,
            child: widget.paths.isEmpty
                ? const _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.folder_open_rounded,
                      title: 'No local recordings yet',
                      body: 'Start recording with the device, or download existing recordings from Device.',
                    ),
                  )
                : searching
                ? _SearchResultsList(query: _query, paths: widget.paths)
                : _GroupedLibraryList(
                    paths: widget.paths,
                    selecting: _selecting,
                    selected: _selected,
                    savingOrDeleting: _saving || _deleting,
                    onSelected: (path) => setState(() {
                      if (!_selected.add(path)) {
                        _selected.remove(path);
                      }
                    }),
                    onLongPress: (path) {
                      HapticFeedback.selectionClick();
                      setState(() {
                        _selecting = true;
                        _selected.add(path);
                      });
                    },
                  ),
          ),
        ),
      ],
    );
  }
}

class _SelectionToolbar extends StatelessWidget {
  const _SelectionToolbar({
    required this.count,
    required this.saveLabel,
    required this.allSelected,
    this.onSelectAll,
    this.onClear,
    this.onCancel,
    this.onSave,
    this.onDelete,
    this.saving = false,
    this.deleting = false,
  });
  final int count;
  final String saveLabel;
  final bool allSelected;
  final VoidCallback? onSelectAll;
  final VoidCallback? onClear;
  final VoidCallback? onCancel;
  final VoidCallback? onSave;
  final VoidCallback? onDelete;
  final bool saving;
  final bool deleting;

  Widget _progress() => const SizedBox.square(
    dimension: 20,
    child: CircularProgressIndicator(strokeWidth: 2),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact =
          constraints.maxWidth < 340 ||
          MediaQuery.textScalerOf(context).scale(14) > 18;
      final textButtonStyle = TextButton.styleFrom(
        minimumSize: const Size(44, 48),
        padding: const EdgeInsets.symmetric(horizontal: 6),
      );
      final iconButtonStyle = IconButton.styleFrom(
        minimumSize: const Size.square(48),
        visualDensity: VisualDensity.standard,
      );
      return Row(
        key: const ValueKey('recording-selection-toolbar'),
        children: [
          if (compact)
            IconButton(
              tooltip: allSelected ? 'Clear' : 'Select all',
              style: iconButtonStyle,
              onPressed: allSelected ? onClear : onSelectAll,
              icon: Icon(
                allSelected ? Icons.deselect_rounded : Icons.select_all_rounded,
              ),
            )
          else ...[
            TextButton(
              style: textButtonStyle,
              onPressed: onSelectAll,
              child: const Text('Select all'),
            ),
            TextButton(
              style: textButtonStyle,
              onPressed: onClear,
              child: const Text('Clear'),
            ),
          ],
          Expanded(
            child: Semantics(
              label: '$count selected',
              excludeSemantics: true,
              child: Text(
                compact ? '$count items' : '$count selected',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 12,
                ),
              ),
            ),
          ),
          IconButton(
            tooltip: saveLabel,
            style: iconButtonStyle,
            onPressed: onSave,
            icon: saving ? _progress() : const Icon(Icons.save_alt_rounded),
          ),
          IconButton(
            tooltip: deleting ? 'Deleting…' : 'Delete selected',
            onPressed: onDelete,
            style: iconButtonStyle,
            color: AppColors.coral,
            icon: deleting
                ? _progress()
                : const Icon(Icons.delete_outline_rounded),
          ),
          IconButton(
            tooltip: 'Cancel selection',
            style: iconButtonStyle,
            onPressed: onCancel,
            icon: const Icon(Icons.close_rounded),
          ),
        ],
      );
    },
  );
}

class _DeviceFilesTab extends StatelessWidget {
  const _DeviceFilesTab({required this.busy});

  final bool busy;

  Future<void> _deleteSelected(
    BuildContext context,
    RecorderController controller,
  ) async {
    if (controller.selectedFileIds.isEmpty) return;
    final count = controller.selectedFileIds.length;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Delete device recordings?'),
        content: Text('Permanently delete $count recordings from the device. This cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text('Delete', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final deleted = await controller.deleteSelectedDeviceFiles();
    if (!context.mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text('Deleted $deleted device recordings')));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final downloadableCount = c.unexportedFiles.length;
    final selectedDownloadableCount = c.selectedUnexportedFiles.length;
    final selectedLocked = c.selectedFileIds.any(
      (id) => c
          .recordingView(
            RecordingReference(fileId: id, path: c.localPathFor(id)),
          )
          .audioLocked,
    );
    final anyDownloadLocked = c.unexportedFiles.any(
      (file) =>
          c.recordingView(RecordingReference(fileId: file.fileId)).audioLocked,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!c.selecting && downloadableCount > 0)
          OutlinedButton.icon(
            onPressed: c.connected && !busy && !anyDownloadLocked
                ? () => startWifiExport(context, c)
                : null,
            icon: const Icon(Icons.wifi_rounded),
            label: const Text('Download all via Wi-Fi'),
          ),
        if (c.selecting && c.files.isNotEmpty)
          _SelectionToolbar(
            count: c.selectedFileIds.length,
            allSelected:
                c.files.isNotEmpty &&
                c.files
                    .where(
                      (file) => !c
                          .recordingView(
                            RecordingReference(fileId: file.fileId),
                          )
                          .audioLocked,
                    )
                    .every((file) => c.selectedFileIds.contains(file.fileId)),
            saveLabel: selectedDownloadableCount == 0 ? 'Selected already downloaded' : 'Download selected',
            onSelectAll: busy ? null : c.selectAllFiles,
            onClear: busy || c.selectedFileIds.isEmpty
                ? null
                : c.clearSelection,
            onCancel: busy ? null : c.toggleSelecting,
            onSave: busy || selectedLocked || selectedDownloadableCount == 0
                ? null
                : () => startWifiExport(context, c),
            onDelete: busy || selectedLocked || c.selectedFileIds.isEmpty
                ? null
                : () => _deleteSelected(context, c),
          ),
        if (c.selecting || downloadableCount > 0) const SizedBox(height: 10),
        Expanded(
          child: RefreshIndicator(
            key: const ValueKey('device-recordings-refresh'),
            onRefresh: c.refreshDeviceFiles,
            notificationPredicate: (notification) =>
                c.connected &&
                !busy &&
                !c.selecting &&
                notification.depth == 0 &&
                notification.metrics.axis == Axis.vertical,
            child: !c.connected
                ? const _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.link_off_rounded,
                      title: 'No device connected',
                      body: 'Tap Scan above to connect your soundcore Work and list device recordings.',
                    ),
                  )
                : c.files.isEmpty
                ? const _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.inbox_rounded,
                      title: 'No recordings on device',
                      body: 'Pull down to refresh the recording list.',
                      productImage: 'assets/product/d3200_device_white.webp',
                    ),
                  )
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    key: const PageStorageKey('device-recordings-scroll'),
                    padding: EdgeInsets.only(
                      bottom: PageScaffold.bottomInset(context),
                    ),
                    itemCount: c.files.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, i) {
                      final f = c.files[i];
                      final selected = c.selectedFileIds.contains(f.fileId);
                      final hasLocal = c.isDownloaded(f);
                      final downloading = c.activeBleDownloadFileId == f.fileId;
                      final locked = c
                          .recordingView(
                            RecordingReference(
                              fileId: f.fileId,
                              path: c.localPathFor(f.fileId),
                            ),
                          )
                          .audioLocked;
                      return _DeviceFileTile(
                        file: f,
                        selecting: c.selecting,
                        selected: selected,
                        hasLocal: hasLocal,
                        downloading: downloading,
                        onTap: c.selecting
                            ? (busy || locked
                                  ? null
                                  : () => c.toggleFileSelected(f.fileId))
                            : () => RecordingNavigation.open(
                                context,
                                RecordingReference(
                                  fileId: f.fileId,
                                  path: c.localPathFor(f.fileId),
                                ),
                              ),
                        onLongPress: busy || locked
                            ? null
                            : () {
                                HapticFeedback.selectionClick();
                                if (!c.selecting) {
                                  c.selectOnly(f.fileId);
                                } else if (!selected) {
                                  c.toggleFileSelected(f.fileId);
                                }
                              },
                        onExport:
                            !c.canDownloadOverBle ||
                                downloading ||
                                hasLocal ||
                                locked
                            ? null
                            : () => c.downloadFileOverBle(f),
                        onDelete: busy || locked
                            ? null
                            : () => c.deleteFile(f.fileId),
                      );
                    },
                  ),
          ),
        ),
      ],
    );
  }
}

class _LibraryEntry {
  const _LibraryEntry({
    required this.path,
    required this.fileId,
    required this.recordedAt,
    required this.title,
    required this.named,
    required this.preview,
    required this.duration,
    required this.status,
    required this.error,
    required this.locked,
  });

  final String path;
  final int? fileId;
  final DateTime? recordedAt;
  final String title;

  /// Whether [title] is a real name and not just the recording date.
  final bool named;
  final String preview;
  final Duration? duration;
  final String? status;
  final bool error;
  final bool locked;
}

/// "Today, 2:01 AM", "Wed 23 Dec, 11:16 AM".
String _formatLibraryDateTime(DateTime? dt) {
  if (dt == null) return '—';
  final now = DateTime.now();
  final daysAgo = DateTime.utc(
    now.year,
    now.month,
    now.day,
  ).difference(DateTime.utc(dt.year, dt.month, dt.day)).inDays;
  final day = switch (daysAgo) {
    0 => 'Today',
    1 => 'Yesterday',
    _ => formatDay(dt, now: now),
  };
  return '$day, ${formatTime(dt)}';
}

/// Start of a transcript line that says nothing in a two-line preview.
final RegExp _previewPrefix = RegExp(
  r'^(?:\[[\d:]+\]\s*)?(?:Speaker \d+:\s*)?',
  multiLine: true,
);

const List<String> _monthNames = [
  'January',
  'February',
  'March',
  'April',
  'May',
  'June',
  'July',
  'August',
  'September',
  'October',
  'November',
  'December',
];

String _monthLabel(String key) {
  final parts = key.split('-');
  final year = int.parse(parts[0]);
  final month = int.parse(parts[1]);
  final name = _monthNames[month - 1];
  return year == DateTime.now().year ? name : '$name $year';
}

_LibraryEntry _libraryEntryFor(RecorderController c, String path) {
  final fileId = c.fileIdFromPath(path);
  final reference = RecordingReference(
    fileId: fileId,
    path: path,
  );
  final r = c.recordingView(reference);
  // Two lines are shown, so the rest of a long transcript is left alone.
  final clean = FilesBody.cleanTranscript(r.text);
  final text = (clean.length > 600 ? clean.substring(0, 600) : clean)
      .replaceAll(_previewPrefix, '');
  final status = r.audioLocked
      ? (r.live ? 'Recording' : 'Saving')
      : r.processing
      ? 'Processing'
      : r.error != null
      ? 'Processing failed'
      : null;
  return _LibraryEntry(
    path: path,
    fileId: fileId,
    recordedAt: r.recordedAt,
    title: r.title,
    named: fileId == null || r.title != c.recordingDateTitle(fileId),
    preview: text,
    duration: c.localDurationForPath(path),
    status: status,
    error: r.error != null,
    locked: r.audioLocked,
  );
}


class _LibrarySection {
  const _LibrarySection(this.label, this.entries);

  final String label;
  final List<_LibraryEntry> entries;
}

List<_LibrarySection> _groupSections(RecorderController c, List<String> paths) {
  final entries = [for (final p in paths) _libraryEntryFor(c, p)];
  entries.sort((a, b) {
    final at = a.recordedAt?.millisecondsSinceEpoch ?? 0;
    final bt = b.recordedAt?.millisecondsSinceEpoch ?? 0;
    if (at != bt) return bt.compareTo(at);
    return b.path.compareTo(a.path);
  });
  final weekCutoff = DateTime.now().subtract(const Duration(days: 7));
  final thisWeek = <_LibraryEntry>[];
  final months = <String, List<_LibraryEntry>>{};
  final earlier = <_LibraryEntry>[];
  for (final e in entries) {
    final t = e.recordedAt;
    if (t == null) {
      earlier.add(e);
      continue;
    }
    if (t.isAfter(weekCutoff)) {
      thisWeek.add(e);
      continue;
    }
    final key = '${t.year}-${t.month.toString().padLeft(2, '0')}';
    months.putIfAbsent(key, () => []).add(e);
  }
  final sections = <_LibrarySection>[];
  if (thisWeek.isNotEmpty) {
    sections.add(_LibrarySection('This week', thisWeek));
  }
  final monthKeys = months.keys.toList()..sort((a, b) => b.compareTo(a));
  for (final key in monthKeys) {
    sections.add(_LibrarySection(_monthLabel(key), months[key]!));
  }
  if (earlier.isNotEmpty) {
    sections.add(_LibrarySection('Earlier', earlier));
  }
  return sections;
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(6, 16, 6, 10),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: AppColors.textSecondary,
      ),
    ),
  );
}

/// Round icon at the start of a recording row, lit while it is loaded.
class _RowIcon extends StatelessWidget {
  const _RowIcon({required this.icon, this.active = false});

  final IconData icon;
  final bool active;

  @override
  Widget build(BuildContext context) => Container(
    width: 44,
    height: 44,
    decoration: BoxDecoration(
      color: active ? AppColors.accent : AppColors.fill,
      shape: BoxShape.circle,
    ),
    child: Icon(
      icon,
      size: 22,
      color: active ? AppColors.on(AppColors.accent) : AppColors.textPrimary,
    ),
  );
}

class _GroupedLibraryList extends StatelessWidget {
  const _GroupedLibraryList({
    required this.paths,
    required this.selecting,
    required this.selected,
    required this.savingOrDeleting,
    required this.onSelected,
    required this.onLongPress,
  });

  final List<String> paths;
  final bool selecting;
  final Set<String> selected;
  final bool savingOrDeleting;
  final ValueChanged<String> onSelected;
  final ValueChanged<String> onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final sections = _groupSections(c, paths);
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      key: const PageStorageKey('local-recordings-scroll'),
      padding: EdgeInsets.only(bottom: PageScaffold.bottomInset(context)),
      children: [
        for (final section in sections) ...[
          _SectionHeader(label: section.label),
          for (final entry in section.entries) ...[
            _LibraryCard(
              entry: entry,
              selecting: selecting,
              selected: selected.contains(entry.path),
              onSelected: savingOrDeleting || entry.locked
                  ? null
                  : () => onSelected(entry.path),
              onLongPress: savingOrDeleting || entry.locked
                  ? null
                  : () => onLongPress(entry.path),
            ),
            const SizedBox(height: 8),
          ],
        ],
      ],
    );
  }
}


class _SearchHit {
  const _SearchHit({
    required this.path,
    required this.fileId,
    required this.segmentId,
    required this.startMs,
    required this.text,
  });

  final String path;
  final int? fileId;

  /// `-1` marks a title-only match; otherwise a transcript segment id.
  final int segmentId;
  final int startMs;
  final String text;
}

class _SearchResult {
  const _SearchResult({
    required this.path,
    required this.fileId,
    required this.recordedAt,
    required this.title,
    required this.titleMatch,
    required this.segmentHits,
  });

  final String path;
  final int? fileId;
  final DateTime? recordedAt;
  final String title;
  final bool titleMatch;
  final List<_SearchHit> segmentHits;
}


class _SearchResultsList extends StatefulWidget {
  const _SearchResultsList({required this.query, required this.paths});

  final String query;
  final List<String> paths;

  @override
  State<_SearchResultsList> createState() => _SearchResultsListState();
}

class _SearchResultsListState extends State<_SearchResultsList> {
  String? _indexSignature;
  List<_SearchHit>? _index;

  /// In-memory search index over titles + transcript segments, built once per
  /// distinct set of paths (no file I/O on each keystroke).
  List<_SearchHit> _ensureIndex(RecorderController c) {
    final signature =
        '${c.recordingNames.revision}\u0000${c.transcriptScale}'
        '\u0000${widget.paths.join('\u0000')}';
    if (_index == null || _indexSignature != signature) {
      _indexSignature = signature;
      final hits = <_SearchHit>[];
      for (final path in widget.paths) {
        final ref = RecordingReference(
          fileId: c.fileIdFromPath(path),
          path: path,
        );
        final r = c.recordingView(ref);
        final fileId = ref.fileId;
        hits.add(
          _SearchHit(
            path: path,
            fileId: ref.fileId,
            segmentId: -1,
            startMs: 0,
            text: [
              r.title,
              ?r.summary?.title,
              if (fileId != null) c.recordingDateTitle(fileId),
            ].join(' '),
          ),
        );
        for (final s in r.segments.expand(
          (s) => readingParts(s, scale: c.transcriptScale),
        )) {
          hits.add(
            _SearchHit(
              path: path,
              fileId: ref.fileId,
              segmentId: s.id,
              startMs: s.startMs,
              text: s.text,
            ),
          );
        }
      }
      _index = hits;
    }
    return _index!;
  }

  List<_SearchResult> _results(RecorderController c) {
    final index = _ensureIndex(c);
    final q = widget.query.toLowerCase();
    final segmentsByPath = <String, List<_SearchHit>>{};
    final titleMatches = <String>{};
    for (final hit in index) {
      if (!hit.text.toLowerCase().contains(q)) continue;
      if (hit.segmentId < 0) {
        titleMatches.add(hit.path);
      } else {
        segmentsByPath.putIfAbsent(hit.path, () => []).add(hit);
      }
    }
    final allPaths = <String>{...segmentsByPath.keys, ...titleMatches};
    final results = <_SearchResult>[];
    for (final path in allPaths) {
      final ref = RecordingReference(
        fileId: c.fileIdFromPath(path),
        path: path,
      );
      final r = c.recordingView(ref);
      final seen = <int>{};
      final segmentHits = <_SearchHit>[];
      for (final h in segmentsByPath[path] ?? const <_SearchHit>[]) {
        if (seen.add(h.segmentId)) segmentHits.add(h);
      }
      segmentHits.sort((a, b) => a.startMs.compareTo(b.startMs));
      results.add(
        _SearchResult(
          path: path,
          fileId: ref.fileId,
          recordedAt: r.recordedAt,
          title: r.title,
          titleMatch: titleMatches.contains(path),
          segmentHits: segmentHits,
        ),
      );
    }
    results.sort((a, b) {
      final at = a.recordedAt?.millisecondsSinceEpoch ?? 0;
      final bt = b.recordedAt?.millisecondsSinceEpoch ?? 0;
      if (at != bt) return bt.compareTo(at);
      return b.path.compareTo(a.path);
    });
    return results;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final results = _results(c);
    if (results.isEmpty) {
      return const _ScrollableHint(
        hint: _Hint(
          icon: Icons.search_off_rounded,
          title: 'No matches',
          body: 'No recording or transcript contains that search.',
        ),
      );
    }
    return ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: EdgeInsets.only(bottom: PageScaffold.bottomInset(context)),
      children: [for (final r in results) _SearchResultCard(result: r)],
    );
  }
}


class _SearchResultCard extends StatelessWidget {
  const _SearchResultCard({required this.result});

  final _SearchResult result;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final loaded = c.playingPath == result.path;
    final ref = RecordingReference(fileId: result.fileId, path: result.path);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: _RowCard(
        onTap: () => RecordingNavigation.open(context, ref),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    loaded
                        ? Icons.graphic_eq_rounded
                        : Icons.notes_rounded,
                    color: loaded ? AppColors.accent : AppColors.textMuted,
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      result.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                      ),
                    ),
                  ),
                ],
              ),
              if (result.titleMatch && result.segmentHits.isEmpty) ...[
                const SizedBox(height: 4),
                Text(
                  'Title match',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
              ],
              for (final hit in result.segmentHits) ...[
                const SizedBox(height: 6),
                InkWell(
                  onTap: () => RecordingNavigation.open(
                    context,
                    ref,
                    target: RecordingSeekTarget(
                      seekMs: hit.startMs,
                      highlightSegmentId: hit.segmentId,
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        formatTimestampMs(hit.startMs),
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: AppColors.accent,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          hit.text,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, height: 1.4),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}


class _LibraryCard extends StatelessWidget {
  const _LibraryCard({
    required this.entry,
    this.selecting = false,
    this.selected = false,
    this.onSelected,
    this.onLongPress,
  });

  final _LibraryEntry entry;
  final bool selecting;
  final bool selected;
  final VoidCallback? onSelected;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final loaded = c.playingPath == entry.path;
    final date = _formatLibraryDateTime(entry.recordedAt);
    final duration = FilesBody.formatDuration(entry.duration);
    return _RowCard(
      key: ValueKey('recording-row-${entry.path}'),
      selected: selected,
      onLongPress: onLongPress,
      onTap: selecting
          ? (entry.locked ? null : onSelected)
          : () => RecordingNavigation.open(
              context,
              RecordingReference(fileId: entry.fileId, path: entry.path),
            ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 16, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (selecting)
              Checkbox(
                value: selected,
                onChanged: entry.locked || onSelected == null
                    ? null
                    : (_) => onSelected?.call(),
              )
            else
              Padding(
                padding: const EdgeInsets.only(right: 14),
                child: _RowIcon(
                  icon: loaded
                      ? Icons.graphic_eq_rounded
                      : Icons.mic_none_rounded,
                  active: loaded,
                ),
              ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    entry.named ? entry.title : date,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    entry.named ? '$date · $duration' : duration,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      color: AppColors.textSecondary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (entry.status != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      entry.status!,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: entry.error
                            ? AppColors.coral
                            : AppColors.accent,
                      ),
                    ),
                  ],
                  if (entry.preview.isNotEmpty && !selecting) ...[
                    const SizedBox(height: 8),
                    Text(
                      entry.preview,
                      key: ValueKey('recording-preview-${entry.path}'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        height: 1.45,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Card behind one recording in a list.
class _RowCard extends StatelessWidget {
  const _RowCard({
    super.key,
    required this.child,
    this.selected = false,
    this.onTap,
    this.onLongPress,
  });

  final Widget child;
  final bool selected;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) => Material(
    color: AppColors.bgCard,
    clipBehavior: Clip.antiAlias,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppTheme.cardRadius),
      side: selected
          ? BorderSide(color: AppColors.ink, width: 2)
          : BorderSide.none,
    ),
    child: InkWell(onTap: onTap, onLongPress: onLongPress, child: child),
  );
}

/// Kick SoftAP export + join sheet (shared by Home / Files body).
Future<void> startWifiExport(BuildContext context, RecorderController c) async {
  final ep = await c.beginWifiExport();
  if (ep == null || !context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: false,
    enableDrag: false,
    builder: (ctx) => _WifiJoinSheet(controller: c),
  );
}

class _ExportBanner extends StatelessWidget {
  const _ExportBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final p = controller.exportProgress;
    if (p.phase == ExportPhase.idle) return const SizedBox.shrink();

    Color color;
    IconData icon;
    switch (p.phase) {
      case ExportPhase.error:
        color = AppColors.coral;
        icon = Icons.error_outline_rounded;
      case ExportPhase.done:
        color = AppColors.mint;
        icon = Icons.check_circle_outline_rounded;
      case ExportPhase.awaitJoin:
        color = AppColors.amber;
        icon = Icons.wifi_rounded;
      default:
        color = AppColors.accent;
        icon = Icons.cloud_download_rounded;
    }

    return SurfaceCard(
      borderColor: color.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  p.message.isNotEmpty ? p.message : p.phase.name,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
              if (p.phase == ExportPhase.done || p.phase == ExportPhase.error)
                IconButton(
                  tooltip: 'Close',
                  onPressed: controller.clearExportState,
                  icon: const Icon(Icons.close, size: 18),
                  color: AppColors.textMuted,
                )
              else if (p.phase != ExportPhase.idle)
                TextButton(
                  onPressed: controller.cancelWifiExport,
                  child: const Text('Cancel'),
                ),
            ],
          ),
          if (p.phase == ExportPhase.transferring ||
              p.phase == ExportPhase.connectingWs) ...[
            const SizedBox(height: 10),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: p.phase == ExportPhase.transferring
                    ? p.batchFraction
                    : null,
                minHeight: 6,
                backgroundColor: AppColors.border,
                color: color,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              p.totalFiles > 0
                  ? 'File ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                        '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}'
                  : '',
              style: TextStyle(
                color: AppColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ],
          if (p.savedPaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              'Saved to app Documents/AnkerRecorder/exports\n'
              '${p.savedPaths.map((e) => e.split('/').last).join(', ')}',
              style: TextStyle(
                color: AppColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ],
          if (p.error != null) ...[
            const SizedBox(height: 6),
            Text(
              p.error!,
              style: TextStyle(color: AppColors.coral, fontSize: 12),
            ),
          ],
        ],
      ),
    );
  }
}

class _WifiJoinSheet extends StatefulWidget {
  const _WifiJoinSheet({required this.controller});

  final RecorderController controller;

  @override
  State<_WifiJoinSheet> createState() => _WifiJoinSheetState();
}

class _WifiJoinSheetState extends State<_WifiJoinSheet> {
  bool _running = false;
  bool _reachable = false;
  bool _probing = false;
  bool _autoStarted = false;
  Timer? _probeTimer;

  @override
  void initState() {
    super.initState();
    // Match the SDK's Wi-Fi check without opening the device's WSS port first.
    _probeTimer = Timer.periodic(const Duration(seconds: 2), (_) => _probe());
    WidgetsBinding.instance.addPostFrameCallback((_) => _probe());
  }

  @override
  void dispose() {
    _probeTimer?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    if (!mounted || _running || _probing) return;
    _probing = true;
    final ok = await widget.controller.isOnSoftApNetwork();
    if (!mounted) return;
    _probing = false;
    if (ok != _reachable) {
      setState(() => _reachable = ok);
    }
    if (ok && !_autoStarted && !_running) {
      _autoStarted = true;
      await _continueExport();
    }
  }

  Future<void> _continueExport() async {
    if (_running) return;
    // A manual tap after a failed auto-attempt still counts as "started" —
    // stops _probe() from silently racing another auto-retry underneath it.
    _autoStarted = true;
    setState(() => _running = true);
    final c = widget.controller;
    final paths = await c.continueWifiExport();
    if (!mounted) return;
    if (paths.isNotEmpty || c.exportProgress.phase == ExportPhase.done) {
      Navigator.of(context).pop();
      final bleNote = c.connected ? '' : ' Bluetooth disconnected, reconnecting…';
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            paths.isEmpty ? 'Export complete$bleNote' : 'Saved ${paths.length} files$bleNote',
          ),
          duration: const Duration(seconds: 5),
        ),
      );
    } else {
      // Leave _autoStarted set: only the explicit "开始导出" button retries
      // from here, so the error message below doesn't get silently cleared
      // by another background auto-attempt every 2s.
      setState(() => _running = false);
      // The inline error card below is easy to miss (esp. on an auto-fired
      // attempt the user didn't watch) — a toast makes the failure obvious.
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(c.exportProgress.error ?? c.errorMessage ?? 'Export failed'),
          backgroundColor: AppColors.coral,
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _openWifiSettings() async {
    if (Platform.isMacOS) {
      try {
        // Opens System Settings → Wi‑Fi on modern macOS.
        await Process.run('open', [
          'x-apple.systempreferences:com.apple.wifi-settings-extension',
        ]);
      } catch (_) {
        try {
          await Process.run('open', [
            '/System/Library/PreferencePanes/Network.prefPane',
          ]);
        } catch (_) {}
      }
      return;
    }
    if (Platform.isIOS) {
      // App-Prefs:root=WIFI is a private, undocumented scheme (not usable
      // for App Store review) but works for sideloaded/dev-signed installs
      // like this one and jumps straight to the Wi‑Fi pane. If it's ever
      // blocked by the OS, fall back to this app's own Settings page.
      final opened = await launchUrl(
        Uri.parse('App-Prefs:root=WIFI'),
        mode: LaunchMode.externalApplication,
      ).catchError((_) => false);
      if (opened) return;
      await openAppSettings();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Go back to Settings and tap Wi-Fi to join the hotspot'),
          duration: Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _copyJoinHint(String ssid, String password) async {
    await Clipboard.setData(
      ClipboardData(
        text:
            'Network name: $ssid\nPassword: $password\n'
            '(If you cannot find it in the list, add it manually via Other… — it may be a hidden network)',
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('SSID and password copied')));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final p = c.exportProgress;
    final ssid = p.ssid ?? '—';
    final password = p.password ?? '—';
    final ep = p.endpoint;
    final transferring =
        _running ||
        p.phase == ExportPhase.connectingWs ||
        p.phase == ExportPhase.transferring;

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.border,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              transferring ? 'Exporting…' : 'Wi-Fi Export',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 12),
            // Step checklist
            _ExportStep(index: 1, title: 'Device responded with hotspot (IP ready)', done: true),
            _ExportStep(
              index: 2,
              title: _reachable ? 'Connected to device Wi-Fi' : 'Join hotspot manually (may be hidden)',
              done: _reachable || transferring,
              active: !_reachable && !transferring,
            ),
            _ExportStep(
              index: 3,
              title: transferring
                  ? (p.message.isNotEmpty ? p.message : 'Transferring files…')
                  : 'Transfer and save to this device',
              done: p.phase == ExportPhase.done,
              active: transferring,
              last: true,
            ),
            const SizedBox(height: 12),
            SurfaceCard(
              borderColor: AppColors.amber.withValues(alpha: 0.45),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    Icons.visibility_off_outlined,
                    color: AppColors.amber,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'SSID "$ssid" is the hotspot name sent to the recorder (same as Feishu: WiFi-timestamp).\n'
                      'It often does not appear in the list — it is usually a hidden network. Add it manually via the system Other… option,\n'
                      'rather than searching the Other Networks list.\n'
                      'Keep the recorder powered on with the case open; the hotspot is 2.4GHz and takes a few seconds to become ready.',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            SurfaceCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  _CredRow(
                    label: 'SSID',
                    value: ssid,
                    onCopy: () => Clipboard.setData(ClipboardData(text: ssid)),
                  ),
                  Divider(height: 18, color: AppColors.border),
                  _CredRow(
                    label: 'Password',
                    value: password,
                    onCopy: () =>
                        Clipboard.setData(ClipboardData(text: password)),
                  ),
                  if (ep != null) ...[
                    Divider(height: 18, color: AppColors.border),
                    _CredRow(
                      label: 'Endpoint',
                      value: ep.displayEndpoint,
                      onCopy: () => Clipboard.setData(
                        ClipboardData(text: ep.displayEndpoint),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: AccentButton(
                    label: 'Open Wi-Fi settings',
                    icon: Icons.settings_rounded,
                    filled: false,
                    onPressed: transferring ? null : _openWifiSettings,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: AccentButton(
                    label: 'Copy credentials',
                    icon: Icons.copy_all_rounded,
                    filled: false,
                    onPressed: transferring
                        ? null
                        : () => _copyJoinHint(ssid, password),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              'Export starts automatically after joining; you can also tap the button below manually.'
              'Detection only checks this device\'s network and does not occupy the device WebSocket port early.',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 11),
            ),
            // Only shown before the first (automatic) attempt — once that's
            // resolved (success navigates away; failure shows p.error below
            // instead), this must not linger next to an idle "开始导出"
            // button implying a start that already stalled.
            if (_reachable && !transferring && !_autoStarted) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    color: AppColors.mint,
                    size: 16,
                  ),
                  SizedBox(width: 6),
                  Text(
                    'Device network detected, starting export…',
                    style: TextStyle(color: AppColors.mint, fontSize: 12),
                  ),
                ],
              ),
            ],
            if (transferring) ...[
              const SizedBox(height: 12),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: p.phase == ExportPhase.transferring
                      ? p.batchFraction
                      : null,
                  minHeight: 6,
                  backgroundColor: AppColors.border,
                  color: AppColors.mint,
                ),
              ),
              if (p.totalFiles > 0) ...[
                const SizedBox(height: 6),
                Text(
                  'File ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                  '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}',
                  style: TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ],
            if (p.error != null) ...[
              const SizedBox(height: 8),
              Text(
                p.error!,
                style: TextStyle(color: AppColors.coral, fontSize: 12),
              ),
            ],
            const SizedBox(height: 16),
            AccentButton(
              label: transferring
                  ? 'Exporting…'
                  : _reachable
                  ? 'Start export'
                  : 'I joined the Wi-Fi — continue',
              icon: Icons.download_done_rounded,
              color: AppColors.mint,
              onPressed: transferring ? null : _continueExport,
            ),
            const SizedBox(height: 10),
            AccentButton(
              label: 'Cancel export',
              filled: false,
              color: AppColors.textMuted,
              onPressed: () async {
                await c.cancelWifiExport();
                if (context.mounted) Navigator.of(context).pop();
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _ExportStep extends StatelessWidget {
  const _ExportStep({
    required this.index,
    required this.title,
    required this.done,
    this.active = false,
    this.last = false,
  });

  final int index;
  final String title;
  final bool done;
  final bool active;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final color = done
        ? AppColors.mint
        : active
        ? AppColors.accent
        : AppColors.textMuted;
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 8),
      child: Row(
        children: [
          Container(
            width: 22,
            height: 22,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done
                  ? AppColors.mint.withValues(alpha: 0.15)
                  : active
                  ? AppColors.accent.withValues(alpha: 0.12)
                  : AppColors.bgElevated,
              shape: BoxShape.circle,
              border: Border.all(color: color.withValues(alpha: 0.5)),
            ),
            child: done
                ? Icon(
                    Icons.check_rounded,
                    size: 14,
                    color: AppColors.mint,
                  )
                : Text(
                    '$index',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: active || done ? FontWeight.w600 : FontWeight.w500,
                color: done || active
                    ? AppColors.textPrimary
                    : AppColors.textMuted,
              ),
            ),
          ),
          if (active && !done)
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 1.8,
                color: AppColors.accent,
              ),
            ),
        ],
      ),
    );
  }
}

class _CredRow extends StatelessWidget {
  const _CredRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(
            label,
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
              fontSize: 13,
            ),
          ),
        ),
        IconButton(
          tooltip: 'Copy',
          onPressed: onCopy,
          icon: const Icon(Icons.copy_rounded, size: 18),
          color: AppColors.accent,
        ),
      ],
    );
  }
}

/// Device-side file row: export / delete only (no playback).
/// Playback is available after Wi‑Fi export under「已导出（本地）」.
class _DeviceFileTile extends StatelessWidget {
  const _DeviceFileTile({
    required this.file,
    required this.selecting,
    required this.selected,
    required this.hasLocal,
    required this.downloading,
    this.onTap,
    this.onLongPress,
    this.onExport,
    this.onDelete,
  });

  final OfflineFileEntry file;
  final bool selecting;
  final bool selected;
  final bool hasLocal;
  final bool downloading;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final VoidCallback? onExport;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    return _RowCard(
      key: ValueKey('device-recording-row-${file.fileId}'),
      selected: selected,
      onLongPress: onLongPress,
      onTap: onTap,
      child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          child: Row(
            children: [
              if (selecting) ...[
                Icon(
                  selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                  color: selected ? AppColors.ink : AppColors.textMuted,
                  size: 22,
                ),
                const SizedBox(width: 10),
              ],
              _RowIcon(
                icon: hasLocal
                    ? Icons.check_rounded
                    : Icons.mic_none_rounded,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      file.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        color: AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '${file.sizeLabel}${hasLocal ? ' · Downloaded' : ''}',
                      style: TextStyle(
                        fontSize: 12,
                        color: AppColors.textSecondary,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              if (!selecting) ...[
                IconButton(
                  tooltip: hasLocal
                      ? 'Downloaded'
                      : downloading
                      ? 'Downloading'
                      : 'Download via Bluetooth',
                  onPressed: onExport,
                  icon: downloading
                      ? const SizedBox.square(
                          dimension: 20,
                          child: CircularProgressIndicator(strokeWidth: 2.5),
                        )
                      : Icon(
                          hasLocal
                              ? Icons.download_done_rounded
                              : Icons.download_rounded,
                          color: hasLocal || onExport == null
                              ? AppColors.textMuted
                              : AppColors.accent,
                        ),
                ),
                IconButton(
                  tooltip: 'Delete on device',
                  onPressed: onDelete,
                  icon: Icon(
                    Icons.delete_outline_rounded,
                    color: AppColors.textMuted,
                  ),
                ),
              ],
            ],
          ),
        ),
    );
  }
}

/// Empty lists must still accept the same pull gesture as populated lists.
class _ScrollableHint extends StatelessWidget {
  const _ScrollableHint({required this.hint});
  final Widget hint;

  @override
  Widget build(BuildContext context) => CustomScrollView(
    physics: const AlwaysScrollableScrollPhysics(),
    slivers: [SliverFillRemaining(hasScrollBody: false, child: hint)],
  );
}

class _Hint extends StatelessWidget {
  const _Hint({
    required this.icon,
    required this.title,
    required this.body,
    this.productImage,
  });

  final IconData icon;
  final String title;
  final String body;
  final String? productImage;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (productImage != null)
            Image.asset(
              productImage!,
              height: 88,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) =>
                  Icon(icon, size: 44, color: AppColors.textMuted),
            )
          else
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: AppColors.fill,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, size: 30, color: AppColors.textSecondary),
            ),
          const SizedBox(height: 16),
          Text(title, style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            body,
            textAlign: TextAlign.center,
            style: TextStyle(
              color: AppColors.textSecondary,
              fontSize: 13,
            ),
          ),
        ],
      ),
    );
  }
}
