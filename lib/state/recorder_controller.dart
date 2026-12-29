import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';

import '../ai/soniox_stt.dart';
import '../ai/offline_models.dart';
import '../ai/offline_whisper.dart';
import '../ai/whisper_stt.dart';
import '../ai/moss_stt.dart';
import '../ai/soniox_stt_stream.dart';
import '../ai/soniox_languages.dart';
import '../ai/stt_types.dart';
import '../ai/apple_speech.dart';
import '../ai/action_service.dart';
import '../ai/name_service.dart';
import '../ai/summary_service.dart';
import '../ai/ai_client.dart';
import '../ai/chat_service.dart';
import '../ai/speech_provider.dart';
import '../ai/transcript_segment.dart';
import '../ai/transcript_cleaner.dart';
import '../export/xlsx_export_service.dart';
import '../audio/audio_duration.dart';
import '../audio/ogg_opus.dart';
import '../audio/opus_pcm_decoder.dart';
import '../audio/opus_wave.dart';
import '../audio/recording_highlights.dart';
import '../ble/ble_service.dart';
import '../ble/ble_file_pull.dart';
import '../ble/realtime_stream.dart';
import '../crypto/btsnoop_parser.dart';
import '../crypto/device_crypto.dart';
import '../platform/background_sync_service.dart';
import '../protocol/commands.dart';
import '../protocol/frame.dart';
import '../protocol/models.dart';
import '../wifi/wifi_export_service.dart';
import '../export/calendar_service.dart';
import '../platform/actions_platform.dart';
import 'action_inbox.dart';
import 'recording_names.dart';
import 'app_settings_store.dart';
import 'device_store.dart';
import 'export_catalog.dart';
import 'transcript_store.dart';
import 'recording.dart';
import 'moss_jobs.dart';

export 'device_store.dart' show DeviceAuthCredentials;
export '../crypto/btsnoop_parser.dart' show ExtractedBindingCredentials;
export 'recording.dart';
export '../ai/speech_provider.dart';

enum AppPhase { idle, scanning, connecting, ready, busy }

enum DeviceAuthState {
  unknown,
  unconfigured,
  authenticating,
  authenticated,
  failed,
  noBindingKey,
}

