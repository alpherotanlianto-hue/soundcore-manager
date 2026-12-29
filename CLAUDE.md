# CLAUDE.md — Soundcore Manager

Flutter app that manages the Anker **soundcore Work D3200** Bluetooth voice recorder (安克录音豆). Reverse-engineered BLE protocol (see `PROTOCOL.md`), independent of the official Feishu app. Runs on Android / iOS / macOS.

## Environment (Windows — IMPORTANT)

- Project root: `D:\Soundcore`
- Flutter SDK: `D:\src\flutter` — **PATH is not set**, always use the full path:
  - `D:\src\flutter\bin\flutter.bat`
  - `D:\src\flutter\bin\dart.bat`
- Pub cache is overridden: set `$env:PUB_CACHE='D:\.pub-cache'` before `pub`/`analyze`/`build`/`test`.
- Use PowerShell (not cmd). Sequence with `;`. Quote paths in single quotes.

## Common commands

```powershell
$env:PUB_CACHE='D:\.pub-cache'

# Analyze (expect 0 errors / 0 warnings; only pre-existing material.dart deprecation *infos*)
& 'D:\src\flutter\bin\flutter.bat' analyze

# Build release APK
& 'D:\src\flutter\bin\flutter.bat' build apk
# → D:\Soundcore\build\app\outputs\flutter-apk\app-release.apk  (~129.5 MB, mostly ffmpeg_kit_flutter_new_audio)

# Tests (one or more files)
& 'D:\src\flutter\bin\flutter.bat' test test\<file>.dart
& 'D:\src\flutter\bin\flutter.bat' test test\foo_test.dart test\bar_test.dart
```

macOS/iOS builds use the scripts in `scripts/` (`debug-mac.sh`, `build-dmg.sh`, `install-ios.sh`) — not used on this Windows machine.

## Architecture

State management is **Provider / ChangeNotifier**. `RecorderController` (`lib/state/recorder_controller.dart`, very large) is the central controller — created in `main.dart`, injected via `ChangeNotifierProvider`, consumed with `context.watch<RecorderController>()`.

```
lib/
├── ai/        # STT (Soniox streaming/batch, Whisper, Apple device speech, MOSS), ai_client (Claude/OpenAI/Gemini/DeepSeek), chat, summary, transcript cleaner/segment
├── audio/     # Ogg/Opus mux, Opus→PCM decode, duration, highlights
├── ble/       # scan/advert parsing, GATT (ble_service), offline file pull, realtime audio stream, UUIDs
├── crypto/    # ECDH/AES session, 0B/8B binding auth, btsnoop key extraction
├── export/    # calendar actions, mp3 export, xlsx export
├── platform/  # background_sync_service, recording_shortcut_service (iOS Action Button)
├── protocol/  # frame format, command words, data models
├── state/     # app_settings_store, device_store, export_catalog, moss_jobs, recorder_controller, recording, transcript_store
├── theme/     # app_theme (AppColors brightness-aware palette)
├── ui/        # shell, recording_navigation, screens/ (home, device, files, settings, recording_detail, recording_chat, communication), widgets/
└── wifi/      # SoftAP connect + batch export (wifi_export_service)
```

## Key technical details / gotchas

- **Playback**: `just_audio` + `just_audio_background`. `JustAudioBackground.init(...)` runs first in `main()` with:
  - channel id `com.soundcore.audio.playback`, channel name `Soundcore`, `androidNotificationOngoing: true`.
  - There is exactly **one** `AudioPlayer` and **one** `setAudioSource` call, in `RecorderController.playExported`, always via `_mediaItemSource(...)` which attaches a `MediaItem` (title/artist/album). No `setFilePath`/`setAsset`/`setUrl` anywhere.
