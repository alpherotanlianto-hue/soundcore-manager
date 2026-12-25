import 'dart:io';

import 'package:flutter/services.dart';

/// Lays out text with Roboto, as Android does. The default test font draws
/// every glyph as a full square, so English labels overflow only in tests.
/// It is also registered under the test font names, which styles without an
/// explicit family fall back to.
Future<void> loadRoboto() async {
  final root = Platform.environment['FLUTTER_ROOT'];
  if (root == null) throw StateError('Run the tests with `flutter test`.');
  final fonts = '$root/bin/cache/artifacts/material_fonts';
  // The cached files are lower case on some hosts, capitalized on others.
  final file = Directory(fonts).listSync().whereType<File>().singleWhere(
    (file) => file.path.toLowerCase().endsWith('roboto-regular.ttf'),
  );
  final bytes = ByteData.sublistView(await file.readAsBytes());
  for (final family in ['Roboto', 'Ahem', 'FlutterTest']) {
    await (FontLoader(family)..addFont(Future.value(bytes))).load();
  }
}
