# Tandem for Mac

**Ask by voice or text. Take the keyboard whenever you want.** Tandem works in your Mac apps alongside you. Move the mouse or type to take over. When you pause, Tandem checks the screen again and can continue from your edit.

[![Watch Tandem plan a trip, keep a keyboard edit and respond to a spoken change of plan](docs/cover.png)](https://kerryzl77.github.io/tandem-mac/)

[Watch the demo](https://kerryzl77.github.io/tandem-mac/) · [Download MP4](https://raw.githubusercontent.com/kerryzl77/tandem-mac/main/docs/tandem.mp4) · [Captions](docs/tandem.vtt)

## Try it on your Mac

This is a **source preview** for Apple silicon. The local build uses an ad hoc signature and has no Apple notarization. Fresh-install testing by a person is still pending. There is no packaged installer in this preview.

You’ll need macOS 14 or later, a Swift 6 toolchain with the macOS SDK, and an OpenAI API key with access to `gpt-live-1.2` for live sessions. Building and running the offline tests requires no API key.

```sh
git clone https://github.com/kerryzl77/tandem-mac.git
cd tandem-mac
swift build
swift test
scripts/build-app.zsh release
open build/Tandem.app
```

1. In Welcome, grant Microphone, Screen Recording and Accessibility for Tandem. Reopen the app if macOS asks. A rebuild can require granting access again.
2. Paste your key in Welcome, click **Test key**, then **Use for this session** and **Done**. The temporary key clears when you quit. Keychain saving failed on the test Mac.
3. Hide personal windows on every display. Open a blank TextEdit document. Click the purple bubble or press **Control–Space**. At **Listening**, try “Type a short packing list for New Orleans in this document.”
4. Add an item yourself while it types. Watch how it responds to your edit. To change plans, speak again or type in **Ask Tandem…**.

## Stay in control

| Control | What happens |
| --- | --- |
| Move the pointer or type | Tandem yields. It may resume after you stop, or ask what you want to do next. |
| **Stop**, **Esc twice** or **⌘⇧.** | Ends the session locally. Use these when timing matters. A spoken “stop” depends on the model, can lag and leaves the conversation open when recognized. |
| **Mute** | Pauses microphone input. Screen sharing and spoken replies continue. Closing the panel also leaves the session open. |
| Right-click the bubble and turn off **Voice** while idle | Start your next session in text mode. |
| **Yes** or **No** | When Tandem detects a send, deletion or payment, it asks for a click or typed confirmation. Declining ends the session. Detection can miss actions. Stay present and check the target. |

Tandem can misread the screen or follow instructions embedded in a page. Keep sensitive windows closed and supervise actions, especially on unfamiliar sites.

## Privacy and cost

During voice and text-only sessions, Tandem sends screen video, screen snapshots, requests and action results directly to OpenAI. It sends microphone audio when the mic is on. Testing a key also contacts OpenAI. API usage is billed to your account. Local logs in `~/Library/Logs/Tandem` can include transcripts and actions. Keep them private.

The demo combines real Mac sessions with AI-generated music and narration. The keyboard takeover was scripted. The voice scene feeds prerecorded AI speech to the live model and captures Tandem’s replies. It demonstrates a spoken follow-up. Physical microphone pickup is a separate check.

## Inside the app

The Swift package includes [the interface](Sources/TandemApp), [session control](Sources/TandemSession), [screen capture](Sources/TandemCapture), [live model transport](Sources/TandemLive) and [input execution](Sources/TandemInput). The WebRTC framework is bundled for offline builds. The release build excludes the evaluation runner. The development utilities can operate the real desktop and incur charges. Use `swift test` for offline checks.

Tandem is an independent project with no affiliation with OpenAI.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
