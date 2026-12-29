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

## Get the app (Android)

**[⬇ Download the app](https://github.com/alpherotanlianto-hue/soundcore-manager/releases/latest/download/soundcore-manager.apk)** (about 90 MB)

You need an Android phone (Android 7 or later) and a soundcore Work (D3200) recorder. You don't need a GitHub account or a computer.

**Want transcripts without the internet?** There is a second version, **soundcore Offline**, on the [releases page](https://github.com/alpherotanlianto-hue/soundcore-manager/releases). It is being tested. It does everything the normal app does and can also turn speech into text on the phone itself: free, private and without a key. You download the speech model once in the app (376 MB, or 161 MB for a simpler one).

| | Online services (both versions) | On the phone (offline version) |
|---|---|---|
| Speed | Minutes | About as long as the recording |
| Accuracy | Best | Good for clear speech, weaker with noise |
| Speaker names, text while recording | Yes, with Soniox | No |
| Audio leaves the phone | Yes | No |

You can install both. They are separate apps, so each keeps its own recordings and settings, and only one can be connected to the recorder at a time.

### 1. Install it

1. Open this page on your phone and tap the download link above.
2. Open the downloaded file, `soundcore-manager.apk`.
3. If Android says your browser is not allowed to install apps, tap **Settings**, turn on **Allow from this source**, then go back.
4. Tap **Install**. Android may warn you because the app does not come from the Play Store. Only continue if you downloaded it from this page.
5. Open **soundcore work AI**, which is the app's name on your phone.

### 2. Connect your recorder

1. Turn on Bluetooth and keep the recorder close to the phone.
2. In the app, tap **Scan** and choose your soundcore Work.
3. Allow the permissions Android asks for. The app needs them to find the recorder.

If the recorder does not appear, close the official app first, because it may be holding the connection.

### 3. Turn on transcripts and AI

Playing and downloading recordings works right away. Transcripts and AI answers come from online services, and you connect them with a key: a long password that you copy from their website once.

1. Open **Settings** in the app.
2. Under **Speech service**, choose who turns speech into text. **Soniox** shows text live and tells speakers apart.
3. Under **AI service**, choose who writes summaries and answers questions. **Gemini** has free models, so it is an easy one to start with.
4. For each service, tap **Get a key**, sign in on the website, create a key and copy it.
5. Go back to the app, paste the key and tap **Save**.

Keep your keys private. Some services charge for use, so check their prices first. A ChatGPT or Claude subscription does not include a key. On Gemini's free plan, Google may use your text to improve its products.

### 4. Use it

- **Record**: start from the recorder, or tap **Start** in the **Device** tab.
- **Get older recordings**: on **Home**, open **Device** and download the ones you want.
- **Read and ask**: tap a recording to play it, read the transcript, see the summary or ask questions.
- **To-dos**: tasks and dates found in your recordings are in the **To-do** tab.

Ask people before you record them.

### Update or remove

To update, download the app again from this page and install it over the old one. Your recordings stay. **Uninstalling the app can delete the recordings and transcripts stored in it**, so export the ones you want to keep first.

Something not working? [Report a problem](https://github.com/alpherotanlianto-hue/soundcore-manager/issues) (this needs a free GitHub account).

## Features

- **Record and sync**: control the recorder and transfer its recordings over Bluetooth or Wi-Fi.
- **Transcripts that follow along**: speakers are separated, and the text scrolls and highlights word by word during playback.
- **AI summaries and chat**: ask questions about a recording, with Claude, OpenAI, Gemini or DeepSeek. Chats are saved.
- **To-do inbox**: tasks and dates found in recordings can be added to your calendar or sent to another AI app.
- **Automatic names**: recordings are named after the calendar event at that time, or their topic.
- **Export**: MP3, Excel or the original audio.
- **Modern design**: light and dark mode, adjustable text size, playback controls in the notification.

## For developers

You need [Flutter](https://docs.flutter.dev/get-started/install).

```bash
flutter pub get
flutter run          # run on a connected device
flutter build apk    # build for Android
flutter test         # run the tests

# The version with offline transcription, installed as a separate app
flutter build apk --target-platform android-arm64 --dart-define=OFFLINE_SPEECH=true
```

On a Mac, `scripts/` has helpers for macOS and iOS builds.

## Supported services

Transcription and AI features use your own API keys, entered in **Settings**:

| Feature | Service |
|---|---|
| Transcription | Soniox, Whisper (run by Groq or OpenAI), MOSS, Whisper on the phone (offline version), or Apple on-device speech (iOS 26 or later) |
| Summaries, chat, to-dos, names | Claude, OpenAI, Gemini or DeepSeek |

Audio or text is sent to the service you choose when you use these features.

## Known limits

- Offline transcription has been tried on one phone (Snapdragon 7s Gen 2, 8 GB of memory). Phones with less memory may not manage it.
- OpenAI and Whisper through Groq or OpenAI have only been covered by automated tests so far, not used with a real account.
- This version is tested on an Android phone. The iOS and macOS versions have not been tested with the latest changes.
- Key binding for recorder firmware `03.56` and later has only been covered by unit tests, not confirmed on a device.

## Technical notes

The recorder's Bluetooth protocol is described in [`PROTOCOL.md`](PROTOCOL.md) (in Chinese).

## License

[MIT](LICENSE). Includes code from [Soundcore](https://github.com/tacshi/Soundcore) by Rocky Shi, also under the MIT License.

The app includes [FFmpeg](https://ffmpeg.org) through [ffmpeg_kit_flutter_new_audio](https://pub.dev/packages/ffmpeg_kit_flutter_new_audio), under the LGPL 3.0. Offline transcription uses [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Apache 2.0) with OpenAI's [Whisper](https://github.com/openai/whisper) models and [Silero VAD](https://github.com/snakers4/silero-vad) (both MIT).
