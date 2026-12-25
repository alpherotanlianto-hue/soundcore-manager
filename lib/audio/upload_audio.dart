import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'ogg_opus.dart';

/// Audio ready to be uploaded for transcription.
class UploadAudio {
  const UploadAudio(this.path, {this.temporary = false});

  final String path;

  /// Whether [path] is a compressed copy that [dispose] removes again.
  final bool temporary;

  Future<void> dispose() async {
    if (!temporary) return;
    try {
      await File(path).parent.delete(recursive: true);
    } catch (_) {
      // The system clears its temporary folder by itself.
    }
  }
}

/// WAV files smaller than this are uploaded as they are.
const int _compressAbove = 4 * 1024 * 1024;

/// Compresses a large WAV to mono Opus, about 20 times smaller, so that it can
/// be uploaded over a slow connection. The timing stays the same, which the
/// transcript's word times depend on. Falls back to the original file.
Future<UploadAudio> compressForUpload(String path) async {
  final original = UploadAudio(path);
  final file = File(path);
  if (await file.length() < _compressAbove) return original;
  final handle = await file.open();
  try {
    if (!OggOpus.isWav(await handle.read(16))) return original;
  } finally {
    await handle.close();
  }

  Directory? dir;
  try {
    dir = await Directory.systemTemp.createTemp('upload');
    final out = p.join(dir.path, '${p.basenameWithoutExtension(path)}.ogg');
    final session = await FFmpegKit.executeWithArguments([
      '-y', '-i', path, '-vn', '-ac', '1', '-ar', '48000', //
      '-c:a', 'libopus', '-b:a', '32k', out,
    ]);
    final result = File(out);
    if (ReturnCode.isSuccess(await session.getReturnCode()) &&
        await result.exists() &&
        await result.length() > 64) {
      debugPrint('[Upload] ${await file.length()}B -> ${await result.length()}B');
      return UploadAudio(out, temporary: true);
    }
    debugPrint('[Upload] compression failed, sending the original');
  } catch (e) {
    debugPrint('[Upload] compression unavailable: $e');
  }
  try {
    await dir?.delete(recursive: true);
  } catch (_) {}
  return original;
}
