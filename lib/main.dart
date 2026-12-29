import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:provider/provider.dart';

import 'ai/offline_models.dart';
import 'state/recorder_controller.dart';
import 'platform/recording_shortcut_service.dart';
import 'theme/app_theme.dart';
import 'ui/shell.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.soundcore.audio.playback',
    androidNotificationChannelName: 'Soundcore',
    androidNotificationOngoing: true,
    fastForwardInterval: const Duration(seconds: 5),
    rewindInterval: const Duration(seconds: 5),
  );
  if (defaultTargetPlatform == TargetPlatform.iOS ||
      defaultTargetPlatform == TargetPlatform.macOS) {
    try {
      // Must be set before RecorderController creates BleService. This lets
      // Core Bluetooth restore active connections after background eviction.
      await FlutterBluePlus.setOptions(restoreState: true);
    } catch (error) {
      debugPrint('[BLE] State restoration setup failed: $error');
    }
  }
  // The plugin logs every packet by default, which slows down transfers.
  unawaited(FlutterBluePlus.setLogLevel(LogLevel.warning));
  final controller = RecorderController(
    offlineModels: offlineSpeechIncluded
        ? OfflineModelStore(folder: offlineModelFolder)
        : null,
  );
  runApp(SoundcoreManagerApp(controller: controller));
  unawaited(
    RecordingShortcutService.instance.initialize(
      onStartRecording: controller.requestRecordingFromShortcut,
    ),
  );
}

class SoundcoreManagerApp extends StatefulWidget {
  const SoundcoreManagerApp({super.key, this.controller});

  final RecorderController? controller;

  @override
  State<SoundcoreManagerApp> createState() => _SoundcoreManagerAppState();
}

class _SoundcoreManagerAppState extends State<SoundcoreManagerApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangePlatformBrightness() {
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final app = Builder(
      builder: (context) {
        final themeMode = context.select<RecorderController, ThemeMode>(
          (controller) => controller.themeMode,
        );
        final platformDark =
            WidgetsBinding.instance.platformDispatcher.platformBrightness ==
                Brightness.dark;
        final effectiveDark = switch (themeMode) {
          ThemeMode.dark => true,
          ThemeMode.light => false,
          ThemeMode.system => platformDark,
        };
        return MaterialApp(
          // Key changes when the effective brightness changes, forcing the
          // whole tree to re-resolve the brightness-aware AppColors palette.
          key: ValueKey('theme-$themeMode-$effectiveDark'),
          title: 'soundcore work AI',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light,
          darkTheme: AppTheme.dark,
          themeMode: themeMode,
          builder: (context, child) {
            final brightness = Theme.of(context).brightness;
            AppColors.useDark(brightness == Brightness.dark);
            return AnnotatedRegion<SystemUiOverlayStyle>(
              value: AppTheme.overlayStyle(brightness),
              child: child!,
            );
          },
          home: const AppShell(),
        );
      },
    );
    final controller = widget.controller;
    if (controller != null) {
      return ChangeNotifierProvider.value(value: controller, child: app);
    }
    return ChangeNotifierProvider(
      create: (_) => RecorderController(),
      child: app,
    );
  }
}
