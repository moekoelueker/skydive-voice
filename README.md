# Skydive Voice

Skydive Voice gives ChatGPT's Skydive a spoken voice on your Mac. When Skydive shows an answer you asked for, Skydive Voice reads it aloud with Kokoro, a natural voice that runs entirely on your Mac. It lives in the menu bar, turns on by itself when you open Skydive, keeps a private history of answers, and is free and open source (MIT).

It works by reading answers Skydive marks with "Voice reply: … End reply." in its overlay. You add one short instruction to Skydive once, and from then on only those marked answers are spoken.

## Requirements

- A Mac with Apple silicon, macOS 26 or later
- The ChatGPT app for Mac with Skydive
- About 95 MB for the voice, downloaded once
- Headphones, so Skydive doesn't hear its own answers

## Install

1. Download **Skydive-Voice.dmg** from the [latest release](https://github.com/moekoelueker/skydive-voice/releases/latest).
2. Open it and drag Skydive Voice to Applications. Open it from there.
3. The Setup Guide walks you through the rest:
   - **Voice.** Downloads the Kokoro voice files from Hugging Face ([FluidInference/kokoro-82m-coreml](https://huggingface.co/FluidInference/kokoro-82m-coreml), Apache-2.0, pinned revision `006395f`). Every file is checked against a fixed SHA-256 before it is used. If you already have the same files, choose **Use files you already have…**.
   - **Screen Recording.** macOS asks for this because Skydive shows answers in overlay windows. Skydive Voice reads only Skydive's overlay windows, never the rest of your screen, and saves or uploads no images. macOS may ask you to quit and reopen; the guide continues where it stopped.
   - **Instruction.** Copy the instruction and paste it at the end of ChatGPT Settings > Skydive > Custom instructions (not the general custom instructions). It syncs to Skydive on your other Macs.
   - **Test** the voice, then **Try it**: ask Skydive "What is two plus two?" and hear the answer.
   - **Done.** Choose whether to save history, open at login and speak automatically when Skydive opens. All three are on by default and can be changed in Settings > General.

Nothing starts by itself until setup is done, and a copy opened from the disk image only offers to move itself to Applications. Reopen the guide any time from the menu bar icon.

## Using it

Open Skydive as usual. Skydive Voice watches quietly and turns on automatic replies when Skydive's overlay appears. New marked answers are spoken; answers already on screen are saved but never spoken. If you turned that off in Settings > General, choose **Start automatic replies…** in the menu instead.

- **Outputs.** Automatic speech plays only on outputs you approved. The first time on a new output, click **Speak here** in the menu or in Settings. Built-in and display speakers remind you that people nearby will hear answers, and so does any Bluetooth or USB output, because the app can't tell headphones from a speaker there. Only wired headphones are approved by the Setup Guide's voice test alone. Switching to an output you haven't approved pauses automatic speech, and switching back resumes it. Settings > Playback lists approved outputs, each with Remove.
- **Calls and recordings.** While another app uses the microphone, automatic speech pauses and answers are kept for replay. Only Skydive's own listening is exempt; a voice conversation in the ChatGPT app pauses it too. **Allow anyway for this session** lifts the pause until Skydive quits. **Always allow while <app> uses the mic** stores that app, so recorders and streaming tools never pause it. Settings > General lists allowed apps with Remove, and **Pause while another app uses the mic** turns the check off.
- **Other pauses.** After three automatic replies within a minute, the next one pauses automatic speech, in case Skydive is hearing itself. Locking the Mac, sleep and the screensaver turn monitoring off; after unlock it comes back for the same Skydive session. If you turn automatic replies off yourself, they stay off until Skydive quits and opens again.
- **Manual mode.** **Start in manual mode** collects marked answers silently. **Replay last answer** and **Recent answers** in the menu play them.

While speaking, a small playback pill shows the answer with pause, skip back and forward (3, 5, 10 or 15 seconds), speed (0.75× to 3×) and stop. Settings has the speed, the pill's position, keyboard shortcuts (Control + Option + period stops speech by default) and Light, Dark or System appearance.

## History

**History…** in the menu opens every recognized marked answer, grouped into Skydive sessions (one Skydive run, or a new session after 30 minutes without answers). Each entry has its time, whether it was spoken, an optional topic and a question you can add. Search covers answers, questions and titles, and **Replay** works without Skydive running.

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

Skydive Voice updates itself with [Sparkle](https://sparkle-project.org). Updates are Developer ID signed and notarized by Apple, and every update and the update feed carry an EdDSA signature the app checks against the key built into it. Choose **Check for Updates…** in the menu or in Settings > About any time.

## Not hearing replies?

Choose **Not hearing replies?** in the menu. It checks Screen Recording, Skydive, its overlay, the voice files and the voice, and **Copy diagnostics** puts versions and on or off states on the clipboard (never answers, paths or names) for a [bug report](https://github.com/moekoelueker/skydive-voice/issues/new?template=bug.yml).

## Limits

- Tested on one Mac with one Skydive version. Support is best effort; please include Copy diagnostics in bug reports.
- Skydive updates can break it. When Skydive's overlay changes, replies can stop until Skydive Voice catches up; see [known Skydive versions](docs/known-skydive-versions.md).
- English voice only (Kokoro's af_heart).
- Skydive Voice cannot see your question, only the marked answer on screen. Text recognition can misread words, and faint, overlapping or very short notes can be missed. Don't rely on it to approve actions.

## Uninstall

1. In **Not hearing replies?**, choose **Remove Skydive Voice data…**. This deletes the voice files, history and the app's settings and turns off Open at login.
2. Remove the Skydive Voice paragraph from ChatGPT Settings > Skydive > Custom instructions.
3. Reset Screen Recording in Terminal with `tccutil reset ScreenCapture com.zenalabs.SkydiveVoice`, then drag Skydive Voice to the Trash.
4. If you skipped step 1 (or the app is already gone), remove what it kept by hand: delete `~/Library/Application Support/Skydive Voice` and run `defaults delete com.zenalabs.SkydiveVoice`.

## Build from source

Apple silicon, macOS 26 SDK, Swift 6.2 (Xcode 26.2 or later) and an Apple Development signing identity.

```sh
./build.sh build        # .build/Skydive Voice.app, signed with your Apple Development identity
./build.sh test         # builds, then runs the checks in Tests/ (no audio is played)
./build.sh snapshots    # renders Settings, History, the Setup Guide and Help to .build/snapshots
./build.sh bench --extended
```

`./build.sh` downloads Sparkle 2.9.6 (checksum pinned) and builds the voice worker in `Worker/` with SwiftPM on [FluidAudio](https://github.com/FluidInference/FluidAudio) 0.15.6, pinned by commit. The app itself is compiled from `Sources/*.swift`. `scripts/check-bundle.sh` runs on every build and fails if anything unexpected is inside the app, including any espeak-derived file. Set `APP_OUTPUT` to stage a build somewhere else while a copy is running. `bench`, `cold` and `offline` need real voice files: set `SKYDIVE_VOICE_MODELS` to a folder holding them, or run `.build/check download <new folder>` first (the folder must not exist yet) and point `SKYDIVE_VOICE_MODELS` at `<new folder>/Models`. Tests never read or write the app's own folder in Application Support. The worker protocol is described in [docs/PROTOCOL.md](docs/PROTOCOL.md).

Releases: `scripts/release.sh VERSION` builds, signs with Developer ID, notarizes, staples and writes the disk images and the signed appcast to `dist/VERSION` (`--prepare-only` stops before notarization; a later full run replaces that output, and a notarized release is never deleted by the script). It needs release notes in `docs/release-notes/VERSION.txt`, a build number above the live feed's, and a notarytool keychain profile (an App Store Connect API key or an app-specific password; the script prints both commands when the profile is missing). `scripts/rehearse-update.sh` rehearses a full Sparkle update on localhost under a separate bundle identifier (an update with a wrong signature must be rejected; the genuine one must install and keep preferences and an enabled login item), and `scripts/verify-release.sh VERSION` checks a published release.

## License

Skydive Voice is MIT licensed; see [LICENSE](LICENSE). It bundles Sparkle (MIT) and FluidAudio (Apache-2.0) with their dependencies, and downloads the Kokoro-82M Core ML voice (Apache-2.0); see [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md). No espeak-ng code or data is used or shipped.

Not affiliated with OpenAI. ChatGPT and Skydive are trademarks of OpenAI.
