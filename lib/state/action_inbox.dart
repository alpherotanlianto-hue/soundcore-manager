import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../ai/action_service.dart';
import '../ai/ai_client.dart';
import '../ai/transcript_segment.dart';
import '../export/calendar_service.dart';

enum ActionStatus {
  /// Found by the AI and waiting for the user to add or skip it.
  suggested,
  open,
  done,

  /// Kept so that scanning the recording again does not bring it back.
  skipped,
}

class ActionItem {
  const ActionItem({
    required this.id,
    required this.recordingKey,
    required this.title,
    required this.evidence,
    this.owner,
    this.whenSaid,
    this.due,
    this.hasTime = false,
    this.durationMinutes,
    this.status = ActionStatus.suggested,
    this.calendarId,
    this.eventId,
  });

  final String id;
  final String recordingKey;
  final String title;
  final String evidence;
  final String? owner;
  final String? whenSaid;
  final DateTime? due;
  final bool hasTime;
  final int? durationMinutes;
  final ActionStatus status;

  /// Set once the item is in the phone's calendar.
  final String? calendarId;
  final String? eventId;

  bool get inCalendar => eventId != null;

  /// All-day items are overdue only once their day has ended.
  bool isPast(DateTime now) {
    final due = this.due;
    if (due == null) return false;
    return hasTime
        ? due.isBefore(now)
        : due.isBefore(DateTime(now.year, now.month, now.day));
  }

  ActionItem copyWith({
    String? recordingKey,
    String? title,
    DateTime? Function()? due,
    bool? hasTime,
    ActionStatus? status,
    String? calendarId,
    String? eventId,
  }) => ActionItem(
    id: id,
    recordingKey: recordingKey ?? this.recordingKey,
    title: title ?? this.title,
    evidence: evidence,
    owner: owner,
    whenSaid: whenSaid,
    due: due == null ? this.due : due(),
    hasTime: hasTime ?? this.hasTime,
    durationMinutes: durationMinutes,
    status: status ?? this.status,
    calendarId: calendarId ?? this.calendarId,
    eventId: eventId ?? this.eventId,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'recordingKey': recordingKey,
    'title': title,
    'evidence': evidence,
    'owner': owner,
    'whenSaid': whenSaid,
    'due': due?.toIso8601String(),
    'hasTime': hasTime,
    'durationMinutes': durationMinutes,
    'status': status.name,
    'calendarId': calendarId,
    'eventId': eventId,
  };

  factory ActionItem.fromJson(Map<String, dynamic> json) => ActionItem(
    id: json['id'] as String,
    recordingKey: json['recordingKey'] as String,
    title: json['title'] as String,
    evidence: json['evidence'] as String,
    owner: json['owner'] as String?,
    whenSaid: json['whenSaid'] as String?,
    due: DateTime.tryParse(json['due'] as String? ?? ''),
    hasTime: json['hasTime'] == true,
    durationMinutes: json['durationMinutes'] as int?,
    status: ActionStatus.values.byName(json['status'] as String),
    calendarId: json['calendarId'] as String?,
    eventId: json['eventId'] as String?,
  );
}

/// What the scanner needs to know about a recording.
typedef ActionSource = ({
  List<TranscriptSegment> segments,
  Map<String, String> speakerNames,
  DateTime? recordedAt,
});

/// Reads and writes a small JSON file. Tests keep it in memory.
class ActionStore {
  ActionStore({this.inMemory = false, this.fileName = 'actions.json'});

  final String fileName;

  final bool inMemory;
  Future<void> _pendingSave = Future.value();

  Future<File> _file() async {
    final base = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'AnkerRecorder'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return File(p.join(dir.path, fileName));
  }

  Future<Map<String, dynamic>> load() async {
    if (inMemory) return const {};
    final file = await _file();
    if (!await file.exists()) return const {};
    try {
      return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    } on FormatException catch (error) {
      debugPrint('[Actions] unreadable file kept aside: $error');
      await file.rename('${file.path}.broken');
      return const {};
    }
  }

  Future<void> save(Map<String, dynamic> json) {
    if (inMemory) return Future.value();
    final text = jsonEncode(json);
    return _pendingSave = _pendingSave.then((_) async {
      try {
        final file = await _file();
        final temporary = File('${file.path}.tmp');
        await temporary.writeAsString(text, flush: true);
        await temporary.rename(file.path);
      } catch (error) {
        debugPrint('[Actions] save failed: $error');
      }
    });
  }
}

