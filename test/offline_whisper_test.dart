import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/ai/offline_models.dart';
import 'package:anker_recorder/ai/offline_whisper.dart';
import 'package:anker_recorder/ai/stt_types.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/recording.dart';
import 'package:anker_recorder/ui/screens/settings_screen.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:provider/provider.dart';

final _content = <String, Uint8List>{
  for (final name in [
    'silero_vad.onnx',
    'small-encoder.int8.onnx',
    'small-decoder.int8.onnx',
    'small-tokens.txt',
    'base-encoder.int8.onnx',
  ])
    name: Uint8List.fromList(utf8.encode(name * 50)),
};

List<OfflineModelFile> _files(OfflineModel model) => [
  for (final MapEntry(key: name, value: bytes) in _content.entries)
    if (name.startsWith('silero') || name.startsWith(model.id))
      OfflineModelFile(
        name,
        'https://models.test/$name',
        bytes.length,
        '${sha256.convert(bytes)}',
      ),
];

Uint8List _bytesFor(http.BaseRequest request) =>
    _content[request.url.pathSegments.last]!;

class _Offline extends OfflineWhisperService {
  final languages = <String?>[];
  final result = Completer<void>();

  @override
  Future<SttResult> transcribePath(
    String path, {
    required OfflineModelFiles files,
    String? language,
    int threads = 4,
    SttFileProgressCallback? onProgress,
    bool Function()? isCurrent,
  }) async {
    languages.add(language);
    await result.future;
    return const SttResult(
      text: 'Halo semua',
      segments: [
        TranscriptSegment(
          id: 0,
          startMs: 0,
          endMs: 900,
          speaker: '',
          text: 'Halo semua',
        ),
      ],
    );
  }
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('models'));
  tearDown(() => dir.delete(recursive: true));

  OfflineModelStore store(http.Client client) => OfflineModelStore(
    folder: () async => dir.path,
    client: client,
    sources: _files,
  );

  test('speech is joined up to a length and split at pauses', () {
    SpeechSpan span(double from, double to) =>
        (start: (from * 16000).round(), end: (to * 16000).round());
    expect(
      joinSpeech([span(0, 5), span(5.5, 12), span(12.4, 24), span(24.5, 30)]),
      [span(0, 24), span(24.5, 30)],
    );
    expect(joinSpeech([span(0, 2), span(4, 6)]), [span(0, 2), span(4, 6)]);
    expect(joinSpeech([span(0, 24)]), [span(0, 24)]);
    expect(joinSpeech([]), isEmpty);
  });

  test('endless repeats and sound notes are removed, normal text is not', () {
    expect(cleanWhisperText(' [Music] '), '');
    expect(cleanWhisperText('(suara musik)'), '');
    expect(cleanWhisperText('\u0F3C \u0F3C'), '');
    expect(cleanWhisperText('- ...'), '');
    expect(cleanWhisperText('10'), '10');
    expect(cleanWhisperText('好的'), '好的');
    expect(
      cleanWhisperText('Halo. ${'apa yang ada? ' * 8}'),
      startsWith('Halo. apa yang ada?'),
    );
    expect(
      cleanWhisperText('Halo. ${'apa yang ada? ' * 8}').length,
      lessThan(40),
    );
    for (final text in [
      'Oke, oke, oke. Iya, iya.',
      'Gaji 50.000.000 rupiah (kotor) per tahun.',
      '谢谢谢谢',
    ]) {
      expect(cleanWhisperText(text), text);
    }
  });

  test(
    'a model is downloaded once, checked, found again and removed',
    () async {
      var requests = 0;
      final first = store(
        MockClient((request) async {
          requests++;
          return http.Response.bytes(_bytesFor(request), 200);
        }),
      );
      addTearDown(first.dispose);
      await first.load();
      expect(first.isReady(OfflineModel.small), isFalse);
      await first.download(OfflineModel.small);
      expect(first.error, isNull);
      expect(first.progress, 1);
      expect(
        await File(first.filesOf(OfflineModel.small)!.encoder).exists(),
        isTrue,
      );
      await first.download(OfflineModel.small);
      expect(requests, 4);
      // The second model shares the voice detector.
      await first.download(OfflineModel.base);
      expect(requests, 5);

      final again = store(MockClient((_) => fail('downloaded again')));
      addTearDown(again.dispose);
      await again.load();
      expect(again.isReady(OfflineModel.small), isTrue);
      await again.delete(OfflineModel.small);
      expect(again.isReady(OfflineModel.small), isFalse);
      final last = store(MockClient((_) => fail('unused')));
      addTearDown(last.dispose);
      await last.load();
      expect(last.isReady(OfflineModel.small), isFalse);
      expect(last.isReady(OfflineModel.base), isTrue);
    },
  );

  test('a broken download continues where it stopped', () async {
    final ranges = <String?>[];
    var broken = true;
    final models = store(
      MockClient.streaming((request, _) async {
        final bytes = _bytesFor(request);
        final range = request.headers['range'];
        if (request.url.path.contains('encoder')) ranges.add(range);
        final from = range == null
            ? 0
            : int.parse(RegExp(r'\d+').firstMatch(range)![0]!);
        if (broken && request.url.path.contains('encoder')) {
          return http.StreamedResponse(
            Stream.fromIterable([bytes.sublist(0, 100)]),
            200,
          );
        }
        return http.StreamedResponse(
          Stream.fromIterable([bytes.sublist(from)]),
          from > 0 ? 206 : 200,
        );
      }),
    );
    addTearDown(models.dispose);
    await models.download(OfflineModel.small);
    expect(models.error, contains('continue where it left off'));
    expect(models.isReady(OfflineModel.small), isFalse);
    broken = false;
    await models.download(OfflineModel.small);
    expect(models.error, isNull);
    expect(models.isReady(OfflineModel.small), isTrue);
    expect(ranges, [null, 'bytes=100-']);
  });

  test('changed files are refused', () async {
    final models = store(
      MockClient(
        (request) async =>
            http.Response.bytes(Uint8List(_bytesFor(request).length), 200),
      ),
    );
    addTearDown(models.dispose);
    await models.download(OfflineModel.small);
    expect(models.error, contains('damaged'));
    expect(models.isReady(OfflineModel.small), isFalse);
    expect(await dir.list().isEmpty, isTrue);
  });

  test('the version without offline speech does not offer it', () {
    final c = RecorderController(loadPersistedState: false);
    addTearDown(c.dispose);
    expect(c.speechProviders, isNot(contains(SttProvider.offline)));
    expect(c.speechProviders, contains(SttProvider.soniox));
  });

  test('a recording is transcribed offline, and only with a model', () async {
    final models = store(
      MockClient(
        (request) async => http.Response.bytes(_bytesFor(request), 200),
      ),
    );
    final offline = _Offline();
    final c = RecorderController(
      loadPersistedState: false,
      offlineModels: models,
      offlineSpeech: offline,
    );
    addTearDown(c.dispose);
    final path = '${dir.path}/301.wav';
    await File(path).writeAsBytes([1, 2, 3]);
    final ref = RecordingReference(path: path);
    c.setSpeechProvider(SttProvider.offline);
    c.setTranscriptLanguage('id');
    await c.transcribeLocalFile(path);
    expect(offline.languages, isEmpty);
    expect(c.recordingView(ref).error, contains('Settings'));

    await models.download(OfflineModel.small);
    final running = c.transcribeLocalFile(path);
    await Future<void>.delayed(Duration.zero);
    expect(c.fileProcessingBusy, isTrue);
    offline.result.complete();
    await running;
    expect(offline.languages, ['id']);
    expect(c.recordingView(ref).text, contains('Halo semua'));
    expect(c.recordingView(ref).provider, SttProvider.offline);
  });

  for (final (width, scale) in [(390.0, 1.0), (320.0, 2.0)]) {
    testWidgets('Settings downloads a model, $width wide, text x$scale', (
      tester,
    ) async {
      tester.view.physicalSize = Size(width, 5000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final gate = Completer<void>();
      final models = store(
        MockClient((request) async {
          await gate.future;
          return http.Response('', 500);
        }),
      );
      final c = RecorderController(
        loadPersistedState: false,
        offlineModels: models,
      );
      addTearDown(c.dispose);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: c,
          child: MaterialApp(
            home: MediaQuery.withClampedTextScaling(
              minScaleFactor: scale,
              maxScaleFactor: scale,
              child: const SettingsScreen(),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Whisper Offline'));
      await tester.pump();
      expect(c.speechProvider, SttProvider.offline);
      expect(find.textContaining('Audio stays on this phone'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.textContaining('Download 3'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(find.text('Stop'), findsOneWidget);
      await tester.runAsync(() async {
        gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(find.textContaining('The download stopped'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