- **Android audio service**: `MainActivity.kt` extends `AudioServiceActivity`; `AndroidManifest.xml` registers `AudioService` + `MediaButtonReceiver`. The notification channel is created at **IMPORTANCE_LOW** (hardcoded in audio_service) and only if not already present — it can't be upgraded programmatically.
- **Release icon stripping**: `android/app/src/main/res/raw/keep.xml` must keep `@drawable/audio_service_*`. The plugin finds those icons by name, so R8 strips them, and without them it throws ("You must specify an icon resource id") before any media notification is posted. Debug builds do not show this.
- **Calendar in release builds**: `android/app/proguard-rules.pro` must keep `com.builttoroam.devicecalendar.**`; otherwise R8 renames the plugin's JSON fields and the app finds no calendars. Debug builds do not show this.
- **To-dos**: `lib/ai/action_service.dart` finds them (dates resolved from the recording date, quotes checked against the transcript), `lib/state/action_inbox.dart` queues scans and stores them in `AnkerRecorder/actions.json`, `ActionsBridge.kt` posts the notification and sends text to AI apps. A new AI app needs its package in both `ActionsBridge.kt` and the manifest's `<queries>`.
- **Recording names**: `RecorderController._recordingTitle` picks the name the user typed (part of the file name), then the one in `lib/state/recording_names.dart` (calendar event at that time, else a short topic from `lib/ai/name_service.dart`; stored in `AnkerRecorder/names.json`), then the summary title, then the date.
- **Look and theme**: `AppColors` values are getters that switch between a light and a dark palette (`lib/theme/app_theme.dart`), so widgets using them cannot be `const`. Text on a coloured surface uses `AppColors.on(color)`, never `Colors.white`. The font is Geist (`assets/fonts/`, OFL). Shared pieces are in `lib/ui/widgets/widgets.dart`: `PageScaffold`, `PageTitle`, `PillSegments`, `SurfaceCard`. The tab bar floats over the page, so scrolling pages need its bottom inset.
- **DeepSeek JSON**: it may leave dates and times unquoted (`"date":2026-12-30`); `ActionService.parse` repairs that.
- **Chat replies**: earlier answers are sent back as the same JSON the model must write; as plain text they made DeepSeek return unusable replies. Answers may use only `**bold**`, `==highlight==`, `## ` headings and lists, drawn by `lib/ui/widgets/formatted_answer.dart`.
- **Following playback**: `readingParts` (`lib/ai/transcript_segment.dart`) splits long segments into paragraphs that fit the screen, shorter for larger text and for Chinese. Only transcripts with real word times colour the spoken word; those made before 26 Dec 2026 have none until "Transcribe again" is used.
- **Uploads for transcription**: `lib/audio/upload_audio.dart` compresses large WAVs to Opus first (132 MB to 6 MB); uncompressed, they timed out on mobile data. Soniox and Whisper use it, MOSS does not yet.
- **Bluetooth downloads** (`lib/ble/ble_file_pull.dart`): data collects in `<id>.opus.part`, which is kept when a transfer stops and continued later. The offset in `1A/07` counts 166 bytes per frame, not the 160 bytes of audio (`OfflineFileEntry.transportOffset`); a wrong one returns garbage sequence numbers.
- **Stop only pauses**: the app's Stop sends `18/82 02`; Start continues the same file. Until the take is ended on the recorder or by disconnecting, every `1A/07` request is answered with that take (`OtherRecordingOpen`). Whisper transcribes after the pause and again if the take grows; MOSS waits for status 0.
- **File id of a new take**: it comes from `1A/06`, or from the list entry without an end time. `1B/0E` returns pages of 10, oldest first, so never guess the id from a page: that saved new takes under the oldest recording.
- **Per-packet work**: audio arrives at up to 300 packets a second on the main thread. Never call `notifyListeners`, log or run a regex for each one; that froze the app and cut downloads to 2 KB/s (now 40-50). `AppTheme.light`/`dark` must stay cached, a new `ThemeData` redraws the whole app.
- **Background transfers (Android)**: Back must not close the activity (`MainActivity.setFrameworkHandlesBack`), because that ends the Flutter engine and the Bluetooth link. With the screen off Android only runs scans that have a service filter.
- **AI text features**: `lib/ai/ai_client.dart` sends every summary, chat and cleanup request, to Claude, OpenAI or Gemini (raw HTTP, streamed, JSON schema) or DeepSeek. Provider, model and keys come from Settings as one `AiConfig`. A 503/529 is retried once. Gemini's free keys only work with Helium and Hydrogen.
- **Whisper** (`lib/ai/whisper_stt.dart`): runs on Groq (default) or OpenAI, which switches `whisper-1` off on 26 February 2027. Only after a recording ends (`SttProvider.isLive` is false), with word times but no speakers. Files over 24 MB are sent as one-hour parts.
- **Offline version**: `--dart-define=OFFLINE_SPEECH=true` adds Whisper on the phone (`lib/ai/offline_whisper.dart`, sherpa-onnx in an isolate; `offline_models.dart` downloads and checks the models). The same switch gives the APK its own ID (`.offline`) and name in `build.gradle.kts`; the normal build leaves the native libraries out. Small takes about real time on the test phone with 4 threads (6 is slower), Base 0.6x but poor Indonesian. `BackgroundSyncService.during` keeps it running with the screen off. `RecordingSyncService` must use the `specialUse` type while Bluetooth is not allowed yet: Android 14+ crashes the app for `connectedDevice` without that permission, so test Transcribe on a fresh install.
- **Service logos** (`lib/ui/widgets/service_logo.dart`): SVG path data from Lobe Icons (MIT, keep the notice), drawn by a small parser.
- **Background sync**: `RecordingSyncService.kt` is a foreground service; its notification strings were translated to English ("Recording sync", "Soundcore", "Syncing recordings in the background").
- Android Kotlin lives in `android/app/src/main/kotlin/com/anker/anker_recorder/` (only `MainActivity.kt` + `RecordingSyncService.kt`).
- Protocol details (service/characteristic UUIDs, command words, crypto flow) are in `PROTOCOL.md` and `README.md` (both in Chinese).

## Git state

- `main` is the user's own project, pushed to `github` (`alpherotanlianto-hue/soundcore-manager`, public). Its history starts fresh on 26 Dec 2026.
- The full earlier history is only local, on `english-ai-features`. `original` and the remote `origin` are the project the code came from (`tacshi/Soundcore`, read only).
- Keep the Rocky Shi copyright line in `LICENSE`; the MIT license requires it.
- `android/build/` holds generated Gradle reports; leave it uncommitted.
- This Windows checkout is not where macOS/iOS releases are produced.
