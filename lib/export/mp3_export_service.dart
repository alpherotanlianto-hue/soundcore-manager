import 'dart:async';

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';

/// Outcome of an MP3 conversion.
enum Mp3ConvertStatus { success, cancelled, failed }

/// Converts a playable audio file to MP3 (128 kbit, LAME) using FFmpegKit.
///
/// The command runs natively (not on the UI thread). Call [run] and pass an
/// [onProgress] callback for FFmpegKit statistics; [cancel] stops the running
/// session (the caller is responsible for deleting the partial output file).
class Mp3Converter {
  Mp3Converter({required this.sourcePath, required this.outputPath});

  final String sourcePath;
  final String outputPath;

  int? _sessionId;

  Future<Mp3ConvertStatus> run({void Function(int processedMs)? onProgress}) {
    final command =
        "-i '${sourcePath.replaceAll("'", r"'\''")}' "
        "-c:a libmp3lame -b:a 128k "
        "'${outputPath.replaceAll("'", r"'\''")}'";
    final completer = Completer<Mp3ConvertStatus>();
    unawaited(
      FFmpegKit.executeAsync(
        command,
        (session) async {
          try {
            final returnCode = await session.getReturnCode();
            if (ReturnCode.isCancel(returnCode)) {
              if (!completer.isCompleted) {
                completer.complete(Mp3ConvertStatus.cancelled);
              }
            } else if (ReturnCode.isSuccess(returnCode)) {
              if (!completer.isCompleted) {
                completer.complete(Mp3ConvertStatus.success);
              }
            } else {
              if (!completer.isCompleted) {
                completer.complete(Mp3ConvertStatus.failed);
              }
            }
          } catch (_) {
            if (!completer.isCompleted) {
              completer.complete(Mp3ConvertStatus.failed);
            }
          }
        },
        null,
        (statistics) => onProgress?.call(statistics.getTime()),
      ).then((session) {
        _sessionId = session.getSessionId();
      }).catchError((Object _) {
        if (!completer.isCompleted) completer.complete(Mp3ConvertStatus.failed);
      }),
    );
    return completer.future;
  }

  Future<void> cancel() async {
    final id = _sessionId;
    if (id != null) await FFmpegKit.cancel(id);
  }
}
