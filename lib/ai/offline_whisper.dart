import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffmpeg_kit_flutter_new_audio/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_audio/return_code.dart';
import 'package:path/path.dart' as p;
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import '../audio/ogg_opus.dart';
import 'offline_models.dart';
import 'stt_types.dart';
import 'transcript_segment.dart';

/// A failure of offline transcription with a message for the user.
class OfflineWhisperException implements Exception {
  const OfflineWhisperException(this.message);

  final String message;

  @override
  String toString() => message;
}

const _sampleRate = 16000;

/// Whisper reads at most 30 seconds at a time.
const _maxChunkSeconds = 28;

/// A stretch of speech, in samples from the start of the recording.
typedef SpeechSpan = ({int start, int end});

/// Transcribes recordings on this device with Whisper. Nothing is uploaded.
/// It gives the time of each paragraph, but no word times or speakers.
class OfflineWhisperService {
  /// [libraryPath] is the folder with the native library, for tests.
  OfflineWhisperService({this.libraryPath});

  final String? libraryPath;

  Future<SttResult> transcribePath(
    String path, {
    required OfflineModelFiles files,
    String? language,
    int threads = 4,
    SttFileProgressCallback? onProgress,
    bool Function()? isCurrent,
  }) async {
    onProgress?.call(const SttFileProgress(SttFileStage.preparing));
    final dir = await Directory.systemTemp.createTemp('offline');
    try {
      final wav = p.join(dir.path, 'audio.wav');
      final session = await FFmpegKit.executeWithArguments([
        '-y', '-i', await OggOpus.ensurePlayable(path), '-vn', //
        '-ac', '1', '-ar', '$_sampleRate', '-c:a', 'pcm_s16le', wav,
      ]);
      if (!ReturnCode.isSuccess(await session.getReturnCode())) {
        throw const OfflineWhisperException(
          'The recording is too short or damaged to transcribe.',
        );
      }
      final segments = await transcribeWav(
        wav,
        files: files,
        language: language,
        threads: threads,
        onProgress: onProgress,
        isCurrent: isCurrent,
      );
      return SttResult(
        text: normalizeSttText(renderSegmentsText(segments)),
        sourcePath: path,
        language: language,
        segments: segments,
      );
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {
        // The system clears its temporary folder by itself.
      }
    }
  }

  /// Transcribes a 16 kHz mono 16-bit WAV in a separate isolate. Stops after
  /// the current chunk when [isCurrent] turns false.
  Future<List<TranscriptSegment>> transcribeWav(
    String wav, {
    required OfflineModelFiles files,
    String? language,
    int threads = 4,
    SttFileProgressCallback? onProgress,
    bool Function()? isCurrent,
  }) async {
    final messages = ReceivePort();
    final segments = <TranscriptSegment>[];
    await Isolate.spawn(
      _run,
      _Job(
        reply: messages.sendPort,
        wav: wav,
        files: files,
        language: language ?? '',
        threads: threads,
        libraryPath: libraryPath,
      ),
      onError: messages.sendPort,
      onExit: messages.sendPort,
    );
    Object? error;
    await for (final message in messages) {
      switch (message) {
        case SendPort control:
          // Sent before each chunk; the worker waits for the answer.
          control.send(isCurrent?.call() ?? true);
        case (final double done, final TranscriptSegment? segment):
          if (segment != null) segments.add(segment);
          onProgress?.call(
            SttFileProgress(
              SttFileStage.processing,
              uploadedBytes: (done * 1000).round(),
              totalBytes: 1000,
            ),
          );
        case [final Object? failure, _]:
          error = failure;
        case null:
          messages.close();
      }
    }
    if (error != null) {
      throw const OfflineWhisperException(
        'Offline transcription failed. Close other apps and try again, or '
        'choose the smaller model in Settings.',
      );
    }
    return [
      for (final (i, segment) in segments.indexed)
        TranscriptSegment(
          id: i,
          startMs: segment.startMs,
          endMs: segment.endMs,
          speaker: '',
          text: segment.text,
        ),
    ];
  }
}

class _Job {
  const _Job({
    required this.reply,
    required this.wav,
    required this.files,
    required this.language,
    required this.threads,
    required this.libraryPath,
  });

  final SendPort reply;
  final String wav;
  final OfflineModelFiles files;
  final String language;
  final int threads;
  final String? libraryPath;
}

