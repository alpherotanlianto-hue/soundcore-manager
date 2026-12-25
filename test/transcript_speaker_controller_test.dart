import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/ai/ai_client.dart';
import 'package:anker_recorder/ai/chat_service.dart';
import 'package:anker_recorder/ai/summary_service.dart';
import 'package:anker_recorder/ai/transcript_segment.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/transcript_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _deepSeek = AiConfig(
  provider: AiProvider.deepSeek,
  deepSeekApiKey: 'k',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'speaker aliases render by path and file id and reset on replacement',
    () async {
      const path = '/tmp/1783917051.wav';
      const raw = 'Speaker 1: 你好\nSpeaker 2: 再见';
      final controller = RecorderController(loadPersistedState: false)
        ..transcriptsByPath[path] = raw
        ..transcriptsByFileId[1783917051] = raw;
      addTearDown(controller.dispose);

      await controller.renameTranscriptSpeaker(path, '1', '张三：');

      expect(controller.transcriptForPath(path), '张三: 你好\nSpeaker 2: 再见');
      expect(controller.transcriptForFileId(1783917051), '张三: 你好\nSpeaker 2: 再见');
      expect(
        controller.transcriptSpeakersForPath(path).first.displayLabel,
        '张三',
      );

      controller.rememberTranscript(path, 'Speaker 1: 新的结果');
      expect(controller.speakerAliasesByPath, isEmpty);
      expect(controller.speakerAliasesByFileId, isEmpty);
      expect(controller.transcriptForPath(path), 'Speaker 1: 新的结果');
    },
  );

  test(
    'recording rename and deletion migrate then remove speaker aliases',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'anker-recorder-speaker-test-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final source = File('${directory.path}/1783917051.wav');
      await source.writeAsBytes([1, 2, 3]);
      final controller = RecorderController(loadPersistedState: false)
        ..exportedPaths = [source.path]
        ..transcriptsByPath[source.path] = 'Speaker 1: 你好'
        ..transcriptsByFileId[1783917051] = 'Speaker 1: 你好'
        ..speakerAliasesByPath[source.path] = {'1': '张三'}
        ..speakerAliasesByFileId[1783917051] = {'1': '张三'};
      addTearDown(controller.dispose);

      final renamed = await controller.renameLocalExport(source.path, '访谈');
      expect(controller.speakerAliasesByPath[source.path], isNull);
      expect(controller.speakerAliasesByPath[renamed], {'1': '张三'});
      expect(controller.transcriptForPath(renamed), '张三: 你好');

      final result = await controller.deleteLocalExports([renamed]);
      expect(result.deleted, 1);
      expect(controller.speakerAliasesByPath, isEmpty);
      expect(controller.speakerAliasesByFileId, isEmpty);
    },
  );

  test('rename keeps timings and raw text; delete removes all AI data', () async {
    final directory = await Directory.systemTemp.createTemp(
      'anker-recorder-ai-data-test-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final source = File('${directory.path}/1783917052.wav');
    await source.writeAsBytes([1, 2, 3]);

    http.Response reply(Map<String, Object?> content) => http.Response(
      jsonEncode({
        'choices': [
          {
            'message': {'content': jsonEncode(content)},
          },
        ],
      }),
      200,
    );
    final controller = RecorderController(
      loadPersistedState: false,
      summaryService: SummaryService(
        client: MockClient(
          (_) async => reply({
            'title': 'Greeting',
            'summary': 'A greeting.',
            'keyPoints': <String>[],
            'decisions': <String>[],
            'actions': <Object>[],
            'uncertainties': <String>[],
          }),
        ),
      )..config = _deepSeek,
      chatService: ChatService(
        client: MockClient(
          (_) async => reply({'answer': 'Hi', 'memory_edits': <Object>[]}),
        ),
      )..config = _deepSeek,
    );
    addTearDown(controller.dispose);
    controller.exportedPaths = [source.path];
    controller.rememberTranscript(
      source.path,
      '[00:05] Speaker 1: Hello',
      segments: const [
        TranscriptSegment(
          id: 0,
          startMs: 5000,
          endMs: 6000,
          speaker: '1',
          text: 'Hello',
        ),
      ],
      rawText: 'Speaker 1: um hello',
    );
    // Left behind by a rename made before timings were migrated.
    final stale = '${directory.path}/1783917052_Old.wav';
    controller.segmentsByPath[stale] = controller.segmentsByPath[source.path]!;

    final renamed = await controller.renameLocalExport(source.path, 'Intro');
    final ref = RecordingReference(fileId: 1783917052, path: renamed);
    expect(controller.recordingView(ref).segments.single.startMs, 5000);
    expect(controller.recordingView(ref).rawText, 'Speaker 1: um hello');
    expect(controller.segmentsByPath, isNot(contains(source.path)));

    await controller.summarizeRecording(ref, template: SummaryTemplate.general);
    await controller.sendChatMessage(ref, 'Who spoke?');
    expect(controller.recordingView(ref).summary?.summary, 'A greeting.');
    expect(controller.chatHistoryFor(ref), hasLength(2));
    final saved = await TranscriptStore.load();
    expect(saved.chats['file:1783917052']!.last.content, 'Hi');

    final result = await controller.deleteLocalExports([renamed]);
    expect(result.deleted, 1);
    expect(controller.segmentsByPath, isEmpty);
    expect(controller.rawTranscriptsByPath, isEmpty);
    expect(controller.recordingView(ref).summary, isNull);
    expect(controller.chatHistoryFor(ref), isEmpty);
  });
}
