# App and voice worker protocol

Skydive Voice speaks through a separate process, `Skydive Voice.app/Contents/Helpers/SkydiveVoiceWorker`. Keeping the Core ML model in its own process means a stuck or crashed synthesis never takes the menu bar app down, Stop can end it at once, and its few hundred megabytes go away when it exits. This page describes how the two talk. The shared Swift definitions are in `Worker/Sources/VoiceProtocol/WorkerProtocol.swift`, compiled into both sides.

## Launch and trust

1. The app checks the helper file with `SecStaticCodeCheckValidity` (strict validation, all architectures) against this requirement, where `TEAM` is the app's own team identifier read from its own signature with `SecCodeCopySigningInformation`:

   ```
   identifier "com.zenalabs.SkydiveVoice.Worker" and anchor apple generic and certificate leaf[subject.OU] = "TEAM"
   ```

   Apple Development builds and Developer ID builds both pass, as long as app and worker come from the same team. An unsigned or ad hoc app has no team, so it never starts a worker. There is no override.
2. The app starts the worker with stdin and stdout as pipes and stderr discarded. The environment holds only `PATH`, `HOME` and `CFFIXED_USER_HOME`; both home variables point at `Models/worker-home`, so FluidAudio's shared English assets (normally under `~/.cache/fluidaudio`) and Core ML's caches stay with the installed voice files and nothing in the worker reaches the user's own home. `CFFIXED_USER_HOME` is honored under the hardened runtime; the bench checks that the worker refuses to load when its own copy of the shared files is missing, even with `~/.cache/fluidaudio` present. The arguments are empty.
3. The app checks the running process again by PID against the same requirement, so a file swapped between the two checks is still refused, then sends `hello`.

Speech text travels only inside a `synthesize` frame. It is never in argv, the environment, a file or a log.

## Frames

Every message in both directions is one frame: a 4-byte big-endian unsigned length, then that many bytes of UTF-8 JSON (one object). The length must be between 1 and 8,388,608 bytes. Anything else ends the session. JSON is written without escaped slashes so a 60-second audio reply (about 7.7 MB of base64) fits in one frame.

Inside the worker, the original stdout descriptor is duplicated for frames and descriptor 1 is redirected to stderr before anything else runs. Whatever FluidAudio, Core ML or a stray `print` writes goes to stderr, which the app discards, so nothing can corrupt a frame.

## Messages

Each object has a `type`. Fields a type does not use are left out.

| Direction | type | Fields |
| --- | --- | --- |
| app → worker | `hello` | `minVersion`, `maxVersion` (the protocol versions the app speaks) |
| worker → app | `hello` | `version` (chosen), `engine`, `voices` |
| app → worker | `load` | `id`, `modelDirectory` (absolute path), `voice` (`af_heart`) |
| worker → app | `loaded` | `id` |
| app → worker | `synthesize` | `id`, `text` (1 to 500 characters; the app sends at most 180), `voice` |
| worker → app | `audio` | `id`, `sampleRate` (24000), `frames`, `pcm` (base64 of little-endian Float32 mono samples) |
| worker → app | `error` | `id` when it answers a request, `code` |

Error codes: `unsupportedVersion` (with the worker's `minVersion` and `maxVersion`), `badRequest`, `notReady` (synthesize before load), `modelMissing` (a required voice file is absent or empty), `loadFailed`, `synthesisFailed`. Codes are strings, so a newer worker's code still decodes; the app treats any unknown code as a failure.

Example session (base64 shortened):

```
→ {"type":"hello","minVersion":1,"maxVersion":1}
← {"type":"hello","version":1,"engine":"FluidAudio 0.15.6 Kokoro-82M","voices":["af_heart"]}
→ {"type":"load","id":"6F1C…","modelDirectory":"/Users/…/Library/Application Support/Skydive Voice/Models","voice":"af_heart"}
← {"type":"loaded","id":"6F1C…"}
→ {"type":"synthesize","id":"0B7A…","text":"The sky is blue.","voice":"af_heart"}
← {"type":"audio","id":"0B7A…","sampleRate":24000,"frames":43200,"pcm":"AAAAAA…"}
```

## Versions

The app offers the range it speaks. The worker picks the highest version in both ranges and answers `hello` with it, or answers `error`/`unsupportedVersion` and exits. Any first frame other than `hello` gets `badRequest` and the worker exits. App and worker always ship together inside one signed bundle, so a mismatch means a damaged install; the app shows "Could not verify the voice helper. Reinstall the app". Version 1 is the only version so far. A change that old apps could not read raises `maxVersion` on both sides and keeps the older version for as long as both still ship.

## Order, timeouts and stopping

- One request at a time. The app sends the next request only after the reply to the previous one, and every reply carries the request's `id` (the `hello` reply has none). A reply with another id is rejected.
- The app waits 10 s for `hello`, 60 s for `load` (a first load compiles the model for this Mac and can take several seconds) and 25 s for each `synthesize` (a piece full of unusual words on a busy older Mac). A timeout ends the worker.
- The app checks every `audio` reply: 24 kHz, 1 to 1,440,000 frames, a byte count that matches, finite samples within ±4, and not silent. Anything else is treated as a failure.
- Stop and Cancel end the worker: the app terminates it and sends SIGKILL after 250 ms if it is still running. The next request starts a fresh worker, which is fast once the model is compiled.
- The worker exits on its own when stdin closes or the app process ends (a kqueue watch on the parent PID), unloading the model first when it can.
- The app keeps a worker warm while Skydive's overlay is visible in automatic mode and lets it go after five minutes without an overlay, or after one minute idle otherwise. Right after the voice files install it loads once, silently, so the first real reply does not wait for the one-time compile.

## Voice files the worker reads

`modelDirectory` must contain FluidAudio's Kokoro ANE chain under `kokoro-82m-coreml/ANE/` (seven compiled stages, `af_heart.bin`, `vocab.json`), and the worker's home must hold the G2P model, `g2p_vocab.json` and `us_lexicon_cache.json` under `.cache/fluidaudio/Models/kokoro/`. The app installs exactly these 49 files from Hugging Face `FluidInference/kokoro-82m-coreml` at revision `006395f65025af251858b1ab0a7178a6a1e73f9f` and checks each SHA-256 (`Sources/VoiceManifest.swift`); the app starts the worker only while a stamp written after that check still matches every file. The worker runs with FluidAudio's offline mode on and never downloads anything.