Future<void> _run(_Job job) async {
  sherpa.initBindings(job.libraryPath);
  final file = await File(job.wav).open();
  sherpa.OfflineRecognizer? recognizer;
  try {
    final offset = await _dataOffset(file);
    final total = (await file.length() - offset) ~/ 2;

    Future<Float32List> read(int from, int to) async {
      await file.setPosition(offset + from * 2);
      final bytes = await file.read((math.min(to, total) - from) * 2);
      final data = ByteData.sublistView(bytes);
      return Float32List.fromList([
        for (var i = 0; i + 1 < bytes.length; i += 2)
          data.getInt16(i, Endian.little) / 32768,
      ]);
    }

    final spans = joinSpeech(
      await _findSpeech(job.files.voiceDetector, total, read),
    );
    if (spans.isEmpty) return;
    recognizer = sherpa.OfflineRecognizer(
      sherpa.OfflineRecognizerConfig(
        model: sherpa.OfflineModelConfig(
          whisper: sherpa.OfflineWhisperModelConfig(
            encoder: job.files.encoder,
            decoder: job.files.decoder,
            language: job.language,
            task: 'transcribe',
            // Leave tailPaddings alone: less silence is only 10% faster and
            // made noisy speech worse.
          ),
          tokens: job.files.tokens,
          modelType: 'whisper',
          numThreads: job.threads,
          debug: false,
        ),
      ),
    );
    for (final span in spans) {
      final answer = ReceivePort();
      job.reply.send(answer.sendPort);
      if (await answer.first != true) return;
      // Whisper loses the first sound of a word when it is cut close.
      final from = math.max(0, span.start - _sampleRate ~/ 5);
      final to = math.min(total, span.end + _sampleRate ~/ 5);
      final stream = recognizer.createStream()
        ..acceptWaveform(samples: await read(from, to), sampleRate: _sampleRate)
        // The default of 6 cuts off fast speech, Indonesian above all.
        ..setOption(key: 'max_tokens_per_second', value: '12');
      recognizer.decode(stream);
      final text = cleanWhisperText(recognizer.getResult(stream).text);
      stream.free();
      job.reply.send((
        span.end / total,
        text.isEmpty
            ? null
            : TranscriptSegment(
                id: 0,
                startMs: span.start * 1000 ~/ _sampleRate,
                endMs: span.end * 1000 ~/ _sampleRate,
                speaker: '',
                text: text,
              ),
      ));
    }
  } finally {
    recognizer?.free();
    await file.close();
  }
}

/// Position of the samples in a WAV file.
Future<int> _dataOffset(RandomAccessFile file) async {
  await file.setPosition(0);
  final head = await file.read(4096);
  final data = ByteData.sublistView(head);
  var at = 12;
  while (at + 8 <= head.length) {
    if (String.fromCharCodes(head, at, at + 4) == 'data') return at + 8;
    final size = data.getUint32(at + 4, Endian.little);
    at += 8 + size + (size & 1);
  }
  throw const FormatException('No audio in WAV');
}

Future<List<SpeechSpan>> _findSpeech(
  String model,
  int total,
  Future<Float32List> Function(int from, int to) read,
) async {
  const window = 512;
  final detector = sherpa.VoiceActivityDetector(
    config: sherpa.VadModelConfig(
      sileroVad: sherpa.SileroVadModelConfig(
        model: model,
        minSilenceDuration: 0.4,
        maxSpeechDuration: _maxChunkSeconds - 4,
      ),
      sampleRate: _sampleRate,
      numThreads: 1,
      debug: false,
    ),
    bufferSizeInSeconds: 60,
  );
  final spans = <SpeechSpan>[];
  void collect() {
    while (!detector.isEmpty()) {
      final segment = detector.front();
      spans.add((
        start: segment.start,
        end: segment.start + segment.samples.length,
      ));
      detector.pop();
    }
  }

  try {
    const block = window * 300;
    for (var at = 0; at < total; at += block) {
      final samples = await read(at, at + block);
      for (var i = 0; i + window <= samples.length; i += window) {
        detector.acceptWaveform(
          Float32List.sublistView(samples, i, i + window),
        );
      }
      collect();
    }
    detector.flush();
    collect();
  } finally {
    detector.free();
  }
  return spans;
}

/// Joins stretches of speech so that Whisper hears whole sentences, up to
/// [seconds]. A pause of [pauseSeconds] starts a new paragraph.
List<SpeechSpan> joinSpeech(
  List<SpeechSpan> spans, {
  double seconds = 25,
  double pauseSeconds = 1.5,
}) {
  final joined = <SpeechSpan>[];
  for (final span in spans) {
    if (joined.isNotEmpty) {
      final last = joined.last;
      if (span.start - last.end < pauseSeconds * _sampleRate &&
          span.end - last.start <= seconds * _sampleRate) {
        joined.last = (start: last.start, end: span.end);
        continue;
      }
    }
    joined.add(span);
  }
  return joined;
}

final _noise = RegExp(r'^\s*[\[(][^\])]*[\])]\s*$');

final _letters = RegExp(r'[\p{L}\p{N}]', unicode: true);

/// Drops notes such as "[Music]", stray symbols and phrases that Whisper repeats endlessly
/// when it cannot make out the speech.
String cleanWhisperText(String raw) {
  final text = raw.trim();
  if (_noise.hasMatch(text) || !_letters.hasMatch(text)) return '';
  return text.replaceAllMapped(
    RegExp(r'(.{2,60}?)\1{4,}', dotAll: true),
    (match) => match.group(1)!,
  );
}