/// To-dos found in all recordings, and the queue of recordings to scan.
class ActionInbox extends ChangeNotifier {
  ActionInbox({
    required this.config,
    required this.source,
    ActionService? service,
    ActionStore? store,
    CalendarService? calendar,
    this.onFound,
  }) : _service = service ?? ActionService(),
       _store = store ?? ActionStore(),
       calendar = calendar ?? CalendarService();

  final AiConfig Function() config;
  final ActionSource Function(String recordingKey) source;
  final CalendarService calendar;

  /// Called with the items that still wait for review after a scan the user
  /// did not start.
  final void Function(List<ActionItem> waiting)? onFound;

  final ActionService _service;
  final ActionStore _store;

  List<ActionItem> _items = [];

  /// Fingerprint of the transcript each recording was last scanned with.
  final Map<String, String> _scanned = {};

  /// Recordings to scan; the value tells whether the user asked for it.
  /// Saved, so a scan interrupted by closing the app is picked up again.
  final Map<String, bool> _queue = {};
  final Map<String, String> _errors = {};

  /// Recordings that had their turn in the current run. Failed ones stay
  /// queued for the next app start instead of being retried in a loop.
  final Set<String> _tried = {};
  String? _scanning;
  bool _running = false;
  bool _disposed = false;
  Future<void> _loaded = Future.value();

  /// Calendar that new events go to, once chosen.
  String? calendarId;
  String? calendarName;

  List<ActionItem> withStatus(ActionStatus status) => [
    for (final item in _items)
      if (item.status == status) item,
  ];

  /// Items to show with one recording.
  List<ActionItem> forRecording(String key) => [
    for (final item in _items)
      if (item.recordingKey == key && item.status != ActionStatus.skipped) item,
  ];

  ActionItem? item(String id) =>
      _items.where((item) => item.id == id).firstOrNull;

  bool isScanned(String key) => _scanned.containsKey(key);
  bool isScanning(String key) => _scanning == key || _queue.containsKey(key);
  int get scansLeft => _queue.length;
  bool get isBusy => _scanning != null;
  String? errorFor(String key) => _errors[key];

  /// The most recent problem, for the list of all recordings.
  String? get lastError => _errors.values.lastOrNull;

  Future<void> load() => _loaded = _load();

  Future<void> _load() async {
    try {
      final json = await _store.load();
      if (_disposed) return;
      _items = [
        for (final raw in json['items'] as List? ?? const [])
          ActionItem.fromJson(Map<String, dynamic>.from(raw as Map)),
        ..._items,
      ];
      _scanned.addAll(
        Map<String, String>.from(json['scanned'] as Map? ?? const {}),
      );
      for (final key in json['queue'] as List? ?? const []) {
        _queue.putIfAbsent(key as String, () => false);
      }
      calendarId ??= json['calendarId'] as String?;
      calendarName ??= json['calendarName'] as String?;
    } catch (error) {
      debugPrint('[Actions] load failed: $error');
    }
    if (!_disposed) notifyListeners();
  }

  /// Picks up scans left over from the last run.
  void resume() => unawaited(_run());

  Future<void> _changed() async {
    if (_disposed) return;
    notifyListeners();
    await _loaded;
    await _store.save({
      'items': [for (final item in _items) item.toJson()],
      'scanned': _scanned,
      'queue': _queue.keys.toList(),
      'calendarId': calendarId,
      'calendarName': calendarName,
    });
  }

  /// Queues a scan. Unless [manual], an unchanged transcript is not sent to
  /// the AI a second time.
  Future<void> scan(String key, {bool manual = false}) async {
    if (_disposed) return;
    _queue[key] = manual || (_queue[key] ?? false);
    _errors.remove(key);
    _tried.remove(key);
    await _changed();
    await _run();
  }

  Future<void> _run() async {
    if (_running) return;
    _running = true;
    try {
      await _loaded;
      while (!_disposed) {
        final key = _queue.keys.where((k) => !_tried.contains(k)).firstOrNull;
        if (key == null) break;
        _tried.add(key);
        await _scan(key, manual: _queue[key]!);
      }
    } finally {
      _running = false;
    }
  }

