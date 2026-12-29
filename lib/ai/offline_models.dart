import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// One file of a model, checked against [sha256] after the download.
class OfflineModelFile {
  const OfflineModelFile(this.name, this.url, this.bytes, this.sha256);

  final String name;
  final String url;
  final int bytes;
  final String sha256;
}

/// Finds where people speak. Both Whisper models need it.
const _voiceDetector = OfflineModelFile(
  'silero_vad.onnx',
  'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx',
  643854,
  '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
);

// Fixed versions, so that the checksums below keep matching.
const _smallUrl =
    'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-small/resolve/8f3c18b358db4d1f2fc1eae49d75cd20989e4309';
const _baseUrl =
    'https://huggingface.co/csukuangfj/sherpa-onnx-whisper-base/resolve/bb53ee204431c90d314c1cc08d28d23e5b7927cc';

/// Whisper models that run on the phone.
enum OfflineModel {
  small(
    'Whisper Small',
    'small',
    'Recommended. Understands Indonesian, English, Chinese and more. An '
        'hour of audio takes about an hour.',
    [
      _voiceDetector,
      OfflineModelFile(
        'small-encoder.int8.onnx',
        '$_smallUrl/small-encoder.int8.onnx',
        112442483,
        '4cbe7b22fa9026b843b60a68640c747de05bafb1a11b57edc0e66c232d9f33a9',
      ),
      OfflineModelFile(
        'small-decoder.int8.onnx',
        '$_smallUrl/small-decoder.int8.onnx',
        262226114,
        'acad50b5c782696e91b55914cc5ab4f756f1532f76e22aa6fc615f39fb69a8ee',
      ),
      OfflineModelFile(
        'small-tokens.txt',
        '$_smallUrl/small-tokens.txt',
        816730,
        'b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126',
      ),
    ],
  ),
  base(
    'Whisper Base',
    'base',
    'Faster and smaller. Good for clear English, weak in Indonesian.',
    [
      _voiceDetector,
      OfflineModelFile(
        'base-encoder.int8.onnx',
        '$_baseUrl/base-encoder.int8.onnx',
        29120534,
        '0b8fb1304b6109976038efff5ace81720e00386f3ff6b54ee8c75291ca0a1e11',
      ),
      OfflineModelFile(
        'base-decoder.int8.onnx',
        '$_baseUrl/base-decoder.int8.onnx',
        130672026,
        '9759d217388a01b3a4c7c15533201067b48ae819c4daafc8624e64b9409dc02d',
      ),
      OfflineModelFile(
        'base-tokens.txt',
        '$_baseUrl/base-tokens.txt',
        816730,
        'b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126',
      ),
    ],
  );

  const OfflineModel(this.label, this.id, this.advice, this.files);

  final String label;
  final String id;
  final String advice;
  final List<OfflineModelFile> files;

  int get bytes => files.fold(0, (sum, file) => sum + file.bytes);

  static OfflineModel parse(Object? value) => values.firstWhere(
    (model) => model.id == value,
    orElse: () => OfflineModel.small,
  );
}

/// Whether this is the version with offline transcription. Build it with
/// `--dart-define=OFFLINE_SPEECH=true`; the Android build reads the same switch.
const offlineSpeechIncluded = bool.fromEnvironment('OFFLINE_SPEECH');

/// Folder for the models on this device.
Future<String> offlineModelFolder() async =>
    p.join((await getApplicationSupportDirectory()).path, 'models');

/// Paths of a downloaded model.
class OfflineModelFiles {
  const OfflineModelFiles({
    required this.encoder,
    required this.decoder,
    required this.tokens,
    required this.voiceDetector,
  });

  factory OfflineModelFiles.inFolder(String folder, OfflineModel model) =>
      OfflineModelFiles(
        encoder: p.join(folder, '${model.id}-encoder.int8.onnx'),
        decoder: p.join(folder, '${model.id}-decoder.int8.onnx'),
        tokens: p.join(folder, '${model.id}-tokens.txt'),
        voiceDetector: p.join(folder, _voiceDetector.name),
      );

  final String encoder;
  final String decoder;
  final String tokens;
  final String voiceDetector;
}

/// Downloads the offline models and keeps track of which are on the phone.
class OfflineModelStore extends ChangeNotifier {
  OfflineModelStore({
    required this.folder,
    http.Client? client,
    this.sources = _sources,
  }) : _client = client ?? http.Client();

  static List<OfflineModelFile> _sources(OfflineModel model) => model.files;

  /// The files to download for a model; tests use small ones.
  final List<OfflineModelFile> Function(OfflineModel model) sources;

