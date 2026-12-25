import 'dart:typed_data';

import 'package:anker_recorder/audio/ogg_opus.dart';
import 'package:flutter_test/flutter_test.dart';

int _crc32NonReflected(List<int> data) {
  var crc = 0;
  for (final byte in data) {
    crc ^= (byte & 0xFF) << 24;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 0x80000000) != 0
          ? ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
          : (crc << 1) & 0xFFFFFFFF;
    }
  }
  return crc;
}

void main() {
  test('muxRawFrames round-trips raw frames into a valid Ogg Opus stream', () {
    final raw = Uint8List.fromList(
      List.generate(160 * 51, (i) => (i * 13 + 7) & 0xFF),
    );
    final ogg = OggOpus.muxRawFrames(raw);
    expect(OggOpus.isOgg(ogg), isTrue);
    expect(OggOpus.isWav(ogg), isFalse);
    expect(ogg.length, greaterThan(28));
    final text = String.fromCharCodes(ogg);
    expect(text.substring(0, 4), 'OggS');
    expect(text, contains('OpusHead'));
    expect(text, contains('OpusTags'));
  });

  test('Ogg page CRC is self-consistent (non-reflected CRC-32)', () {
    final raw = Uint8List.fromList(List.filled(160 * 10, 0x5A));
    final ogg = OggOpus.muxRawFrames(raw);
    // First page: 27-byte header + N segment-table bytes + body.
    final segCount = ogg[26];
    var bodyLen = 0;
    for (var i = 0; i < segCount; i++) {
      bodyLen += ogg[27 + i];
    }
    final pageLen = 27 + segCount + bodyLen;
    final page = Uint8List.fromList(ogg.sublist(0, pageLen));
    final stored = page[22] |
        (page[23] << 8) |
        (page[24] << 16) |
        (page[25] << 24);
    page[22] = 0;
    page[23] = 0;
    page[24] = 0;
    page[25] = 0;
    expect(_crc32NonReflected(page) & 0xFFFFFFFF, stored & 0xFFFFFFFF);
  });
}
