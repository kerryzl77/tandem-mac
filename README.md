# Tandem for Mac

**Control your Mac by voice. Tandem talks back.**

> “Type ‘Dinner at six’ in TextEdit.”\
> “Make it seven and read it back.”

You see *Dinner at seven* in the document and hear Tandem read it aloud.

Tandem is an open-source app that can see your screen, click and type for you. Ask it to watch for a reply in one window while it takes notes in another.

[Get started](#get-started) · [Controls](#stay-in-control) · [Privacy](#privacy)

## Get started

You’ll need an Apple silicon Mac and Apple’s Command Line Tools with Swift 6.2 or later. If you’re missing the tools, run `xcode-select --install` in Terminal and follow the prompts.

Use an [OpenAI API key](https://platform.openai.com/api-keys) with access to `gpt-live-1.2` and `gpt-6.1-terra`. For live sessions, OpenAI bills your account for API usage.

### 1. Build and open Tandem

To install Tandem for the first time, paste these commands into Terminal and press Return.

```sh
mkdir -p "$HOME/Developer" &&
cd "$HOME/Developer" &&
git clone https://github.com/kerryzl77/tandem-mac.git &&
cd tandem-mac &&
scripts/build-app.zsh release &&
open build/Tandem.app
```

On first launch, the **Welcome to Tandem** window opens. If only the bubble appears, right-click it and select **Welcome & API Key…**.

### 2. Allow access

Under **Mac permissions**, Welcome shows which permissions this copy has. It checks when you open it and when you return from Settings. Click **Open Settings** next to each one you need.

- **Microphone** lets you speak to Tandem. You can skip it if you prefer to type.
- **Screen Recording** lets Tandem see your main display.
- **Accessibility** lets Tandem click and type for you.

Screen Recording and Accessibility open directly in System Settings. Turn on Tandem, or use **+** to add the app you just built if it is missing. The first Microphone click can show a macOS permission prompt. After you choose Don’t Allow, the next click opens Settings. When screen capture first starts, macOS may separately ask whether Tandem can access the screen and audio directly.

<p><img src="docs/setup/tandem-switch.png" width="465" alt="The Tandem switch is on in macOS Screen and System Audio Recording."></p>

If prompted, reopen Tandem with `open ~/Developer/tandem-mac/build/Tandem.app` in Terminal. Each permission you enabled should say **Allowed**.

A rebuild can change the app’s signature. If a switch is on but Welcome still shows **Needs access** after relaunch, remove only Tandem from the affected Screen Recording or Accessibility list with **−**, add this build with **+**, then reopen it.

### 3. Add your OpenAI API key

Paste your key and click **Test key**. “Key accepted” means OpenAI recognizes the key. You’ll still need API credit and access to both models.

<p><img src="docs/setup/key.png" width="526" alt="The blank key field, Test key and Save key buttons, and Use for this session below."></p>

Choose one option, then click **Done**.

- **Use for this session** keeps the key in memory until you quit Tandem.
- **Save key** stores it in your Mac’s Keychain for future sessions.

### 4. Start a session

Close anything private on your main display. Open a blank TextEdit document there.

- **Speak.** Click the purple bubble <img src="docs/setup/bubble.png" width="22" alt="Tandem">. Wait for “Speak or type a request.” Try the [dinner example](#tandem-for-mac).
- **Type.** Right-click the bubble, turn off **Voice**, then click the bubble. You’ll get text replies only.

## Stay in control

Speak or type to change a request. Move the pointer or type in another app to take over. Tandem may resume on its own when you pause.

- Click the **microphone** to mute yourself. Screen sharing and spoken replies continue.
- Click the **square stop button** or press **Esc** twice within one second to end the session. If you leave it running, screen sharing continues and you may still be charged.

### When does Tandem ask for approval?

**A countdown means Tandem will send the message automatically.**

<p><img src="docs/setup/countdown.png" width="248" alt="Send to Robin with three seconds left. Tab to send, Esc cancels."></p>

Check the recipient and draft in the chat. The timer usually runs for five seconds and can last up to ten. Press **Tab** to send early or **Esc** to cancel. With the mic on, speech or a loud sound can cancel the send.

Tandem can skip the timer if you ask in writing and include the exact recipient and message.

**A Yes/No prompt means Tandem needs your approval.**

<p><img src="docs/setup/approval.png" width="364" alt="Tandem asks whether to click Delete in Notes. Yes and No expire after 15 seconds."></p>

For actions like deleting a note, click **Yes** to approve or **No** to decline. You can also type your answer and press Return. Voice and Tab can’t approve it. If you don’t answer within 15 seconds, Tandem skips the action.

## Privacy

- **API key.** A temporary key lasts until you quit Tandem. If you save it, it goes into your Mac’s Keychain.
- **Saved notes.** Right-click the bubble and open **Memory** to review or delete notes and task summaries. Tandem saves them on your Mac by default. You can turn this off in the same menu.
- **Session history.** Choose **Show Session Logs** to open the folder on your Mac. Each session has a JSONL file that can include transcripts, actions and copies of notes. Deleting notes leaves these files intact.

During a session, Tandem sends your main screen, requests and action results to OpenAI. It includes recent notes when memory is on and audio when the mic is on.

## For developers

Explore the [Swift source](Sources/TandemApp) or run `scripts/test-offline.zsh` to test it without an API key.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md)
