import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// An installed app that can receive a recording's text.
class ShareTarget {
  const ShareTarget({required this.package, required this.name, this.icon});

  final String package;
  final String name;
  final Uint8List? icon;
}

/// Android side of the to-do list: its notification, and sending text straight
/// to a chosen app. Other platforms use the in-app list and the share sheet.
class ActionsPlatform {
  ActionsPlatform({MethodChannel? channel, bool? supported})
    : _channel =
          channel ?? const MethodChannel('com.anker.anker_recorder/actions'),
      _supported = supported ?? Platform.isAndroid;

  static final instance = ActionsPlatform();

  final MethodChannel _channel;
  final bool _supported;

  Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    if (!_supported) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('[Actions] $method failed: $error');
      return null;
    }
  }

  /// Calls [onOpen] when the user taps the notification, including the tap
  /// that started the app.
  Future<void> listenForOpen(VoidCallback onOpen) async {
    if (!_supported) return;
    Future<void> consume() async {
      if (await _invoke<bool>('consumeOpen') ?? false) onOpen();
    }

    _channel.setMethodCallHandler((call) async {
      if (call.method == 'open') await consume();
    });
    await consume();
  }

  Future<void> notify({required String title, required String body}) =>
      _invoke<void>('notify', {'title': title, 'body': body});

  Future<void> cancelNotification() => _invoke<void>('cancel');

  /// IANA name such as `Asia/Singapore`.
  Future<String?> timeZone() => _invoke<String>('timeZone');

  Future<List<ShareTarget>> shareTargets() async => [
    for (final raw
        in await _invoke<List<Object?>>('shareTargets') ?? const <Object?>[])
      if (raw is Map)
        ShareTarget(
          package: raw['package'] as String,
          name: raw['name'] as String,
          icon: raw['icon'] as Uint8List?,
        ),
  ];

  /// Opens the app with [text] filled in. False when it could not be opened.
  Future<bool> sendText(String package, String text) async =>
      await _invoke<bool>('sendText', {'package': package, 'text': text}) ??
      false;
}