  Future<void> _scan(String key, {required bool manual}) async {
    final input = source(key);
    final fingerprint = _fingerprint(input);
    if (fingerprint == null || (!manual && _scanned[key] == fingerprint)) {
      _queue.remove(key);
      await _changed();
      return;
    }
    _scanning = key;
    notifyListeners();
    try {
      final found = await _service.find(
        config: config(),
        segments: input.segments,
        speakerNames: input.speakerNames,
        recordedAt: input.recordedAt,
      );
      // Deleted while the request was running.
      if (_disposed || !_queue.containsKey(key)) return;
      // The transcript changed meanwhile, so go again with the new one.
      if (_fingerprint(source(key)) != fingerprint) {
        _tried.remove(key);
        return;
      }
      final added = _merge(key, found);
      _scanned[key] = fingerprint;
      _queue.remove(key);
      if (!manual && added > 0) onFound?.call(withStatus(ActionStatus.suggested));
    } on AiException catch (error) {
      _failed(key, error.message, manual);
    } catch (error) {
      debugPrint('[Actions] scan failed: $error');
      _failed(key, 'Could not look for actions. Please try again.', manual);
    } finally {
      _scanning = null;
      await _changed();
    }
  }

  /// Null when there is nothing to read.
  static String? _fingerprint(ActionSource input) {
    final text = input.segments.map((s) => s.text).join('\n').trim();
    return text.isEmpty ? null : sha256.convert(utf8.encode(text)).toString();
  }

  void _failed(String key, String message, bool manual) {
    if (!_queue.containsKey(key)) return;
    _errors[key] = message;
    // The user saw the error and can press the button again.
    if (manual) _queue.remove(key);
  }

  /// Replaces the recording's unreviewed items; reviewed ones are never
  /// changed or suggested again. Returns how many are waiting for review.
  int _merge(String key, List<FoundAction> found) {
    _items.removeWhere(
      (item) =>
          item.recordingKey == key && item.status == ActionStatus.suggested,
    );
    final kept = _items.where((item) => item.recordingKey == key).toList();
    final known = {
      for (final item in kept) ...[
        ActionService.normalize(item.title),
        ActionService.normalize(item.evidence),
      ],
    };
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final fresh = [
      for (final (index, action) in found.indexed)
        if (!known.contains(ActionService.normalize(action.title)) &&
            !known.contains(ActionService.normalize(action.evidence)))
          ActionItem(
            id: '$stamp-$index',
            recordingKey: key,
            title: action.title,
            evidence: action.evidence,
            owner: action.owner,
            whenSaid: action.whenSaid,
            due: action.due,
            hasTime: action.hasTime,
            durationMinutes: action.durationMinutes,
          ),
    ];
    _items.addAll(fresh);
    return fresh.length;
  }

  Future<void> _replace(ActionItem item) async {
    final index = _items.indexWhere((other) => other.id == item.id);
    if (index < 0) return;
    _items[index] = item;
    await _changed();
  }

  Future<void> setStatus(String id, ActionStatus status) async {
    final current = item(id);
    if (current != null) await _replace(current.copyWith(status: status));
  }

  final Set<String> _saving = {};

  /// Puts [edited] on the to-do list and, if asked, in the chosen calendar.
  /// Nothing changes when the calendar refuses the event.
  Future<void> accept(ActionItem edited, {required bool toCalendar}) async {
    // A second tap while the first is still saving would add the event twice.
    if (!_saving.add(edited.id)) return;
    try {
      var saved = edited.status == ActionStatus.done
          ? edited
          : edited.copyWith(status: ActionStatus.open);
      if (toCalendar && edited.due != null) {
        final target = edited.calendarId ?? calendarId;
        if (target == null) {
          throw const CalendarException('Choose a calendar first.');
        }
        final eventId = await calendar.save(edited, target);
        saved = saved.copyWith(calendarId: target, eventId: eventId);
      }
      await _replace(saved);
    } finally {
      _saving.remove(edited.id);
    }
  }

  Future<void> chooseCalendar(String id, String name) {
    calendarId = id;
    calendarName = name;
    return _changed();
  }

  /// Drops what was not reviewed yet. To-dos the user added stay.
  Future<void> recordingDeleted(String key) {
    _items.removeWhere(
      (item) =>
          item.recordingKey == key &&
          (item.status == ActionStatus.suggested ||
              item.status == ActionStatus.skipped),
    );
    _scanned.remove(key);
    _queue.remove(key);
    _errors.remove(key);
    return _changed();
  }

  Future<void> recordingRenamed(String oldKey, String newKey) {
    _items = [
      for (final item in _items)
        item.recordingKey == oldKey
            ? item.copyWith(recordingKey: newKey)
            : item,
    ];
    final fingerprint = _scanned.remove(oldKey);
    if (fingerprint != null) _scanned[newKey] = fingerprint;
    final queued = _queue.remove(oldKey);
    if (queued != null) _queue[newKey] = queued;
    return _changed();
  }

  @override
  void dispose() {
    _disposed = true;
    _service.dispose();
    super.dispose();
  }
}
