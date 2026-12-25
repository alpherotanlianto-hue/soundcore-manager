import 'dart:async';

import 'package:flutter/foundation.dart';

import '../ai/ai_client.dart';
import '../ai/name_service.dart';
import '../ai/transcript_segment.dart';
import '../export/calendar_service.dart';
import 'action_inbox.dart';

/// What is needed to name a recording.
typedef NameSource = ({
  DateTime? start,
  Future<Duration> Function() length,
  List<TranscriptSegment> segments,
  Map<String, String> speakerNames,
});

/// Names given to recordings by the app: the calendar event at that time, or
/// else a short topic from the AI. A name the user typed is part of the file
/// name and always wins.
class RecordingNames extends ChangeNotifier {
  RecordingNames({
    required this.config,
    required this.source,
    required this.calendar,
    NameService? service,
    ActionStore? store,
  }) : _service = service ?? NameService(),
       _store = store ?? ActionStore(fileName: 'names.json');

  final AiConfig Function() config;

  /// Null when the recording is gone or the user named it.
  final Future<NameSource?> Function(String recordingKey) source;
  final CalendarService calendar;
  final NameService _service;
  final ActionStore _store;

  /// Empty when no name fits, so the recording is not tried again.
  final Map<String, String> _names = {};
  final Set<String> _queue = {};
  bool _running = false;
  bool _disposed = false;
  Future<void> _loaded = Future.value();
  String? error;

  /// Goes up with every change, for caches that contain names.
  int revision = 0;

  String? operator [](String key) {
    final name = _names[key];
    return name == null || name.isEmpty ? null : name;
  }

  bool wasTried(String key) => _names.containsKey(key);
  int get left => _queue.length;

  Future<void> load() => _loaded = _load();

  Future<void> _load() async {
    try {
      final json = await _store.load();
      for (final entry in (json['names'] as Map? ?? const {}).entries) {
        _names.putIfAbsent(entry.key as String, () => entry.value as String);
      }
    } catch (error) {
      debugPrint('[Names] load failed: $error');
    }
    _notify();
  }

  void _notify() {
    if (_disposed) return;
    revision++;
    notifyListeners();
  }

  Future<void> _save() async {
    _notify();
    await _loaded;
    await _store.save({'names': _names});
  }

  /// Finds a name for the recording, replacing the one the app gave before.
  Future<void> name(String key) async {
    if (_disposed) return;
    _queue.add(key);
    error = null;
    _notify();
    if (_running) return;
    _running = true;
    try {
      await _loaded;
      while (!_disposed && _queue.isNotEmpty) {
        final next = _queue.first;
        try {
          final found = await _find(next);
          // Not in the queue any more when it was deleted meanwhile.
          if (_queue.remove(next) && found != null) _names[next] = found;
        } catch (e) {
          debugPrint('[Names] naming failed: $e');
          _queue.remove(next);
          error = e is AiException
              ? e.message
              : 'Could not name a recording. Please try again.';
        }
        await _save();
      }
    } finally {
      _running = false;
    }
  }

  /// Empty when no name fits, null when there was nothing to go by.
  Future<String?> _find(String key) async {
    final input = await source(key);
    if (input == null) return null;
    final start = input.start;
    if (start != null && await calendar.hasAccess()) {
      final end = start.add(await input.length());
      final event = await calendar.eventAt(start, end);
      if (event != null) return event;
    }
    if (!config().isConfigured ||
        input.segments.every((s) => s.text.trim().isEmpty)) {
      return null;
    }
    return await _service.suggest(
          config: config(),
          segments: input.segments,
          speakerNames: input.speakerNames,
        ) ??
        '';
  }

  Future<void> recordingDeleted(String key) async {
    final queued = _queue.remove(key);
    if (_names.remove(key) != null || queued) await _save();
  }

  @override
  void dispose() {
    _disposed = true;
    _service.dispose();
    super.dispose();
  }
}
