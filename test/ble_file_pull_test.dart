import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ble/ble_file_pull.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'completed BLE export preserves only highlight flags as milliseconds',
    () async {
      final packets = StreamController<DecodedPacket>();
      addTearDown(packets.close);
      final file = OfflineFileEntry(
        fileId: DateTime.now().microsecondsSinceEpoch,
        sizeBytes: 14640,
      );
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          packets.add(_packet(RxCmd.fileHeadId, Uint8List(10)));
          for (var i = 0; i < 732; i++) {
            final frame = _sliceFrame(i);
            frame[13] = switch (i) {
              0 => 2,
              460 => 1,
              731 => 4,
              _ => 0,
            };
            packets.add(_packet(RxCmd.fileSliceId, frame));
          }
          packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
        },
        crypto: DeviceCrypto(),
      );
      final path = await pull.pullFile(file);
      final audio = File(path);
      final highlights = File(
        '${audio.parent.path}/${file.fileId}.highlights.json',
      );
      addTearDown(() async {
        await audio.delete();
        if (await highlights.exists()) await highlights.delete();
      });
      expect(await audio.length(), 732 * 160);
      expect(jsonDecode(await highlights.readAsString()), [9200]);
    },
  );

  test('active BLE transfer can outlive the inactivity timeout', () async {
    final packets = StreamController<DecodedPacket>();
    final scheduledPackets = <Future<void>>[];
    final file = OfflineFileEntry(
      fileId: DateTime.now().microsecondsSinceEpoch,
      sizeBytes: 80, // 4 frames
    );
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(_packet(RxCmd.fileHeadId, Uint8List(10)));
        for (var i = 0; i < 4; i++) {
          scheduledPackets.add(
            Future<void>.delayed(Duration(milliseconds: 25 * (i + 1)), () {
              packets.add(_packet(RxCmd.fileSliceId, _sliceFrame(i)));
            }),
          );
        }
      },
      crypto: DeviceCrypto(),
    );

    final path = await pull.pullFile(
      file,
      timeout: const Duration(milliseconds: 50),
    );
    addTearDown(() async {
      await Future.wait(scheduledPackets);
      await packets.close();
      final output = File(path);
      if (await output.exists()) await output.delete();
    });

    expect(await File(path).length(), 640);
  });

  test(
    'list size is converted to payload bytes when no head key arrives',
    () async {
      final packets = StreamController<DecodedPacket>();
      final scheduled = <Future<void>>[];
      final file = OfflineFileEntry(fileId: 1700000001, sizeBytes: 160);
      final pull = BleFilePull(
        packets: packets.stream,
        write: (_) async {
          packets.add(_packet(RxCmd.fileHeadId, Uint8List(10)));
          for (var i = 0; i < 8; i++) {
            scheduled.add(
              Future<void>.delayed(Duration(milliseconds: 10 * (i + 1)), () {
                packets.add(_packet(RxCmd.fileSliceId, _sliceFrame(i)));
              }),
            );
          }
          scheduled.add(
            Future<void>.delayed(const Duration(milliseconds: 120), () {
              packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
            }),
          );
        },
        crypto: DeviceCrypto(),
      );

      final path = await pull.pullFile(file);
      addTearDown(() async {
        await Future.wait(scheduled);
        await packets.close();
        final output = File(path);
        if (await output.exists()) await output.delete();
      });

      expect(await File(path).length(), 8 * 160);
    },
  );

  test('head size is converted from transport to payload bytes', () async {
    final packets = StreamController<DecodedPacket>();
    final scheduled = <Future<void>>[];
    // The list deliberately reports fewer frames than the head.
    final file = OfflineFileEntry(fileId: 1700000002, sizeBytes: 20);
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(
          _packet(RxCmd.fileHeadId, _headFrame(file.fileId, 4 * 166)),
        );
        for (var i = 0; i < 4; i++) {
          scheduled.add(
            Future<void>.delayed(Duration(milliseconds: 10 * (i + 1)), () {
              packets.add(_packet(RxCmd.fileSliceId, _sliceFrame(i)));
            }),
          );
        }
      },
      crypto: DeviceCrypto(),
    );

    final path = await pull.pullFile(
      file,
      timeout: const Duration(milliseconds: 200),
    );
    addTearDown(() async {
      await Future.wait(scheduled);
      await packets.close();
      final output = File(path);
      if (await output.exists()) await output.delete();
    });

    expect(await File(path).length(), 4 * 160);
  });

  test('a head for another file is rejected', () async {
    final packets = StreamController<DecodedPacket>();
    final file = OfflineFileEntry(fileId: 1700000003, sizeBytes: 20);
    final pull = BleFilePull(
      packets: packets.stream,
      write: (_) async {
        packets.add(_packet(RxCmd.fileHeadId, _headFrame(1700000099, 166)));
        packets.add(_packet(RxCmd.fileSliceId, _sliceFrame(0)));
        packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
      },
      crypto: DeviceCrypto(),
    );
    addTearDown(packets.close);

    await expectLater(pull.pullFile(file), throwsStateError);
  });

  group('interrupted transfers', () {
    late Directory directory;
    late OfflineFileEntry file;
    late _Device device;
    late BleFilePull pull;
    var nextId = 1700001000;

    File part() => File(
      '${directory.path}/AnkerRecorder/exports/${file.fileId}.opus.part',
    );

    void start(int frames) {
      file = OfflineFileEntry(fileId: nextId++, sizeBytes: frames * 20);
      device = _Device(file, frames);
      pull = BleFilePull(
        packets: device.packets.stream,
        write: device.write,
        crypto: DeviceCrypto(),
      );
    }

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('ble-pull-');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => directory.path,
          );
    });

    tearDown(() async {
      await device.packets.close();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            null,
          );
      await directory.delete(recursive: true);
    });

    const quick = Duration(milliseconds: 60);

    test('a stalled transfer continues from the last byte', () async {
      start(500);
      device.stopAfter[0] = 200;
      device.marked.addAll([50, 300]);
      final path = await pull.pullFile(file, timeout: quick);
      expect(device.requests, [0, 200 * 166]);
      expect(await File(path).readAsBytes(), device.audio);
      final marks = File(
        '${directory.path}/AnkerRecorder/exports/${file.fileId}.highlights.json',
      );
      expect(jsonDecode(await marks.readAsString()), [1000, 6000]);
      expect(await part().exists(), isFalse);
    });

    test('a lost packet is asked for again', () async {
      start(100);
      device.lost.add(40);
      final path = await pull.pullFile(file, timeout: quick);
      expect(device.requests, [0, 40 * 166]);
      expect(await File(path).readAsBytes(), device.audio);
    });

    test('a later download continues after a failure', () async {
      start(100);
      for (var i = 0; i < 10; i++) {
        device.stopAfter[i] = i == 0 ? 30 : 0;
      }
      await expectLater(
        pull.pullFile(file, timeout: quick),
        throwsStateError,
      );
      expect(await part().length(), 30 * 160);
      expect(device.requests, hasLength(4));
      // The app was closed while half a frame was being written.
      await part().writeAsBytes(List.filled(70, 9), mode: FileMode.append);
      device.stopAfter.clear();
      final path = await pull.pullFile(file, timeout: quick);
      expect(device.requests.last, 30 * 166);
      expect(await File(path).readAsBytes(), device.audio);
    });

    test('a device that starts over does not duplicate audio', () async {
      start(100);
      await part().create(recursive: true);
      await part().writeAsBytes(device.audio.sublist(0, 20 * 160));
      final restarting = BleFilePull(
        packets: device.packets.stream,
        write: (frame) =>
            device.write([...frame]..fillRange(9, 13, 0)),
        crypto: DeviceCrypto(),
      );
      final path = await restarting.pullFile(file, timeout: quick);
      expect(await File(path).readAsBytes(), device.audio);
    });

    test('slices with impossible numbers are never written', () async {
      start(100);
      device.garbage = true;
      await expectLater(
        pull.pullFile(file, timeout: quick),
        throwsStateError,
      );
      expect(await part().length(), 0);
    });

    test('cancelling keeps what arrived', () async {
      start(100);
      device.stopAfter[0] = 60;
      final work = pull.pullFile(file);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      pull.cancel();
      await expectLater(work, throwsA(isA<BleFilePullCancelled>()));
      expect(await part().length(), 60 * 160);
    });
  });

  test('file list values map to frames, duration, and payload', () {
    final entry = OfflineFileEntry(fileId: 1, sizeBytes: 1032580);
    expect(entry.frameCount, 51629);
    expect(entry.durationMs, 1032580);
    expect(entry.payloadBytes, 51629 * 160);
    expect(OfflineFileEntry.payloadBytesForHeadSize(8570414), 51629 * 160);
  });
}

