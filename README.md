# Tandem for Mac

**Work with your Mac, out loud.** Ask Tandem to check a flight, compare car rentals and put the numbers in a PDF. Change your mind halfway through. You can speak, type or take the keyboard yourself.

[![Watch the 57-second demo of Tandem checking a flight, catching a young driver fee and emailing a trip summary](docs/cover.png)](https://kerryzl77.github.io/tandem-mac/)

[Watch the demo](https://kerryzl77.github.io/tandem-mac/) · [Download MP4](https://raw.githubusercontent.com/kerryzl77/tandem-mac/main/docs/tandem.mp4) · [English captions](docs/tandem.vtt)

The rental quote is $166.61 for three days. There’s a catch. The driver is 24. At $22 a day, the fee adds $66. Watch Tandem check the policy, ask Claude Code for a one-page comparison and send it through Gmail after approval.

The film reenacts a supervised Mac session with AI-generated voices. We shortened the conversation, omitted an unsuccessful approval attempt and used “San Francisco Trip” for the filename and email subject. The prices are estimates from that session. Nothing was booked.

## Before you start

This is a **source preview for Apple silicon**. The build uses an ad hoc signature and has no Apple notarization or packaged installer. A person still needs to test a fresh installation.

- **Screen and audio.** Tandem sends screen video, snapshots, instructions and action results directly to OpenAI, even when you type. Microphone audio is sent when the mic is on. Close private windows on every display before starting. Testing a key contacts OpenAI. Live usage is billed to your API account.
- **Memory is on by default.** Tandem saves notes and task summaries in `~/Library/Application Support/Tandem/Memory/memory.json` and includes saved context in later sessions sent to OpenAI. Right-click the bubble and choose **Memory** to inspect, edit, remove or erase items. Uncheck **Remember Across Sessions** to turn memory off. A saved task needs a new instruction to resume.
- **Local logs.** Files in `~/Library/Logs/Tandem` can contain transcripts and action details. Use **Show Session Logs** to inspect them. Keep them private.

## Try it on your Mac

Use macOS 14 or later, Swift 6 and the macOS SDK. You can build and test offline without an API key. Live sessions require an OpenAI API key with access to `gpt-live-1.2`. Clone outside an iCloud-synced folder to avoid signing errors.

```sh
git clone https://github.com/kerryzl77/tandem-mac.git
cd tandem-mac
scripts/test-offline.zsh
scripts/build-app.zsh release
open build/Tandem.app
```

1. In Welcome, grant Screen Recording and Accessibility. Allow Microphone for voice. Reopen the app if macOS asks. A rebuild can require granting access again.
2. Paste your key in Welcome, click **Test key**, then **Use for this session** and **Done**. The temporary key clears when you quit. Keychain saving failed on the test Mac.
3. Open a blank TextEdit document. Click the bubble or press **Control–Space**. At **Listening**, say “Make a packing list for three nights in San Francisco.” You can type the request instead, including on a Mac without a microphone.
4. Add an item yourself. Then ask “What should I bring if it rains?” Tandem can recheck the document and continue from your edit.

## Stay in control

| Control | What happens |
| --- | --- |
| Move the pointer or type | Tandem yields. It can resume after you stop or ask what you want to do next. |
| **Mute** | Silences your microphone. Screen sharing and spoken replies continue. Turn off **Voice** while idle for a text session. |
| **Yes** or **No** | When Tandem detects a send, deletion or payment, audio pauses. Click or type your answer. **No** or a 60-second timeout blocks the action and keeps the session open. Trying again requires a new request and approval. |
| **Stop**, **×**, **Esc twice** within one second or **⌘⇧.** | Ends the session and stops sharing. **×** also hides the panel. Use a local control for an immediate stop. A spoken instruction can take time to register. |

Silence leaves a session open. Tandem can track several requests and watch for changes while you work. Check the screen after a reconnect or interruption. Tandem can misread a page, miss a sensitive action or report completion too early. Stay present and verify the target before approving.

## Inside the app

The Swift package includes [the interface](Sources/TandemApp), [session control](Sources/TandemSession), [memory](Sources/TandemMemory), [screen capture](Sources/TandemCapture), [live model transport](Sources/TandemLive) and [input execution](Sources/TandemInput). The WebRTC framework is bundled for offline builds. The release build excludes the evaluation runner. Development utilities can operate the real desktop and incur charges.

Tandem is an independent project with no affiliation with OpenAI.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
