<p align="center">
  <img src="docs/images/icon.png" width="128" height="128" alt="Skydive Voice app icon">
</p>

<h1 align="center">Skydive Voice</h1>

<p align="center">
  <b>Hear ChatGPT Skydive's answers out loud on your Mac.</b><br>
  A natural voice that runs locally. Free, private and open source.
</p>

<p align="center">
  <a href="https://github.com/moekoelueker/skydive-voice/releases/latest"><img src="https://img.shields.io/github/v/release/moekoelueker/skydive-voice?label=release&color=075e57" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS%2026%2B-Apple%20silicon-1f2328?logo=apple&logoColor=white" alt="macOS 26 or later on Apple silicon">
  <img src="https://img.shields.io/badge/notarized-by%20Apple-1f2328" alt="Notarized by Apple">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-075e57" alt="MIT license"></a>
</p>

<p align="center">
  <a href="https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/images/download-dark.png">
      <img src="docs/images/download-light.png" width="284" alt="Download Skydive Voice for Mac">
    </picture>
  </a>
</p>

<p align="center">
  <sub>The button opens moelueker.com, where you can also hear the voice. Or grab <a href="https://github.com/moekoelueker/skydive-voice/releases/latest/download/Skydive-Voice.dmg">Skydive-Voice.dmg</a> straight from the <a href="https://github.com/moekoelueker/skydive-voice/releases/latest">latest release</a>. It's the same notarized file.</sub>
</p>

<p align="center">
  <a href="https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice">Website</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#download-and-install">Install</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="#support-the-project">Star and support</a>
</p>

<br>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/playback-dark.gif">
    <img src="docs/images/playback-light.gif" width="600" alt="The Skydive Voice playback pill reading an answer: the progress bar fills, the pointer pauses and resumes playback, then clicks Faster once to go from 1.25x to 1.35x">
  </picture>
</p>

<p align="center">
  <sub>Pause, skip back or change the speed while you listen. <a href="https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice">Hear the voice</a> on the website.</sub>
</p>

---

When Skydive shows an answer you asked for, Skydive Voice reads it aloud with Kokoro. It lives in the menu bar, turns on by itself when you open Skydive and keeps a private history of answers.

- **Marked answers only.** It speaks only the answers Skydive marks for it, nothing else on your screen.
- **Runs on your Mac.** The Kokoro voice runs locally. Skydive Voice uploads nothing and needs no account.
- **On by itself.** It turns on when Skydive opens, speaks only on outputs you approved and pauses during calls.
- **A playback pill.** The answer's text with pause, skip back and forward, and speed from 0.75× to 3×.
- **Private History.** Every marked answer, grouped by session, searchable and replayable, kept on your Mac.
- **Updates itself.** Developer ID signed, notarized by Apple, and every update is checked against a key built into the app.

## How it works

```mermaid
%%{init: {"theme": "base", "themeVariables": {"primaryColor": "#075e57", "primaryTextColor": "#ffffff", "primaryBorderColor": "#075e57", "lineColor": "#6b8a87", "fontSize": "14px"}}}%%
flowchart LR
    A["You ask Skydive<br/>a question"] --> B["Skydive marks its answer<br/>Voice reply: … End reply."]
    B --> C["Skydive Voice reads<br/>only Skydive's overlay"]
    C --> D["Kokoro speaks it<br/>on your Mac"]
```

Skydive Voice reads answers Skydive marks with "Voice reply: … End reply." in its overlay. You add one short instruction to Skydive once, and from then on only those marked answers are spoken.

## Download and install

You need a Mac with Apple silicon and macOS 26 or later, the ChatGPT app for Mac with Skydive, about 95 MB for the voice (downloaded once), and headphones, so Skydive doesn't hear its own answers.

