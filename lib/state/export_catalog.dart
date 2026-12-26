import 'dart:math' as math;

import '../protocol/models.dart';

/// Pure ordering/deduplication helpers for device and local recording lists.
class ExportCatalog {
  ExportCatalog._();

  /// Accepts Windows separators too, which `path_provider` returns there.
  static String _fileName(String path) {
    final slash = math.max(path.lastIndexOf('/'), path.lastIndexOf('\\'));
    return path.substring(slash + 1);
  }

  static final RegExp _leadingId = RegExp(r'^(\d+)');

  static final RegExp _supportedName = RegExp(
    r'^\d+(?:_[^/\\]+)?\.(?:wav|opus(?:\.bin)?)$',
  );

  static bool isSupportedExportPath(String path) =>
      _supportedName.hasMatch(_fileName(path));

  static int? fileIdFromPath(String path) {
    final name = _fileName(path);
    final match = _leadingId.firstMatch(name);
    if (match == null) return null;
    return int.tryParse(match.group(1)!);
  }

  static String? _suffixForPath(String path) {
    final name = _fileName(path);
    for (final suffix in const ['.opus.bin', '.opus', '.wav']) {
      if (name.endsWith(suffix)) return suffix;
    }
    return null;
  }

  /// Builds a user-friendly filename while retaining the leading device file
  /// id used to match the recording with the device inventory.
  static String renamedFileName(String path, String label) {
    final name = _fileName(path);
    final id = fileIdFromPath(path);
    if (id == null) throw ArgumentError('Unrecognized recording ID');

    final suffix = _suffixForPath(name);
    if (suffix == null) throw ArgumentError('Unsupported file format');
    final trimmed = label.trim();
    if (trimmed.isEmpty) throw ArgumentError('Enter a file name');
    if (trimmed.length > 100) throw ArgumentError('File name cannot exceed 100 characters');
    if (RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(trimmed)) {
      throw ArgumentError('File name cannot contain \\ / : * ? " < > |');
    }
    return '${id}_$trimmed$suffix';
  }

  static String editableLabelFromPath(String path) {
    final name = _fileName(path);
    final id = fileIdFromPath(path);
    if (id == null) return name;
    final suffix = _suffixForPath(name);
    if (suffix == null) return name;
    final stem = name.substring(0, name.length - suffix.length);
    final prefix = '${id}_';
    return stem.startsWith(prefix) ? stem.substring(prefix.length) : '';
  }

  /// One local row per recording, ordered by the timestamp-shaped file id.
  static List<String> newestPathsFirst(Iterable<String> paths) {
    final byId = <int, String>{};
    final withoutId = <String>{};
    for (final path in paths) {
      final id = fileIdFromPath(path);
      if (id == null) {
        withoutId.add(path);
        continue;
      }
      final current = byId[id];
      if (current == null || _prefer(path, current)) byId[id] = path;
    }

    final ids = byId.keys.toList()..sort((a, b) => b.compareTo(a));
    final fallback = withoutId.toList()..sort((a, b) => b.compareTo(a));
    return [...ids.map((id) => byId[id]!), ...fallback];
  }

  static List<OfflineFileEntry> unexportedNewestFirst(
    Iterable<OfflineFileEntry> deviceFiles,
    Set<int> exportedIds,
  ) {
    final missing = deviceFiles
        .where((file) => !exportedIds.contains(file.fileId))
        .toList();
    missing.sort((a, b) {
      final aTime = a.endTime ?? a.fileId;
      final bTime = b.endTime ?? b.fileId;
      return bTime.compareTo(aTime);
    });
    return missing;
  }

  static bool _prefer(String candidate, String current) {
    final candidatePlayable = candidate.endsWith('.wav');
    final currentPlayable = current.endsWith('.wav');
    if (candidatePlayable != currentPlayable) return candidatePlayable;
    final candidateRaw = candidate.endsWith('.opus.bin');
    final currentRaw = current.endsWith('.opus.bin');
    if (candidateRaw != currentRaw) return !candidateRaw;
    return candidate.compareTo(current) > 0;
  }
}
