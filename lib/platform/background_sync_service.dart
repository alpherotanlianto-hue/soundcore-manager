import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Keeps the Android process eligible to finish an active recorder sync after
/// the UI moves to the background. Apple platforms use Core Bluetooth's
/// background mode and state restoration instead.
class BackgroundSyncService {
  static const _channel = MethodChannel(
    'com.anker.anker_recorder/background_sync',
  );

  static bool _running = false;

  /// Whether the Bluetooth link needs the service, and how many other jobs do.
  static bool _linked = false;
  static int _jobs = 0;
  static Timer? _stopTimer;

  /// Stops after [delay] unless [start] is called first, so that a dropped
  /// connection can come back while another app is open.
  static void stopLater(Duration delay) {
    if (!Platform.isAndroid || !_running) return;
    _stopTimer ??= Timer(delay, () => unawaited(stop()));
  }

  /// Keeps the app running until [job] is done, also with the screen off.
  static Future<T> during<T>(Future<T> Function() job) async {
    _jobs++;
    try {
      await _start(_linked ? null : 'Transcribing on this phone');
      return await job();
    } finally {
      _jobs--;
      if (!_linked) await _stop();
    }
  }

  static Future<void> start() {
    _linked = true;
    _stopTimer?.cancel();
    _stopTimer = null;
    return _start();
  }

  /// [text] replaces the usual line in the notification.
  static Future<void> _start([String? text]) async {
    // Asked again even when running: Android may have ended it since.
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('start', text);
      _running = true;
    } on PlatformException catch (error) {
      debugPrint('[BackgroundSync] Could not start: $error');
    } on MissingPluginException catch (error) {
      debugPrint('[BackgroundSync] Native bridge unavailable: $error');
    }
  }

  static Future<void> stop() {
    _linked = false;
    return _stop();
  }

  static Future<void> _stop() async {
    _stopTimer?.cancel();
    _stopTimer = null;
    if (!Platform.isAndroid || !_running || _jobs > 0) return;
    try {
      await _channel.invokeMethod<void>('stop');
    } on PlatformException catch (error) {
      debugPrint('[BackgroundSync] Could not stop: $error');
    } on MissingPluginException catch (error) {
      debugPrint('[BackgroundSync] Native bridge unavailable: $error');
    } finally {
      _running = false;
    }
  }
}
