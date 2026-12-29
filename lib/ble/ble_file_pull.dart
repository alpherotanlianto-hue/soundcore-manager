import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart'
    show FlutterBluePlusException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../audio/recording_highlights.dart';
import '../crypto/device_crypto.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';

class BleFilePullCancelled implements Exception {
  const BleFilePullCancelled();
}

/// The device keeps sending one recording, whatever is asked for. It does so
/// while that recording is running or paused.
class OtherRecordingOpen extends StateError {
  OtherRecordingOpen(super.message);
}

/// The transfer ended early; what arrived is kept and can be continued.
class _Interrupted implements Exception {
  const _Interrupted(this.reason);
  final String reason;

  @override
  String toString() => 'interrupted ($reason)';
}

/// Pull one offline recording over BLE (0x1A/0x07 head → 0x08 slices → 0x0A done).
///
/// Prefer this for playback of small/medium files; use Wi‑Fi SoftAP for batch.
class BleFilePull {
  BleFilePull({
    required this.packets,
    required this.write,
    required this.crypto,
  });

  final Stream<DecodedPacket> packets;
  final Future<void> Function(List<int> frame) write;
  final DeviceCrypto crypto;
  bool _cancelled = false;
  Completer<void>? _cancelCompleter;

  void cancel() {
    _cancelled = true;
    final completer = _cancelCompleter;
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  void _log(String m) => debugPrint('[BlePull] $m');

  /// Downloads [file], continuing where an earlier attempt stopped.
  ///
  /// The data is collected in `<id>.opus.part`, which stays on disk when the
  /// transfer is interrupted. A stalled transfer is asked for again from the
  /// last byte received; it fails after [maxStalls] requests in a row that
  /// brought nothing new.
  Future<String> pullFile(
    OfflineFileEntry file, {
    // Maximum time without a file packet, not a cap on total transfer time.
    Duration timeout = const Duration(seconds: 20),
    int maxStalls = 3,
    void Function(int received, int expected)? onProgress,
  }) async {
    _cancelled = false;
    _cancelCompleter = Completer<void>();
    final dir = await _exportDir();
    final path = p.join(dir.path, '${file.fileId}.opus');
    final part = File('$path.part');
    final marks = File('$path.part.json');
    try {
      var stalls = 0;
      while (true) {
        final before = await _usableLength(part);
        try {
          final received = await _pullOnce(
            file,
            part,
            marks,
            from: before,
            timeout: timeout,
            // A second request for the same missing packet: go on without it.
            acceptGaps: stalls > 0,
            onProgress: onProgress,
          );
          final highlights = await _readMarks(marks);
          await part.rename(path);
          await _deleteIfPresent(marks);
          await _saveHighlights(path, file.fileId, highlights);
          _log('saved $path ($received bytes)');
          return path;
        } on _Interrupted catch (error) {
          final after = await _usableLength(part);
          stalls = after > before ? 0 : stalls + 1;
          _log('$error at $after bytes, stalls=$stalls');
          if (stalls >= maxStalls) {
            throw StateError(
              after == 0
                  ? 'No audio data received for ${file.fileId}. '
                        'Keep BLE connected and try again.'
                  : 'Incomplete BLE export: ${error.reason}',
            );
          }
        }
      }
    } finally {
      crypto.clearFile('${file.fileId}');
      _cancelCompleter = null;
    }
  }

  /// One request to the device. Returns the total bytes in [part], or throws
  /// [_Interrupted] when it ended early and can be continued.
  Future<int> _pullOnce(
    OfflineFileEntry file,
    File part,
    File marks, {
    required int from,
    required Duration timeout,
    required bool acceptGaps,
    void Function(int received, int expected)? onProgress,
  }) async {
    final fileIdStr = '${file.fileId}';
    crypto.clearFile(fileIdStr);
    if (from > 0) {
      final open = await part.open(mode: FileMode.append);
      await open.truncate(from);
      await open.close();
    }
    final sink = part.openWrite(
      mode: from > 0 ? FileMode.append : FileMode.write,
    );
    final firstFrame = from ~/ _frameBytes;
    final highlights = (from > 0 ? await _readMarks(marks) : <int>[])
      ..removeWhere((ms) => ms >= firstFrame * 20);
    var nextFrame = firstFrame;
    // Written in blocks: a write per frame is slow.
    final block = BytesBuilder(copy: false);
    var expected = file.payloadBytes;
    var decryptOn = false;
    var accepting = false;
    var gap = false;
    int? mismatchedHeadId;
    final head = Completer<void>();
    final finished = Completer<void>();
    var doneByDevice = false;
    final inactivity = Stopwatch()..start();
    void finish() {
      if (!finished.isCompleted) finished.complete();
    }

    final sub = packets.listen((pkt) {
      if (pkt.cmdType != RxCmd.transportType &&
          pkt.cmdType != RxCmd.transportTypeAlt) {
        return;
      }
      if (finished.isCompleted) return;
      if (pkt.cmdId == RxCmd.fileHeadId) {
        inactivity.reset();
        final secret = AudioFileSecretKey.parseFrame(pkt.raw);
        if (secret != null && secret.fileId != file.fileId) {
          // The device can answer with another file's head (for example while
          // a recording is active). Its key and slices do not belong here.
          mismatchedHeadId = secret.fileId;
          _log('head id=${secret.fileId} does not match ${file.fileId}');
          if (!head.isCompleted) head.complete();
          finish();
          return;
        }
        if (secret != null) {
          if (secret.fileSize > 0) {
            final size = OfflineFileEntry.payloadBytesForHeadSize(
              secret.fileSize,
            );
            // A continued transfer may announce only what is left.
            if (from == 0 || size > expected) expected = size;
          }
          decryptOn = crypto.initFileDecrypt(
            fileId: fileIdStr,
            encryptedFileKey: secret.encryptedFileKey,
            sessionNonce: secret.sessionNonce,
            nonce: secret.nonce,
          );
          _log('head id=${secret.fileId} size=$expected decrypt=$decryptOn');
        }
        accepting = true;
        if (!head.isCompleted) head.complete();
        return;
      }
      // Slices before the head are left over from an earlier request.
      if (!accepting) return;
      if (pkt.isFileSlice) {
        inactivity.reset();
        final raw = pkt.raw;
        var i = 9;
        while (raw.length - i >= 5 + _frameBytes) {
          final seq = readU32Le(raw, i);
          final flags = raw[i + 4];
          final start = i + 5;
          i = start + _frameBytes + 1;
          if (seq < nextFrame) continue; // already on disk
          // A number far ahead is not a gap but data read at a wrong place.
          if (seq > nextFrame &&
              (!acceptGaps || seq - nextFrame > _maxGapFrames)) {
            _log('slice $seq arrived, expected $nextFrame');
            gap = true;
            finish();
            return;
          }
          var chunk = Uint8List.fromList(
            Uint8List.sublistView(raw, start, start + _frameBytes),
          );
          if (decryptOn) {
            chunk =
                crypto.decryptChunk(
                  fileId: fileIdStr,
                  sequence: seq,
                  data: chunk,
                ) ??
                chunk;
          }
          // Silence for lost frames keeps the rest at the right time.
          if (seq > nextFrame) {
            block.add(Uint8List((seq - nextFrame) * _frameBytes));
          }
          // D3200 firmware 04.92 marks double taps with flag 0x01 in
          // the saved stream. Each Opus frame contributes 20 ms.
          if (flags == 0x01) {
            highlights.add(seq * 20);
            unawaited(_writeMarks(marks, highlights));
          }
          block.add(chunk);
          if (block.length >= 16 * 1024) sink.add(block.takeBytes());
          nextFrame = seq + 1;
        }
        final received = nextFrame * _frameBytes;
        onProgress?.call(received, expected);
        if (expected > 0 && received >= expected) finish();
        return;
      }
      if (pkt.cmdId == RxCmd.fileDoneId) {
        inactivity.reset();
        doneByDevice = true;
        finish();
      }
    });

    try {
      await write(
        DeviceCommands.startTransportAudioFile(
          fileId: file.fileId,
          alreadyTransferred: OfflineFileEntry.transportOffset(from),
          realtimeFlag: 0,
        ),
      );
      _log('requested file ${file.fileId} from $from');

      try {
        await Future.any([
          head.future,
          _cancelCompleter!.future,
        ]).timeout(const Duration(seconds: 15));
      } on TimeoutException {
        _log('no file head yet — waiting for slices');
        accepting = true;
      }

      while (!_cancelled &&
          !finished.isCompleted &&
          inactivity.elapsed < timeout) {
        final left = timeout - inactivity.elapsed;
        await Future.any([
          finished.future,
          _cancelCompleter!.future,
          Future<void>.delayed(left < _poll ? left : _poll),
        ]);
      }
    } on TimeoutException catch (error) {
      throw _Interrupted('$error');
    } on FlutterBluePlusException catch (error) {
      throw _Interrupted('$error');
    } finally {
      await sub.cancel();
      if (block.isNotEmpty) sink.add(block.takeBytes());
      await sink.flush();
      await sink.close();
    }

    if (_cancelled) throw const BleFilePullCancelled();
    _throwIfMismatchedHead(mismatchedHeadId, file.fileId);
    await _writeMarks(marks, highlights);
    final received = nextFrame * _frameBytes;
    if (received == 0) throw const _Interrupted('no data');
    if (gap) throw const _Interrupted('missing packet');
    // Only the device can say that a file is shorter than announced.
    if (received < expected &&
        (received < expected * 0.95 || !(doneByDevice || acceptGaps))) {
      throw _Interrupted(
        '${doneByDevice ? 'device stopped' : 'no packets'} '
        '$received/$expected bytes',
      );
    }
    return received;
  }

  static const _frameBytes = OfflineFileEntry.payloadBytesPerFrame;
  static const _maxGapFrames = 250; // 5 s
  static const _poll = Duration(milliseconds: 500);

  /// Whole frames on disk; the app may have been closed halfway through one.
  static Future<int> _usableLength(File part) async {
    if (!await part.exists()) return 0;
    return await part.length() ~/ _frameBytes * _frameBytes;
  }

  static Future<List<int>> _readMarks(File marks) async {
    try {
      return (jsonDecode(await marks.readAsString()) as List).cast<int>()
          .toList();
    } catch (_) {
      return [];
    }
  }

  static Future<void> _writeMarks(File marks, List<int> highlights) async {
    try {
      if (highlights.isEmpty) {
        await _deleteIfPresent(marks);
      } else {
        marks.writeAsStringSync(jsonEncode(highlights));
      }
    } on FileSystemException catch (_) {}
  }

  static Future<void> _deleteIfPresent(File file) async {
    if (await file.exists()) await file.delete();
  }

  static void _throwIfMismatchedHead(int? headId, int requestedId) {
    if (headId == null) return;
    throw OtherRecordingOpen(
      'Device returned data for another file ($headId), not $requestedId. '
      'Retry after the recording ends.',
    );
  }

  Future<void> _saveHighlights(
    String path,
    int fileId,
    List<int> highlights,
  ) async {
    final file = recordingHighlightsFile(path, fileId);
    try {
      if (highlights.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      final staged = File('${file.path}.tmp');
      try {
        await staged.writeAsString(jsonEncode(highlights), flush: true);
        await staged.rename(file.path);
      } finally {
        if (await staged.exists()) await staged.delete();
      }
    } on FileSystemException catch (error) {
      _log('could not save highlights for $fileId: $error');
    }
  }

  Future<Directory> _exportDir() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    final dir = Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }
}