  /// Where the models are kept.
  final Future<String> Function() folder;
  final http.Client _client;

  final _ready = <OfflineModel, OfflineModelFiles>{};
  OfflineModel? _downloading;
  double _progress = 0;
  String? _error;
  bool _cancelled = false;
  bool _disposed = false;

  bool isReady(OfflineModel model) => _ready.containsKey(model);
  OfflineModelFiles? filesOf(OfflineModel model) => _ready[model];

  /// The model being downloaded; one at a time.
  OfflineModel? get downloading => _downloading;

  /// From 0 to 1.
  double get progress => _progress;
  String? get error => _error;

  /// Looks for models downloaded earlier. A file only gets its final name
  /// after its checksum was right, so the size is enough here.
  Future<void> load() async {
    final dir = await folder();
    for (final model in OfflineModel.values) {
      if (await _complete(dir, model)) {
        _ready[model] = OfflineModelFiles.inFolder(dir, model);
      }
    }
    _notify();
  }

  Future<bool> _complete(String dir, OfflineModel model) async {
    for (final file in sources(model)) {
      final stat = await FileStat.stat(p.join(dir, file.name));
      if (stat.size != file.bytes) return false;
    }
    return true;
  }

  Future<void> download(OfflineModel model) async {
    if (_downloading != null || isReady(model)) return;
    _downloading = model;
    _progress = 0;
    _error = null;
    _cancelled = false;
    _notify();
    try {
      final dir = await folder();
      await Directory(dir).create(recursive: true);
      final files = sources(model);
      final total = files.fold(0, (sum, file) => sum + file.bytes);
      var done = 0;
      for (final file in files) {
        await _fetch(file, dir, (bytes) => _report((done + bytes) / total));
        if (_cancelled) return;
        done += file.bytes;
      }
      _ready[model] = OfflineModelFiles.inFolder(dir, model);
    } on FileSystemException {
      _error = 'Could not save the model. Free some storage and try again.';
    } on _DamagedDownload {
      _error = 'The download was damaged. Please try again.';
    } catch (e) {
      debugPrint('[OfflineModels] download stopped: $e');
      _error = 'The download stopped. Try again to continue where it left off.';
    } finally {
      _downloading = null;
      _notify();
    }
  }

  /// Stops the download. What has arrived is kept for the next try.
  void cancel() => _cancelled = true;

  Future<void> delete(OfflineModel model) async {
    if (_downloading != null) return;
    _ready.remove(model);
    _notify();
    final dir = await folder();
    for (final file in sources(model)) {
      // The other model still needs this one.
      if (file.name == _voiceDetector.name) continue;
      for (final path in [
        p.join(dir, file.name),
        p.join(dir, '${file.name}.part'),
      ]) {
        try {
          await File(path).delete();
        } on FileSystemException {
          // Not there.
        }
      }
    }
  }

  Future<void> _fetch(
    OfflineModelFile file,
    String dir,
    void Function(int bytes) onBytes,
  ) async {
    final target = File(p.join(dir, file.name));
    if ((await target.stat()).size == file.bytes) return;
    final part = File('${target.path}.part');
    var have = await part.exists() ? await part.length() : 0;
    if (have > file.bytes) {
      await part.delete();
      have = 0;
    }
    if (have < file.bytes) {
      final request = http.Request('GET', Uri.parse(file.url));
      if (have > 0) request.headers['range'] = 'bytes=$have-';
      const silence = Duration(seconds: 30);
      final response = await _client.send(request).timeout(silence);
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      // Some servers ignore the range and send everything again.
      if (response.statusCode == 200) have = 0;
      final sink = part.openWrite(
        mode: have > 0 ? FileMode.append : FileMode.write,
      );
      try {
        await for (final bytes in response.stream.timeout(silence)) {
          if (_cancelled) return;
          sink.add(bytes);
          have += bytes.length;
          onBytes(have);
        }
      } finally {
        await sink.close();
      }
    }
    if (await part.length() < file.bytes) {
      throw const HttpException('Incomplete download');
    }
    final hash = await sha256.bind(part.openRead()).first;
    if ('$hash' != file.sha256) {
      await part.delete();
      throw const _DamagedDownload();
    }
    await part.rename(target.path);
  }

  void _report(double progress) {
    // Bytes arrive in thousands of small pieces; redraw once per percent.
    if (progress - _progress < 0.01 && progress < 1) return;
    _progress = progress;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelled = true;
    _client.close();
    super.dispose();
  }
}

class _DamagedDownload implements Exception {
  const _DamagedDownload();
}