1. **Download.** On your Mac, open [moelueker.com/tools/skydive-voice](https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice) and click **Download for Mac**. Your browser saves **Skydive-Voice.dmg** to Downloads. The [latest release](https://github.com/moekoelueker/skydive-voice/releases/latest) on GitHub has the same file.
2. **Install.** Open the DMG and drag Skydive Voice to Applications.

   <p align="center">
     <img src="docs/images/install.png" width="600" alt="The Skydive Voice disk image window: drag the app to the Applications folder, then open it from Applications">
   </p>

3. **Open it from Applications.** The first time, macOS asks whether to open an app downloaded from the internet. Click **Open**. The Setup Guide then walks you through the rest: the voice download, Screen Recording, one instruction for Skydive, a voice test and a first answer.

   <p align="center">
     <picture>
       <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-dark.png">
       <img src="docs/images/setup-light.png" width="520" alt="Setup Guide step 3: copy the instruction and paste it into ChatGPT Settings > Skydive > Custom instructions">
     </picture>
   </p>

<details>
<summary><b>What each setup step does</b></summary>
<br>

- **Voice.** Downloads the Kokoro voice files from Hugging Face ([FluidInference/kokoro-82m-coreml](https://huggingface.co/FluidInference/kokoro-82m-coreml), Apache-2.0, pinned revision `006395f`). Every file is checked against a fixed SHA-256 before it is used. If you already have the same files, choose **Use files you already have…**.
- **Screen Recording.** macOS asks for this because Skydive shows answers in overlay windows. Skydive Voice reads only Skydive's overlay windows, never the rest of your screen, and saves or uploads no images. The step checks by itself and moves on once access is on. macOS may ask you to quit and reopen; the guide continues where it stopped. If System Settings shows the switch on but access still fails after reopening, the switch most likely belongs to an older copy, and the step offers a one-click reset for Skydive Voice only.
- **Instruction.** Copy the instruction and paste it at the end of ChatGPT Settings > Skydive > Custom instructions (not the general custom instructions). It syncs to Skydive on your other Macs.
- **Test** the voice, then **Try it**: ask Skydive "What is two plus two?". The step shows **Answer seen** once the marked answer is on screen and **Voice confirmed** once you hear it on your output (or click **I heard it** if the app couldn't tell). If Skydive answers without the marker, the step says so within a few seconds and offers **Copy instruction**; a ChatGPT update can reset Skydive's custom instructions.
- **Done.** Four choices: save history, open at login, speak automatically when Skydive opens, and install updates automatically. All four are on by default and can be changed in Settings > General.

**Finish later** closes the guide and keeps setup unfinished; **Finish Setup…** in the menu continues where you stopped. **Skip this step** moves on to the next step.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/setup-done-dark.png">
    <img src="docs/images/setup-done-light.png" width="420" alt="The Setup Guide's last step: Save history, Open at login, Speak automatically when Skydive opens and Install updates automatically, all on">
  </picture>
</p>

Nothing starts by itself until setup is done, and a copy opened from the disk image only offers to move itself to Applications. Reopen the guide any time from the menu bar icon.

</details>

## Using it

Open Skydive as usual. Skydive Voice watches quietly and turns on automatic replies when Skydive's overlay appears. New marked answers are spoken; answers already on screen are saved but never spoken. If you turned that off in Settings > General, choose **Start automatic replies…** in the menu instead.

While speaking, a small playback pill shows the answer with pause, skip back and forward (3, 5, 10 or 15 seconds), speed (0.75× to 3×) and stop. Settings has the speed, the pill's position, keyboard shortcuts (Control + Option + period stops speech by default) and Light, Dark or System appearance.

<p align="center">
  <img src="docs/images/settings.png" width="480" alt="Settings > Playback: speaking speed, skip interval, the playback pill and its position, two approved outputs, and a question asking whether to speak on MacBook Pro Speakers">
</p>

<details>
<summary><b>Outputs, calls and other pauses</b></summary>
<br>

- **Outputs.** Automatic speech plays only on outputs you approved. The first time on a new output, click **Speak here** in the menu or in Settings. Built-in and display speakers remind you that people nearby will hear answers, and so does any Bluetooth or USB output, because the app can't tell headphones from a speaker there. Only wired headphones are approved by the Setup Guide's voice test alone. Switching to an output you haven't approved pauses automatic speech, and switching back resumes it. Settings > Playback lists approved outputs, each with Remove.
- **Calls.** Automatic speech pauses only during calls: while FaceTime, Phone, Zoom, Microsoft Teams, Webex, Slack, Discord, WhatsApp, Telegram, Signal, Messenger, Tuple, Around or a browser (for web calls such as Google Meet) uses the microphone. Answers are kept for replay. Skydive's own listening, Siri and Dictation, recorders and streaming tools such as OBS, and dictation apps never pause it. **Allow anyway for this session** lifts the pause for that one call. **Always allow while &lt;app&gt; uses the mic** stores that call app; Settings > General lists allowed apps with Remove, and **Pause during calls** turns the check off.
- **Other pauses.** After three automatic replies within a minute, the next one pauses automatic speech, in case Skydive is hearing itself. Locking the Mac, sleep and the screensaver turn monitoring off; after unlock it comes back for the same Skydive session. If you turn automatic replies off yourself, they stay off until Skydive quits and opens again.
- **Manual mode.** **Start in manual mode** collects marked answers silently. **Replay last answer** and **Recent answers** in the menu play them.

</details>

## History

**History…** in the menu opens every recognized marked answer, grouped into Skydive sessions (one Skydive run, or a new session after 30 minutes without answers). Each entry has its time, whether it was spoken, an optional topic and a question you can add. Search covers answers, questions and titles, and **Replay** works without Skydive running.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/history-dark.png">
    <img src="docs/images/history-light.png" width="100%" alt="The History window: sessions grouped by day on the left; answers with their time, spoken state, question, Replay, Copy and Delete on the right">
  </picture>
</p>

History is on by default and starts once setup is finished (the Setup Guide's last step shows the choice), so nothing is saved if you skip setup. Turn off **Save history** in Settings > General to stop saving; what is already saved stays until you clear it. **Keep history** removes answers older than 30 or 7 days, and **Clear all history…** deletes the database and starts fresh.

The optional topic instruction (Settings > Setup > Optional topic labels) asks Skydive for a short `Topic:` line above each answer. History uses it as the title, and it is never read aloud.

## Privacy

- Captures pixels only from verified Skydive overlay windows, never a full screen. While Skydive is hidden it only checks the window list. No image is saved or sent anywhere.
- The voice runs on your Mac. No speech service, no account, no API key, no analytics.
- Answer text is saved only in History, on this Mac (`~/Library/Application Support/Skydive Voice/History`, readable only by you and skipped by Time Machine). No audio is saved.
- No microphone access. To pause during calls, it checks which apps are using the microphone, never what they hear.
- Network use: the one-time voice download from Hugging Face, and update checks against this repository's GitHub releases.
- Skydive itself still handles your microphone and screen as OpenAI describes in [Using Skydive on your Mac](https://help.openai.com/en/articles/20001745-using-skydive-on-your-mac).

## Updates

Skydive Voice updates itself with [Sparkle](https://sparkle-project.org). Once a day it checks this repository's releases. A new version downloads in the background and installs when you're not using Skydive and nothing is playing. Then Skydive Voice restarts in a few seconds.

- When an update is ready, the menu shows **Update to** the new version, the menu bar icon gets a small dot, and the button at the bottom of Settings turns teal. Click any of them to install it. If an answer is playing, a call is on or Skydive's panel is open, it waits until that ends and says so.
- Two switches in Settings > General > Updates: **Check for updates daily** and **Install updates automatically**. With automatic install off, Skydive Voice only tells you about an update, and you decide when to install it.
- Quitting Skydive Voice also installs an update that is ready.
- Your settings, History, approved outputs, voice files, Open at login and the Screen Recording permission stay as they are. Only the app itself is replaced.
- If an update can't be downloaded or installed, nothing changes and your version keeps working. Skydive Voice tries again later.
- Updates are Developer ID signed and notarized by Apple, and every update and the update feed carry an EdDSA signature the app checks against the key built into it. An update that fails that check is never installed.

Choose **Check for Updates** at the bottom of Settings, or **Check for Updates…** in the menu, any time.

Want an email when a new version ships, for example after a Skydive update breaks something? Sign up for [update alerts](https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice#update-alerts). No other emails. You can also watch this repository's releases.

## Not hearing replies?

Choose **Not hearing replies?** in the menu. It checks Screen Recording, Skydive, its overlay, the voice files and the voice, and **Copy diagnostics** puts versions and on or off states on the clipboard (never answers, paths or names) for a [bug report](https://github.com/moekoelueker/skydive-voice/issues/new?template=bug.yml).

## Limits

- Tested on one Mac with one Skydive version. Support is best effort; please include Copy diagnostics in bug reports.
- Skydive updates can break it. When Skydive's overlay changes, replies can stop until Skydive Voice catches up; see [known Skydive versions](docs/known-skydive-versions.md).
- English voice only (Kokoro's af_heart).
- Skydive Voice cannot see your question, only the marked answer on screen. Text recognition can misread words, and faint, overlapping or very short notes can be missed. Don't rely on it to approve actions.

## Uninstall

<details>
<summary><b>Remove Skydive Voice and everything it kept</b></summary>
<br>

1. In **Not hearing replies?**, choose **Remove Skydive Voice data…**. This deletes the voice files, history and the app's settings and turns off Open at login.
2. Remove the Skydive Voice paragraph from ChatGPT Settings > Skydive > Custom instructions.
3. Reset Screen Recording in Terminal with `tccutil reset ScreenCapture com.zenalabs.SkydiveVoice`, then drag Skydive Voice to the Trash.
4. If you skipped step 1 (or the app is already gone), remove what it kept by hand: delete `~/Library/Application Support/Skydive Voice` and run `defaults delete com.zenalabs.SkydiveVoice`.

</details>

## Build from source

<details>
<summary><b>Build, test and release</b></summary>
<br>

Apple silicon, macOS 26 SDK, Swift 6.2 (Xcode 26.2 or later) and an Apple Development signing identity.

```sh
./build.sh build        # .build/Skydive Voice.app, signed with your Apple Development identity
./build.sh test         # builds, then runs the checks in Tests/ (no audio is played)
./build.sh snapshots    # renders Settings, History, the Setup Guide and Help to .build/snapshots
./build.sh bench --extended
```

`./build.sh` downloads Sparkle 2.9.6 (checksum pinned) and builds the voice worker in `Worker/` with SwiftPM on [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.15.6, pinned by commit. The app itself is compiled from `Sources/*.swift`. `scripts/check-bundle.sh` runs on every build and fails if anything unexpected is inside the app, including any espeak-derived file. Set `APP_OUTPUT` to stage a build somewhere else while a copy is running. `bench`, `cold` and `offline` need real voice files: set `SKYDIVE_VOICE_MODELS` to a folder holding them, or run `.build/check download <new folder>` first (the folder must not exist yet) and point `SKYDIVE_VOICE_MODELS` at `<new folder>/Models`. Tests never read or write the app's own folder in Application Support. The worker protocol is described in [docs/PROTOCOL.md](docs/PROTOCOL.md).

The pictures in this README come from the app's own views: run `./build.sh snapshots`, then `scripts/readme-media/render.sh` (needs ffmpeg).

Releases: `scripts/release.sh VERSION` builds, signs with Developer ID, notarizes, staples and writes the disk images and the signed appcast to `dist/VERSION` (`--prepare-only` stops before notarization; a later full run replaces that output, and a notarized release is never deleted by the script). It needs release notes in `docs/release-notes/VERSION.txt`, a build number above the live feed's, and a notarytool keychain profile (an App Store Connect API key or an app-specific password; the script prints both commands when the profile is missing). `scripts/rehearse-update.sh` rehearses every update path on localhost under a separate bundle identifier with a throwaway signing key (from the live 1.0.0 for each first-run update choice, from 1.0.0 straight to the newest build, a wrong update or feed signature, an automatic install held while a window is open, a remembered critical update, a click, a read-only folder, a folder made read-only after staging (a click waits, then installs once it is writable), and an install on quit), and requires preferences, History, voice files and an enabled login item to be kept, and `scripts/verify-release.sh VERSION` checks a published release.

Publishing an update: `scripts/publish-update.sh VERSION` does the whole release in one run. It reads its settings from `internal/publish.env` (copy `scripts/publish.env.example`) and refuses to start without the Sparkle key backup, which it only checks for size and never opens. Then it runs the tests and the update rehearsal, builds and notarizes with `release.sh`, and commits the source to a clone of this repository as one snapshot with the same tree as the source commit, a noreply author and no private text. It pushes the commit and the tag together, uploads both disk images to a draft release, adds the signed feed last, checks every file by size and SHA-256, publishes and runs `verify-release.sh`. `--dry-run` changes nothing on GitHub and prints what it would do. `--resume` continues after an interruption. `--critical` marks the update critical. If something fails after publishing, it prints how to roll back. `scripts/test-publish.sh` (part of `./build.sh test`) runs it against stand-ins for GitHub.

</details>

## Support the project

Skydive Voice is free, and it stays free. If it saves you time:

- **Star this repository.** It helps other Skydive users find it.
- **[Buy me a coffee](https://buymeacoffee.com/moelueker).** It helps me keep the app working when Skydive changes.
- **Report what breaks.** A [bug report](https://github.com/moekoelueker/skydive-voice/issues/new?template=bug.yml) with Copy diagnostics, or a note in the [Skydive versions issue](https://github.com/moekoelueker/skydive-voice/issues/1), helps everyone.

<p align="center">
  <a href="https://buymeacoffee.com/moelueker"><img src="https://img.shields.io/badge/Buy%20me%20a%20coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black" alt="Buy me a coffee"></a>
</p>

## License

Skydive Voice is MIT licensed; see [LICENSE](LICENSE). It bundles Sparkle (MIT) and FluidAudio (Apache-2.0) with their dependencies, and downloads the Kokoro-82M Core ML voice (Apache-2.0); see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md). No espeak-ng code or data is used or shipped.

Made by [Moe Lueker](https://moelueker.com/tools/skydive-voice?utm_source=github&utm_medium=readme&utm_campaign=skydive-voice). Not affiliated with OpenAI. ChatGPT and Skydive are trademarks of OpenAI.
