# Soundcore Manager

An Android, iOS and macOS app for the **soundcore Work (D3200)** voice recorder. It connects to the recorder directly over Bluetooth and turns recordings into transcripts, summaries, answers and to-dos.

This is an unofficial app. It is not made or endorsed by Anker or soundcore.

<p>
  <img src="docs/screenshots/transcript.png" width="24%" alt="Transcript following playback, with the spoken word coloured">
  <img src="docs/screenshots/summary.png" width="24%" alt="AI summary">
  <img src="docs/screenshots/chat.png" width="24%" alt="Chat about a recording">
  <img src="docs/screenshots/todo.png" width="24%" alt="To-dos found in recordings">
</p>

<sub>Shown with an invented recording.</sub>

## Features

- **Record and sync**: control the recorder and transfer its recordings over Bluetooth or Wi-Fi.
- **Transcripts that follow along**: speakers are separated, and the text scrolls and highlights word by word during playback.
- **AI summaries and chat**: ask questions about a recording, with Claude, OpenAI, Gemini or DeepSeek. Chats are saved.
- **To-do inbox**: tasks and dates found in recordings can be added to your calendar or sent to another AI app.
- **Automatic names**: recordings are named after the calendar event at that time, or their topic.
- **Export**: MP3, Excel or the original audio.
- **Modern design**: light and dark mode, adjustable text size, playback controls in the notification.

## Set up

You need [Flutter](https://docs.flutter.dev/get-started/install).

```bash
flutter pub get
flutter run          # run on a connected device
flutter build apk    # build for Android
flutter test         # run the tests
```

On a Mac, `scripts/` has helpers for macOS and iOS builds.

Transcription and AI features use your own API keys, entered in **Settings**:

| Feature | Service |
|---|---|
| Transcription | Soniox, Whisper (run by Groq or OpenAI), MOSS, or Apple on-device speech (iOS 26 or later) |
| Summaries, chat, to-dos, names | Claude, OpenAI, Gemini or DeepSeek |

Audio or text is sent to the service you choose when you use these features.

## Known limits

- This version is tested on an Android phone. The iOS and macOS versions have not been tested with the latest changes.
- Key binding for recorder firmware `03.56` and later has only been covered by unit tests, not confirmed on a device.

## Technical notes

The recorder's Bluetooth protocol is described in [`PROTOCOL.md`](PROTOCOL.md) (in Chinese).

## License

[MIT](LICENSE). Includes code from [Soundcore](https://github.com/tacshi/Soundcore) by Rocky Shi, also under the MIT License.