class RecorderController extends ChangeNotifier with WidgetsBindingObserver {
  static const _bleScanTimeout = Duration(seconds: 30);
  static const _boundReconnectDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];

  RecorderController({
    BleService? ble,
    bool loadPersistedState = true,
    PersistedDeviceLoader? persistedDeviceLoader,
    AppleSpeechService? appleSpeech,
    SonioxSttService? sonioxSpeech,
    MossSttService? mossSpeech,
    WhisperSttService? whisperSpeech,
    this.offlineModels,
    OfflineWhisperService? offlineSpeech,
    SummaryService? summaryService,
    ChatService? chatService,
    ActionService? actionService,
    CalendarService? calendarService,
    NameService? nameService,
    MossJobStore? mossJobStore,
    this.recordingShortcutScanTimeout = const Duration(seconds: 30),
  }) : _ble = ble ?? BleService(),
       _appleSpeech = appleSpeech ?? AppleSpeechService(),
       _sonioxStt = sonioxSpeech ?? SonioxSttService(),
       _mossStt = mossSpeech ?? MossSttService(),
       _whisperStt = whisperSpeech ?? WhisperSttService(),
       _offlineStt = offlineSpeech ?? OfflineWhisperService(),
       _summaryService = summaryService ?? SummaryService(),
       _chatService = chatService ?? ChatService(),
       _persistedDeviceLoader = persistedDeviceLoader ?? DeviceStore.load,
       _persistAuth = loadPersistedState {
    _observeLifecycle();
    offlineModels?.addListener(notifyListeners);
    unawaited(offlineModels?.load());
    _subs.add(
      _ble.scanResults.listen((list) {
        devices = list;
        // If we have no saved unit yet, promote a bound D3200 from ads.
        if (lastKnownDevice == null) {
          for (final d in list) {
            if (d.isD3200 || d.looksLikeSoundcore) {
              if (d.isBoundAdvertised || bound) {
                lastKnownDevice = d;
                if (d.isBoundAdvertised) bound = true;
                activeDevice ??= d;
                unawaited(_persistDevice());
                break;
              }
            }
          }
        } else {
          // Refresh MAC/name from ads for the saved id.
          for (final d in list) {
            final saved = lastKnownDevice!;
            if (d.id == saved.id ||
                (d.macAddress != null && d.macAddress == saved.macAddress)) {
              lastKnownDevice = d;
              if (d.isBoundAdvertised) bound = true;
              if (!connected) activeDevice = d;
              break;
            }
          }
        }
        // Bound devices reconnect independently of the scan sheet. Previously
        // auto-connect only lived in that sheet, so a persisted bound device
        // stayed offline until the user opened it manually.
        unawaited(_tryAutoConnectBoundDevice(list));
        notifyListeners();
      }),
    );
    _subs.add(
      _ble.connectionState.listen((up) {
        connected = up;
        if (!up) {
          final wifiHandoff = isWifiExportSession;
          // Ignore transient "not ready" while a connect attempt is still running.
          // Emitting false mid-GATT used to force phase=idle and re-enable multi-tap.
          if (phase == AppPhase.connecting || _ble.isConnecting) {
            notifyListeners();
            return;
          }
          phase = wifiHandoff ? AppPhase.busy : AppPhase.idle;
          // Keep lastKnown* + bound + activeDevice for Device-tab offline UI.
          if (info != null) lastKnownInfo = info;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          info = null;
          files = [];
          selectedFileIds.clear();
          selecting = false;
          recording = false;
          _snapshotLiveText();
          _currentRecording?.active = false;
          _recordWireStatus = 0;
          if (!wifiHandoff) {
            encryptReady = false;
            _crypto.resetSession();
            _crypto.clearBindSession();
            _encryptCompleter = null;
            _resetAuthSessionState();
          }
          _stopBatteryPoll();
          // End the transfer now; it continues after the reconnect.
          _blePull.cancel();
          _fileListPageTimeout?.cancel();
          _loadingFileListPages = false;
          _completeFileRefresh();
          unawaited(_realtime.stop());
          realtimeState = const RealtimeStreamState();
          unawaited(_finishStreamStt());
          unawaited(stopPlayback());
          // Reconnect unexpected drops immediately, except for the expected
          // BLE→Wi-Fi handoff; that reconnect starts after transfer cleanup.
          if (bound && !_explicitDisconnect && !wifiHandoff) {
            BackgroundSyncService.stopLater(_reconnectWindow);
            _resetBoundReconnectBackoff();
            unawaited(startScan());
          }
          _explicitDisconnect = false;
        } else {
          _resetBoundReconnectBackoff();
          // Connected (or reconnected) — keep battery fresh while linked.
          // Also drop any stale "Not connected"-type error a command fired mid-drop
          // (e.g. a battery poll racing the Wi‑Fi SoftAP handoff) — it no
          // longer reflects reality and would otherwise stick around
          // forever next to a now-online status pill.
          errorMessage = null;
          _startBatteryPoll();
        }
        notifyListeners();
      }),
    );
    _subs.add(_ble.packets.listen(_onPacket));
    _subs.add(
      _ble.logs.listen((m) {
        // Diagnostics only: no screen shows them, so nothing is rebuilt.
        logs = [m, ...logs].take(80).toList();
      }),
    );

    _wifi = WifiExportService(
      blePackets: _ble.packets,
      bleWrite: _ble.writeCommand,
      crypto: _crypto,
    );
    _realtime = RealtimeBleStream(
      packets: _ble.packets,
      write: _ble.writeCommand,
      crypto: _crypto,
      onDecryptedFrame: _onRealtimeOpusFrame,
    );
    _blePull = BleFilePull(
      packets: _ble.packets,
      write: _ble.writeCommand,
      crypto: _crypto,
    );
    _subs.add(
      _wifi.progress.listen((p) {
        exportProgress = p;
        notifyListeners();
      }),
    );
    _subs.add(_realtime.stateStream.listen(_onRealtimeState));
    _wirePlayer();
    _mossJobs = MossJobQueue(
      service: _mossStt,
      store: mossJobStore ?? MossJobStore(inMemory: !loadPersistedState),
      apiKey: () => _mossStt.apiKey,
      canStart: () => !_disposed && _fileJobKey == null && !_liveProcessing,
      onChanged: notifyListeners,
      onResult: (job, result) async {
        await _transcriptsLoaded;
        if (_disposed || job.discarded) return;
        if (!await File(job.path).exists()) throw const MossException('audio');
        final path =
            recordingView(RecordingReference(path: job.path)).path ?? job.path;
        if (_disposed || job.discarded) return;
        rememberTranscript(
          path,
          result.text,
          provider: SttProvider.moss,
          sourceLanguage: result.language ?? 'auto',
        );
        await _persistTranscripts(strict: true);
        _transcriptReady(path);
        final session = _sessionForReference(RecordingReference(path: path));
        if (session != null) {
          session.error = null;
          session.text = result.text;
        }
      },
    );
    final calendar = calendarService ?? CalendarService();
    actionInbox = ActionInbox(
      config: () => aiConfig,
      source: _actionSource,
      service: actionService,
      calendar: calendar,
      store: ActionStore(inMemory: !loadPersistedState),
      onFound: (waiting) => unawaited(_notifyActionsFound(waiting)),
    )..addListener(notifyListeners);
    recordingNames = RecordingNames(
      config: () => aiConfig,
      source: _nameSource,
      service: nameService,
      calendar: calendar,
      store: ActionStore(
        inMemory: !loadPersistedState,
        fileName: 'names.json',
      ),
    )..addListener(notifyListeners);
    _settingsReady = !loadPersistedState;
    _settingsLoaded = loadPersistedState
        ? _loadPersistedSettings().whenComplete(() => _settingsReady = true)
        : Future<void>.value();
    if (loadPersistedState) {
      unawaited(_settingsLoaded);
      unawaited(_loadLocalExports());
      unawaited(recordingNames.load());
      _transcriptsLoaded = _loadPersistedTranscripts();
      unawaited(
        Future.wait([
          _settingsLoaded,
          _transcriptsLoaded,
        ]).then((_) => _mossJobs.load()),
      );
      unawaited(
        Future.wait([
          _settingsLoaded,
          _transcriptsLoaded,
          actionInbox.load(),
        ]).then((_) {
          if (!_disposed && autoActions && aiConfig.isConfigured) {
            actionInbox.resume();
          }
        }),
      );
    }
    if (loadPersistedState || persistedDeviceLoader != null) {
      _persistedDeviceLoaded = _loadPersistedDevice();
      unawaited(_persistedDeviceLoaded);
    } else {
      _persistedDeviceLoaded = Future<void>.value();
    }
  }

  String? get mossApiKeyStored => _mossStt.apiKeyOverride;
  bool get mossConfigured => _mossStt.apiKey != null;
  String? get mossRecoveryError => _mossJobs.loadError;

  Future<void> validateAndSaveMossApiKey(String key) async {
    final candidate = key.trim();
    if (candidate.isEmpty) throw const MossException('credentials');
    await _mossStt.validateKey(candidate);
    if (_disposed) return;
    final previous = _mossStt.apiKeyOverride;
    _mossStt.apiKeyOverride = candidate;
    try {
      await _persistSettings(strict: true);
    } catch (_) {
      _mossStt.apiKeyOverride = previous;
      rethrow;
    }
    notifyListeners();
  }

  void clearMossApiKey() {
    _mossStt.apiKeyOverride = null;
    unawaited(_persistSettings());
    notifyListeners();
  }

  /// Company that runs Whisper, and the key for Groq. OpenAI uses the same key
  /// as the AI features.
  WhisperHost whisperHost = WhisperHost.groq;
  String? groqApiKey;

  String? get _whisperKey => switch (whisperHost) {
    WhisperHost.groq => groqApiKey,
    WhisperHost.openAi => aiConfig.openAiApiKey,
  };

  void setWhisperHost(WhisperHost host) {
    whisperHost = host;
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setGroqApiKey(String? key) {
    groqApiKey = key;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// The models on this device; null in the version without offline speech.
  final OfflineModelStore? offlineModels;
  OfflineModel offlineModel = OfflineModel.small;

  void setOfflineModel(OfflineModel model) {
    offlineModel = model;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Speech services that this version of the app offers.
  List<SttProvider> get speechProviders => [
    for (final provider in SttProvider.values)
      if (provider != SttProvider.offline || offlineModels != null) provider,
  ];

  /// Recordings already handed to Whisper; a stop can be reported repeatedly.
  /// Recordings waiting for their turn, and the size of those already done.
  final Set<String> _whisperWaiting = {};
  final Map<String, int> _whisperStarted = {};

  Future<void> _transcribeWithWhisper(
    _SpeechConfiguration config,
    String path,
  ) async {
    final key = _recordingKey(path: path);
    if (!_whisperWaiting.add(key)) return;
    // One recording is processed at a time.
    while (!_disposed && fileProcessingBusy) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    _whisperWaiting.remove(key);
    if (_disposed) return;
    final current = recordingView(RecordingReference(path: path)).path ?? path;
    // A take continued after Stop is longer and needs its text again.
    final stat = FileStat.statSync(current);
    if (_whisperStarted[key] == stat.size) return;
    _whisperStarted[key] = stat.size;
    await _transcribeFile(current, config);
  }

  /// Transcribes a finished take with a service that has no live mode.
  Future<void> _enqueueFinishedRecording(
    _RecordingSession owner,
    String path,
  ) async {
    // Stop in the app only pauses the recorder, and a full stop may never come.
    // MOSS waits for one because it charges for every upload.
    if (owner.paused && owner.configuration.provider != SttProvider.moss) {
      await Future<void>.delayed(const Duration(seconds: 4));
      if (!owner.paused) return;
    } else if (owner.paused || !owner.ended) {
      return;
    }
    if (_disposed ||
        owner.active ||
        _finalizingRecordings.contains(_recordingKey(path: path)) ||
        owner.configuration.provider.isLive ||
        !owner.configuration.enabled ||
        !_isConfigured(owner.configuration)) {
      return;
    }
    if (owner.configuration.provider != SttProvider.moss) {
      return _transcribeWithWhisper(owner.configuration, path);
    }
    try {
      await _mossJobs.enqueue(
        _recordingKey(path: path),
        path,
        key: owner.configuration.mossKey,
      );
    } catch (_) {
      owner.error = 'Could not save the transcription job. Retry in recording details.';
      notifyListeners();
    }
  }

  Future<void> _loadPersistedSettings() async {
    final s = await AppSettingsStore.load();
    if (s.sonioxApiKey != null) _sonioxStt.apiKeyOverride = s.sonioxApiKey;
    _mossStt.apiKeyOverride = s.mossApiKey;
    _applyAiConfig(
      AiConfig(
        provider: s.aiProvider,
        claudeModel: s.claudeModel,
        openAiModel: s.openAiModel,
        geminiModel: s.geminiModel,
        claudeApiKey: s.claudeApiKey,
        openAiApiKey: s.openAiApiKey,
        geminiApiKey: s.geminiApiKey,
        deepSeekApiKey: s.deepSeekApiKey,
      ),
    );
    whisperHost = s.whisperHost;
    groqApiKey = s.groqApiKey;
    offlineModel = s.offlineModel;
    autoTranscribe = s.autoTranscribe;
    autoRealtime = s.autoRealtime;
    autoActions = s.autoActions;
    autoNames = s.autoNames;
    transcriptLanguage = s.transcriptLanguage;
    appleSourceLanguage = s.appleSourceLanguage;
    translationTargetLanguage = s.translationTargetLanguage;
    transcriptFontSize = s.fontSize;
    themeMode = s.themeMode;
    ownerLanguage = isSonioxLanguage(s.ownerLanguage)
        ? s.ownerLanguage.toLowerCase()
        : 'zh';
    guestLanguage = isSonioxLanguage(s.guestLanguage)
        ? s.guestLanguage.toLowerCase()
        : 'en';
    if (ownerLanguage == guestLanguage) {
      ownerLanguage = 'zh';
      guestLanguage = 'en';
    }
    sttMode = autoTranscribe ? s.sttMode : SttDisplayMode.transcription;
    await refreshAppleCapabilities();
    if (_disposed) return;
    speechProvider = initialSpeechProvider(
      saved: s.speechProvider,
      appleSupported: appleCapabilities.supported,
      sonioxConfigured: _sonioxStt.isConfigured,
    );
    if (!speechProvider.isLive ||
        (speechProvider == SttProvider.apple &&
            sttMode == SttDisplayMode.conversation)) {
      sttMode = SttDisplayMode.transcription;
    }
    if (s.speechProvider == null) unawaited(_persistSettings());
    notifyListeners();
  }

  Future<void> _persistSettings({bool strict = false}) async {
    await AppSettingsStore.save(
      AppSettings(
        speechProvider: speechProvider,
        appleSourceLanguage: appleSourceLanguage,
        sonioxApiKey: _sonioxStt.apiKeyOverride,
        mossApiKey: _mossStt.apiKeyOverride,
        deepSeekApiKey: aiConfig.deepSeekApiKey,
        claudeApiKey: aiConfig.claudeApiKey,
        aiProvider: aiConfig.provider,
        claudeModel: aiConfig.claudeModel,
        openAiApiKey: aiConfig.openAiApiKey,
        geminiApiKey: aiConfig.geminiApiKey,
        openAiModel: aiConfig.openAiModel,
        geminiModel: aiConfig.geminiModel,
        whisperHost: whisperHost,
        groqApiKey: groqApiKey,
        offlineModel: offlineModel,
        autoTranscribe: autoTranscribe,
        autoRealtime: autoRealtime,
        autoActions: autoActions,
        autoNames: autoNames,
        transcriptLanguage: transcriptLanguage,
        sttMode: sttMode,
        translationTargetLanguage: translationTargetLanguage,
        ownerLanguage: ownerLanguage,
        guestLanguage: guestLanguage,
        fontSize: transcriptFontSize,
        themeMode: themeMode,
      ),
      strict: strict,
    );
  }

  bool get appleSpeechReady =>
      appleSourceLanguage.isNotEmpty &&
      appleCapabilities.supported &&
      appleCapabilities.speechStatus == SpeechResourceStatus.ready &&
      !appleCapabilitiesLoading;

  bool get appleTranslationAvailable =>
      appleSourceLanguage.isNotEmpty &&
      appleCapabilities.supported &&
      appleCapabilities.translationStatus == SpeechResourceStatus.ready &&
      !appleCapabilitiesLoading;

  bool get conversationModeAvailable =>
      autoTranscribe && speechProvider == SttProvider.soniox;

  Future<void> refreshAppleCapabilities() async {
    final revision = ++_capabilityRevision;
    appleCapabilitiesLoading = true;
    appleSetupError = null;
    notifyListeners();
    try {
      var result = await _appleSpeech.capabilities(
        sourceLanguage: appleSourceLanguage.isEmpty
            ? null
            : appleSourceLanguage,
        targetLanguage: translationTargetLanguage,
      );
      if (_disposed || revision != _capabilityRevision) return;
      if (appleSourceLanguage.isEmpty &&
          result.suggestedSourceLanguage != null) {
        appleSourceLanguage = result.suggestedSourceLanguage!;
        result = await _appleSpeech.capabilities(
          sourceLanguage: appleSourceLanguage,
          targetLanguage: translationTargetLanguage,
        );
        if (_disposed || revision != _capabilityRevision) return;
      }
      appleCapabilities = result;
    } catch (error) {
      if (_disposed || revision != _capabilityRevision) return;
      appleCapabilities = const AppleSpeechCapabilities.unsupported();
      appleSetupError = _speechErrorMessage(error);
    } finally {
      if (!_disposed && revision == _capabilityRevision) {
        appleCapabilitiesLoading = false;
        notifyListeners();
      }
    }
  }

  Future<void> prepareAppleLanguages() async {
    if (appleLanguagePreparationBusy) return;
    if (appleSourceLanguage.isEmpty) {
      appleSetupError = 'Choose a recording language';
      notifyListeners();
      return;
    }
    appleLanguagePreparationBusy = true;
    appleSetupError = null;
    notifyListeners();
    try {
      await _appleSpeech.prepareLanguages(
        sourceLanguage: appleSourceLanguage,
        targetLanguage: translationTargetLanguage,
      );
      if (_disposed) return;
      await refreshAppleCapabilities();
      await _persistSettings();
    } catch (error) {
      if (!_disposed) {
        // Speech may have installed even if the optional translation pair failed.
        await refreshAppleCapabilities();
        appleSetupError = _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed) {
        appleLanguagePreparationBusy = false;
        notifyListeners();
      }
    }
  }

  void setSpeechProvider(SttProvider provider) {
    if (provider == speechProvider) return;
    speechProvider = provider;
    if (!provider.isLive ||
        (provider == SttProvider.apple &&
            sttMode == SttDisplayMode.conversation)) {
      sttMode = SttDisplayMode.transcription;
    }
    notifyListeners();
    unawaited(_persistSettings());
    if (provider == SttProvider.apple) unawaited(refreshAppleCapabilities());
  }

  void setAppleSourceLanguage(String language) {
    final code = language.trim();
    if (appleSourceLanguage == code) return;
    appleSourceLanguage = code;
    unawaited(refreshAppleCapabilities());
    unawaited(_persistSettings());
  }

  _SpeechConfiguration get _settingsConfiguration => _SpeechConfiguration(
    provider: speechProvider,
    sourceLanguage: speechProvider == SttProvider.apple
        ? appleSourceLanguage
        : transcriptLanguage,
    targetLanguage: translationTargetLanguage,
    ownerLanguage: ownerLanguage,
    guestLanguage: guestLanguage,
    mode: !speechProvider.isLive
        ? SttDisplayMode.transcription
        : sttMode,
    enabled: autoTranscribe,
    appleReady: appleSpeechReady,
    appleTranslationReady: appleTranslationAvailable,
    sonioxKey: _sonioxStt.apiKey,
    mossKey: _mossStt.apiKey,
    whisperKey: _whisperKey,
    whisperHost: whisperHost,
    offlineFiles: offlineModels?.filesOf(offlineModel),
  );

  _RecordingSession? get _currentRecording =>
      _recordingSessions[_currentSessionId];
  bool get _liveProcessing =>
      recording ||
      realtimeState.active ||
      streamingSttActive ||
      _streamSttStarting ||
      (_currentRecording?.finalizing ?? false);
  // Final BLE/file callbacks can arrive after capture and stream flags clear.
  // They still belong to this take and must never adopt the next provider.
  _SpeechConfiguration get _activeConfiguration =>
      _liveConfiguration ?? _settingsConfiguration;
  bool _isConfigured(_SpeechConfiguration config) =>
      config.provider == SttProvider.apple
      ? config.appleReady && config.sourceLanguage.isNotEmpty
      : config.provider == SttProvider.moss
      ? config.mossKey?.isNotEmpty == true
      : config.provider == SttProvider.whisper
      ? config.whisperKey?.isNotEmpty == true
      : config.provider == SttProvider.offline
      ? config.offlineFiles != null
      : config.sonioxKey?.isNotEmpty == true;
  bool get _activeSttConfigured => _isConfigured(_activeConfiguration);
  bool get _activeAutoTranscribe => _activeConfiguration.enabled;
  String get activeTranslationTargetLanguage =>
      _activeConfiguration.targetLanguage;
  String get activeOwnerLanguage => _activeConfiguration.ownerLanguage;
  String get activeGuestLanguage => _activeConfiguration.guestLanguage;

  RecordingReference? get currentRecordingReference {
    final session = _currentRecording;
    if (session == null) return null;
    return RecordingReference(
      sessionId: session.id,
      fileId: session.fileId,
      path: session.path,
    );
  }

  String _recordingKey({int? fileId, String? path}) {
    final id = fileId ?? (path == null ? null : fileIdFromPath(path));
    return id == null ? 'path:$path' : 'file:$id';
  }

  String _referenceKey(RecordingReference ref) {
    final session = _recordingSessions[ref.sessionId];
    return _recordingKey(
      fileId: session?.fileId ?? ref.fileId,
      path: session?.path ?? ref.path,
    );
  }

  _RecordingSession? _sessionForReference(RecordingReference ref) {
    if (ref.sessionId != null) return _recordingSessions[ref.sessionId];
    final id =
        ref.fileId ?? (ref.path == null ? null : fileIdFromPath(ref.path!));
    for (final session in _recordingSessions.values.toList().reversed) {
      if (id != null && session.fileId == id ||
          ref.path != null && session.path == ref.path) {
        return session;
      }
    }
    return null;
  }

  RecordingViewData recordingView(RecordingReference ref) {
    final session = _sessionForReference(ref);
    final id =
        session?.fileId ??
        ref.fileId ??
        (ref.path == null ? null : fileIdFromPath(ref.path!));
    var path = id == null ? null : localPathsByFileId[id];
    if (path == null && id != null) {
      for (final candidate in exportedPaths) {
        if (fileIdFromPath(candidate) == id) {
          path = candidate;
          break;
        }
      }
    }
    path ??= session?.path ?? ref.path;
    final key = _recordingKey(fileId: id, path: path);
    final metadata = _transcriptMetadata[key];
    final stored = path == null
        ? (id == null ? null : transcriptForFileId(id))
        : transcriptForPath(path);
    final current = session != null && session.id == _currentSessionId;
    final readingLive = current && (session.active || session.finalizing);
    final text = readingLive ? session.text : (stored ?? session?.text ?? '');
    final savedTranslation = _recordingTranslations[key];
    final translated = readingLive
        ? session.translation
        : (savedTranslation?.sourceRevision == metadata?.revision
              ? savedTranslation
              : null);
    return RecordingViewData(
      reference: RecordingReference(
        sessionId: ref.sessionId,
        fileId: id,
        path: path,
      ),
      path: path,
      title: _recordingTitle(fileId: id, path: path),
      text: text,
      translation: translated ?? (stored == null ? session?.translation : null),
      sourceLanguage:
          metadata?.sourceLanguage ?? session?.configuration.sourceLanguage,
      mode: session?.configuration.mode ?? SttDisplayMode.transcription,
      provider:
          metadata?.provider ??
          session?.configuration.provider ??
          speechProvider,
      transcriptionEnabled: session?.configuration.enabled ?? autoTranscribe,
      speechReady: _isConfigured(
        session?.configuration ?? _settingsConfiguration,
      ),
      live: current && recording,
      paused: session?.paused ?? false,
      audioLocked:
          (current && (recording || session.finalizing)) ||
          _isRecordingAudioLocked(id, path),
      processing:
          _fileJobKey == key ||
          session?.finalizing == true ||
          (_mossJobs.forRecording(key)?.pending ?? false) ||
          _mossJobs.active?.recordingKey == key,
      error:
          _recordingErrors[key] ??
          _mossJobs.forRecording(key)?.error ??
          session?.error,
      progress: _fileJobKey == key
          ? fileTranscriptionProgress
          : _mossJobs.forRecording(key)?.progress,
      summary: _recordingSummaries[key],
      summarizing: _summarizingKeys.contains(key),
      summaryError: _summaryErrors[key],
      segments: path == null ? const [] : _segmentsForPath(path),
      speakerNames: path == null ? const {} : _speakerAliasesForPath(path),
      rawText: path == null ? null : rawTranscriptsByPath[path],
      recordedAt: id == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(id * 1000),
    );
  }

  /// The name the user typed, the name the app found, the title of the
  /// summary, or else the date.
  String _recordingTitle({required int? fileId, required String? path}) {
    final label = path == null ? '' : ExportCatalog.editableLabelFromPath(path);
    if (label.isNotEmpty) return label;
    final key = _recordingKey(fileId: fileId, path: path);
    final summary = _recordingSummaries[key]?.title?.trim() ?? '';
    return recordingNames[key] ??
        (summary.isNotEmpty
            ? summary
            : fileId == null
            ? 'Current recording'
            : recordingDateTitle(fileId));
  }

  String recordingDateTitle(int id) {
    final date = DateTime.fromMillisecondsSinceEpoch(id * 1000);
    String pad(int value) => value.toString().padLeft(2, '0');
    return '${date.year}/${pad(date.month)}/${pad(date.day)} ${pad(date.hour)}:${pad(date.minute)}';
  }

  /// Canonical path for a live session, resolved the same way [recordingView]
  /// does — so segments are stored under the key the detail screen reads.
  String? _recordingPathFor(_RecordingSession? session) {
    if (session == null) return null;
    final id =
        session.fileId ?? (session.path == null ? null : fileIdFromPath(session.path!));
    var path = id == null ? null : localPathsByFileId[id];
    if (path == null && id != null) {
      for (final candidate in exportedPaths) {
        if (fileIdFromPath(candidate) == id) {
          path = candidate;
          break;
        }
      }
    }
    return path ?? session.path;
  }

  bool _isRecordingAudioLocked(int? id, String? path) {
    final current = _currentRecording;
    final matches =
        current != null &&
        ((id != null && current.fileId == id) ||
            (path != null && current.path == path));
    return matches &&
            (recording || realtimeState.active || current.finalizing) ||
        (id != null && recording && realtimeState.fileId == id) ||
        _finalizingRecordings.contains(_recordingKey(fileId: id, path: path));
  }

  void _requireFinishedRecording(String path) {
    if (_isRecordingAudioLocked(fileIdFromPath(path), path)) {
      throw StateError('Try again after the recording is saved.');
    }
  }

  bool get fileProcessingBusy =>
      _fileJobKey != null || _mossJobs.busy || _liveProcessing;

  void _bindCurrentRecording({int? fileId, String? path}) {
    final session = _currentRecording;
    if (session == null) return;
    // A previous take can finish asynchronously after the next one starts.
    if (session.fileId != null && fileId != null && session.fileId != fileId) {
      return;
    }
    session.fileId ??= fileId ?? (path == null ? null : fileIdFromPath(path));
    if (path != null) session.path = path;
  }

  void _snapshotLiveText() {
    final session = _currentRecording;
    if (session == null) return;
    session.text =
        (transcriptPartial?.isNotEmpty == true
                ? transcriptPartial!
                : transcript)
            .trim();
    session.error = transcriptError;
    final turns = translationTurns.where((turn) => turn.text.trim().isNotEmpty);
    if (turns.isNotEmpty) {
      session.translation = RecordingTranslation(
        text: turns.map((turn) => turn.text.trim()).join('\n\n'),
        sourceLanguage: session.configuration.sourceLanguage,
        targetLanguage: session.configuration.targetLanguage,
        provider: session.configuration.provider,
        sourceRevision: 0,
      );
    }
  }

  void _saveLiveRecording(_RecordingSession session, {String? path}) {
    final destination = path ?? session.path;
    if (destination == null || session.text.isEmpty) return;
    session.path = destination;
    rememberTranscript(
      destination,
      session.text,
      provider: session.configuration.provider,
      sourceLanguage: session.configuration.sourceLanguage,
    );
    final translated = session.translation;
    if (translated != null) {
      final key = _recordingKey(path: destination);
      _recordingTranslations[key] = RecordingTranslation(
        text: translated.text,
        sourceLanguage: translated.sourceLanguage,
        targetLanguage: translated.targetLanguage,
        provider: translated.provider,
        sourceRevision: _transcriptMetadata[key]!.revision,
      );
      unawaited(_persistTranscripts());
    }
  }

  String _speechErrorMessage(Object error) {
    if (error is MossException) return error.message;
    if (error is WhisperException) return error.message;
    if (error is OfflineWhisperException) return error.message;
    final code = error is PlatformException ? error.code : error.toString();
    return switch (code) {
      'unsupported' => 'This device does not support on-device processing. Choose a cloud speech service in Settings.',
      'language_unsupported' => 'This language is not supported. Choose another language.',
      'resources_missing' => 'Download the required languages in Settings.',
      'cancelled' => 'Processing was cancelled. Try again.',
      'busy' => 'Wait for the current processing to finish, then try again.',
      'audio_invalid' => 'Could not read the recording. Download it again.',
      _ => 'Processing failed. Please try again.',
    };
  }

  Future<void> _loadPersistedDevice() async {
    if (_persistAuth) {
      final savedAuth = await DeviceStore.loadAuth();
      if (!_disposed && savedAuth != null) {
        authCredentials = savedAuth;
        if (authState == DeviceAuthState.unconfigured ||
            authState == DeviceAuthState.unknown) {
          authState = DeviceAuthState.unknown;
        }
        notifyListeners();
      }
    }
    final saved = await _persistedDeviceLoader();
    if (saved.device == null && !saved.bound) return;
    lastKnownDevice = saved.device;
    lastKnownInfo = saved.info;
    if (saved.bound) bound = true;
    // Surface on Device tab even before this session connects.
    activeDevice ??= lastKnownDevice;
    notifyListeners();
    if (saved.bound && saved.device != null) {
      unawaited(_startBoundDeviceReconnect());
    }
  }

  Future<void> _startBoundDeviceReconnect() async {
    if (connected ||
        phase == AppPhase.scanning ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    statusMessage = 'Auto-connecting to bound device…';
    await startScan();
  }

  /// Handle the one-shot action exposed through the iOS Action Button.
  ///
  /// Repeated invocations coalesce while a request is pending or sending. A
  /// request is never retained beyond its reconnect attempt, preventing a
  /// later unrelated auto-reconnect from unexpectedly starting a recording.
  Future<void> requestRecordingFromShortcut() async {
    shortcutNavigationRevision++;
    notifyListeners();

    if (_recordingShortcutPending || _recordingShortcutStarting) return;
    if (recording) {
      statusMessage = 'Recording';
      errorMessage = null;
      notifyListeners();
      return;
    }
    if (isWifiExportSession || isExporting) {
      _failRecordingShortcut('Exporting recordings; cannot start a new recording right now.');
      return;
    }

    _recordingShortcutPending = true;
    statusMessage = connected ? 'Starting quick recording…' : 'Quick recording: preparing to connect…';
    errorMessage = null;
    notifyListeners();

    await _persistedDeviceLoaded;
    if (!_recordingShortcutPending) return;

    if (recording) {
      _finishRecordingShortcut();
      statusMessage = 'Recording';
      notifyListeners();
      return;
    }

    if (connected && _ble.isConnected) {
      if (blocksRecordingControl) {
        _failRecordingShortcut('Device is busy. Press the action button again later.');
        return;
      }
      await _runPendingRecordingShortcutIfReady();
      return;
    }

    if (!bound || lastKnownDevice == null) {
      _failRecordingShortcut('No bound recorder found. Connect the device in the app first.');
      return;
    }

    statusMessage = 'Quick recording: connecting ${lastKnownDevice!.displayName}…';
    _startRecordingShortcutScanTimeout();
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      _recordingShortcutConnecting = true;
      _recordingShortcutTimer?.cancel();
      _recordingShortcutTimer = null;
    }
    notifyListeners();

    if (phase != AppPhase.scanning &&
        phase != AppPhase.connecting &&
        !_ble.isConnecting) {
      await startScan();
      if (_recordingShortcutPending &&
          !connected &&
          phase == AppPhase.idle &&
          errorMessage != null) {
        _failRecordingShortcut(errorMessage!);
      }
    }
  }

  void _startRecordingShortcutScanTimeout() {
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = Timer(recordingShortcutScanTimeout, () {
      if (!_recordingShortcutPending || _recordingShortcutConnecting) return;
      _failRecordingShortcut('Could not find the bound recorder within 30 seconds. Move closer and try again.');
    });
  }

  void _finishRecordingShortcut() {
    _recordingShortcutPending = false;
    _recordingShortcutConnecting = false;
    _recordingShortcutTimer?.cancel();
    _recordingShortcutTimer = null;
  }

  void _failRecordingShortcut(String message) {
    _finishRecordingShortcut();
    statusMessage = 'Quick recording did not start';
    errorMessage = message;
    notifyListeners();
  }

  /// Returns null when there was no shortcut request, true for success/no-op,
  /// and false when the BLE start command failed.
  Future<bool?> _runPendingRecordingShortcutIfReady() async {
    if (!_recordingShortcutPending || _recordingShortcutStarting) return null;
    if (recording) {
      _finishRecordingShortcut();
      statusMessage = 'Recording';
      notifyListeners();
      return true;
    }
    if (!connected || !_ble.isConnected) return null;
    if (isWifiExportSession || isExporting) {
      _failRecordingShortcut('Exporting recordings; cannot start a new recording right now.');
      return false;
    }
    if (blocksRecordingControl) {
      _failRecordingShortcut('Device is busy. Press the action button again later.');
      return false;
    }

    _finishRecordingShortcut();
    _recordingShortcutStarting = true;
    try {
      final started = await _startRecordChecked();
      if (!started) {
        statusMessage = 'Quick recording did not start';
        notifyListeners();
      }
      return started;
    } finally {
      _recordingShortcutStarting = false;
    }
  }

  Future<void> _tryAutoConnectBoundDevice(List<ScannedDevice> scanned) async {
    if (!bound ||
        connected ||
        phase == AppPhase.connecting ||
        _ble.isConnecting) {
      return;
    }
    final saved = lastKnownDevice;
    if (saved == null) return;

    ScannedDevice? target;
    for (final candidate in scanned) {
      final sameId = candidate.id == saved.id;
      final sameMac =
          saved.macAddress != null &&
          candidate.macAddress != null &&
          candidate.macAddress == saved.macAddress;
      if (sameId || sameMac) {
        target = candidate;
        break;
      }
    }
    if (target == null) return;

    await connect(target);
  }

  Future<void> _persistDevice() async {
    final d = activeDevice ?? lastKnownDevice;
    if (d == null && !bound) {
      await DeviceStore.clear();
      return;
    }
    await DeviceStore.save(
      bound: bound,
      device: d,
      info: info ?? lastKnownInfo,
    );
  }

  Future<void> _loadPersistedTranscripts() async {
    final saved = await TranscriptStore.load();
    // Merge so a transcript completed during startup is never overwritten.
    for (final entry in saved.byPath.entries) {
      transcriptsByPath.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.byFileId.entries) {
      transcriptsByFileId.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.aliasesByPath.entries) {
      speakerAliasesByPath.putIfAbsent(
        entry.key,
        () => Map<String, String>.from(entry.value),
      );
    }
    for (final entry in saved.aliasesByFileId.entries) {
      speakerAliasesByFileId.putIfAbsent(
        entry.key,
        () => Map<String, String>.from(entry.value),
      );
    }
    for (final entry in saved.metadata.entries) {
      _transcriptMetadata.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.translations.entries) {
      final metadata = _transcriptMetadata[entry.key];
      if (metadata?.revision == entry.value.sourceRevision) {
        _recordingTranslations.putIfAbsent(entry.key, () => entry.value);
      }
    }
    for (final entry in saved.summaries.entries) {
      _recordingSummaries.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.segmentsByPath.entries) {
      segmentsByPath.putIfAbsent(entry.key, () => List.of(entry.value));
    }
    for (final entry in saved.rawByPath.entries) {
      rawTranscriptsByPath.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.chats.entries) {
      _chatHistories.putIfAbsent(entry.key, () => entry.value);
    }
    for (final entry in saved.chatTranscripts.entries) {
      _chatTranscripts.putIfAbsent(entry.key, () => entry.value);
    }
    notifyListeners();
  }

  Future<void> _persistTranscripts({bool strict = false}) async {
    await _transcriptsLoaded;
    await TranscriptStore.save(
      byPath: transcriptsByPath,
      byFileId: transcriptsByFileId,
      aliasesByPath: speakerAliasesByPath,
      aliasesByFileId: speakerAliasesByFileId,
      metadata: _transcriptMetadata,
      translations: _recordingTranslations,
      summaries: _recordingSummaries,
      segmentsByPath: segmentsByPath,
      rawByPath: rawTranscriptsByPath,
      chats: _chatHistories,
      chatTranscripts: _chatTranscripts,
      strict: strict,
    );
  }

  void _onRealtimeState(RealtimeStreamState s) {
    if (s.fileId != null || s.path != null) {
      final owner = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (owner != null && owner.id != _currentSessionId) {
        if (s.path != null && s.bytesReceived > 0 && !s.active) {
          _registerExportedPaths([s.path!]);
          _saveLiveRecording(owner, path: s.path);
          final key = _recordingKey(path: s.path);
          _finalizingRecordings.add(key);
          unawaited(
            _convertExportToWav(s.path!).whenComplete(() {
              _finalizingRecordings.remove(key);
              unawaited(_enqueueFinishedRecording(owner, s.path!));
              notifyListeners();
            }),
          );
        }
        notifyListeners();
        return;
      }
    }
    final wasActive = realtimeState.active;
    realtimeState = s;
    _bindCurrentRecording(fileId: s.fileId, path: s.path);
    if (s.path != null && s.bytesReceived > 0) {
      final path = s.path!;
      _registerExportedPaths([path]);
      // Prefer low-latency PCM stream STT; fall back to rolling Ogg batch.
      if (s.active &&
          _activeAutoTranscribe &&
          !_streamSttPreferred &&
          _activeConfiguration.provider == SttProvider.soniox &&
          !sonioxTranslationModeActive) {
        unawaited(
          _maybeTranscribeRolling(path, s.bytesReceived, finalPass: false),
        );
      }
    }
    // When a session finishes with data, keep path listed for playback + final STT.
    if (!s.active && s.path != null && s.bytesReceived > 0) {
      final finishedPath = s.path!;
      final finishedKey = _recordingKey(path: finishedPath);
      _finalizingRecordings.add(finishedKey);
      unawaited(
        _convertExportToWav(finishedPath).whenComplete(() {
          _finalizingRecordings.remove(finishedKey);
          final owner = _sessionForReference(
            RecordingReference(path: finishedPath),
          );
          if (owner != null && !owner.configuration.provider.isLive) {
            owner.finalizing = false;
            unawaited(_enqueueFinishedRecording(owner, finishedPath));
          }
          notifyListeners();
        }),
      );
      statusMessage =
          'Live recording saved ${s.path!.split('/').last}(${(s.bytesReceived / 1024).toStringAsFixed(1)} KB)';
      // Attach any live transcript we already have to this file card.
      final session = _sessionForReference(
        RecordingReference(fileId: s.fileId, path: s.path),
      );
      if (session != null) {
        if (session.id == _currentSessionId) _snapshotLiveText();
        _saveLiveRecording(session, path: s.path);
      }
      if (_recordWireStatus != 2) {
        if (_streamSttPreferred || _sttStream != null || _pendingPcm.isNotEmpty) {
          unawaited(_finishStreamStt(bindPath: s.path));
        } else if (_activeAutoTranscribe &&
            _activeConfiguration.provider == SttProvider.soniox) {
          unawaited(
            _maybeTranscribeRolling(s.path!, s.bytesReceived, finalPass: true),
          );
        }
      }
    } else if (wasActive && !s.active) {
      unawaited(_finishStreamStt(bindPath: s.path));
      _scheduleAutoTransferMissing();
    }
    notifyListeners();
  }

  /// Store per-file transcript so Home list can show text (not just a button).
  void rememberTranscript(
    String path,
    String text, {
    SttProvider? provider,
    String? sourceLanguage,
    List<TranscriptSegment>? segments,
    String? rawText,
  }) {
    final t = normalizeSttText(text);
    if (path.isEmpty || t.isEmpty) return;
    final key = _recordingKey(path: path);
    final previous = _rawTranscriptForPath(path);
    final metadata = _transcriptMetadata[key];
    final changed =
        previous != t ||
        metadata == null ||
        (sourceLanguage != null && sourceLanguage != metadata.sourceLanguage);
    if (changed) {
      _clearSpeakerAliases(path);
      _recordingTranslations.remove(key);
    }
    _transcriptMetadata[key] = TranscriptMetadata(
      provider: provider ?? metadata?.provider ?? SttProvider.soniox,
      sourceLanguage: sourceLanguage ?? metadata?.sourceLanguage,
      revision: (metadata?.revision ?? 0) + (changed ? 1 : 0),
    );
    transcriptsByPath[path] = t;
    // Also index by file id when known.
    final id = fileIdFromPath(path);
    if (id != null) transcriptsByFileId[id] = t;
    final segs = segments;
    if (segs != null && segs.isNotEmpty) {
      segmentsByPath[path] = List.of(segs);
    }
    final raw = rawText?.trim();
    if (raw != null && raw.isNotEmpty) {
      rawTranscriptsByPath[path] = raw;
    }
    unawaited(_persistTranscripts());
  }

  /// Cleaned structured segments for a local recording, if available.
  List<TranscriptSegment> segmentsForPath(String path) =>
      segmentsByPath[path] ?? const [];

  /// Segments for a path, rebuilding them from existing text when they are
  /// missing (no re-transcription — only data already on the device is used).
  List<TranscriptSegment> _segmentsForPath(String path) {
    final stored = segmentsByPath[path];
    if (stored != null && stored.isNotEmpty) return stored;
    final text = rawTranscriptsByPath[path] ?? transcriptsByPath[path];
    if (text == null || text.trim().isEmpty) return const [];
    final rebuilt = segmentsFromPlainText(text);
    if (rebuilt.isNotEmpty) {
      segmentsByPath[path] = rebuilt;
      unawaited(_persistTranscripts());
    }
    return rebuilt;
  }

  /// Original (pre-cleanup) Soniox text, if available.
  String? rawTranscriptForPath(String path) {
    final direct = rawTranscriptsByPath[path];
    if (direct != null && direct.isNotEmpty) return direct;
    return null;
  }

  Future<List<TranscriptSegment>> _cleanSegments(
    List<TranscriptSegment> segments,
  ) async {
    var cleaned = cleanSegmentsLocal(segments);
    if (aiConfig.isConfigured && cleaned.isNotEmpty) {
      cleaned = await cleanSegmentsWithAi(cleaned, config: aiConfig);
    }
    return cleaned;
  }

  /// Apply cleanup (Stage A + B) and store segments + cleaned text + raw text.
  ///
  /// Never silently skips storing segments when the transcript text is
  /// non-empty: if segments come back empty but text exists, it falls back to
  /// one segment per line using the recording's elapsed time.
  Future<void> _finalizeSonioxSegments({
    required String path,
    required String rawText,
    required List<TranscriptSegment> segments,
    required SttProvider provider,
    required String sourceLanguage,
    int durationMs = 0,
  }) async {
    if (path.isEmpty || rawText.trim().isEmpty) return;
    var segs = segments;
    if (segs.isEmpty) {
      debugPrint('[STT] no segments for $path; rebuilding from text');
      segs = segmentsFromPlainText(rawText, durationMs: durationMs);
    }
    if (segs.isEmpty) return;
    final cleaned = await _cleanSegments(segs);
    final cleanedText = renderSegmentsText(cleaned);
    rememberTranscript(
      path,
      cleanedText,
      provider: provider,
      sourceLanguage: sourceLanguage,
      segments: cleaned,
      rawText: rawText,
    );
    _transcriptReady(path);
  }

  /// Jump the player to a segment's start time and start playing.
  Future<void> playSegmentAt(
    String path, {
    int? fileId,
    required int startMs,
  }) async {
    final sameTrack =
        playingPath != null &&
        (playingPath == path || (fileId != null && playingFileId == fileId));
    if (!sameTrack) {
      await playExported(path, fileId: fileId);
      if (playingPath == null) return;
    }
    await seekTo(Duration(milliseconds: startMs));
    if (!isPlaying) {
      await togglePlayPause();
    }
  }

  String? transcriptForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      _speakerAliasesForPath(path),
    );
  }

  String? _rawTranscriptForPath(String path) {
    final direct = transcriptsByPath[path];
    if (direct != null && direct.isNotEmpty) return direct;
    final id = fileIdFromPath(path);
    if (id != null) {
      final byId = transcriptsByFileId[id];
      if (byId != null && byId.isNotEmpty) return byId;
    }
    // Only mirror *live* draft onto the newest export while a session is active.
    // Avoids showing a previous take's text on the file list after a new start.
    if (isLiveSession &&
        _currentRecording != null &&
        (fileIdFromPath(path) == _currentRecording!.fileId ||
            path == _currentRecording!.path)) {
      final live = transcript.trim();
      if (live.isNotEmpty) return live;
      final partial = transcriptPartial?.trim();
      if (partial != null && partial.isNotEmpty) return partial;
    }
    return null;
  }

  String? transcriptForFileId(int fileId) {
    final raw = transcriptsByFileId[fileId];
    if (raw == null) return null;
    return applyTranscriptSpeakerAliases(
      normalizeSttText(raw),
      speakerAliasesByFileId[fileId] ?? const {},
    );
  }

  List<TranscriptSpeaker> transcriptSpeakersForPath(String path) {
    final raw = _rawTranscriptForPath(path);
    if (raw == null) return const [];
    return extractTranscriptSpeakers(
      normalizeSttText(raw),
      aliases: _speakerAliasesForPath(path),
    );
  }

  Future<void> renameTranscriptSpeaker(
    String path,
    String speakerId,
    String value,
  ) async {
    final id = speakerId.trim();
    final raw = _rawTranscriptForPath(path);
    if (id.isEmpty ||
        raw == null ||
        !extractTranscriptSpeakers(
          normalizeSttText(raw),
        ).any((speaker) => speaker.id == id)) {
      throw ArgumentError('Speaker does not exist');
    }

    var alias = value.trim();
    alias = alias.replaceFirst(RegExp(r'[:：]\s*$'), '').trimRight();
    if (alias.isEmpty) throw ArgumentError('Enter a speaker name');
    if (alias.runes.length > 40) throw ArgumentError('Speaker name cannot exceed 40 characters');

    final defaultLabel = 'Speaker $id';
    _setSpeakerAlias(speakerAliasesByPath, path, id, alias, defaultLabel);
    final fileId = fileIdFromPath(path);
    if (fileId != null) {
      _setSpeakerAlias(speakerAliasesByFileId, fileId, id, alias, defaultLabel);
    }
    notifyListeners();
    await _persistTranscripts();
  }

  Map<String, String> _speakerAliasesForPath(String path) {
    final direct = speakerAliasesByPath[path];
    if (direct != null) return direct;
    final id = fileIdFromPath(path);
    return id == null ? const {} : speakerAliasesByFileId[id] ?? const {};
  }

  void _setSpeakerAlias<K>(
    Map<K, Map<String, String>> aliasesByRecording,
    K recording,
    String speakerId,
    String alias,
    String defaultLabel,
  ) {
    if (alias == defaultLabel) {
      final aliases = aliasesByRecording[recording];
      aliases?.remove(speakerId);
      if (aliases?.isEmpty ?? false) aliasesByRecording.remove(recording);
      return;
    }
    aliasesByRecording.putIfAbsent(
      recording,
      () => <String, String>{},
    )[speakerId] = alias;
  }

  void _clearSpeakerAliases(String path) {
    speakerAliasesByPath.remove(path);
    final id = fileIdFromPath(path);
    if (id != null) speakerAliasesByFileId.remove(id);
  }

  /// Live BLE Opus frame → PCM16 → provider WS STT (when auto-transcribe on).
  void _onRealtimeOpusFrame(Uint8List frame) {
    if (!_activeConfiguration.provider.isLive ||
        !_activeAutoTranscribe ||
        !_activeSttConfigured ||
        _recordWireStatus == 2) {
      return;
    }
    if (!_preferStreamStt) return;
    if (!_opusPcm.ensureStarted()) {
      _preferStreamStt = false;
      if (sonioxTranslationModeActive) {
        transcriptError = '$_activeTranslationModeLabel could not start live audio decoding';
        notifyListeners();
      }
      return;
    }
    final pcm = _opusPcm.decodeFrame(frame);
    if (pcm == null || pcm.isEmpty) return;
    pcmFramesDecoded = _opusPcm.framesDecoded;

    final session = _sttStream;
    if (session != null && session.isServerReady) {
      session.sendPcm(pcm);
      return;
    }
    // Buffer PCM while WS handshakes so early frames are not dropped.
    _pendingPcm.add(pcm);
    if (_pendingPcm.length > 16000 * 2 * 5) {
      // Cap ~5s pending to avoid RAM blow-up if WS never comes up.
      final all = _pendingPcm.toBytes();
      _pendingPcm.clear();
      _pendingPcm.add(Uint8List.sublistView(all, all.length ~/ 2));
    }
    unawaited(_ensureStreamStt());
  }

  /// Prefer PCM WS when decode works; false after hard stream failure → Ogg batch.
  bool get _streamSttPreferred =>
      _activeConfiguration.provider.isLive &&
      _preferStreamStt &&
      _opusPcm.isReady &&
      _activeAutoTranscribe;

  Future<bool> _ensureStreamStt({bool force = false}) async {
    if (!_activeConfiguration.provider.isLive ||
        !_activeAutoTranscribe ||
        !_activeSttConfigured ||
        !_preferStreamStt) {
      return false;
    }
    if (!force && _sttStream != null && _sttStream!.isServerReady) {
      streamingSttActive = true;
      _flushPendingPcm();
      return true;
    }
    if (!force && _streamSttStarting) return false;
    final config = _activeConfiguration;
    if (config.provider == SttProvider.apple &&
        config.mode == SttDisplayMode.translation &&
        !config.appleTranslationReady) {
      transcriptError = 'Download the translation language in Settings.';
      _snapshotLiveText();
      notifyListeners();
      // Recognition remains useful even if translation resources are missing.
    }
    if (!_opusPcm.ensureStarted()) {
      _preferStreamStt = false;
      if (sonioxTranslationModeActive) {
        transcriptError = '$_activeTranslationModeLabel could not start live audio decoding';
        notifyListeners();
      }
      return false;
    }

    _streamSttStarting = true;
    final revision = ++_sttLifecycleRevision;
    SttStreamSession? session;
    StreamSubscription<SttStreamEvent>? subscription;
    try {
      final previousSession = _sttStream;
      final previousSubscription = _sttStreamSub;
      final carriedTokens = previousSession is SonioxSttStreamSession
          ? previousSession.finalTokens
          : const <Map<String, dynamic>>[];
      _sttStream = null;
      _sttStreamSub = null;
      await previousSubscription?.cancel();
      await previousSession?.close();
      await previousSession?.dispose();
      if (revision != _sttLifecycleRevision) return false;

      if (config.provider == SttProvider.apple) {
        await _fileCancellation;
        if (revision != _sttLifecycleRevision) return false;
      }

      session = _createStreamSession(config, initialTokens: carriedTokens);
      subscription = session.events.listen((event) {
        if (revision == _sttLifecycleRevision) {
          _onSttStreamEvent(event);
        }
      });
      _sttStream = session;
      _sttStreamSub = subscription;
      await session.start();
      if (revision != _sttLifecycleRevision) return false;
      streamingSttActive = true;
      _preferStreamStt = true;
      transcriptError =
          config.provider == SttProvider.apple &&
              config.mode == SttDisplayMode.translation &&
              !config.appleTranslationReady
          ? 'Download the translation language in Settings; it applies to the next recording.'
          : null;
      statusMessage = 'Transcribing';
      _snapshotLiveText();
      _flushPendingPcm();
      notifyListeners();
      return true;
    } catch (e) {
      if (revision != _sttLifecycleRevision) return false;
      debugPrint('[STT] ${config.provider.name} stream start failed: $e');
      streamingSttActive = false;
      _preferStreamStt = false;
      _pendingPcm.clear();
      transcriptError = config.provider == SttProvider.apple
          ? _speechErrorMessage(e)
          : 'Live transcription failed. Retry after the recording is saved.';
      _snapshotLiveText();
      if (identical(_sttStream, session)) _sttStream = null;
      if (identical(_sttStreamSub, subscription)) _sttStreamSub = null;
      await subscription?.cancel();
      await session?.close();
      await session?.dispose();
      notifyListeners();
      return false;
    } finally {
      if (revision == _sttLifecycleRevision) {
        _streamSttStarting = false;
      }
    }
  }

  SttStreamSession _createStreamSession(
    _SpeechConfiguration config, {
    List<Map<String, dynamic>> initialTokens = const [],
  }) {
    if (config.provider == SttProvider.apple) {
      return _appleSpeech.createStreamSession(
        sourceLanguage: config.sourceLanguage,
        targetLanguage:
            config.mode == SttDisplayMode.translation &&
                config.appleTranslationReady
            ? config.targetLanguage
            : null,
      );
    }
    final communication = config.mode == SttDisplayMode.conversation;
    final translationConfig = switch (config.mode) {
      SttDisplayMode.transcription => const SonioxTranslationConfig.none(),
      SttDisplayMode.translation => SonioxTranslationConfig.oneWay(
        config.targetLanguage,
      ),
      SttDisplayMode.conversation => SonioxTranslationConfig.twoWay(
        config.ownerLanguage,
        config.guestLanguage,
      ),
    };
    return SonioxSttStreamSession(
      apiKey: config.sonioxKey!,
      sampleRate: 16000,
      languageHints: communication
          ? [config.ownerLanguage, config.guestLanguage]
          : (config.sourceLanguage == 'auto'
                ? const []
                : [config.sourceLanguage]),
      translation: translationConfig,
      initialTokens: initialTokens,
    );
  }

  void _flushPendingPcm() {
    final session = _sttStream;
    if (session == null || !session.isServerReady) return;
    if (_pendingPcm.isEmpty) return;
    final buf = _pendingPcm.toBytes();
    _pendingPcm.clear();
    session.sendPcm(buf);
  }

  /// Schedule a single UI refresh for a burst of partial events (≈4/sec).
  void _scheduleLiveFlush() {
    if (_liveFlushScheduled) return;
    _liveFlushScheduled = true;
    _liveFlushTimer ??= Timer(const Duration(milliseconds: 250), () {
      _liveFlushTimer = null;
      _liveFlushScheduled = false;
      if (!_disposed) notifyListeners();
    });
  }

  void _onSttStreamEvent(SttStreamEvent e) {
    final translationSnapshotUpdated =
        (translationModeActive || communicationModeActive) &&
        (e.type == 'partial' || e.type == 'done');
    if (translationSnapshotUpdated) {
      if (translationModeActive) {
        translationTurns = e.translationTurns
            .where(
              (turn) => turn.targetLanguage == activeTranslationTargetLanguage,
            )
            .toList(growable: false);
        pendingTranslationSource = e.pendingTranslationSource;
      } else if (communicationModeActive) {
        ownerTranslationTurns = e.translationTurns
            .where((turn) => turn.targetLanguage == activeOwnerLanguage)
            .toList(growable: false);
        guestTranslationTurns = e.translationTurns
            .where((turn) => turn.targetLanguage == activeGuestLanguage)
            .toList(growable: false);
      }
    }
    switch (e.type) {
      case 'partial':
        if (e.text.isEmpty) {
          if (translationSnapshotUpdated) {
            transcribing = true;
            _snapshotLiveText();
            _scheduleLiveFlush();
          }
          return;
        }
        final incoming = normalizeSttText(e.text);
        if (incoming.isEmpty) return;
        if (_activeConfiguration.provider == SttProvider.apple) {
          if (e.speechFinal) {
            transcript = incoming;
            transcriptPartial = null;
          } else {
            transcriptPartial = incoming;
          }
        } else if (e.speechFinal) {
          final prev = transcript.trim();
          // Cumulative drafts (Soniox) already include prior text.
          if (prev.isNotEmpty && incoming.startsWith(prev)) {
            transcript = incoming;
          } else {
            transcript = prev.isEmpty ? incoming : '$prev $incoming'.trim();
          }
          transcriptPartial = null;
        } else {
          final base = transcript.trim();
          if (base.isEmpty || incoming.startsWith(base)) {
            transcriptPartial = incoming;
          } else {
            transcriptPartial = '$base $incoming'.trim();
          }
        }
        transcribing = true;
        _snapshotLiveText();
        _scheduleLiveFlush();
      case 'done':
        if (e.text.isNotEmpty) {
          transcript = normalizeSttText(e.text);
          transcriptPartial = null;
        }
        transcribing = false;
        streamingSttActive = false;
        statusMessage = 'Transcription complete';
        _snapshotLiveText();
        notifyListeners();
      case 'error':
        transcriptError = _activeConfiguration.provider == SttProvider.apple
            ? _speechErrorMessage(
                PlatformException(code: e.error ?? 'processing_failed'),
              )
            : 'Live transcription was interrupted. Retry after the recording is saved.';
        streamingSttActive = false;
        _preferStreamStt = false;
        _snapshotLiveText();
        notifyListeners();
      case 'translationError':
        transcriptError = 'Translation failed; the original text is kept. Retry after the recording is saved.';
        _snapshotLiveText();
        notifyListeners();
      case 'closed':
        streamingSttActive = false;
        transcribing = false;
        _snapshotLiveText();
        notifyListeners();
      default:
        break;
    }
  }

  @visibleForTesting
  void attachSttStreamForTesting(SttStreamSession session) {
    final revision = ++_sttLifecycleRevision;
    _sttStream = session;
    _sttStreamSub = session.events.listen((event) {
      if (revision == _sttLifecycleRevision) {
        _onSttStreamEvent(event);
      }
    });
    streamingSttActive = true;
  }

  @visibleForTesting
  void handleRealtimeOpusFrameForTesting(Uint8List frame) =>
      _onRealtimeOpusFrame(frame);

  @visibleForTesting
  void handleRealtimeStateForTesting(RealtimeStreamState state) =>
      _onRealtimeState(state);

  Future<void> _finishStreamStt({String? bindPath}) async {
    final session = _sttStream;
    final recordingSession = _currentRecording;
    // Resolve the canonical path the same way the batch path does, so segments
    // are stored under the key the detail screen reads.
    final resolvedPath = _recordingPathFor(recordingSession) ?? bindPath;
    if (session == null && _pendingPcm.isEmpty) {
      if (recordingSession != null) {
        recordingSession.finalizing = false;
        _snapshotLiveText();
        _saveLiveRecording(recordingSession, path: resolvedPath);
        if (resolvedPath != null) {
          unawaited(
            _finalizeSonioxSegments(
              path: resolvedPath,
              rawText: recordingSession.text,
              segments: const [],
              provider: recordingSession.configuration.provider,
              sourceLanguage: recordingSession.configuration.sourceLanguage,
            ),
          );
        }
      }
      return;
    }
    if (recordingSession != null) recordingSession.finalizing = true;
    final revision = _sttLifecycleRevision;
    final subscription = _sttStreamSub;
    _sttStream = null;
    _sttStreamSub = null;
    streamingSttActive = false;
    List<TranscriptSegment> doneSegments = const [];
    String doneText = '';
    var doneDurationMs = 0;
    try {
      if (session != null) {
        _flushPendingPcmTo(session);
        final done = await session.finish();
        if (revision != _sttLifecycleRevision) return;
        if (done != null) {
          doneText = done.text;
          doneSegments = done.segments;
          doneDurationMs = ((done.durationSec ?? 0) * 1000).round();
          // Prefer stitched session text when longer / complete.
          if (done.text.isNotEmpty && done.text.length >= transcript.length) {
            transcript = done.text;
          }
          transcriptPartial = null;
        }
      }
      if (revision != _sttLifecycleRevision) return;
      _snapshotLiveText();
      if (recordingSession != null) {
        _saveLiveRecording(recordingSession, path: resolvedPath);
        // Always finalize segments (guard falls back to line segments when
        // the stream produced text but no structured segments).
        unawaited(
          _finalizeSonioxSegments(
            path: resolvedPath ?? recordingSession.path ?? '',
            rawText: doneText.isNotEmpty ? doneText : recordingSession.text,
            segments: doneSegments,
            provider: recordingSession.configuration.provider,
            sourceLanguage: recordingSession.configuration.sourceLanguage,
            durationMs: doneDurationMs,
          ),
        );
      }
    } catch (e) {
      debugPrint('[STT] stream finish: $e');
      if (revision == _sttLifecycleRevision && recordingSession != null) {
        transcriptError = 'Some processing did not finish. Retry in recording details.';
        _snapshotLiveText();
        _saveLiveRecording(recordingSession, path: resolvedPath);
      }
    } finally {
      await subscription?.cancel();
      await session?.dispose();
      if (recordingSession != null) recordingSession.finalizing = false;
      if (revision == _sttLifecycleRevision) {
        _pendingPcm.clear();
        transcribing = _fileJobKey != null;
        notifyListeners();
      }
    }
  }

  void _cancelStreamSttAfterPause() {
    _snapshotLiveText();
    final recordingSession = _currentRecording;
    final session = _sttStream;
    final carriedTokens = session is SonioxSttStreamSession
        ? session.finalTokens
        : const <Map<String, dynamic>>[];
    if (recordingSession != null) {
      recordingSession.active = false;
      recordingSession.paused = true;
      recordingSession.finalizing = false;
      final path = _recordingPathFor(recordingSession);
      _saveLiveRecording(recordingSession, path: path);
      if (path != null) {
        // Persist segments on pause too (build from carried tokens or text).
        final segments = carriedTokens.isEmpty
            ? const <TranscriptSegment>[]
            : buildTranscriptSegments(carriedTokens);
        unawaited(
          _finalizeSonioxSegments(
            path: path,
            rawText: recordingSession.text,
            segments: segments,
            provider: recordingSession.configuration.provider,
            sourceLanguage: recordingSession.configuration.sourceLanguage,
          ),
        );
      }
    }
    final subscription = _sttStreamSub;
    _sttLifecycleRevision++;
    _sttStream = null;
    _sttStreamSub = null;
    _streamSttStarting = false;
    _pendingPcm.clear();
    streamingSttActive = false;
    if (transcribingPath == null) transcribing = false;
    transcriptError = null;

    Future<void>? closeFuture;
    try {
      // Soniox marks the socket closed synchronously before its first await.
      closeFuture = session?.close();
    } catch (e) {
      debugPrint('[STT] pause close: $e');
    }
    unawaited(() async {
      try {
        await subscription?.cancel();
        await closeFuture;
        await session?.dispose();
      } catch (e) {
        debugPrint('[STT] pause dispose: $e');
      }
    }());
  }

  void _flushPendingPcmTo(SttStreamSession session) {
    if (_pendingPcm.isEmpty) return;
    final buf = _pendingPcm.toBytes();
    _pendingPcm.clear();
    session.sendPcm(buf);
  }

  void setAutoTranscribe(bool v) {
    autoTranscribe = v;
    if (!v) {
      sttMode = SttDisplayMode.transcription;
      if (!_liveProcessing) _resetTranslationTurns();
    }
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setAutoRealtime(bool v) {
    autoRealtime = v;
    if (!v && _autoTransferRunning) _blePull.cancel();
    notifyListeners();
    unawaited(_persistSettings());
    if (v && connected) {
      if (recording || info?.recording == true) {
        unawaited(_maybeStartAutoRealtime(reason: 'setting_enabled'));
      } else {
        unawaited(refreshFilesOnTabEnter());
      }
    }
  }

  /// Background stream finalization can outlive a recorder disconnect after a
  /// long take; it must not keep the live page open once the device is gone.
  bool get isLiveSession =>
      connected && (recording || realtimeState.active || streamingSttActive);

  bool get sonioxTranslationModeAvailable =>
      autoTranscribe &&
      (speechProvider == SttProvider.soniox ||
          (speechProvider == SttProvider.apple && appleTranslationAvailable));

  bool get translationModeActive =>
      _activeConfiguration.enabled &&
      _activeConfiguration.mode == SttDisplayMode.translation;

  bool get communicationModeActive =>
      _activeConfiguration.enabled &&
      _activeConfiguration.provider == SttProvider.soniox &&
      _activeConfiguration.mode == SttDisplayMode.conversation;

  bool get sonioxTranslationModeActive =>
      _activeConfiguration.provider == SttProvider.soniox &&
      (translationModeActive || communicationModeActive);

  String get _activeTranslationModeLabel =>
      translationModeActive ? 'Translation mode' : 'Conversation mode';

  bool get isCommunicationLiveSession =>
      communicationModeActive && isLiveSession;

  void setTranscriptLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    transcriptLanguage = normalized.isEmpty ? 'auto' : normalized;
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setSonioxApiKey(String? key) {
    final t = key?.trim();
    _sonioxStt.apiKeyOverride = (t == null || t.isEmpty) ? null : t;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Saved / override keys for Settings text fields (not env-only secrets).
  String? get sonioxApiKeyStored => _sonioxStt.apiKeyOverride;

  /// Service, model and keys used for summaries, chat and cleanup.
  AiConfig get aiConfig => _summaryService.config;

  void _applyAiConfig(AiConfig config) {
    _summaryService.config = config;
    _chatService.config = config;
  }

  void setAiConfig(AiConfig config) {
    _applyAiConfig(config);
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setAutoActions(bool value) {
    autoActions = value;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// Key under which [actionInbox] files the to-dos of a recording.
  String actionKey(RecordingReference ref) {
    final view = recordingView(ref);
    return _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
  }

  /// Reverse of [_recordingKey].
  RecordingReference referenceForKey(String key) => key.startsWith('file:')
      ? RecordingReference(fileId: int.parse(key.substring(5)))
      : RecordingReference(path: key.substring(5));

  ActionSource _actionSource(String key) {
    final view = recordingView(referenceForKey(key));
    return (
      segments: view.segments.isNotEmpty
          ? view.segments
          : segmentsFromPlainText(normalizeSttText(view.text)),
      speakerNames: view.speakerNames,
      recordedAt: view.recordedAt,
    );
  }

  /// Called whenever a recording got its final transcript.
  void _transcriptReady(String path) {
    if (_disposed) return;
    if (autoNames) {
      unawaited(recordingNames.name(_recordingKey(path: path)));
    }
    _findActions(path);
  }

  Future<NameSource?> _nameSource(String key) async {
    final view = recordingView(referenceForKey(key));
    final path = view.path;
    if (path == null || ExportCatalog.editableLabelFromPath(path).isNotEmpty) {
      return null;
    }
    final source = _actionSource(key);
    return (
      start: view.recordedAt,
      length: () async =>
          await AudioDuration.read(path) ??
          Duration(milliseconds: source.segments.lastOrNull?.endMs ?? 0),
      segments: source.segments,
      speakerNames: source.speakerNames,
    );
  }

  /// Finished recordings with a transcript that only have a date as name.
  Set<String> get unnamedRecordings => {
    for (final path in exportedPaths)
      if (ExportCatalog.editableLabelFromPath(path).isEmpty &&
          !_isRecordingAudioLocked(fileIdFromPath(path), path) &&
          (transcriptForPath(path)?.trim().isNotEmpty ?? false) &&
          !recordingNames.wasTried(_recordingKey(path: path)))
        _recordingKey(path: path),
  };

  void nameOlderRecordings() {
    for (final key in unnamedRecordings) {
      unawaited(recordingNames.name(key));
    }
  }

  void setAutoNames(bool value) {
    autoNames = value;
    notifyListeners();
    unawaited(_persistSettings());
  }

  void _findActions(String path) {
    if (_disposed || !autoActions || !aiConfig.isConfigured) return;
    unawaited(actionInbox.scan(_recordingKey(path: path)));
  }

  /// Finished recordings with a transcript that were never checked for
  /// to-dos, such as those made before the feature existed.
  Set<String> get unscannedRecordings => {
    for (final path in exportedPaths)
      if (!_isRecordingAudioLocked(fileIdFromPath(path), path) &&
          (transcriptForPath(path)?.trim().isNotEmpty ?? false) &&
          !actionInbox.isScanned(_recordingKey(path: path)))
        _recordingKey(path: path),
  };

  void scanOlderRecordings() {
    for (final key in unscannedRecordings) {
      unawaited(actionInbox.scan(key, manual: true));
    }
  }

  Future<void> _notifyActionsFound(List<ActionItem> waiting) async {
    // Android only shows the permission question while the app is open.
    if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      await requestNotificationPermission();
    }
    await ActionsPlatform.instance.notify(
      title: waiting.length == 1
          ? '1 to-do found in your recordings'
          : '${waiting.length} to-dos found in your recordings',
      body: waiting.reversed.take(3).map((item) => item.title).join('\n'),
    );
  }

  Future<void> summarizeRecording(
    RecordingReference ref, {
    required SummaryTemplate template,
  }) async {
    await _settingsLoaded;
    if (_disposed) return;
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    final text = normalizeSttText(view.text).trim();
    if (!aiConfig.isConfigured) {
      _summaryErrors[key] = aiConfig.missingKeyMessage;
      notifyListeners();
      return;
    }
    if (text.isEmpty) {
      _summaryErrors[key] = 'There is no transcript to summarize.';
      notifyListeners();
      return;
    }
    if (_summarizingKeys.contains(key)) return;
    _summarizingKeys.add(key);
    _summaryErrors.remove(key);
    notifyListeners();
    try {
      // Open a checkpoint store so an interrupted run resumes finished chunks.
      final checkpoints = await SummaryCheckpointStore.open();
      final summary = await _summaryService.summarize(
        segments: view.segments.isNotEmpty
            ? view.segments
            : segmentsFromPlainText(text),
        template: template,
        speakerNames: view.speakerNames,
        checkpoints: checkpoints,
      );
      if (_disposed) return;
      // Never lose the transcript: summary is separate and optional.
      _recordingSummaries[key] = summary;
      await _persistTranscripts();
    } on SummaryException catch (error) {
      if (_disposed) return;
      _summaryErrors[key] = error.message;
    } catch (_) {
      if (_disposed) return;
      _summaryErrors[key] = 'Summarization failed. Please try again.';
    } finally {
      _summarizingKeys.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  List<ChatMessage> chatHistoryFor(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    return _chatHistories[key] ?? const [];
  }

  /// The chat's working transcript (memory): edited copy if the AI/user made
  /// corrections, otherwise the real transcript.
  String chatTranscriptFor(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    return _chatTranscripts[key] ?? normalizeSttText(view.text);
  }

  bool isChatBusy(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    return _chatBusy.contains(key);
  }

  bool hasChatMemoryEdits(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    return _chatTranscripts.containsKey(key);
  }

  void resetChatMemory(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    _chatTranscripts.remove(key);
    notifyListeners();
    unawaited(_persistTranscripts());
  }

  /// Deletes the saved conversation; transcript corrections are kept.
  void clearChatHistory(RecordingReference ref) {
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    if (_chatBusy.contains(key)) return;
    _chatHistories.remove(key);
    notifyListeners();
    unawaited(_persistTranscripts());
  }

  /// Send a chat question. The assistant may return memory edits that are
  /// applied to the working transcript before the next turn.
  Future<void> sendChatMessage(RecordingReference ref, String question) async {
    await _settingsLoaded;
    // Saved messages must be in place before the history is copied.
    await _transcriptsLoaded;
    if (_disposed) return;
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    final questionText = question.trim();
    if (questionText.isEmpty || _chatBusy.contains(key)) return;

    final history = List<ChatMessage>.from(_chatHistories[key] ?? const []);
    final transcript = _chatTranscripts[key] ?? normalizeSttText(view.text);
    final summary = _recordingSummaries[key];

    _chatBusy.add(key);
    notifyListeners();
    try {
      final reply = await _chatService.ask(
        transcript: transcript,
        summary: summary == null ? null : summaryToPlainText(summary),
        history: history,
        question: questionText,
      );
      if (_disposed) return;
      var working = transcript;
      for (final edit in reply.memoryEdits) {
        working = working.replaceAll(edit.find, edit.replace);
      }
      if (working != transcript) _chatTranscripts[key] = working;
      history.add(ChatMessage(role: 'user', content: questionText));
      history.add(ChatMessage(role: 'assistant', content: reply.answer));
      _chatHistories[key] = history;
      await _persistTranscripts();
    } finally {
      _chatBusy.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  /// Re-summarize from the chat's (possibly corrected) working transcript.
  Future<void> summarizeFromChatTranscript(
    RecordingReference ref, {
    required SummaryTemplate template,
  }) async {
    await _settingsLoaded;
    if (_disposed) return;
    final view = recordingView(ref);
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    final text = chatTranscriptFor(ref).trim();
    if (!aiConfig.isConfigured) {
      _summaryErrors[key] = aiConfig.missingKeyMessage;
      notifyListeners();
      return;
    }
    if (text.isEmpty) {
      _summaryErrors[key] = 'There is no transcript to summarize.';
      notifyListeners();
      return;
    }
    if (_summarizingKeys.contains(key)) return;
    _summarizingKeys.add(key);
    _summaryErrors.remove(key);
    notifyListeners();
    try {
      final checkpoints = await SummaryCheckpointStore.open();
      final summary = await _summaryService.summarize(
        segments: segmentsFromPlainText(text),
        template: template,
        checkpoints: checkpoints,
      );
      if (_disposed) return;
      _recordingSummaries[key] = summary;
      await _persistTranscripts();
    } on SummaryException catch (error) {
      if (_disposed) return;
      _summaryErrors[key] = error.message;
    } catch (_) {
      if (_disposed) return;
      _summaryErrors[key] = 'Summarization failed. Please try again.';
    } finally {
      _summarizingKeys.remove(key);
      if (!_disposed) notifyListeners();
    }
  }

  /// Build the two-sheet XLSX (Summary + Original Transcript) and save it.
  /// Returns the saved file path, or null when there is no transcript.
  Future<String?> exportSummaryXlsx(RecordingReference ref) async {
    final view = recordingView(ref);
    final text = normalizeSttText(view.text);
    if (text.trim().isEmpty) return null;
    final key = _recordingKey(
      fileId: view.reference.fileId,
      path: view.reference.path,
    );
    final summary = _recordingSummaries[key] ??
        RecordingSummary(
          summary: '',
          keyPoints: const [],
          decisions: const [],
          actions: const [],
          uncertainties: const [],
          rejectedActions: const [],
          template: SummaryTemplate.general,
        );
    final bytes = await XlsxExportService.buildInIsolate(
      transcript: text,
      summary: summary,
      segments: view.segments,
      speakerNames: view.speakerNames,
      recordedAt: view.recordedAt,
    );
    if (bytes.isEmpty) {
      _recordingErrors[key] = 'Could not build the Excel file. Please try again.';
      notifyListeners();
      return null;
    }
    final fileName =
        'soundcore_${view.reference.fileId ?? 'recording'}.xlsx';
    final file = await XlsxExportService.saveToFile(bytes, fileName: fileName);
    if (!await file.exists() || await file.length() == 0) {
      _recordingErrors[key] = 'Could not save the Excel file. Please try again.';
      notifyListeners();
      return null;
    }
    return file.path;
  }

  bool get sttConfigured =>
      _settingsReady && _isConfigured(_settingsConfiguration);

  bool get sonioxConfigured => _sonioxStt.isConfigured;

  void clearTranscript() {
    transcript = '';
    transcriptPartial = null;
    transcriptError = null;
    _resetTranslationTurns();
    notifyListeners();
  }

  void setSttMode(SttDisplayMode mode) {
    if (!speechProvider.isLive &&
        mode != SttDisplayMode.transcription) {
      return;
    }
    if (mode != SttDisplayMode.transcription &&
        (!autoTranscribe ||
            (mode == SttDisplayMode.conversation &&
                !conversationModeAvailable) ||
            (mode == SttDisplayMode.translation &&
                !sonioxTranslationModeAvailable))) {
      return;
    }
    if (sttMode == mode) return;
    sttMode = mode;
    _preferStreamStt = true;
    transcriptError = null;
    // Clear stale translation turns and any prior-mode snapshot in every case.
    _resetTranslationTurns();
    final liveSession = _currentRecording;
    if (liveSession != null) liveSession.translation = null;

    if (_liveProcessing && _liveConfiguration != null) {
      // Mid-recording: freeze the new mode into the live config and cleanly
      // restart the stream session so the switch takes effect immediately.
      final updated = _liveConfiguration!.withMode(mode);
      _liveConfiguration = updated;
      _currentRecording?.configuration = updated;
      _pendingPcm.clear();
      unawaited(_ensureStreamStt(force: true));
    }
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setTranslationTargetLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (normalized.isEmpty) return;
    if (translationTargetLanguage == normalized) return;
    translationTargetLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    unawaited(refreshAppleCapabilities());
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setOwnerLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (!isSonioxLanguage(normalized) || normalized == guestLanguage) return;
    if (ownerLanguage == normalized) return;
    ownerLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void setGuestLanguage(String code) {
    final normalized = code.trim().toLowerCase();
    if (!isSonioxLanguage(normalized) || normalized == ownerLanguage) return;
    if (guestLanguage == normalized) return;
    guestLanguage = normalized;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void swapCommunicationLanguages() {
    final previousOwner = ownerLanguage;
    ownerLanguage = guestLanguage;
    guestLanguage = previousOwner;
    if (!_liveProcessing) _resetTranslationTurns();
    notifyListeners();
    unawaited(_persistSettings());
  }

  void _resetTranslationTurns() {
    translationTurns = const [];
    pendingTranslationSource = null;
    ownerTranslationTurns = const [];
    guestTranslationTurns = const [];
  }

  /// Fresh recording session: clear live draft and STT stream (keep per-file history).
  Future<void> _beginNewLiveTranscriptSession() async {
    final previous = _currentRecording;
    if (previous != null) {
      _snapshotLiveText();
      previous.active = false;
      if (!previous.configuration.provider.isLive) {
        previous.paused = false;
        previous.ended = true;
      }
      previous.finalizing = false;
      _saveLiveRecording(previous);
      if (previous.path != null &&
          !realtimeState.active &&
          !_finalizingRecordings.contains(_recordingKey(path: previous.path))) {
        unawaited(_enqueueFinishedRecording(previous, previous.path!));
      }
    }
    final config = _settingsConfiguration;
    _currentSessionId =
        '${DateTime.now().microsecondsSinceEpoch}-${++liveSessionRevision}';
    _recordingSessions[_currentSessionId!] = _RecordingSession(
      _currentSessionId!,
      config,
    );
    _liveConfiguration = config;
    if (appleLanguagePreparationBusy) {
      _fileCancellation = _appleSpeech.cancelFileProcessing();
    }
    if (_fileJobKey != null && _fileJobProvider == SttProvider.apple) {
      _fileJobRevision++;
      if (_fileJobKey != null) {
        _recordingErrors[_fileJobKey!] = 'Processing paused with the recording. Retry after it ends.';
      }
      _fileCancellation = _appleSpeech.cancelFileProcessing();
      _fileJobKey = null;
      _fileJobProvider = null;
      transcribingPath = null;
      fileTranscriptionProgress = null;
    }
    _sttLifecycleRevision++;
    transcript = '';
    transcriptPartial = null;
    transcriptError = null;
    transcribing = _fileJobKey != null;
    if (config.enabled && !_isConfigured(config)) {
      transcriptError = config.provider == SttProvider.apple
          ? 'Choose and download the recording language in Settings; it applies to the next recording.'
          : 'Configure ${config.provider.label}, it applies to the next recording.';
      _currentRecording?.error = transcriptError;
    }
    _resetTranslationTurns();
    _lastSttBytes = 0;
    _lastSttAt = DateTime.fromMillisecondsSinceEpoch(0);
    pcmFramesDecoded = 0;
    streamingSttActive = false;
    _streamSttStarting = false;
    _pendingPcm.clear();
    final session = _sttStream;
    final subscription = _sttStreamSub;
    _sttStream = null;
    _sttStreamSub = null;
    try {
      await subscription?.cancel();
    } catch (_) {}
    if (session != null) {
      try {
        // Close without waiting for done — avoid pasting previous session text.
        await session.close();
        await session.dispose();
      } catch (e) {
        debugPrint('[STT] reset session: $e');
      }
    }
    notifyListeners();
  }

  Future<SpeechResourceStatus> recordingSpeechStatus(
    String sourceLanguage,
  ) async {
    final capabilities = await _appleSpeech.capabilities(
      sourceLanguage: sourceLanguage,
    );
    return capabilities.speechStatus;
  }

  Future<void> transcribeRecording(
    RecordingReference ref, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    final view = recordingView(ref);
    if (view.path == null) {
      _recordingErrors[_referenceKey(ref)] = 'Download the recording first.';
      notifyListeners();
      return;
    }
    await transcribeLocalFile(
      view.path!,
      sourceLanguage:
          sourceLanguage ??
          (speechProvider == SttProvider.apple && view.sourceLanguage != 'auto'
              ? view.sourceLanguage
              : null),
      prepareLanguages: prepareLanguages,
    );
  }

  /// File jobs never write the current live transcript.
  Future<void> transcribeLocalFile(
    String path, {
    String? sourceLanguage,
    bool prepareLanguages = false,
  }) async {
    await _settingsLoaded;
    if (_disposed) return;
    final settings = _settingsConfiguration;
    final config =
        settings.provider == SttProvider.apple && sourceLanguage != null
        ? settings.withSourceLanguage(sourceLanguage.trim())
        : settings;
    await _transcribeFile(path, config, prepareLanguages: prepareLanguages);
  }

  Future<void> _transcribeFile(
    String path,
    _SpeechConfiguration config, {
    bool prepareLanguages = false,
  }) async {
    final key = _recordingKey(path: path);
    if (fileProcessingBusy ||
        _isRecordingAudioLocked(fileIdFromPath(path), path)) {
      _recordingErrors[key] = 'Retry after the current recording or processing finishes.';
      notifyListeners();
      return;
    }
    if (config.provider == SttProvider.apple
        ? config.sourceLanguage.isEmpty
        : !_isConfigured(config)) {
      _recordingErrors[key] = config.provider == SttProvider.apple
          ? 'Choose a recording language'
          : 'Configure ${config.provider.label} in Settings.';
      notifyListeners();
      return;
    }
    if (config.provider == SttProvider.moss) {
      _recordingErrors.remove(key);
      try {
        await _mossJobs.enqueue(key, path, key: config.mossKey, retry: true);
      } catch (_) {
        _recordingErrors[key] = 'Could not save the transcription job. Check storage and retry.';
      }
      notifyListeners();
      return;
    }
    final revision = ++_fileJobRevision;
    _fileJobKey = key;
    _fileJobProvider = config.provider;
    transcribingPath = path;
    transcribing = true;
    fileTranscriptionProgress = const SttFileProgress(SttFileStage.preparing);
    _recordingErrors.remove(key);
    notifyListeners();
    try {
      if (config.provider == SttProvider.apple) {
        final capabilities = await _appleSpeech.capabilities(
          sourceLanguage: config.sourceLanguage,
        );
        if (_disposed || revision != _fileJobRevision) return;
        if (!capabilities.supported) {
          throw PlatformException(code: 'unsupported');
        }
        if (capabilities.speechStatus == SpeechResourceStatus.unsupported) {
          throw PlatformException(code: 'language_unsupported');
        }
        if (capabilities.speechStatus == SpeechResourceStatus.needsDownload) {
          if (!prepareLanguages) {
            throw PlatformException(code: 'resources_missing');
          }
          await _appleSpeech.prepareLanguages(
            sourceLanguage: config.sourceLanguage,
          );
          if (_disposed || revision != _fileJobRevision) return;
        }
      }
      final result = await _transcribePath(
        path,
        configuration: config,
        isCurrent: () => !_disposed && revision == _fileJobRevision,
        onProgress: (progress) {
          if (_disposed || revision != _fileJobRevision) return;
          fileTranscriptionProgress = progress;
          notifyListeners();
        },
      );
      if (_disposed || revision != _fileJobRevision) return;
      if (result.text.trim().isEmpty) {
        _recordingErrors[key] = 'No speech detected. Try again.';
      } else {
        final currentPath =
            recordingView(RecordingReference(path: path)).path ?? path;
        final sourceLanguage = config.provider == SttProvider.apple
            ? config.sourceLanguage
            : result.language ?? config.sourceLanguage;
        if (config.provider != SttProvider.apple &&
            result.segments.isNotEmpty) {
          await _finalizeSonioxSegments(
            path: currentPath,
            rawText: result.text,
            segments: result.segments,
            provider: config.provider,
            sourceLanguage: sourceLanguage,
          );
        } else {
          rememberTranscript(
            currentPath,
            result.text,
            provider: config.provider,
            sourceLanguage: sourceLanguage,
          );
          _transcriptReady(currentPath);
        }
        statusMessage = 'Transcript saved';
        // Refresh a closed live route without retaining an obsolete error.
        final session = _sessionForReference(
          RecordingReference(path: currentPath),
        );
        if (session != null && !session.active) session.error = null;
      }
    } catch (error) {
      if (!_disposed && revision == _fileJobRevision) {
        _recordingErrors[key] =
            error is PlatformException && error.code == 'resources_missing'
            ? 'Download the selected recording language, then retry.'
            : _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed && revision == _fileJobRevision) {
        _fileJobKey = null;
        _fileJobProvider = null;
        transcribingPath = null;
        fileTranscriptionProgress = null;
        transcribing = streamingSttActive;
        notifyListeners();
      }
    }
  }

  Future<void> prepareRecordingTranslation(
    RecordingReference ref, {
    required String sourceLanguage,
    required String targetLanguage,
  }) => translateRecording(
    ref,
    sourceLanguage: sourceLanguage,
    targetLanguage: targetLanguage,
    prepareLanguages: true,
  );

  Future<void> translateRecording(
    RecordingReference ref, {
    String? sourceLanguage,
    String? targetLanguage,
    bool prepareLanguages = false,
  }) async {
    final view = recordingView(ref);
    final key = _referenceKey(ref);
    if (fileProcessingBusy || view.audioLocked) {
      _recordingErrors[key] = 'Retry after the current recording or processing finishes.';
      notifyListeners();
      return;
    }
    if (view.text.trim().isEmpty) return;
    final source =
        sourceLanguage ??
        (view.sourceLanguage == null || view.sourceLanguage == 'auto'
            ? appleSourceLanguage
            : view.sourceLanguage!);
    final target = targetLanguage ?? translationTargetLanguage;
    if (source.isEmpty) {
      _recordingErrors[key] = 'Choose a recording language in Settings.';
      notifyListeners();
      return;
    }
    final revision = ++_fileJobRevision;
    final sourceRevision = _transcriptMetadata[key]?.revision ?? 0;
    _fileJobKey = key;
    _fileJobProvider = SttProvider.apple;
    _recordingErrors.remove(key);
    fileTranscriptionProgress = const SttFileProgress(SttFileStage.processing);
    notifyListeners();
    try {
      if (prepareLanguages) {
        await _appleSpeech.prepareTranslation(
          sourceLanguage: source,
          targetLanguage: target,
        );
        if (_disposed || revision != _fileJobRevision) return;
      }
      final translated = await _appleSpeech.translate(
        view.text,
        sourceLanguage: source,
        targetLanguage: target,
      );
      if (_disposed ||
          revision != _fileJobRevision ||
          sourceRevision != (_transcriptMetadata[key]?.revision ?? 0) ||
          recordingView(ref).text != view.text) {
        return;
      }
      if (translated.trim().isEmpty) throw StateError('empty_translation');
      _transcriptMetadata.putIfAbsent(
        key,
        () => TranscriptMetadata(
          provider: view.provider,
          sourceLanguage: source,
          revision: sourceRevision,
        ),
      );
      _recordingTranslations[key] = RecordingTranslation(
        text: translated,
        sourceLanguage: source,
        targetLanguage: target,
        provider: SttProvider.apple,
        sourceRevision: sourceRevision,
      );
      _sessionForReference(ref)?.error = null;
      await _persistTranscripts();
    } catch (error) {
      if (!_disposed && revision == _fileJobRevision) {
        _recordingErrors[key] = _speechErrorMessage(error);
      }
    } finally {
      if (!_disposed && revision == _fileJobRevision) {
        _fileJobKey = null;
        _fileJobProvider = null;
        fileTranscriptionProgress = null;
        notifyListeners();
      }
    }
  }

  Future<SttResult> _transcribePath(
    String path, {
    _SpeechConfiguration? configuration,
    SttFileProgressCallback? onProgress,
    bool Function()? isCurrent,
  }) async {
    final config = configuration ?? _activeConfiguration;
    if (config.provider == SttProvider.apple) {
      final wavPath = await _convertExportToWav(path);
      if (isCurrent != null && !isCurrent()) {
        throw PlatformException(code: 'cancelled');
      }
      if (!wavPath.endsWith('.wav')) {
        throw PlatformException(code: 'audio_invalid');
      }
      return _appleSpeech.transcribePath(
        wavPath,
        sourceLanguage: config.sourceLanguage,
        onProgress: onProgress,
      );
    }
    final language = config.sourceLanguage == 'auto'
        ? null
        : config.sourceLanguage;
    if (config.provider == SttProvider.whisper) {
      return _whisperStt.transcribePath(
        path,
        host: config.whisperHost,
        apiKey: config.whisperKey!.trim(),
        language: language,
        onProgress: onProgress,
      );
    }
    if (config.provider == SttProvider.offline) {
      return BackgroundSyncService.during(
        () => _offlineStt.transcribePath(
          path,
          files: config.offlineFiles!,
          language: language,
          onProgress: onProgress,
          isCurrent: isCurrent,
        ),
      );
    }
    return _sonioxStt.transcribePath(
      path,
      language: language,
      onProgress: onProgress,
    );
  }

  Future<void> _maybeTranscribeRolling(
    String path,
    int bytes, {
    required bool finalPass,
  }) async {
    if (_activeConfiguration.provider != SttProvider.soniox ||
        !_activeSttConfigured ||
        !_activeAutoTranscribe) {
      return;
    }
    if (_recordWireStatus == 2) return;
    if (transcribing && !finalPass) return;
    final revision = _sttLifecycleRevision;
    final now = DateTime.now();
    final minBytes = finalPass ? 1600 : 24 * 1024; // ~2.5s vs ~3s of frames
    final minInterval = finalPass ? Duration.zero : const Duration(seconds: 8);
    if (bytes < minBytes) return;
    if (!finalPass) {
      if (bytes - _lastSttBytes < 16 * 1024) return;
      if (now.difference(_lastSttAt) < minInterval) return;
    }
    _lastSttAt = now;
    _lastSttBytes = bytes;
    transcribing = true;
    transcriptError = null;
    notifyListeners();
    try {
      final r = await _transcribePath(path);
      if (revision != _sttLifecycleRevision || _recordWireStatus == 2) return;
      if (r.text.isNotEmpty) {
        if (finalPass) {
          transcript = r.text;
          transcriptPartial = null;
          if (r.segments.isNotEmpty) {
            await _finalizeSonioxSegments(
              path: path,
              rawText: r.text,
              segments: r.segments,
              provider: SttProvider.soniox,
              sourceLanguage: _activeConfiguration.sourceLanguage,
            );
          } else {
            rememberTranscript(
              path,
              r.text,
              provider: SttProvider.soniox,
              sourceLanguage: _activeConfiguration.sourceLanguage,
            );
            _transcriptReady(path);
          }
        } else {
          // Keep growing draft; prefer longer / newer full-file STT.
          transcriptPartial = r.text;
          if (r.text.length >= transcript.length) {
            transcript = r.text;
          }
          rememberTranscript(
            path,
            r.text,
            provider: SttProvider.soniox,
            sourceLanguage: _activeConfiguration.sourceLanguage,
          );
        }
      }
      _snapshotLiveText();
    } catch (e) {
      if (revision != _sttLifecycleRevision || _recordWireStatus == 2) return;
      // Soft-fail during rolling; surface message.
      transcriptError = _speechErrorMessage(e);
      debugPrint('[STT] rolling failed: $e');
    } finally {
      if (revision == _sttLifecycleRevision) {
        transcribing = false;
        notifyListeners();
      }
    }
  }

  DateTime _lastPositionNotify = DateTime.fromMillisecondsSinceEpoch(0);

  void _wirePlayer() {
    _subs.add(
      _player.playerStateStream.listen((s) {
        isPlaying = s.playing;
        // Clear sticky "Playing" header once audio is no longer playing.
        if (!s.playing) {
          _clearPlayingStatus();
        }
        notifyListeners();
      }),
    );
    // Throttle position UI updates (~8 Hz) to avoid rebuilding the whole tree.
    _subs.add(
      _player.positionStream.listen((pos) {
        position = pos;
        final now = DateTime.now();
        if (now.difference(_lastPositionNotify) >=
            const Duration(milliseconds: 120)) {
          _lastPositionNotify = now;
          notifyListeners();
        }
      }),
    );
    _subs.add(
      _player.durationStream.listen((d) {
        duration = d ?? Duration.zero;
        notifyListeners();
      }),
    );
    _subs.add(
      _player.processingStateStream.listen((state) {
        if (state == ProcessingState.completed) {
          isPlaying = false;
          // Leave file loaded so user can scrub / replay from start.
          position = Duration.zero;
          _clearPlayingStatus();
          unawaited(_player.seek(Duration.zero));
          unawaited(_player.pause());
          notifyListeners();
        }
      }),
    );
  }

  /// Drop playback-only status so Home header does not stick on "Playing".
  void _clearPlayingStatus() {
    final m = statusMessage;
    if (m == null) return;
    if (m.startsWith('Playing') || m.startsWith('Preparing to play')) {
      statusMessage = null;
    }
  }

  final BleService _ble;
  final PersistedDeviceLoader _persistedDeviceLoader;
  final Duration recordingShortcutScanTimeout;
  late final Future<void> _settingsLoaded;
  bool _settingsReady = false;
  late final Future<void> _persistedDeviceLoaded;
  final DeviceCrypto _crypto = DeviceCrypto();
  late final WifiExportService _wifi;
  late final RealtimeBleStream _realtime;
  late final BleFilePull _blePull;
  final AudioPlayer _player = AudioPlayer();
  final List<StreamSubscription> _subs = [];

  /// Auto BLE realtime transfer while device is recording (no SoftAP).
  bool autoRealtime = true;

  /// Look for to-dos as soon as a recording is transcribed.
  bool autoActions = true;

  /// Name recordings after a calendar event or their topic.
  bool autoNames = true;

  /// To-dos found in the recordings.
  late final ActionInbox actionInbox;
  late final RecordingNames recordingNames;
  bool _autoTransferRunning = false;
  Completer<void>? _autoTransferDone;
  bool _autoTransferYieldRequested = false;
  int? _autoDownloadingFileId;
  bool get autoTransferActive => _autoTransferRunning;
  int? get activeBleDownloadFileId =>
      downloadingFileId ?? _autoDownloadingFileId;
  bool get canDownloadOverBle =>
      connected &&
      !_liveProcessing &&
      !realtimeState.active &&
      downloadingFileId == null &&
      !isWifiExportSession &&
      !isExporting &&
      phase != AppPhase.connecting &&
      (phase != AppPhase.busy || autoTransferActive);
  bool get blocksRecordingControl =>
      phase == AppPhase.busy && !_autoTransferRunning;
  RealtimeStreamState realtimeState = const RealtimeStreamState();

  /// Near-realtime AI transcription (PCM WS stream + Ogg batch fallback).
  bool autoTranscribe = true;

  String transcriptLanguage = 'auto';
  SttDisplayMode sttMode = SttDisplayMode.transcription;

  /// Transcript font-size preference (applies to all three modes + summary).
  TranscriptFontSize transcriptFontSize = TranscriptFontSize.small;

  /// Font scale for transcript text: small=1.0, medium=1.25, large=1.5.
  double get transcriptScale => switch (transcriptFontSize) {
    TranscriptFontSize.small => 1.0,
    TranscriptFontSize.medium => 1.25,
    TranscriptFontSize.large => 1.5,
  };

  void setTranscriptFontSize(TranscriptFontSize size) {
    if (transcriptFontSize == size) return;
    transcriptFontSize = size;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// App theme preference (Light / Dark / System). Defaults to System.
  ThemeMode themeMode = ThemeMode.system;

  void setThemeMode(ThemeMode mode) {
    if (themeMode == mode) return;
    themeMode = mode;
    notifyListeners();
    unawaited(_persistSettings());
  }

  /// True when the user declined the Android 13+ notification permission, so
  /// the media notification will not appear.
  bool notificationPermissionDenied = false;
  bool _notificationPermissionRequested = false;

  /// Requests POST_NOTIFICATIONS the first time playback starts (never at
  /// app launch). Called by [playExported].
  Future<void> requestNotificationPermission() async {
    if (_notificationPermissionRequested) return;
    _notificationPermissionRequested = true;
    if (!Platform.isAndroid) return;
    final status = await Permission.notification.request();
    if (!status.isGranted) {
      notificationPermissionDenied = true;
      notifyListeners();
    }
  }

  Future<void> openNotificationSettings() async {
    await openAppSettings();
  }

  String translationTargetLanguage = 'zh';
  String ownerLanguage = 'zh';
  String guestLanguage = 'en';
  List<SttTranslationTurn> translationTurns = const [];
  SttSourceChunk? pendingTranslationSource;
  List<SttTranslationTurn> ownerTranslationTurns = const [];
  List<SttTranslationTurn> guestTranslationTurns = const [];
  String transcript = '';
  String? transcriptPartial;
  bool transcribing = false;
  String? transcribingPath;
  SttFileProgress? fileTranscriptionProgress;
  String? transcriptError;

  /// Live streaming STT session active after Opus→PCM decode.
  bool streamingSttActive = false;

  /// Decoded Opus frames in the current session (diagnostics).
  int pcmFramesDecoded = 0;
  final SonioxSttService _sonioxStt;
  final WhisperSttService _whisperStt;
  final OfflineWhisperService _offlineStt;
  final MossSttService _mossStt;
  final SummaryService _summaryService;
  final ChatService _chatService;
  late final MossJobQueue _mossJobs;
  final AppleSpeechService _appleSpeech;
  SttProvider speechProvider = SttProvider.soniox;
  String appleSourceLanguage = '';
  AppleSpeechCapabilities appleCapabilities =
      const AppleSpeechCapabilities.unsupported();
  bool appleCapabilitiesLoading = false;
  bool appleLanguagePreparationBusy = false;
  String? appleSetupError;
  int _capabilityRevision = 0;
  bool _disposed = false;
  int liveSessionRevision = 0;
  String? _currentSessionId;
  final Map<String, _RecordingSession> _recordingSessions = {};
  _SpeechConfiguration? _liveConfiguration;
  final Map<String, TranscriptMetadata> _transcriptMetadata = {};
  final Map<String, RecordingTranslation> _recordingTranslations = {};
  final Map<String, String> _recordingErrors = {};
  final Map<String, RecordingSummary> _recordingSummaries = {};
  final Set<String> _summarizingKeys = {};
  final Map<String, String> _summaryErrors = {};
  final Map<String, List<ChatMessage>> _chatHistories = {};
  final Map<String, String> _chatTranscripts = {};
  final Set<String> _chatBusy = {};
  final Set<String> _finalizingRecordings = {};
  int _fileJobRevision = 0;
  String? _fileJobKey;
  SttProvider? _fileJobProvider;
  Future<void> _fileCancellation = Future<void>.value();
  final OpusPcmDecoder _opusPcm = OpusPcmDecoder(outputSampleRate: 16000);
  SttStreamSession? _sttStream;
  StreamSubscription? _sttStreamSub;
  bool _streamSttStarting = false;
  int _sttLifecycleRevision = 0;

  /// When false, use rolling Ogg batch STT (stream failed or Opus unavailable).
  bool _preferStreamStt = true;
  final BytesBuilder _pendingPcm = BytesBuilder(copy: false);
  DateTime _lastSttAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastSttBytes = 0;

  /// Coalesces frequent partial STT events into ~4 UI updates per second.
  Timer? _liveFlushTimer;
  bool _liveFlushScheduled = false;

  Completer<bool>? _encryptCompleter;
  Completer<int?>? _authCompleter;
  Completer<bool>? _bindKeyCompleter;
  String? _pendingBindEmail;
  final bool _persistAuth;
  DeviceAuthCredentials? authCredentials;
  DeviceAuthState authState = DeviceAuthState.unconfigured;
  bool get hasAuthCredentials => authCredentials?.isValid == true;
  bool get authReady => authState == DeviceAuthState.authenticated;
  AppPhase phase = AppPhase.idle;
  bool connected = false;
  List<ScannedDevice> devices = [];
  DeviceInfoModel? info;
  List<OfflineFileEntry> files = [];
  List<String> logs = [];
  String? statusMessage;
  String? errorMessage;
  bool recording = false;
  bool bound = false;
  ScannedDevice? activeDevice;

  /// Incremented for each shortcut invocation so AppShell can select Home.
  int shortcutNavigationRevision = 0;
  bool _recordingShortcutPending = false;
  bool _recordingShortcutConnecting = false;
  bool _recordingShortcutStarting = false;
  Timer? _recordingShortcutTimer;
  Timer? _scanTimeoutTimer;
  Timer? _boundReconnectTimer;
  int _boundReconnectAttempt = 0;
  bool get recordingShortcutPending => _recordingShortcutPending;

  /// Set right before a user-initiated disconnect() so the connection-state
  /// listener doesn't immediately try to auto-reconnect a bound device.
  bool _explicitDisconnect = false;

  /// Survives disconnect so the Device tab can still show a known/bound unit.
  ScannedDevice? lastKnownDevice;
  DeviceInfoModel? lastKnownInfo;

  /// Multi-select for batch export.
  bool selecting = false;
  final Set<int> selectedFileIds = {};

  /// ECDH session established (needed to decrypt exports).
  bool encryptReady = false;

  /// Local exported paths (standard WAV when decryption succeeds).
  List<String> exportedPaths = [];
  final Map<String, Future<String>> _wavConversions = {};
  bool _catalogConversionRunning = false;
  final Map<String, Duration> _localDurations = {};
  final Set<String> _durationLoads = {};

  /// fileId → local path after Wi‑Fi export.
  final Map<int, String> localPathsByFileId = {};

  /// Device file currently being downloaded on demand over BLE.
  int? downloadingFileId;

  /// path → last STT text for that local export.
  final Map<String, String> transcriptsByPath = {};

  /// fileId → STT text (device list + local).
  final Map<int, String> transcriptsByFileId = {};

  /// Local recording path → provider speaker id → custom display name.
  final Map<String, Map<String, String>> speakerAliasesByPath = {};

  /// Device file id → provider speaker id → custom display name.
  final Map<int, Map<String, String>> speakerAliasesByFileId = {};

  /// Local recording path → cleaned structured segments.
  final Map<String, List<TranscriptSegment>> segmentsByPath = {};

  /// Local recording path → original (pre-cleanup) Soniox text.
  final Map<String, String> rawTranscriptsByPath = {};
  Future<void> _transcriptsLoaded = Future<void>.value();

  /// Legacy expand id (device list no longer expands for playback).
  int? expandedFileId;

  String? playingPath;

  /// File id of the currently loaded local track (if parseable from path).
  int? playingFileId;
  bool isPlaying = false;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  double playbackSpeed = 1.0;

  /// Incremented on every [seekTo] so the transcript view can distinguish a
  /// user seek (jump + re-enable follow) from normal playback advance.
  int seekRevision = 0;

  /// Available playback rates for the speed dropdown.
  static const List<double> playbackSpeeds = [
    0.5,
    0.75,
    1.0,
    1.25,
    1.5,
    1.75,
    2.0,
  ];

  bool get hasLoadedTrack => playingPath != null;

  String get playingTitle {
    final path = playingPath;
    if (path == null) return '';
    return path.split('/').last;
  }

  double get playbackProgress {
    if (duration.inMilliseconds <= 0) return 0;
    return (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
  }

  ExportProgress exportProgress = ExportProgress();
  bool get isExporting =>
      exportProgress.phase != ExportPhase.idle &&
      exportProgress.phase != ExportPhase.done &&
      exportProgress.phase != ExportPhase.error &&
      exportProgress.phase != ExportPhase.awaitJoin;

  /// SoftAP open succeeded; waiting for user to join network.
  bool get needsWifiJoin => exportProgress.phase == ExportPhase.awaitJoin;

  /// Any active Wi‑Fi export session (opening SoftAP → transfer → closing).
  /// Used to avoid yanking the user back to Scan when BLE drops mid-export.
  bool get isWifiExportSession {
    final p = exportProgress.phase;
    return p == ExportPhase.openingSoftAp ||
        p == ExportPhase.awaitJoin ||
        p == ExportPhase.connectingWs ||
        p == ExportPhase.transferring ||
        p == ExportPhase.closing;
  }

  /// Check whether a local interface joined the device's SoftAP subnet.
  /// This intentionally does not touch the device's WebSocket port.
  Future<bool> isOnSoftApNetwork() async {
    final ep = exportProgress.endpoint;
    if (ep == null) return false;
    return WifiExportService.isOnSoftApNetwork(ep);
  }

  int get adsSeen => _ble.adsSeen;

  void toggleSelecting() {
    selecting = !selecting;
    if (!selecting) selectedFileIds.clear();
    notifyListeners();
  }

  void toggleFileSelected(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    if (selectedFileIds.contains(fileId)) {
      selectedFileIds.remove(fileId);
    } else {
      selectedFileIds.add(fileId);
    }
    notifyListeners();
  }

  void selectAllFiles() {
    selectedFileIds
      ..clear()
      ..addAll(
        files
            .where(
              (f) => !_isRecordingAudioLocked(f.fileId, localPathFor(f.fileId)),
            )
            .map((f) => f.fileId),
      );
    selecting = true;
    notifyListeners();
  }

  void clearSelection() {
    selectedFileIds.clear();
    notifyListeners();
  }

  /// Select a single file and enter selection mode (for one-tap export).
  void selectOnly(int fileId) {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) return;
    selecting = true;
    selectedFileIds
      ..clear()
      ..add(fileId);
    notifyListeners();
  }

  List<OfflineFileEntry> get selectedFiles =>
      files.where((f) => selectedFileIds.contains(f.fileId)).toList();

  List<OfflineFileEntry> get unexportedFiles =>
      files.where((f) => localPathFor(f.fileId) == null).toList();

  List<OfflineFileEntry> get selectedUnexportedFiles =>
      selectedFiles.where((f) => localPathFor(f.fileId) == null).toList();

  Future<void> startScan() async {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    phase = AppPhase.scanning;
    statusMessage = 'Checking Bluetooth…';
    notifyListeners();
    try {
      final saved = bound ? lastKnownDevice : null;
      if (saved != null && await _ble.isD3200ConnectedToSystem(saved.id)) {
        statusMessage = 'Restoring ${saved.displayName} connection…';
        notifyListeners();
        await connect(saved);
        if (connected) return;

        // The restored link went stale while being adopted. Fall back to a
        // normal scan without leaving the failed direct-connect error visible.
        errorMessage = null;
        phase = AppPhase.scanning;
        statusMessage = 'Checking Bluetooth…';
        notifyListeners();
      }
      await _ble.startScan(timeout: _bleScanTimeout);
      statusMessage = 'Scanning for soundcore Work (D3200)…';
      notifyListeners();
      if (!connected && phase == AppPhase.scanning) {
        // FlutterBluePlus stops its native scan when the timeout elapses, but
        // startScan() returns as soon as scanning begins. Mirror that timeout
        // in controller state so the UI cannot remain stuck on a dead scan.
        _scanTimeoutTimer = Timer(_bleScanTimeout, () {
          if (!connected && phase == AppPhase.scanning) {
            unawaited(_finishTimedOutScan());
          }
        });
      }
    } catch (e) {
      _scanTimeoutTimer?.cancel();
      errorMessage = e.toString().replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError):\s*'),
        '',
      );
      phase = AppPhase.idle;
      statusMessage = null;
      notifyListeners();
      // Bluetooth may only be off for a moment. Without permission there is
      // nothing to retry.
      if (!bluetoothPermissionDenied) _scheduleBoundReconnect();
    }
  }

  /// True when the last scan failed because Bluetooth permission was denied.
  bool get bluetoothPermissionDenied =>
      errorMessage == BleService.bluetoothPermissionError;

  /// Open the app's system settings so the user can grant Bluetooth access.
  Future<void> openBluetoothSettings() => _ble.openSystemSettings();

  Future<void> stopScan() async {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _scanTimeoutTimer?.cancel();
    await _ble.stopScan();
    if (!connected) phase = AppPhase.idle;
    statusMessage = devices.isEmpty && adsSeen > 0
        ? 'Saw $adsSeen BLE broadcasts with no matching D3200 — restart the recorder and retry'
        : null;
    notifyListeners();
  }

  Future<void> _finishTimedOutScan() async {
    await stopScan();
    _scheduleBoundReconnect();
  }

  bool get _canRetryBoundConnection =>
      bound &&
      lastKnownDevice != null &&
      !connected &&
      phase == AppPhase.idle &&
      !_ble.isConnecting &&
      !isWifiExportSession &&
      !isExporting &&
      !needsWifiJoin;

  void _scheduleBoundReconnect() {
    if (!_canRetryBoundConnection || _boundReconnectTimer != null) return;
    final index = _boundReconnectAttempt < _boundReconnectDelays.length
        ? _boundReconnectAttempt
        : _boundReconnectDelays.length - 1;
    final delay = _boundReconnectDelays[index];
    _boundReconnectAttempt++;
    statusMessage = 'Bound device not found; ${delay.inSeconds}s auto-retry…';
    notifyListeners();
    _boundReconnectTimer = Timer(delay, () {
      _boundReconnectTimer = null;
      if (_canRetryBoundConnection) {
        unawaited(startScan());
      }
    });
  }

  /// How long the app stays awake in the background for a lost recorder.
  static const _reconnectWindow = Duration(minutes: 5);

  void _resetBoundReconnectBackoff() {
    _boundReconnectTimer?.cancel();
    _boundReconnectTimer = null;
    _boundReconnectAttempt = 0;
  }

  Future<void> connect(ScannedDevice d) async {
    // Single-flight: ignore extra taps while connecting (or BLE layer busy).
    if (phase == AppPhase.connecting || _ble.isConnecting) {
      statusMessage = 'Connecting…';
      notifyListeners();
      return;
    }

    if (_recordingShortcutPending) {
      _recordingShortcutConnecting = true;
      _recordingShortcutTimer?.cancel();
      _recordingShortcutTimer = null;
    }

    _scanTimeoutTimer?.cancel();
    errorMessage = null;
    activeDevice = d;
    phase = AppPhase.connecting;
    statusMessage = 'Connecting ${d.displayName}…';
    connected = false;
    notifyListeners();
    // Start while the activity is visible. Android 12+ restricts launching a
    // foreground service after the app has already entered the background.
    await BackgroundSyncService.start();
    bool? shortcutResult;
    String? shortcutFailure;
    try {
      await _ble.connect(d.id, serviceUuidHint: d.serviceUuid);
      // Retry after GATT is ready in case Android initially rejected the
      // connected-device service before Bluetooth permission settled.
      await BackgroundSyncService.start();
      connected = true;
      phase = AppPhase.ready;
      statusMessage = 'Connected';
      lastKnownDevice = d;
      // D3200 treats the first successful GATT connection as ownership: after
      // connecting it stops discoverable advertising to other hosts even when
      // no separate bind command was sent. Persist that observed device state
      // so only this exact recorder is eligible for automatic reconnection.
      bound = true;
      unawaited(_persistDevice());
      notifyListeners();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await refreshInfo();
      // ECDH encrypt handshake so file exports can be decrypted.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await establishEncryptSession();
      // Firmware 03.56 / 03.66+ gates 01/A6, 1A/0E, 1B/0E, and 1A/07 behind
      // 0B/8B authentication when a binding key is stored.
      if (hasAuthCredentials) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        await authenticateSession();
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
      await syncTime();
      shortcutResult = await _runPendingRecordingShortcutIfReady();
      if (shortcutResult == false) shortcutFailure = errorMessage;
      _startBatteryPoll();
      // Home may already be visible before an iOS connection completes, so its
      // initial tab refresh has already returned while disconnected. Always
      // request the device inventory once the GATT session is fully ready.
      await listFiles();
      // If the bean is already recording, start BLE realtime pull automatically.
      if (recording || info?.recording == true) {
        await _maybeStartAutoRealtime(reason: 'connected');
      }
      if (shortcutResult == false) {
        statusMessage = 'Quick recording did not start';
        errorMessage = shortcutFailure ?? 'Could not start recording.';
        notifyListeners();
      } else if (shortcutResult == true && recording) {
        statusMessage = 'Recording';
        notifyListeners();
      }
    } catch (e) {
      // Prefer cleaned message from BleService / strip noisy prefixes.
      final connectionError = e.toString().replaceFirst(
        RegExp(r'^(Bad state|Exception|StateError|TimeoutException):\s*'),
        '',
      );
      errorMessage = connectionError;
      phase = AppPhase.idle;
      statusMessage = null;
      // Keep lastKnownDevice if we had one from a prior session.
      activeDevice = lastKnownDevice;
      connected = false;
      if (!_ble.isConnected) {
        // A recorder that dropped out may answer the next attempt.
        BackgroundSyncService.stopLater(
          bound ? _reconnectWindow : Duration.zero,
        );
      }
      _scheduleBoundReconnect();
      if (_recordingShortcutPending) {
        _failRecordingShortcut(connectionError);
      } else {
        notifyListeners();
      }
    }
  }

  Future<void> disconnect() async {
    _explicitDisconnect = true;
    _resetBoundReconnectBackoff();
    _scanTimeoutTimer?.cancel();
    _postBindFileRefreshTimer?.cancel();
    _stopBatteryPoll();
    await _wifi.cancel();
    await stopPlayback();
    if (info != null) lastKnownInfo = info;
    if (activeDevice != null) lastKnownDevice = activeDevice;
    await _ble.disconnect();
    // Keep lastKnownDevice / bound for offline Device tab; clear live session only.
    activeDevice = lastKnownDevice;
    info = null;
    files = [];
    selectedFileIds.clear();
    selecting = false;
    recording = false;
    _snapshotLiveText();
    _currentRecording?.active = false;
    _recordWireStatus = 0;
    encryptReady = false;
    _crypto.resetSession();
    _crypto.clearBindSession();
    _resetAuthSessionState();
    phase = AppPhase.idle;
    statusMessage = null;
    connected = false;
    await BackgroundSyncService.stop();
    unawaited(_persistDevice());
    notifyListeners();
  }

  /// Display name for Device tab (live or last known).
  String get displayDeviceName =>
      activeDevice?.displayName ?? lastKnownDevice?.displayName ?? 'Device';

  /// Snapshot used when offline.
  ScannedDevice? get displayDevice => activeDevice ?? lastKnownDevice;

  /// BLE `0x2E/0x01` ECDH handshake (Feishu `notifyEncryptFileData`).
  Future<bool> establishEncryptSession({
    Duration timeout = const Duration(seconds: 12),
  }) async {
    if (!_ble.isConnected) return false;
    if (encryptReady && _crypto.hasSession) return true;

    final mac =
        activeDevice?.macAddress ??
        info?.boxMac ??
        activeDevice?.id ??
        'unknown';
    statusMessage = 'Preparing device…';
    phase = AppPhase.busy;
    notifyListeners();

    _encryptCompleter = Completer<bool>();
    try {
      final pub = _crypto.ensureKeyPair();
      // Feishu stores MAC on EncryptMessageDispatch for session storage key.
      logs = [
        'ENCRYPT TX pub ${pub.length}B mac=$mac',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(DeviceCommands.notifyEncryptPublicKey(pub));
      final ok = await _encryptCompleter!.future.timeout(timeout);
      encryptReady = ok;
      statusMessage = ok ? 'Device ready' : 'Device preparation failed. Reconnect.';
      phase = AppPhase.ready;
      notifyListeners();
      return ok;
    } on TimeoutException {
      encryptReady = false;
      errorMessage = 'Device preparation timed out. Reconnect.';
      statusMessage = 'Device preparation timed out. Reconnect.';
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } catch (e) {
      encryptReady = false;
      errorMessage = e.toString();
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } finally {
      _encryptCompleter = null;
    }
  }

  void _resetAuthSessionState() {
    if (_authCompleter != null && !_authCompleter!.isCompleted) {
      _authCompleter!.complete(null);
    }
    _authCompleter = null;
    if (_bindKeyCompleter != null && !_bindKeyCompleter!.isCompleted) {
      _bindKeyCompleter!.complete(false);
    }
    _bindKeyCompleter = null;
    _pendingBindEmail = null;
    authState = hasAuthCredentials
        ? DeviceAuthState.unknown
        : DeviceAuthState.unconfigured;
  }

  /// Firmware 03.56 / 03.66+ BLE authentication (`0B/03` optional + `0B/8B`).
  Future<bool> authenticateSession({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (!_ble.isConnected) return false;
    final creds = authCredentials;
    if (creds == null || !creds.isValid) {
      authState = DeviceAuthState.unconfigured;
      notifyListeners();
      return false;
    }
    final bindingKey = creds.bindingKey!;
    final payload = DeviceCrypto.buildAuthPayload(
      accountId: creds.accountId,
      bindingKey: bindingKey,
    );
    if (payload == null) {
      authState = DeviceAuthState.failed;
      errorMessage = 'Invalid binding key format.';
      notifyListeners();
      return false;
    }

    authState = DeviceAuthState.authenticating;
    statusMessage = 'Authenticating device…';
    errorMessage = null;
    phase = AppPhase.busy;
    notifyListeners();

    _authCompleter = Completer<int?>();
    try {
      final email = creds.email?.trim();
      if (email != null && email.isNotEmpty) {
        await _ble.writeCommand(DeviceCommands.sendAccount(email));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      }
      logs = [
        'AUTH TX 0B/8B ${payload.length}B accountId=${creds.accountId.substring(0, creds.accountId.length < 8 ? creds.accountId.length : 8)}…',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(DeviceCommands.authenticate(payload));

      final code = await _authCompleter!.future.timeout(timeout);
      if (code == 0x00) {
        authState = DeviceAuthState.authenticated;
        statusMessage = 'Device authenticated';
        errorMessage = null;
        phase = AppPhase.ready;
        notifyListeners();
        return true;
      }
      if (code == 0xFD) {
        authState = DeviceAuthState.noBindingKey;
        statusMessage = 'Device has no saved binding key';
        errorMessage = 'Device has no saved binding key (0xFD). Run key binding on the Device tab.';
      } else if (code == 0xFF) {
        authState = DeviceAuthState.failed;
        statusMessage = 'Device authentication failed';
        errorMessage = 'Device authentication rejected (0xFF): binding key mismatch or device clock skew too large.';
      } else {
        authState = DeviceAuthState.failed;
        final hex = code == null
            ? 'No response'
            : '0x${code.toRadixString(16).padLeft(2, '0').toUpperCase()}';
        statusMessage = 'Device authentication failed';
        errorMessage = 'Device authentication failed ($hex)';
      }
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } on TimeoutException {
      authState = DeviceAuthState.failed;
      statusMessage = 'Device authentication timed out';
      errorMessage = 'Device authentication timed out. The firmware may not support 0B/8B or the connection dropped.';
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } catch (e) {
      authState = DeviceAuthState.failed;
      errorMessage = e.toString();
      phase = AppPhase.ready;
      notifyListeners();
      return false;
    } finally {
      _authCompleter = null;
    }
  }

  /// Parse Android `btsnoop_hci.log` bytes for `0B/87` account ID, `0B/88`
  /// shared secret (→ HKDF binding key), and optional `0B/03` email.
  ExtractedBindingCredentials parseBtsnoopBytes(Uint8List bytes) =>
      BtsnoopParser.extract(bytes);

  /// Save imported or derived binding credentials and optionally authenticate
  /// immediately if connected.
  Future<bool> saveAuthCredentials(
    DeviceAuthCredentials creds, {
    bool authenticateNow = true,
  }) async {
    if (!creds.isValid) {
      errorMessage = 'Invalid Account ID or 32-byte binding key format.';
      notifyListeners();
      return false;
    }
    authCredentials = creds;
    authState = DeviceAuthState.unknown;
    errorMessage = null;
    if (_persistAuth) {
      await DeviceStore.saveAuth(creds);
    }
    notifyListeners();
    if (authenticateNow && _ble.isConnected) {
      final ok = await authenticateSession();
      if (ok) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        await syncTime();
        await listFiles();
      }
      return ok;
    }
    return true;
  }

  Future<void> clearAuthCredentials() async {
    authCredentials = null;
    authState = DeviceAuthState.unconfigured;
    if (_persistAuth) {
      await DeviceStore.clearAuth();
    }
    statusMessage = 'Binding key cleared';
    notifyListeners();
  }

  Future<bool> _sendChecked(List<int> frame, {String? label}) async {
    if (!_ble.isConnected) {
      errorMessage = 'Not connected';
      notifyListeners();
      return false;
    }
    phase = AppPhase.busy;
    if (label != null) statusMessage = label;
    notifyListeners();
    try {
      await _ble.writeCommand(frame);
      // A command just went through — any earlier error (e.g. a stale
      // "Not connected" from a command that raced a disconnect) is no longer true.
      errorMessage = null;
      return true;
    } catch (e) {
      errorMessage = e.toString();
      return false;
    } finally {
      phase = connected ? AppPhase.ready : AppPhase.idle;
      notifyListeners();
    }
  }

  Future<void> _send(List<int> frame, {String? label}) async {
    await _sendChecked(frame, label: label);
  }

  Future<void> refreshInfo({bool silent = false}) =>
      _send(DeviceCommands.getDeviceInfo(), label: silent ? null : 'Fetching device info…');

  Timer? _batteryPollTimer;

  /// Poll device info while connected so mic/case battery stay fresh.
  /// Live 0x01/0x03 pushes are also handled, but many firmwares only update on query.
  void _startBatteryPoll() {
    _batteryPollTimer?.cancel();
    if (!connected) return;
    _batteryPollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!connected || !_ble.isConnected) return;
      if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
      if (isWifiExportSession || isExporting) return;
      unawaited(refreshInfo(silent: true));
    });
  }

  void _stopBatteryPoll() {
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
  }

  /// Called when Device tab is shown — force a fresh battery snapshot.
  Future<void> refreshInfoOnDeviceTabEnter() async {
    if (!connected || !_ble.isConnected) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    if (isWifiExportSession || isExporting) return;
    await refreshInfo(silent: true);
  }

  Future<void> syncTime() => _send(DeviceCommands.syncTime(), label: 'Syncing clock…');

  Future<void> startRecord() async {
    await _startRecordChecked();
  }

  Future<bool> _startRecordChecked() async {
    await _settingsLoaded;
    if (_disposed) return false;
    await _yieldAutoTransfer();
    final sent = await _sendChecked(
      DeviceCommands.startRecord(),
      label: 'Starting recording…',
    );
    if (!sent) return false;
    // Optimistic; device will confirm via 0x18/0x82 or 1A06.
    _applyRecordStatus(1, source: 'app_start');
    return true;
  }

  Future<void> pauseRecord() async {
    final sent = await _sendChecked(
      DeviceCommands.pauseRecord(),
      label: 'Stopping recording…',
    );
    if (!sent) return;
    // Optimistic; device will confirm via 0x18/0x82 status 0/2.
    _applyRecordStatus(2, source: 'app_pause');
  }

  /// Feishu `onAudioStatusChanged` / device-info recording bit:
  /// status `0` stop, `1` recording, `2` pause.
  /// Last wire status: 0=stop, 1=recording, 2=pause (for resume vs new take).
  int _recordWireStatus = 0;

  void _applyRecordStatus(
    int status, {
    int? fileId,
    int? durationSec,
    String source = '',
  }) {
    if (!_settingsReady) {
      unawaited(
        _settingsLoaded.then((_) {
          if (!_disposed) {
            _applyRecordStatus(
              status,
              fileId: fileId,
              durationSec: durationSec,
              source: source,
            );
          }
        }),
      );
      return;
    }
    final wasRecording = recording;
    final prevWire = _recordWireStatus;
    final active = status == 1;
    final retargetFile = active && fileId != null && fileId > 0;
    // Skip no-ops; still apply when a new live file id must retarget realtime.
    if (recording == active && !retargetFile && status == prevWire) {
      return;
    }
    recording = active;
    _recordWireStatus = status;
    // Keep DeviceInfoModel bit aligned so later device-info packets don't re-stick UI.
    if (info != null && info!.recording != active) {
      info = info!.copyWith(recording: active);
      lastKnownInfo = info;
    }

    if (active) {
      // New take after a full stop (not pause→resume): wipe live draft UI.
      final finishedOnlyResume =
          prevWire == 2 &&
          _currentRecording?.configuration.provider.isLive == false &&
          (fileId == null ||
              _currentRecording?.fileId == null ||
              _currentRecording?.fileId == fileId);
      final finishedOnlyNewFile =
          _currentRecording?.configuration.provider.isLive == false &&
          fileId != null &&
          _currentRecording?.fileId != null &&
          _currentRecording?.fileId != fileId;
      if (prevWire == 0 ||
          finishedOnlyNewFile ||
          (source == 'app_start' && !finishedOnlyResume)) {
        unawaited(_beginNewLiveTranscriptSession());
      }
      _bindCurrentRecording(fileId: fileId);
      _currentRecording?.active = true;
      _currentRecording?.paused = false;
      // New take: re-enable PCM stream STT (may have fallen back last session).
      _preferStreamStt = true;
      pcmFramesDecoded = 0;
      statusMessage = fileId != null && fileId > 0 ? 'Recording · File $fileId' : 'Recording';
      // The current recording always streams live over BLE — transcription
      // depends on it. `autoRealtime` ("自动传输") only gates catching up on
      // already-finished, un-exported recordings (see _autoTransferMissingFiles).
      if (!isWifiExportSession) {
        if (fileId != null && fileId > 0) {
          unawaited(_startCurrentRecordingTransfer(fileId));
        } else {
          unawaited(
            _maybeStartAutoRealtime(
              reason: source.isEmpty ? 'record_status' : source,
            ),
          );
        }
      }
    } else {
      _snapshotLiveText();
      _currentRecording?.active = false;
      _currentRecording?.paused = status == 2;
      if (status == 0) _currentRecording?.ended = true;
      _currentRecording?.finalizing =
          status == 0 && (realtimeState.active || _sttStream != null);
      const label = 'Recording stopped';
      if (durationSec != null && durationSec > 0) {
        statusMessage = '$label(${durationSec}s)';
      } else {
        statusMessage = label;
      }
      if (wasRecording || realtimeState.active) {
        _realtime.onRecordingStopped();
      }
      if (status == 2) {
        // Pause is a hard boundary: disconnect Soniox immediately and reject
        // queued callbacks or a batch fallback from the paused take.
        _cancelStreamSttAfterPause();
      } else {
        // A full stop may finish gracefully while realtime audio settles.
        try {
          _sttStream?.finalizeUtterance();
        } catch (_) {}
      }
      if (status == 0 && !realtimeState.active) {
        final owner = _currentRecording;
        if (owner?.path != null) {
          unawaited(_enqueueFinishedRecording(owner!, owner.path!));
        }
      }
      // Refresh inventory after hardware/app stop so Files tab shows the clip.
      if (status == 0 && connected) {
        unawaited(listFiles());
      }
    }
    debugPrint(
      '[Record] status=$status active=$active src=$source '
      'fileId=$fileId was=$wasRecording',
    );
    notifyListeners();
  }

  /// Resolve current recording file id and start BLE realtime stream.
  /// Not gated by `autoRealtime` — the current recording always streams live
  /// so transcription keeps working regardless of the backlog-transfer setting.
  Future<void> _maybeStartAutoRealtime({required String reason}) async {
    if (!connected || !_ble.isConnected) return;
    if (isWifiExportSession) return;
    final recordingNow = recording || info?.recording == true;
    if (recordingNow) await _yieldAutoTransfer();

    if (!encryptReady) {
      await establishEncryptSession();
    }

    // Prefer list-with-end-time: includes currentTransportTimestamp.
    try {
      await _ble.writeCommand(DeviceCommands.listFilesWithEndTime());
    } catch (_) {
      try {
        await _ble.writeCommand(DeviceCommands.listFiles());
      } catch (e) {
        debugPrint('[Realtime] listFiles failed: $e');
      }
    }
    // Packet handler will call _kickRealtimeFromFileList when list arrives.
    statusMessage = recordingNow ? 'Live transfer: waiting for current recording file…' : 'Checking unexported recordings…';
    notifyListeners();
    debugPrint('[Realtime] arm auto stream ($reason)');
  }

  void _kickRealtimeFromFileList(OfflineFileList list) {
    if (!connected) return;
    if (isWifiExportSession) return;
    if (!recording && info?.recording != true) return;

    final curr = list.currentTransportTimestamp;
    int? fileId;
    if (curr != null && curr > 0) {
      fileId = curr;
    } else if (recording || info?.recording == true) {
      // The live file has no end time yet. Any other entry is an older
      // recording, and the page holds the oldest ones first.
      for (final file in list.files) {
        if (file.endTime == 0) fileId = file.fileId;
      }
    }

    if (fileId == null || fileId <= 0) {
      if (recording || info?.recording == true) {
        statusMessage = 'Waiting for recording to start…';
        notifyListeners();
        // Normally the recorder announces the file by itself (1A/06).
        _currentFileTimer?.cancel();
        _currentFileTimer = Timer(const Duration(seconds: 2), () {
          if (_disposed || !recording || realtimeState.active) return;
          unawaited(_maybeStartAutoRealtime(reason: 'file unknown'));
        });
      }
      return;
    }

    if (realtimeState.active && realtimeState.fileId == fileId) return;

    unawaited(() async {
      try {
        await _startCurrentRecordingTransfer(fileId!);
        statusMessage = 'Receiving recording…';
        notifyListeners();
      } catch (e) {
        errorMessage = 'Could not receive the recording. Reconnect the device.';
        notifyListeners();
      }
    }());
  }

  Future<void> _startCurrentRecordingTransfer(int fileId) async {
    _bindCurrentRecording(fileId: fileId);
    await _yieldAutoTransfer();
    if (!connected || !_ble.isConnected) return;
    if (!recording && info?.recording != true) return;
    await _realtime.startForFile(fileId);
  }

  Future<void> _yieldAutoTransfer() async {
    final done = _autoTransferDone;
    if (done == null) return;
    _autoTransferYieldRequested = true;
    _blePull.cancel();
    // Wait for the old sink and packet subscription to close before another
    // caller takes ownership of the shared BLE puller.
    await done.future;
  }

  var _fileListPage = 0;
  var _loadingFileListPages = false;
  final _sinceFileList = Stopwatch()..start();
  final List<OfflineFileEntry> _fileListPages = [];
  Timer? _fileListPageTimeout;
  Timer? _currentFileTimer;
  Completer<void>? _fileRefreshDone;
  Timer? _fileRefreshTimeout;

  Future<void> refreshLocalFiles() async {
    if (_liveProcessing ||
        isExporting ||
        needsWifiJoin ||
        _catalogConversionRunning) {
      return;
    }
    await _loadLocalExports();
  }

  /// Pull-to-refresh remains active until the device inventory has arrived.
  Future<void> refreshDeviceFiles() {
    final pending = _fileRefreshDone;
    if (pending != null) return pending.future;
    if (!connected ||
        isExporting ||
        needsWifiJoin ||
        downloadingFileId != null ||
        phase == AppPhase.busy ||
        phase == AppPhase.connecting) {
      return Future<void>.value();
    }
    final done = _fileRefreshDone = Completer<void>();
    _fileRefreshTimeout = Timer(const Duration(seconds: 20), () {
      _loadingFileListPages = false;
      _fileListPageTimeout?.cancel();
      errorMessage = 'Refresh timed out. Pull down to retry.';
      _completeFileRefresh();
      notifyListeners();
    });
    unawaited(() async {
      try {
        if (!_loadingFileListPages) await listFiles();
        if (!identical(_fileRefreshDone, done)) return;
        if (!connected || errorMessage != null) {
          _loadingFileListPages = false;
          _completeFileRefresh();
        }
      } catch (_) {
        if (!identical(_fileRefreshDone, done)) return;
        errorMessage = 'Refresh failed. Pull down to retry.';
        _loadingFileListPages = false;
        _completeFileRefresh();
        notifyListeners();
      }
    }());
    return done.future;
  }

  void _completeFileRefresh() {
    _fileRefreshTimeout?.cancel();
    _fileRefreshTimeout = null;
    final done = _fileRefreshDone;
    _fileRefreshDone = null;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> listFiles() async {
    // Replies carry no page number. Starting over between two pages made the
    // late page end the new list, and the newest recordings went missing.
    if (_loadingFileListPages &&
        _sinceFileList.elapsed < const Duration(seconds: 3)) {
      return;
    }
    _sinceFileList.reset();
    _fileListPageTimeout?.cancel();
    _fileListPage = 0;
    _fileListPages.clear();
    _loadingFileListPages = true;
    // The D3200 SDK's public getAllAudioRecordFiles() uses 1B/0E and fetches
    // subsequent pages whenever a response contains the full 10 entries.
    return _send(
      DeviceCommands.listFilesWithEndTime(page: _fileListPage),
      label: 'Fetching recording list…',
    );
  }

  void _handleFileListPage(OfflineFileList list) {
    _fileListPageTimeout?.cancel();
    if (!_loadingFileListPages) {
      // A full page is only the oldest part of the list.
      final older = list.fileCount < 10 ? const <OfflineFileEntry>[] : files;
      files = _sortFilesNewestFirst(
        {for (final file in [...older, ...list.files]) file.fileId: file}
            .values
            .toList(),
      );
      statusMessage = '${files.length} recordings';
      _kickRealtimeFromFileList(list);
      _scheduleAutoTransferMissing();
      return;
    }

    final byId = <int, OfflineFileEntry>{
      for (final file in _fileListPages) file.fileId: file,
      for (final file in list.files) file.fileId: file,
    };
    _fileListPages
      ..clear()
      ..addAll(byId.values);
    files = _sortFilesNewestFirst(_fileListPages);

    if (list.fileCount == 10) {
      _fileListPage++;
      final requestedPage = _fileListPage;
      statusMessage = 'Fetching recording list…(${files.length} found)';
      notifyListeners();
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 50), () async {
          if (!connected || !_loadingFileListPages) return;
          try {
            await _ble.writeCommand(
              DeviceCommands.listFilesWithEndTime(page: _fileListPage),
            );
            // The device may silently never answer this page (BLE hiccup,
            // busy firmware) — without a timeout _loadingFileListPages would
            // stay stuck true and this partial list would never finalize.
            _fileListPageTimeout = Timer(const Duration(seconds: 8), () {
              if (!_loadingFileListPages || _fileListPage != requestedPage) {
                return;
              }
              _loadingFileListPages = false;
              statusMessage =
                  '${files.length} recordings (page ${requestedPage + 1} did not respond)';
              _completeFileRefresh();
              notifyListeners();
            });
          } catch (error) {
            _loadingFileListPages = false;
            errorMessage = 'Could not fetch all recordings. Refresh and retry.';
            _completeFileRefresh();
            notifyListeners();
          }
        }),
      );
      return;
    }

    _loadingFileListPages = false;
    statusMessage = '${files.length} recordings';
    _completeFileRefresh();
    _kickRealtimeFromFileList(list);
    _scheduleAutoTransferMissing();
  }

  /// Auto-refresh offline file inventory when the Files tab is shown.
  /// Skips if disconnected, mid-export, or already busy on the wire.
  Future<void> refreshFilesOnTabEnter() async {
    if (!connected) return;
    if (isExporting || needsWifiJoin) return;
    if (phase == AppPhase.busy || phase == AppPhase.connecting) return;
    await listFiles();
  }

  void _scheduleAutoTransferMissing() {
    if (_disposed || !autoRealtime || _autoTransferRunning) return;
    unawaited(
      Future<void>.delayed(
        const Duration(milliseconds: 200),
        _autoTransferMissingFiles,
      ),
    );
  }

  static const _otherRecordingOpen =
      'The recorder still holds the last recording open. End it on the recorder, or disconnect and connect again, to download others.';

  /// Catch up completed recordings over BLE without interrupting the current
  /// recording/realtime stream. Device and local lists remain newest-first.
  Future<void> _autoTransferMissingFiles() async {
    if (_disposed || _autoTransferRunning || !autoRealtime) return;
    if (_loadingFileListPages || downloadingFileId != null) return;
    if (!connected || !_ble.isConnected || files.isEmpty) return;
    if (recording || info?.recording == true || realtimeState.active) return;
    if (isWifiExportSession || isExporting) return;
    if (phase == AppPhase.connecting || phase == AppPhase.busy) return;

    _autoTransferRunning = true;
    final done = _autoTransferDone = Completer<void>();
    _autoTransferYieldRequested = false;
    notifyListeners();
    var exported = 0;
    var blocked = false;
    final failed = <int>[];
    try {
      await _loadLocalExports(notify: false);
      final completeIds = await _completeLocalExportIds(files);
      final missing = ExportCatalog.unexportedNewestFirst(files, completeIds);
      if (_shouldYieldAutoTransfer) return;
      if (missing.isEmpty) {
        statusMessage = 'Exported recordings are up to date';
        return;
      }

      if (!encryptReady) await establishEncryptSession();
      if (_shouldYieldAutoTransfer) return;
      phase = AppPhase.busy;
      await _ble.setFastTransfer(true);

      for (final file in missing) {
        if (_shouldYieldAutoTransfer) break;
        _autoDownloadingFileId = file.fileId;
        String progressMessage([String progress = '']) {
          final deviceIds = files.map((file) => file.fileId).toSet();
          final completed = deviceIds.intersection(completeIds).length;
          return 'Auto transfer $completed/${deviceIds.length}$progress · ${file.title}';
        }

        var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
        try {
          statusMessage = progressMessage();
          notifyListeners();
          final rawPath = await _blePull.pullFile(
            file,
            onProgress: (received, expected) {
              if (_shouldYieldAutoTransfer) return;
              final now = DateTime.now();
              if (now.difference(lastProgressAt) <
                  const Duration(milliseconds: 250)) {
                return;
              }
              lastProgressAt = now;
              final progress = expected > 0
                  ? ' ${(received * 100 / expected).clamp(0, 100).floor()}%'
                  : '';
              statusMessage = progressMessage(progress);
              notifyListeners();
            },
          );
          final path = await _convertExportToWav(rawPath, register: false);
          _localDurations.remove(path);
          _registerExportedPaths([path]);
          completeIds.add(file.fileId);
          exported++;
          if (!_shouldYieldAutoTransfer) statusMessage = progressMessage();
          notifyListeners();
        } on BleFilePullCancelled {
          break;
        } on OtherRecordingOpen {
          // Every other file would get the same answer.
          blocked = true;
          break;
        } catch (error) {
          final dropped = !connected || !_ble.isConnected;
          // After a lost connection the transfer continues on reconnect.
          if (!dropped) failed.add(file.fileId);
          logs = [
            'AUTO EXPORT ${file.fileId} failed: $error',
            ...logs,
          ].take(80).toList();
          if (dropped) break;
        }
      }

      if (failed.isNotEmpty) {
        errorMessage = '${failed.length} recordings failed to auto-transfer. They will retry after refresh.';
      }
      if (!_autoTransferYieldRequested) {
        statusMessage = blocked
            ? _otherRecordingOpen
            : exported > 0
            ? 'Auto-transferred $exported recordings'
            : failed.isEmpty
            ? statusMessage
            : 'Auto transfer incomplete';
      }
    } finally {
      unawaited(_ble.setFastTransfer(false));
      _autoDownloadingFileId = null;
      _autoTransferRunning = false;
      _autoTransferDone = null;
      if (downloadingFileId == null) {
        phase = connected ? AppPhase.ready : AppPhase.idle;
      }
      done.complete();
      notifyListeners();
    }
  }

  bool get _shouldYieldAutoTransfer =>
      _disposed ||
      _autoTransferYieldRequested ||
      !autoRealtime ||
      !connected ||
      !_ble.isConnected ||
      downloadingFileId != null ||
      recording ||
      info?.recording == true ||
      realtimeState.active;

  /// On-demand single-file download over BLE — no Wi‑Fi SoftAP setup needed.
  /// Wi‑Fi export is only worth the join dance for multiple files at once.
  Future<void> downloadFileOverBle(OfflineFileEntry file) async {
    if (_liveProcessing ||
        _isRecordingAudioLocked(file.fileId, localPathFor(file.fileId))) {
      errorMessage = 'Download after the recording is saved.';
      notifyListeners();
      return;
    }
    if (!connected || !_ble.isConnected) {
      errorMessage = 'Connect over BLE first.';
      notifyListeners();
      return;
    }
    if (!canDownloadOverBle) {
      errorMessage = 'Download after the current transfer finishes.';
      notifyListeners();
      return;
    }

    downloadingFileId = file.fileId;
    phase = AppPhase.busy;
    errorMessage = null;
    statusMessage = 'Downloading ${file.title}…';
    notifyListeners();
    var lastProgressAt = DateTime.fromMillisecondsSinceEpoch(0);
    try {
      await _yieldAutoTransfer();
      // The auto transfer may have finished this file while yielding.
      if ((await _completeLocalExportIds([file])).contains(file.fileId)) {
        statusMessage = 'Downloaded ${file.title}';
        return;
      }
      if (!encryptReady) await establishEncryptSession();
      if (!connected || !_ble.isConnected || _liveProcessing) return;

      phase = AppPhase.busy;
      notifyListeners();
      await _ble.setFastTransfer(true);
      final rawPath = await _blePull.pullFile(
        file,
        onProgress: (received, expected) {
          final now = DateTime.now();
          if (now.difference(lastProgressAt) <
              const Duration(milliseconds: 250)) {
            return;
          }
          lastProgressAt = now;
          final progress = expected > 0
              ? ' ${(received * 100 / expected).clamp(0, 100).floor()}%'
              : '';
          statusMessage = 'Downloading $progress · ${file.title}';
          notifyListeners();
        },
      );
      final path = await _convertExportToWav(rawPath, register: false);
      _localDurations.remove(path);
      _registerExportedPaths([path]);
      statusMessage = 'Downloaded ${file.title}';
    } on BleFilePullCancelled {
      statusMessage = 'Download cancelled';
    } on OtherRecordingOpen {
      errorMessage = _otherRecordingOpen;
      statusMessage = 'Download failed';
    } catch (e) {
      errorMessage =
          'Download stopped. It continues where it left off when you retry.';
      statusMessage = 'Download failed';
    } finally {
      unawaited(_ble.setFastTransfer(false));
      downloadingFileId = null;
      phase = connected ? AppPhase.ready : AppPhase.idle;
      notifyListeners();
      _scheduleAutoTransferMissing();
    }
  }

  /// Whether the whole recording is on the phone, not a copy that was cut off.
  bool isDownloaded(OfflineFileEntry file) {
    final path = localPathFor(file.fileId);
    if (path == null) return false;
    final local = localDurationForPath(path);
    return local == null ||
        local.inMilliseconds >= (file.durationMs * 0.95).floor();
  }

  Future<Set<int>> _completeLocalExportIds(
    Iterable<OfflineFileEntry> deviceFiles,
  ) async {
    final complete = <int>{};
    for (final file in deviceFiles) {
      final path = localPathsByFileId[file.fileId];
      if (path == null) continue;
      try {
        final local = File(path);
        if (!await local.exists()) continue;
        if (await local.length() <= 0) continue;
        // The list size is not a byte count, and local exports are WAV or
        // raw Opus, so compare audio duration rather than file size.
        final expectedMs = file.durationMs;
        final duration = expectedMs > 0 ? await AudioDuration.read(path) : null;
        if (duration == null ||
            duration.inMilliseconds >= (expectedMs * 0.95).floor()) {
          complete.add(file.fileId);
        }
      } catch (_) {}
    }
    return complete;
  }

  Future<Directory> _localExportDirectory() async {
    Directory base;
    try {
      base = await getApplicationDocumentsDirectory();
    } catch (_) {
      base = Directory.systemTemp;
    }
    return Directory(p.join(base.path, 'AnkerRecorder', 'exports'));
  }

  Future<void> _loadLocalExports({bool notify = true}) async {
    try {
      final dir = await _localExportDirectory();
      if (!await dir.exists()) {
        if (notify) notifyListeners();
        return;
      }
      final paths = <String>[];
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        if (ExportCatalog.isSupportedExportPath(name)) {
          paths.add(entity.path);
        }
      }
      _registerExportedPaths([...exportedPaths, ...paths]);
      final wavIds = paths
          .where((path) => path.endsWith('.wav'))
          .map(ExportCatalog.fileIdFromPath)
          .whereType<int>()
          .toSet();
      unawaited(_convertRawOnlyExports(paths, wavIds));
      if (notify) notifyListeners();
    } catch (error) {
      debugPrint('[Exports] load local catalog failed: $error');
    }
  }

  Future<void> _convertRawOnlyExports(
    Iterable<String> paths,
    Set<int> wavIds,
  ) async {
    if (_catalogConversionRunning) return;
    _catalogConversionRunning = true;
    try {
      for (final path in paths.where((path) => path.endsWith('.opus'))) {
        final id = ExportCatalog.fileIdFromPath(path);
        if (id == null || !wavIds.contains(id)) {
          await _convertExportToWav(path);
        }
      }
    } finally {
      _catalogConversionRunning = false;
    }
  }

  /// Copy local recordings and their transcripts to a user-selected folder.
  Future<({int audios, int transcripts, List<String> failed})> saveLocalCopies(
    Iterable<String> paths,
    String destinationPath,
  ) async {
    final destination = Directory(destinationPath);
    var audios = 0;
    var transcripts = 0;
    final failed = <String>[];

    try {
      if (!await destination.exists()) {
        await destination.create(recursive: true);
      }
    } catch (e) {
      return (audios: 0, transcripts: 0, failed: ['Could not write to the selected folder. Choose another location and retry.']);
    }

    for (final path in paths.toSet()) {
      final source = File(path);
      final name = p.basename(path);
      try {
        _requireFinishedRecording(path);
        if (!await source.exists()) throw StateError('Recording file does not exist');
        final audioTarget = p.join(destination.path, name);
        if (!p.equals(p.absolute(path), p.absolute(audioTarget))) {
          await source.copy(audioTarget);
        }
        audios++;

        final transcript = transcriptForPath(path)?.trim();
        if (transcript != null && transcript.isNotEmpty) {
          final stem = name.replaceFirst(
            RegExp(r'\.(?:wav|opus(?:\.bin)?)$'),
            '',
          );
          final textTarget = File(p.join(destination.path, '$stem.txt'));
          await textTarget.writeAsString(
            normalizeSttText(transcript),
            flush: true,
          );
          transcripts++;
        }
      } catch (e) {
        failed.add('$name: could not save, please retry');
      }
    }

    statusMessage = failed.isEmpty
        ? 'Saved $audios recordings and $transcripts transcripts'
        : 'Save complete: $audios recordings, ${failed.length} failed';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (audios: audios, transcripts: transcripts, failed: failed);
  }

  /// Materialize the selected recordings and transcript sidecars for the
  /// platform share sheet (AirDrop, Save to Files, and other apps on iOS).
  Future<List<String>> prepareLocalSharePaths(Iterable<String> paths) async {
    final result = <String>[];
    final sidecarDir = Directory(
      p.join(Directory.systemTemp.path, 'AnkerRecorder', 'share'),
    );
    await sidecarDir.create(recursive: true);

    for (final path in paths.toSet()) {
      _requireFinishedRecording(path);
      final audio = File(path);
      if (!await audio.exists()) continue;
      result.add(path);

      final transcript = transcriptForPath(path)?.trim();
      if (transcript == null || transcript.isEmpty) continue;
      final name = p.basename(path);
      final stem = name.replaceFirst(RegExp(r'\.(?:wav|opus(?:\.bin)?)$'), '');
      final sidecar = File(p.join(sidecarDir.path, '$stem.txt'));
      await sidecar.writeAsString(normalizeSttText(transcript), flush: true);
      result.add(sidecar.path);
    }
    return result;
  }

  Future<({int deleted, List<String> failed})> deleteLocalExports(
    Iterable<String> paths,
  ) async {
    final selected = paths.toSet();
    final removed = <String>{};
    var deleted = 0;
    final failed = <String>[];

    for (final path in selected) {
      final id = ExportCatalog.fileIdFromPath(path);
      final logicalPaths = id == null
          ? <String>{path}
          : <String>{
              path,
              p.join(p.dirname(path), '$id.wav'),
              p.join(p.dirname(path), '$id.opus'),
              p.join(p.dirname(path), '$id.ogg'),
              p.join(p.dirname(path), '$id.opus.bin'),
            };
      try {
        _requireFinishedRecording(path);
        final key = _recordingKey(path: path);
        // A summary or chat reply still in flight would store its result
        // again after the recording is gone.
        if (_fileJobKey == key ||
            _summarizingKeys.contains(key) ||
            _chatBusy.contains(key)) {
          throw StateError('Delete after processing finishes.');
        }
        if (playingPath == path || (id != null && playingFileId == id)) {
          await stopPlayback();
        }
        for (final candidate in logicalPaths) {
          final file = File(candidate);
          if (await file.exists()) await file.delete();
          transcriptsByPath.remove(candidate);
          segmentsByPath.remove(candidate);
          rawTranscriptsByPath.remove(candidate);
          speakerAliasesByPath.remove(candidate);
          _localDurations.remove(candidate);
        }
        if (id != null) {
          final highlights = recordingHighlightsFile(path, id);
          try {
            if (await highlights.exists()) await highlights.delete();
          } on FileSystemException catch (error) {
            debugPrint('[Exports] Could not remove highlights for $id: $error');
          }
          transcriptsByFileId.remove(id);
          speakerAliasesByFileId.remove(id);
          // Includes entries left under an earlier name of this recording.
          bool sameRecording(String item, Object? _) =>
              fileIdFromPath(item) == id;
          segmentsByPath.removeWhere(sameRecording);
          rawTranscriptsByPath.removeWhere(sameRecording);
        }
        await _mossJobs.discard(key);
        _recordingSummaries.remove(key);
        _summaryErrors.remove(key);
        unawaited(actionInbox.recordingDeleted(key));
        unawaited(recordingNames.recordingDeleted(key));
        _chatHistories.remove(key);
        _chatTranscripts.remove(key);
        _transcriptMetadata.remove(key);
        _recordingTranslations.remove(key);
        _recordingErrors.remove(key);
        _recordingSessions.removeWhere(
          (_, session) =>
              id != null && session.fileId == id || session.path == path,
        );
        removed.add(path);
        deleted++;
      } catch (error) {
        failed.add('${p.basename(path)}: could not delete, retry later');
      }
    }

    exportedPaths.removeWhere((path) {
      final id = ExportCatalog.fileIdFromPath(path);
      return removed.contains(path) ||
          (id != null &&
              removed.any((item) => ExportCatalog.fileIdFromPath(item) == id));
    });
    _registerExportedPaths(exportedPaths);
    if (expandedLocalPath != null && selected.contains(expandedLocalPath)) {
      expandedLocalPath = null;
    }
    await _persistTranscripts();
    statusMessage = failed.isEmpty
        ? 'Deleted $deleted local recordings'
        : 'Deleted $deleted recordings, ${failed.length} failed';
    errorMessage = failed.isEmpty ? null : failed.join('\n');
    notifyListeners();
    return (deleted: deleted, failed: failed);
  }

  Future<String> renameLocalExport(String path, String label) async {
    _requireFinishedRecording(path);
    if (_fileJobKey == _recordingKey(path: path)) throw StateError('Rename after processing finishes.');
    final mossJob = _mossJobs.active;
    if (mossJob?.recordingKey == _recordingKey(path: path) &&
        (mossJob?.stage == MossJobStage.queued ||
            mossJob?.stage == MossJobStage.uploadUnknown)) {
      throw StateError('Rename after upload finishes.');
    }
    final source = File(path);
    if (!await source.exists()) throw StateError('File does not exist');

    final targetName = ExportCatalog.renamedFileName(path, label);
    final targetPath = p.join(p.dirname(path), targetName);
    if (targetPath == path) return path;
    final target = File(targetPath);
    if (await target.exists()) throw StateError('A file with the same name already exists');

    final id = ExportCatalog.fileIdFromPath(path);
    if (playingPath == path || (id != null && playingFileId == id)) {
      await stopPlayback();
    }

    await source.rename(targetPath);
    await _mossJobs.rename(
      _recordingKey(path: path),
      _recordingKey(path: targetPath),
      targetPath,
    );

    final transcript = transcriptsByPath.remove(path);
    if (transcript != null) transcriptsByPath[targetPath] = transcript;
    final segments = segmentsByPath.remove(path);
    if (segments != null) segmentsByPath[targetPath] = segments;
    final rawTranscript = rawTranscriptsByPath.remove(path);
    if (rawTranscript != null) {
      rawTranscriptsByPath[targetPath] = rawTranscript;
    }
    final aliases = speakerAliasesByPath.remove(path);
    if (aliases != null) speakerAliasesByPath[targetPath] = aliases;
    final oldKey = _recordingKey(path: path);
    final newKey = _recordingKey(path: targetPath);
    if (oldKey != newKey) {
      final chat = _chatHistories.remove(oldKey);
      if (chat != null) _chatHistories[newKey] = chat;
      final chatTranscript = _chatTranscripts.remove(oldKey);
      if (chatTranscript != null) _chatTranscripts[newKey] = chatTranscript;
      unawaited(actionInbox.recordingRenamed(oldKey, newKey));
    }
    for (final session in _recordingSessions.values) {
      if (session.path == path) session.path = targetPath;
    }
    final cachedDuration = _localDurations.remove(path);
    if (cachedDuration != null) _localDurations[targetPath] = cachedDuration;
    final renamedPaths = exportedPaths
        .map((item) => item == path ? targetPath : item)
        .toList();
    exportedPaths = [];
    _registerExportedPaths(renamedPaths);
    if (expandedLocalPath == path) expandedLocalPath = targetPath;
    await _persistTranscripts();

    statusMessage = 'Renamed to $targetName';
    errorMessage = null;
    notifyListeners();
    return targetPath;
  }

  void _registerExportedPaths(Iterable<String> paths) {
    exportedPaths = ExportCatalog.newestPathsFirst([
      ...exportedPaths,
      ...paths,
    ]);
    localPathsByFileId.clear();
    for (final path in exportedPaths) {
      final id = ExportCatalog.fileIdFromPath(path);
      if (id != null) localPathsByFileId[id] = path;
    }
    _localDurations.removeWhere((path, _) => !exportedPaths.contains(path));
  }

  Duration? localDurationForPath(String path) {
    final cached = _localDurations[path];
    if (cached != null) return cached;
    if (_durationLoads.add(path)) unawaited(_loadLocalDuration(path));
    return null;
  }

  Future<void> _loadLocalDuration(String path) async {
    try {
      final value = await AudioDuration.read(path);
      if (value != null && exportedPaths.contains(path)) {
        _localDurations[path] = value;
        notifyListeners();
      }
    } finally {
      _durationLoads.remove(path);
    }
  }

  Future<String> _convertExportToWav(
    String path, {
    bool register = true,
    List<String>? conversionFailures,
  }) async {
    if (!path.endsWith('.opus')) return path;
    final existing = _wavConversions[path];
    final ownsConversion = existing == null;
    final conversion = existing ?? OpusWave.convertRawFile(path);
    if (ownsConversion) {
      _wavConversions[path] = conversion;
    }
    try {
      final wavPath = await conversion;
      // A take continued after Stop is longer than before.
      _localDurations.remove(wavPath);
      if (register) {
        _registerExportedPaths([wavPath]);
        if (errorMessage == 'Could not prepare playback; the recording is kept. Retry.') {
          errorMessage = null;
        }
        notifyListeners();
      }
      return wavPath;
    } catch (error) {
      debugPrint('[Exports] WAV conversion failed for $path: $error');
      final failure = '${p.basename(path)}: $error';
      if (conversionFailures != null) {
        conversionFailures.add(failure);
      } else {
        errorMessage = 'Could not prepare playback; the recording is kept. Retry.';
        notifyListeners();
      }
      return path;
    } finally {
      if (ownsConversion && identical(_wavConversions[path], conversion)) {
        _wavConversions.remove(path);
      }
    }
  }

  Future<void> deleteFile(int fileId) async {
    if (_isRecordingAudioLocked(fileId, localPathFor(fileId))) {
      errorMessage = 'Delete after the recording is saved.';
      notifyListeners();
      return;
    }
    await _send(DeviceCommands.deleteFile(fileId), label: 'Deleting file…');
  }

  Future<int> deleteSelectedDeviceFiles() async {
    if (!_ble.isConnected || selectedFileIds.isEmpty) return 0;
    final ids = selectedFileIds
        .where((id) => !_isRecordingAudioLocked(id, localPathFor(id)))
        .toList();
    if (ids.isEmpty) return 0;
    phase = AppPhase.busy;
    errorMessage = null;
    var deleted = 0;
    notifyListeners();
    try {
      for (var i = 0; i < ids.length; i++) {
        statusMessage = 'Deleting ${i + 1}/${ids.length}…';
        notifyListeners();
        await _ble.writeCommand(DeviceCommands.deleteFile(ids[i]));
        deleted++;
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      files.removeWhere((file) => ids.contains(file.fileId));
      selectedFileIds.clear();
      selecting = false;
      statusMessage = 'Deleted $deleted device recordings';
      await Future<void>.delayed(const Duration(milliseconds: 250));
      await _ble.writeCommand(DeviceCommands.listFiles());
    } catch (error) {
      errorMessage = 'Some recordings were not deleted. Refresh and retry.';
    } finally {
      phase = connected ? AppPhase.ready : AppPhase.idle;
      notifyListeners();
    }
    return deleted;
  }

  /// Last bind/unbind we sent: true=bind, false=unbind, null=unknown.
  /// Feishu uses the same RX id (0x87) for both; we need this to interpret ACKs.
  bool? _pendingBindRequest;
  Timer? _postBindFileRefreshTimer;

  void _schedulePostBindFileRefresh() {
    _postBindFileRefreshTimer?.cancel();
    _postBindFileRefreshTimer = Timer(const Duration(milliseconds: 700), () {
      if (!connected || !bound || isExporting || needsWifiJoin) return;
      unawaited(listFiles());
    });
  }

  Future<void> bindDevice() async {
    _pendingBindRequest = true;
    await _send(DeviceCommands.bind(), label: 'Binding…');
  }

  /// Firmware 03.56 / 03.66+ extended binding (`0B/87` with accountId +
  /// timestamp + P-256 public key → `0B/88` with device pubkey + ECDH shared
  /// secret). Persists the derived `binding_key` and immediately authenticates.
  Future<bool> bindDeviceWithKey({
    String? accountId,
    String? email,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (!_ble.isConnected) {
      errorMessage = 'Not connected';
      notifyListeners();
      return false;
    }
    final session = _crypto.startBindSession(
      accountId: accountId ?? authCredentials?.accountId,
    );
    _pendingBindRequest = true;
    _pendingBindEmail = email?.trim().isEmpty == true
        ? authCredentials?.email
        : email?.trim();
    _bindKeyCompleter = Completer<bool>();

    statusMessage = 'Running key binding…';
    errorMessage = null;
    phase = AppPhase.busy;
    notifyListeners();

    try {
      logs = [
        'BIND TX 0B/87 key-bind id=${session.accountId.substring(0, session.accountId.length < 8 ? session.accountId.length : 8)}… pub=${session.publicKey.length}B',
        ...logs,
      ].take(80).toList();
      await _ble.writeCommand(
        DeviceCommands.bindWithKey(
          accountId: session.accountId,
          publicKey: session.publicKey,
        ),
      );
      final ok = await _bindKeyCompleter!.future.timeout(timeout);
      phase = AppPhase.ready;
      if (ok) {
        statusMessage = 'Key binding succeeded, authenticating…';
        notifyListeners();
        final authed = await authenticateSession();
        if (authed) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          await syncTime();
          await listFiles();
        }
        return authed;
      }
      statusMessage = 'Key binding failed';
      errorMessage ??= 'Device rejected key binding (if bound to the official app, unbind there first, or import the binding key instead).';
      notifyListeners();
      return false;
    } on TimeoutException {
      _crypto.clearBindSession();
      phase = AppPhase.ready;
      statusMessage = 'Key binding timed out';
      errorMessage = 'Timed out waiting for the device 0B/88 response (if the device requires a button press, press it and retry).';
      notifyListeners();
      return false;
    } catch (e) {
      _crypto.clearBindSession();
      phase = AppPhase.ready;
      errorMessage = e.toString();
      notifyListeners();
      return false;
    } finally {
      _bindKeyCompleter = null;
      _pendingBindEmail = null;
    }
  }

  /// Unbind with the stock Feishu payload. This preserves recordings and
  /// disconnects BLE after a successful ACK.
  Future<void> unbindDevice() async {
    _postBindFileRefreshTimer?.cancel();
    _pendingBindRequest = false;
    await _send(DeviceCommands.unbind(), label: 'Unbinding…');
  }

  Future<void> resetDevice() =>
      _send(DeviceCommands.resetDevice(), label: 'Factory resetting…');

  Future<void> setFindMy(bool on) =>
      _send(DeviceCommands.setFindMy(on), label: on ? 'Turning on Find My…' : 'Turning off Find My…');

  // ── Wi‑Fi batch export ────────────────────────────────────────────────

  /// Snapshot of files to transfer, taken while still BLE-connected. Joining
  /// the device's SoftAP for the actual transfer causes a natural BLE drop,
  /// which wipes `files`/`selectedFileIds` — continueWifiExport() must not
  /// re-derive its target list from those afterwards or it sees nothing.
  List<OfflineFileEntry> _pendingExportTargets = [];
  int _wifiExportRun = 0;

  /// Open device SoftAP and wait for IP:port. UI should then prompt join.
  Future<WifiEndpoint?> beginWifiExport() async {
    if (_liveProcessing) {
      errorMessage = 'Export after the recording is saved.';
      notifyListeners();
      return null;
    }
    _wifiExportRun++;
    if (!_ble.isConnected) {
      errorMessage = 'Connect over BLE first.';
      notifyListeners();
      return null;
    }
    final targets =
        (selectedFileIds.isNotEmpty ? selectedUnexportedFiles : unexportedFiles)
            .where(
              (file) => !_isRecordingAudioLocked(
                file.fileId,
                localPathFor(file.fileId),
              ),
            )
            .toList();
    if (targets.isEmpty) {
      errorMessage = selectedFileIds.isNotEmpty ? 'Selected recordings are already exported' : 'All recordings are already exported';
      notifyListeners();
      return null;
    }
    _pendingExportTargets = List.of(targets);

    errorMessage = null;
    phase = AppPhase.busy;
    statusMessage = 'Preparing download…';
    notifyListeners();

    // Ensure ECDH session before SoftAP so file keys can be unwrapped.
    if (!encryptReady) {
      final ok = await establishEncryptSession();
      if (!ok) {
        statusMessage = 'Recording cannot be decrypted right now. Reconnect the device and retry.';
        notifyListeners();
      }
    }

    statusMessage = 'Turning on device Wi-Fi…';
    notifyListeners();

    try {
      final ep = await _wifi.openSoftAp(
        onConfigured: () async {
          // Match Soundcore SDK handleConfigSuccess(): preserve the encryption
          // session, disconnect BLE, then let the recorder finish SoftAP startup.
          _stopBatteryPoll();
          await _ble.disconnect();
        },
      );
      statusMessage = 'Join Wi-Fi "${ep.ssid}", then tap Continue export.';
      // Stay "busy" while awaiting join so other ops don't collide.
      notifyListeners();
      return ep;
    } catch (e) {
      errorMessage = e.toString();
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = null;
      notifyListeners();
      return null;
    }
  }

  /// After user joined SoftAP, run WebSocket transfer for selection (or all).
  Future<List<String>> continueWifiExport() async {
    final run = _wifiExportRun;
    final ep = exportProgress.endpoint;
    if (ep == null) {
      const msg = 'Device Wi-Fi is not ready. Restart the export.';
      errorMessage = msg;
      // The join sheet only reads exportProgress.error, not errorMessage —
      // without this it silently resets with no visible feedback.
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }
    final targets = _pendingExportTargets;
    if (targets.isEmpty) {
      const msg = 'No files selected';
      errorMessage = msg;
      exportProgress = exportProgress.copyWith(
        phase: ExportPhase.error,
        error: msg,
      );
      notifyListeners();
      return const [];
    }

    phase = AppPhase.busy;
    statusMessage = encryptReady ? 'Transferring and decrypting over Wi-Fi…' : 'Transferring over Wi-Fi (raw ciphertext)…';
    notifyListeners();

    try {
      final rawPaths = await _wifi.transferFiles(endpoint: ep, files: targets);
      if (run != _wifiExportRun) return const [];
      final paths = <String>[];
      final conversionFailures = <String>[];
      for (final path in rawPaths) {
        paths.add(
          await _convertExportToWav(
            path,
            register: false,
            conversionFailures: conversionFailures,
          ),
        );
      }
      _registerExportedPaths(paths);
      _pendingExportTargets = [];
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = paths.isEmpty
          ? 'Export finished but no data'
          : 'Exported ${paths.length} files'
                '${encryptReady ? "(decrypted)" : "(raw ciphertext — no session)"}';
      // WAV conversion runs per file after the transfer; surface failures
      // instead of silently leaving the raw .opus frame stream behind.
      errorMessage = conversionFailures.isEmpty
          ? null
          : 'WAV conversion failed; kept raw Opus frames: ${conversionFailures.join("; ")}';
      selecting = false;
      selectedFileIds.clear();
      notifyListeners();
      _reconnectBleAfterWifiExport();
      return paths;
    } catch (e) {
      if (run != _wifiExportRun) return const [];
      errorMessage = e.toString();
      phase = connected ? AppPhase.ready : AppPhase.idle;
      statusMessage = 'Export failed';
      notifyListeners();
      _reconnectBleAfterWifiExport();
      return const [];
    }
  }

  // ── Playback (local exported files only) ──────────────────────────────

  /// Which local export row shows inline transport (path key).
  String? expandedLocalPath;

  void toggleLocalExpanded(String path) {
    expandedLocalPath = expandedLocalPath == path ? null : path;
    notifyListeners();
  }

  void toggleFileExpanded(int fileId) {
    if (selecting) {
      toggleFileSelected(fileId);
      return;
    }
    expandedFileId = expandedFileId == fileId ? null : fileId;
    notifyListeners();
  }

  String? localPathFor(int fileId) => localPathsByFileId[fileId];

  int? fileIdFromPath(String path) => _fileIdFromPath(path);

  bool isFilePlaying(int fileId) => playingFileId == fileId && isPlaying;

  bool isFileLoaded(int fileId) => playingFileId == fileId;

  /// Load local [path] and start playback. Tapping the same track pauses.
  ///
  /// Completed exports are standard WAV. Legacy raw Opus files are still muxed
  /// to Ogg on demand for playback compatibility.
  Future<void> playExported(String path, {int? fileId}) async {
    if (_isRecordingAudioLocked(fileId ?? fileIdFromPath(path), path)) {
      errorMessage = 'Playback is available after the recording is saved.';
      notifyListeners();
      return;
    }
    try {
      final file = File(path);
      if (!await file.exists()) {
        errorMessage = 'Recording not found. Download it again.';
        statusMessage = 'Cannot play';
        notifyListeners();
        return;
      }
      if (await file.length() == 0) {
        errorMessage = 'File is empty, cannot play.';
        statusMessage = 'Cannot play';
        notifyListeners();
        return;
      }

      // Keep the local row expanded so transport controls stay visible.
      expandedLocalPath = path;

      // Same logical track (raw .opus or its .ogg sidecar).
      final logicalId = fileId ?? _fileIdFromPath(path);
      if (playingPath != null &&
          (playingPath == path ||
              playingFileId == logicalId && logicalId != null)) {
        await togglePlayPause();
        return;
      }
      errorMessage = null;
      statusMessage = 'Preparing to play ${path.split('/').last}…';
      notifyListeners();

      final playPath = await OggOpus.ensurePlayable(path);
      final len = await File(playPath).length();
      if (len < 64) {
        throw StateError('Wrapped audio is invalid (${len}B)');
      }

      await _player.stop();
      final source = _mediaItemSource(playPath: playPath, path: path, fileId: logicalId);
      final durationFromFile = await _player.setAudioSource(source);
      await _player.setSpeed(playbackSpeed);
      playingPath = path; // keep UI key on original export path
      playingFileId = logicalId;
      position = Duration.zero;
      duration = durationFromFile ?? _player.duration ?? Duration.zero;
      // Duration may arrive async on some platforms.
      if (duration <= Duration.zero) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        duration = _player.duration ?? Duration.zero;
      }
      // Request POST_NOTIFICATIONS the first time playback starts so the media
      // notification can appear on Android 13+.
      unawaited(requestNotificationPermission());
      await _player.play();
      final sec = duration.inMilliseconds / 1000.0;
      statusMessage = duration > Duration.zero
          ? 'Playing · ${sec.toStringAsFixed(1)}s'
          : 'Playing ${path.split('/').last}';
      notifyListeners();
    } catch (e) {
      errorMessage = 'Cannot play the recording. Download it again and retry.';
      statusMessage = 'Cannot play';
      playingPath = null;
      playingFileId = null;
      isPlaying = false;
      duration = Duration.zero;
      notifyListeners();
    }
  }

  /// Builds the just_audio_background source for a local recording, tagging it
  /// with the [MediaItem] metadata shown in the media notification and lock
  /// screen. The title matches the detail screen; artist/album is the summary
  /// title when present, otherwise "Soundcore".
  AudioSource _mediaItemSource({
    required String playPath,
    required String path,
    required int? fileId,
  }) {
    final title = _recordingTitle(fileId: fileId, path: path);
    final summaryTitle =
        _recordingSummaries[_recordingKey(fileId: fileId, path: path)]
            ?.title
            ?.trim();
    final subtitle =
        summaryTitle != null &&
            summaryTitle.isNotEmpty &&
            summaryTitle != title
        ? summaryTitle
        : 'Soundcore';
    return AudioSource.file(
      playPath,
      tag: MediaItem(
        id: playPath,
        title: title,
        artist: subtitle,
        album: subtitle,
      ),
    );
  }

  int? _fileIdFromPath(String path) => ExportCatalog.fileIdFromPath(path);

  Future<void> togglePlayPause() async {
    if (playingPath == null) return;
    try {
      if (isPlaying) {
        await _player.pause();
        _clearPlayingStatus();
      } else {
        // Restart if finished.
        if (duration > Duration.zero &&
            position >= duration - const Duration(milliseconds: 200)) {
          await _player.seek(Duration.zero);
        }
        await _player.play();
        final sec = duration.inMilliseconds / 1000.0;
        statusMessage = duration > Duration.zero
            ? 'Playing · ${sec.toStringAsFixed(1)}s'
            : 'Playing';
      }
      notifyListeners();
    } catch (e) {
      errorMessage = 'Cannot control playback. Reopen the recording.';
      notifyListeners();
    }
  }

  Future<void> seekBy(Duration delta) async {
    if (playingPath == null) return;
    final total = duration > Duration.zero ? duration : position + delta;
    var target = position + delta;
    if (target < Duration.zero) target = Duration.zero;
    if (total > Duration.zero && target > total) target = total;
    await seekTo(target);
  }

  Future<void> seekTo(Duration target) async {
    if (playingPath == null) return;
    try {
      // Optimistic update: reflect the target immediately so the transcript
      // highlight, follow scroll and coloured word re-sync in the same frame,
      // without waiting for the next throttled position tick.
      position = target;
      seekRevision++;
      notifyListeners();
      await _player.seek(target);
    } catch (e) {
      errorMessage = 'Cannot seek. Try again.';
      notifyListeners();
    }
  }

  Future<void> setPlaybackSpeed(double speed) async {
    playbackSpeed = speed;
    try {
      await _player.setSpeed(speed);
    } catch (e) {
      errorMessage = 'Cannot change playback speed. Try again.';
    }
    notifyListeners();
  }

  Future<void> stopPlayback() async {
    try {
      await _player.stop();
    } catch (_) {}
    playingPath = null;
    playingFileId = null;
    isPlaying = false;
    position = Duration.zero;
    duration = Duration.zero;
    _clearPlayingStatus();
    notifyListeners();
  }

  Future<void> cancelWifiExport() async {
    _wifiExportRun++;
    await _wifi.cancel();
    _pendingExportTargets = [];
    phase = connected ? AppPhase.ready : AppPhase.idle;
    statusMessage = 'Export cancelled';
    notifyListeners();
    _reconnectBleAfterWifiExport();
  }

  void _reconnectBleAfterWifiExport() {
    if (!connected && bound && !_explicitDisconnect && !_ble.isConnecting) {
      unawaited(startScan());
    }
  }

  Future<void> copyWifiCredentials() async {
    final s = exportProgress.ssid;
    final pw = exportProgress.password;
    if (s == null || pw == null) return;
    await Clipboard.setData(ClipboardData(text: 'SSID: $s\nPassword: $pw'));
    statusMessage = 'Credentials copied';
    notifyListeners();
  }

  void clearExportState() {
    exportProgress = ExportProgress();
    notifyListeners();
  }

  /// Newest first. Prefer [OfflineFileEntry.endTime], else [fileId] (unix ts).
  List<OfflineFileEntry> _sortFilesNewestFirst(List<OfflineFileEntry> list) {
    final copy = List<OfflineFileEntry>.from(list);
    copy.sort((a, b) {
      final ta = a.endTime ?? a.fileId;
      final tb = b.endTime ?? b.fileId;
      return tb.compareTo(ta);
    });
    return copy;
  }

  void _onPacket(DecodedPacket p) {
    // Audio data belongs to the download or the live stream, which report
    // their own progress. Rebuilding for each packet froze the app.
    if (p.isFileSlice) return;
    // Device info family (type 0x01)
    if (p.cmdType == RxCmd.deviceInfoType) {
      if (p.cmdId == RxCmd.deviceInfoId) {
        info = DeviceInfoModel.parsePacket(p.raw);
        lastKnownInfo = info;
        if (activeDevice != null) lastKnownDevice = activeDevice;
        unawaited(_persistDevice());
        statusMessage =
            'Mic ${info?.battery ?? "—"}% · Case ${info?.boxBattery ?? "—"}%';
        final hex = info?.rawHex ?? '';
        if (hex.isNotEmpty) {
          logs = [
            'DEVINFO ${hex.length > 120 ? '${hex.substring(0, 120)}…' : hex}',
            ...logs,
          ].take(80).toList();
        }
      } else if (p.cmdId == RxCmd.batteryId && p.payload.length >= 2) {
        // Convert D3200's 0–9 battery buckets to display percentages.
        final micRaw = p.payload[0] & 0xFF;
        final boxRaw = p.payload[1] & 0xFF;
        final mic = DeviceInfoModel.batteryRemaining(micRaw) ?? 0;
        final box = DeviceInfoModel.batteryRemaining(boxRaw) ?? 0;
        info = (info ?? DeviceInfoModel()).copyWith(
          battery: mic,
          boxBattery: box,
        );
        lastKnownInfo = info;
        statusMessage = 'Mic $mic% · Case $box%';
        logs = [
          'BATT mic=$mic% (raw $micRaw) box=$box% (raw $boxRaw)',
          ...logs,
        ].take(80).toList();
        debugPrint('[Battery] mic=$mic% raw=$micRaw box=$box% raw=$boxRaw');
      } else if (p.cmdId == RxCmd.chargingId && p.payload.length >= 2) {
        final micChg = (p.payload[0] & 0xFF) == 1;
        final boxChg = (p.payload[1] & 0xFF) == 1;
        info = (info ?? DeviceInfoModel()).copyWith(
          charging: micChg,
          boxCharging: boxChg,
        );
        lastKnownInfo = info;
        statusMessage = micChg || boxChg ? 'Charging…' : 'Not charging';
        // Charging transitions often don't include % — refresh full device info.
        unawaited(
          Future<void>.delayed(
            const Duration(milliseconds: 400),
            () => refreshInfo(silent: true),
          ),
        );
      } else if (p.cmdId == RxCmd.resetId) {
        statusMessage = p.isSuccess ? 'Device reset' : 'Reset failed';
      } else if (p.cmdId == RxCmd.syncTimeId) {
        statusMessage = p.isSuccess ? 'Clock synced' : 'Clock sync failed';
      }
    }

    // File list (newest first — fileId is a unix timestamp for D3200).
    final isFileList =
        (p.cmdType == RxCmd.transportType ||
            p.cmdType == RxCmd.transportTypeAlt) &&
        p.cmdId == RxCmd.fileListId;
    if (isFileList && p.isRejected) {
      // Keep the previous list: a refusal says nothing about what is stored.
      _fileListPageTimeout?.cancel();
      _loadingFileListPages = false;
      statusMessage = 'Device rejected the recording list request';
      errorMessage = authReady
          ? 'Device rejected the recording list request. Re-authenticate or reconnect.'
          : 'Device rejected the recording list request. The firmware needs binding-key authentication (bind or import a key on the Device tab).';
      _completeFileRefresh();
    } else if (p.cmdType == RxCmd.transportType &&
        p.cmdId == RxCmd.fileListId) {
      final list = OfflineFileList.parse(p.payload);
      files = _sortFilesNewestFirst(list.files);
      statusMessage = '${files.length} recordings';
      _kickRealtimeFromFileList(list);
      _scheduleAutoTransferMissing();
    }
    if (!p.isRejected &&
        p.cmdType == RxCmd.transportTypeAlt &&
        p.cmdId == RxCmd.fileListId) {
      final list = OfflineFileList.parse(p.payload, withEndTime: true);
      _handleFileListPage(list);
    }

    // 1A06 — new file while recording (Feishu: always status=recording + fileId LE @payload[0]).
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.recordStatusId) {
      if (p.payload.length >= 4) {
        final fileId = readU32Le(p.payload, 0);
        if (fileId > 0) {
          _applyRecordStatus(1, fileId: fileId, source: '1A06');
        }
      }
    }

    // Delete
    if (p.cmdType == RxCmd.transportType && p.cmdId == RxCmd.deleteId) {
      statusMessage = p.isSuccess ? 'File deleted' : 'Delete failed';
      if (p.isSuccess) {
        listFiles();
      }
    }

    // 0x18/0x82 — Feishu onReceiveAudioStatusChanged (not cmdId 6 path):
    // payload[0]: 0=stop, 1=resume/record, 2=pause; stop may include duration u32 @1.
    if (p.cmdType == RxCmd.audioType && p.cmdId == RxCmd.audioControlId) {
      if (p.payload.isNotEmpty) {
        final status = p.payload[0] & 0xFF;
        int? durationSec;
        if (status == 0 && p.payload.length >= 5) {
          durationSec = readU32Le(p.payload, 1);
        }
        // Only apply known statuses; ignore empty ACKs without a status byte meaning.
        if (status == 0 || status == 1 || status == 2) {
          _applyRecordStatus(
            status,
            durationSec: durationSec,
            source: '0x18/0x82',
          );
        }
      }
    }

    // Device info recording bit (0/1/2; we store bool as status==1 only).
    // Always sync UI so hardware mic-off clears the sticky "Recording" pill.
    if (p.cmdType == RxCmd.deviceInfoType && p.cmdId == RxCmd.deviceInfoId) {
      final deviceRecording = info?.recording == true;
      if (deviceRecording != recording) {
        _applyRecordStatus(deviceRecording ? 1 : 0, source: 'device_info');
      } else if (deviceRecording &&
          !realtimeState.active &&
          !isWifiExportSession) {
        unawaited(_maybeStartAutoRealtime(reason: 'device_info_recording'));
      }
    }

    // Binding & Auth — Feishu BindingMessageDispatch + firmware 03.56+ auth:
    //  0x03 = account email ACK
    //  0x87 = bind/unbind command result (successFlag low nibble of status)
    //  0x88 = device confirm after bind (may contain pubkey + ECDH shared secret)
    //  0x8B = session auth result (00=ok, FF=bad key/ts, FE=err, FD=no key)
    if (p.cmdType == RxCmd.bindType) {
      if (p.cmdId == RxCmd.authResultId) {
        final code = p.payload.isNotEmpty ? (p.payload[0] & 0xFF) : null;
        logs = [
          'AUTH RX 0B/8B code=${code == null ? "empty" : "0x${code.toRadixString(16).padLeft(2, '0').toUpperCase()}"}',
          ...logs,
        ].take(80).toList();
        if (!(_authCompleter?.isCompleted ?? true)) {
          _authCompleter!.complete(code);
        }
      } else if (p.cmdId == RxCmd.bindResultId) {
        final ok = p.isSuccess;
        if (_pendingBindRequest == false) {
          // Unbind ACK
          if (ok) {
            bound = false;
            statusMessage = 'Unbound (scan to reconnect)';
            unawaited(_persistDevice());
            // Match Feishu: drop link after successful unbind.
            unawaited(
              Future<void>.delayed(
                const Duration(milliseconds: 400),
                () => disconnect(),
              ),
            );
          } else {
            statusMessage = 'Unbind failed';
            errorMessage = 'Unbind failed. Reconnect and retry.';
          }
        } else {
          // Bind ACK (or unknown — treat as bind)
          if (ok) {
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            unawaited(_persistDevice());
            statusMessage = 'Binding…';
            if (_bindKeyCompleter == null) {
              _schedulePostBindFileRefresh();
            }
          } else {
            statusMessage = 'Binding failed';
            errorMessage = _bindKeyCompleter != null
                ? 'Device rejected key binding (if bound to the official app, unbind there first, or import the binding key instead).'
                : 'Binding failed. Reconnect and retry.';
            _crypto.clearBindSession();
            if (!(_bindKeyCompleter?.isCompleted ?? true)) {
              _bindKeyCompleter!.complete(false);
            }
          }
        }
      } else if (p.cmdId == RxCmd.bindConfirmId) {
        final confirm = BindConfirmPayload.parse(p.payload);
        if (confirm != null) {
          final result = _crypto.completeBindSession(confirm);
          if (result != null) {
            logs = [
              'BIND RX 0B/88 key derived verified=${result.verified}',
              ...logs,
            ].take(80).toList();
            final creds = DeviceAuthCredentials(
              accountId: result.accountId,
              bindingKeyHex: DeviceCrypto.toHex(result.bindingKey),
              email: _pendingBindEmail,
            );
            authCredentials = creds;
            if (_persistAuth) {
              unawaited(DeviceStore.saveAuth(creds));
            }
            bound = true;
            if (activeDevice != null) lastKnownDevice = activeDevice;
            unawaited(_persistDevice());
            if (!(_bindKeyCompleter?.isCompleted ?? true)) {
              _bindKeyCompleter!.complete(true);
            }
          } else if (!(_bindKeyCompleter?.isCompleted ?? true)) {
            _bindKeyCompleter!.complete(false);
          }
        } else if (p.isSuccess) {
          bound = true;
          if (activeDevice != null) lastKnownDevice = activeDevice;
          unawaited(_persistDevice());
          statusMessage = 'Bound';
          _schedulePostBindFileRefresh();
        } else {
          statusMessage = 'Binding confirmation failed';
          errorMessage = 'Binding failed. Reconnect and retry.';
          if (!(_bindKeyCompleter?.isCompleted ?? true)) {
            _bindKeyCompleter!.complete(false);
          }
        }
      }
    }

    // Encrypt handshake RX (type 0x2E id 0x01)
    if (p.cmdType == RxCmd.encryptType && p.cmdId == RxCmd.encryptHandshakeId) {
      _onEncryptResponse(p);
    }

    notifyListeners();
  }

  void _onEncryptResponse(DecodedPacket p) {
    // Feishu EncryptMessageDispatch: need full frame ≥ 106
    // device pubkey @9 (65B), shared @74 (32B)
    final raw = p.raw;
    logs = [
      'ENCRYPT RX ok=${p.isSuccess} len=${raw.length}',
      ...logs,
    ].take(80).toList();
    if (raw.length < 106) {
      if (!(_encryptCompleter?.isCompleted ?? true)) {
        _encryptCompleter!.complete(false);
      }
      return;
    }
    final devPub = Uint8List.fromList(raw.sublist(9, 74));
    final devShared = Uint8List.fromList(raw.sublist(74, 106));
    final ok = _crypto.completeHandshake(
      devicePublicKey: devPub,
      deviceSharedKey: devShared,
    );
    encryptReady = ok;
    if (!(_encryptCompleter?.isCompleted ?? true)) {
      _encryptCompleter!.complete(ok);
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) {
      super.notifyListeners();
      _mossJobs.wake();
    }
  }

    void _observeLifecycle() {
    try {
      WidgetsBinding.instance.addObserver(this);
    } catch (_) {
      // No binding in some non-widget tests; lifecycle observation is skipped.
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        // Persist the live transcript state before the app is backgrounded.
        if (_currentRecording != null) _snapshotLiveText();
        unawaited(_persistTranscripts());
        break;
      case AppLifecycleState.resumed:
        // Re-check BLE and refresh the device list on returning to foreground.
        if (bound && !connected && lastKnownDevice != null) {
          unawaited(startScan());
        } else if (connected) {
          unawaited(refreshDeviceFiles());
        }
        break;
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    try {
      WidgetsBinding.instance.removeObserver(this);
    } catch (_) {}
    _completeFileRefresh();
    _fileJobRevision++;
    _capabilityRevision++;
    _sttLifecycleRevision++;
    _postBindFileRefreshTimer?.cancel();
    _fileListPageTimeout?.cancel();
    _currentFileTimer?.cancel();
    _recordingShortcutTimer?.cancel();
    _scanTimeoutTimer?.cancel();
    _boundReconnectTimer?.cancel();
    _liveFlushTimer?.cancel();
    _stopBatteryPoll();
    for (final s in _subs) {
      s.cancel();
    }
    unawaited(_sttStreamSub?.cancel());
    unawaited(_sttStream?.dispose());
    _opusPcm.dispose();
    unawaited(_player.dispose());
    unawaited(_realtime.dispose());
    _sonioxStt.dispose();
    _whisperStt.dispose();
    offlineModels?.dispose();
    actionInbox.dispose();
    recordingNames.dispose();
    _summaryService.dispose();
    _chatService.dispose();
    _mossJobs.dispose();
    unawaited(_appleSpeech.dispose());
    _wifi.dispose();
    _ble.dispose();
    super.dispose();
  }
}

class _SpeechConfiguration {
  const _SpeechConfiguration({
    required this.provider,
    required this.sourceLanguage,
    required this.targetLanguage,
    required this.ownerLanguage,
    required this.guestLanguage,
    required this.mode,
    required this.enabled,
    required this.appleReady,
    required this.appleTranslationReady,
    this.sonioxKey,
    this.mossKey,
    this.whisperKey,
    this.whisperHost = WhisperHost.groq,
    this.offlineFiles,
  });
  final SttProvider provider;
  final String sourceLanguage;
  final String targetLanguage;
  final String ownerLanguage;
  final String guestLanguage;
  final SttDisplayMode mode;
  final bool enabled;
  final bool appleReady;
  final bool appleTranslationReady;
  final String? sonioxKey;
  final String? mossKey;
  final String? whisperKey;
  final WhisperHost whisperHost;
  final OfflineModelFiles? offlineFiles;

  _SpeechConfiguration withSourceLanguage(String source) =>
      _SpeechConfiguration(
        provider: provider,
        sourceLanguage: source,
        targetLanguage: targetLanguage,
        ownerLanguage: ownerLanguage,
        guestLanguage: guestLanguage,
        mode: mode,
        enabled: enabled,
        appleReady: appleReady,
        appleTranslationReady: appleTranslationReady,
        sonioxKey: sonioxKey,
        mossKey: mossKey,
        whisperKey: whisperKey,
        whisperHost: whisperHost,
        offlineFiles: offlineFiles,
      );

  _SpeechConfiguration withMode(SttDisplayMode newMode) =>
      _SpeechConfiguration(
        provider: provider,
        sourceLanguage: sourceLanguage,
        targetLanguage: targetLanguage,
        ownerLanguage: ownerLanguage,
        guestLanguage: guestLanguage,
        mode: newMode,
        enabled: enabled,
        appleReady: appleReady,
        appleTranslationReady: appleTranslationReady,
        sonioxKey: sonioxKey,
        mossKey: mossKey,
        whisperKey: whisperKey,
        whisperHost: whisperHost,
        offlineFiles: offlineFiles,
      );
}

class _RecordingSession {
  _RecordingSession(this.id, this.configuration);
  final String id;
  _SpeechConfiguration configuration;
  int? fileId;
  String? path;
  String text = '';
  RecordingTranslation? translation;
  String? error;
  bool ended = false;
  bool active = true;
  bool paused = false;
  bool finalizing = false;
}
