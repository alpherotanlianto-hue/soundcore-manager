enum SttProvider {
  apple('Apple On-device'),
  soniox('Soniox'),
  whisper('Whisper'),

  /// Whisper on this device. Only in the offline version of the app.
  offline('Whisper Offline'),
  moss('MOSS Pro');

  const SttProvider(this.label);
  final String label;

  /// Whether text appears while recording. The others transcribe the finished
  /// recording.
  bool get isLive => this == apple || this == soniox;

  static SttProvider? parse(Object? value) {
    for (final provider in values) {
      if (provider.name == value) return provider;
    }
    return null;
  }
}

SttProvider initialSpeechProvider({
  required SttProvider? saved,
  required bool appleSupported,
  required bool sonioxConfigured,
}) =>
    saved ??
    (appleSupported && !sonioxConfigured
        ? SttProvider.apple
        : SttProvider.soniox);