Uint8List _headFrame(int fileId, int headSize) {
  final raw = Uint8List(97);
  raw.setRange(9, 13, u32Le(fileId));
  raw.setRange(13, 17, u32Le(headSize));
  return raw;
}

DecodedPacket _packet(int commandId, Uint8List raw) {
  return DecodedPacket(
    raw: raw,
    statusByte: 1,
    cmdType: RxCmd.transportType,
    cmdId: commandId,
    payload: Uint8List(0),
  );
}

Uint8List _sliceFrame(int sequence) {
  final raw = Uint8List(175);
  final sequenceBytes = u32Le(sequence);
  raw.setRange(9, 13, sequenceBytes);
  raw[13] = 0;
  raw.fillRange(14, 174, sequence + 1);
  return raw;
}

/// A device that has [total] slices and sends them from the requested offset.
class _Device {
  _Device(this.file, this.total);

  final OfflineFileEntry file;
  final int total;
  final packets = StreamController<DecodedPacket>.broadcast();
  final requests = <int>[];

  /// Slices to send for each request, by request number; the rest send all.
  final stopAfter = <int, int>{};
  final lost = <int>{};
  final marked = <int>{};
  var garbage = false;

  Future<void> write(List<int> frame) async {
    final from = readU32Le(Uint8List.fromList(frame), 9);
    final request = requests.length;
    requests.add(from);
    // A slice of the previous request that was still on its way.
    if (from > 0) packets.add(_packet(RxCmd.fileSliceId, _slice(total - 1)));
    packets.add(_packet(RxCmd.fileHeadId, Uint8List(10)));
    final first = from ~/ 166;
    final count = stopAfter[request] ?? total;
    for (var i = first; i < total && i < first + count; i++) {
      if (request == 0 && lost.contains(i)) continue;
      packets.add(_packet(RxCmd.fileSliceId, _slice(i)));
    }
    if (!stopAfter.containsKey(request)) {
      packets.add(_packet(RxCmd.fileDoneId, Uint8List(10)));
    }
  }

  Uint8List _slice(int i) {
    final raw = Uint8List(175)..setRange(9, 13, u32Le(garbage ? 2537738086 : i));
    raw[13] = marked.contains(i) ? 1 : 0;
    raw.fillRange(14, 174, i % 251 + 1);
    return raw;
  }

  List<int> get audio => [
    for (var i = 0; i < total; i++) ...List.filled(160, i % 251 + 1),
  ];
}
