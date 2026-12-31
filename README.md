<img src="Resources/icon.png" width="128" alt="just-speak icon">

# just-speak

Hold a key, speak, let go — your words appear, cleaned up, wherever the cursor is.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/indicator-dark.png">
  <img src="docs/indicator-light.png" width="520" alt="Six rounded bars form a monochrome waveform with fine scanlines">
</picture>

- **Dictation Mode** in the menu bar lets you switch between one-pass Gemini Live, OpenAI transcription
  with a separate rewrite, and on-device recognition. [Choose a mode](#dictation-modes).
- **Clipboard untouched**: text is typed as synthetic Unicode keystrokes.
- **Local history**: plain JSONL per month, readable with `jq`/`grep` or `just-speak history`.
- **JSON config** with hot reload.

## Install

```sh
brew install --cask jxu-dev-c/tap/just-speak
mkdir -p ~/.config/just-speak    # API keys for transcription and rewrite; see "API keys" below
printf 'OPENAI_API_KEY=sk-...\nGEMINI_API_KEY=...\n' >> ~/.config/just-speak/.env && chmod 600 ~/.config/just-speak/.env
open -a JustSpeak
```

Not an admin? `/Applications` needs admin rights, so install into your own Applications folder instead
with `brew install --cask --appdir=~/Applications jxu-dev-c/tap/just-speak`, or set
`export HOMEBREW_CASK_OPTS="--appdir=$HOME/Applications"` in your shell profile so upgrades go there too.

There's no Apple Developer account behind this project, so releases are signed with a self-signed
identity and not notarized. The cask clears the quarantine flag so Gatekeeper lets it open. If you
download the zip from GitHub Releases yourself, run
`xattr -dr com.apple.quarantine JustSpeak.app` (or use System Settings → Privacy & Security → Open Anyway).

Grant the two permissions it asks for (System Settings → Privacy & Security):
**Microphone** and **Accessibility** (the hotkey and typing into other apps). macOS shows each
prompt only once; afterwards the menu's "Grant permissions…" opens the right Settings pane.
Releases and `build-app.sh` sign with the same self-signed identity, so these grants survive upgrades and rebuilds.

### API keys

- **OpenAI** (`OPENAI_API_KEY`) is only needed for OpenAI transcription. Create one at
  [platform.openai.com/api-keys](https://platform.openai.com/api-keys).
- **Google Gemini** (`GEMINI_API_KEY`) powers Gemini Live and the default text rewrite.
  Create a key in [Google AI Studio](https://aistudio.google.com/apikey). It's the only key needed for Gemini Live Only.

```sh
mkdir -p ~/.config/just-speak
printf 'OPENAI_API_KEY=sk-...\nGEMINI_API_KEY=...\n' >> ~/.config/just-speak/.env
chmod 600 ~/.config/just-speak/.env
just-speak rewrite "um so like hello"   # check: prints the cleaned-up text
```

An inline key in `asr.openai.apiKey`, `asr.gemini.apiKey` or `rewrite.apiKey` takes priority over the
environment variable, then `~/.config/just-speak/.env`. Gemini Live can reuse an inline rewrite key only
when the endpoint is the default Google URL. Use the `.env` file for the app, since an app opened from
Finder or `open` doesn't see variables exported in your shell profile. Keys are read at launch,
so quit and reopen JustSpeak after changing them.

**Upgrading from Mercury 3** — Add `GEMINI_API_KEY` to the existing `.env` and restart. Keep your OpenAI key.
When the old endpoint, model and effort still have their original values and `rewrite.apiKey` is empty,
the app switches to Gemini in memory. To migrate a custom setup, remove `rewrite.endpoint`, `rewrite.model`,
`rewrite.reasoningEffort` and the old `rewrite.apiKey` from the file to inherit the new defaults.
Custom endpoints use only an explicit `rewrite.apiKey`.

### Dictation modes

Click the microphone in the menu bar and choose **Dictation Mode**. The selection is saved as
`asr.provider` in `config.json` and applies to the next recording. Existing installations keep their choice.

| Menu choice | `asr.provider` | What happens to your dictation |
|---|---|---|
| **OpenAI + Gemini** (default) | `openai` | [OpenAI streaming ASR](https://developers.openai.com/api/docs/models/gpt-live-transcribe) returns a transcript. [Gemini 3.5 Flash-Lite](https://ai.google.dev/gemini-api/docs/models/gemini-3.5-flash-lite) rewrites the text. History keeps both versions. |
| **Gemini Live Only** | `gemini` | [Gemini Transcribe Live 1](https://aistudio.google.com/docs/live-api/live-transcribe#smart-transcription) streams audio and returns a single cleaned-up text. No OpenAI or separate rewrite request. |
| **Local Speech Model** | `local` | [Fun-ASR-Nano](https://github.com/FunAudioLLM/Fun-ASR) transcribes on your Mac. Turn off text rewriting for fully offline use. |

**Gemini Live Only** uses Smart transcription for punctuation, formatting and spoken corrections.
Each press opens one stream and releasing the key ends the turn. Set
`rewrite.enabled` to `false`, globally or per app, for Verbatim transcription on the same model.
The other text rewrite options, including custom prompts and `minChars`, have no effect in this mode.
Google limits a live session to [10 minutes](https://aistudio.google.com/docs/live-api/live-transcribe#limitations).

Smart mode can interpret speech as an editing command. If the final text is less than a third of
the latest interim, JustSpeak retries once in Verbatim mode on the same Gemini model.
This can add latency and billable audio. History stores the one final text in `raw` and marks
`geminiOutput` as `smart`, `verbatim` or `recovered`. It never saves an interim as a raw transcript.
An unavailable Gemini connection or key produces a warning without switching providers.

**OpenAI and local** support a separate rewrite. The default prompt condenses repetition and false
starts while preserving questions, facts and requests. Set `rewrite.systemPrompt` for your own editing
or summary instructions. Use `rewrite.appOverrides` (keyed by bundle ID, glob such as `"com.jetbrains.*"`,
or app name) to change `enabled`, `systemPrompt` or `newlines` per app. On rewrite failure the app
inserts the transcript and shows a warning. Disable rewriting for transcription alone.

### Live typing

The transcript is typed into the field while you speak. With `openai` the first words show up
~1 s in, then word by word. Gemini Live updates the text as it refines its guess.
With `local`, text shows up a phrase at a time: whenever you pause, what you've
said is transcribed (~75 ms per second of new audio) and typed, so nothing appears while you talk
without a pause. When you let go the final text replaces it. Only the part that changed is
deleted and retyped, and text that was already in the field is left alone. To keep this simple, the swap
assumes the field still ends with what was typed, so typing or moving the cursor before it lands can garble
the result. Cancelling (Esc) keeps whatever streamed in. If you switch apps mid-dictation, nothing more is
typed and the final text is left for "Copy Last Dictation". Set `output.stream` to `false` to insert only the
final text at release. It needs `output.method: "type"`.

With OpenAI and the default Gemini rewrite endpoint, the first complete sentence ending available
at or after release can start the rewrite while OpenAI finalizes the transcript. This also works
with live typing off. Only an exact match reuses the result. A changed
transcript can cost a second request. Set `rewrite.overlap` to `false` to send only final transcripts.
The menu and history measure the remaining rewrite wait after transcription.

### Local speech model (optional)

To transcribe on-device, download the model once and set `"asr": {"provider": "local"}` in `config.json`:

```sh
just-speak setup                 # model → ~/Library/Application Support/just-speak/models (~1 GB, once)
```

### Build from source

```sh
scripts/fetch-deps.sh            # sherpa-onnx dylibs → vendor/, model → ~/Library/Application Support/just-speak/models
scripts/build-app.sh --install   # build, sign, copy to /Applications, link /usr/local/bin/just-speak
```

## Privacy

Cloud recognition streams audio and vocabulary hints to the selected provider while you hold the key.
Gemini Live sends them only to Google. OpenAI mode sends them to OpenAI. With `local`, audio stays on your Mac.
When text rewriting is enabled for OpenAI or local recognition, the transcript, hotwords and replacements
go to the configured rewrite endpoint (Google by default). Use `local` and set `rewrite.enabled` to
`false` to stay fully offline. History stays on disk in
`~/Library/Application Support/just-speak/history/` as plain JSON (owner-only permissions), and
the log records only timings and sizes, never what you said.

## Requirements

- macOS 14+ on Apple Silicon (prebuilt sherpa-onnx libraries are arm64)
- Xcode or the Swift 6 toolchain (building from source only)
- [API keys](#api-keys) for the services used by your selected mode
- Local provider only: ~1.1 GB disk for the model, and `uv` or `python3` for its one-off conversion (`just-speak setup`)

## Numbers (M5)

OpenAI (`gpt-live-transcribe`, `delay: medium`):

| | |
|---|---|
| Footprint | ~15 MB idle and while dictating |
| ASR at release | ~0.6–0.8 s, however long you spoke (text streams back during speech) |
| Cost | $0.017 per minute of audio |

`delay` barely moves release latency (minimal…xhigh all measured ~0.5–0.7 s), so it defaults to the more
accurate `medium`.

Gemini 3.5 Flash-Lite took a median 0.52 s per complete rewrite (p90 0.61 s) across 48 requests
with a warm connection and eight English, Chinese and mixed-language inputs, with and without vocabulary hints. Network and
model load affect these timings. Overlap can reduce the wait after transcription.

Local (Fun-ASR-Nano, 4 threads):

| | |
|---|---|
| Idle (model unloaded) | ~15 MB, 0% CPU |
| Model loaded | ~0.9–1.3 GB, loads in ~1.2 s (overlapped with your speech) |
| ASR | ~0.07× real time — 10 s of speech ≈ 0.75 s |
| Long dictation | transcribed in pieces at your pauses while you keep talking; only the speech since your last pause is left at release, and none if you paused before letting go |

The model is converted at install time so onnxruntime memory-maps its weights
(`scripts/externalize_onnx.py`): 2.2 GB → 0.9 GB loaded, same speed and output.
The CoreML execution provider was measured ~10× slower for this model and is not used.

Fun-ASR-Nano's sherpa-onnx export has a 512-token context (prompt + ~17 audio tokens/s + output), so
a single pass truncates past ~20 s. Silero VAD cuts a recording at the first pause after 6 s of speech
(or at the latest pause before 18 s if there is none), and the speech since the last pause is decoded
whenever you pause, so release latency stays flat however long you talk. Silence is trimmed, and a
recording with no speech is ignored.
Keep `hotwords` to a few dozen entries — they share that context. For explicit spoken-to-written mappings
(e.g. `"dot env": ".env"`, `"jay x u dev": "jxu-dev-c"`) or larger vocabularies that shouldn't consume local ASR
context, use `replacements` in `config.json`.

## Use

Hold **Right Option**, speak, release. Esc cancels.
Line breaks are sent as Shift+Return so chat apps don't send early (set `output.newlines` to change;
note that terminals treat Shift+Return as Return). Pressing another key while holding the hotkey
(e.g. ⌥← to jump words) cancels too, so Option keeps working as a modifier.

A soft sound marks the start and end of dictation. A small waveform at the bottom of the screen
follows your voice and settles during pauses. When you release the key, the bars curl into closing
quotation marks while JustSpeak finishes the text. Fine scanlines give the indicator the look of a
monochrome CRT. The black bars in Light Mode turn white in Dark Mode, where a soft glow follows
your voice. With Reduce Motion enabled, the bars stay still and change opacity with speech.
Only errors show a caption.

Configure the sounds under `feedback` or set `feedback.pill` to `false` to hide the recording indicator.
Run `just-speak render-indicator docs` to regenerate the screenshots above.

Menu bar icon: 🎤 idle · rose mic recording · ⋯ processing · ⚠︎ something needs attention (open the menu).
Use the **Microphone** submenu (or set `audio.inputDevice` in `config.json`) to pin a specific input device such as the
built-in microphone instead of a Bluetooth headset; when disconnected, it falls back to the macOS system default.
Bluetooth headset microphones work, but macOS switches the headset to call quality while one is in use; pin the
built-in microphone to keep music playing in full quality.

Config: `~/.config/just-speak/config.json` — see [`config.example.json`](config.example.json).

## CLI

```sh
just-speak history --since 7d          # print (add --raw for the pre-rewrite text, --json, --grep)
just-speak transcribe a.wav b.wav      # recognition only, with timings; --provider openai|gemini|local
                                       #   --realtime: feed at speaking pace (true release latency; prints what
                                       #   live typing would show to stderr); --whole: one pass (local)
just-speak transcribe --provider gemini --realtime a.wav  # Smart or Verbatim according to rewrite.enabled
just-speak rewrite "um so like hello"  # explicitly call the configured text rewriter
just-speak config-path
```

## Files

| | |
|---|---|
| `~/.config/just-speak/config.json` | settings |
| `~/.config/just-speak/.env` | `OPENAI_API_KEY`, `GEMINI_API_KEY` (if not in config) |
| `~/Library/Application Support/just-speak/history/YYYY-MM.jsonl` | one JSON record per line (owner-only, 0600) |
| `~/Library/Logs/just-speak.log` | timings and errors only — never transcript text |
| `~/Library/Application Support/just-speak/models/` | `funasr-nano-int8-mmap/`, `silero_vad.onnx` (local provider) |

## Development

```sh
swift build && swift test
swift run just-speak transcribe ~/Library/Application\ Support/just-speak/models/funasr-nano-int8-mmap/test_wavs/far_3.wav
```

### Measuring release latency

The optional test below uses live, billable APIs and the macOS Samantha and Tingting voices. It runs
the production pipeline with default settings, synthetic audio and no user hotwords or prompts.
It sends 100 ms blocks at speaking pace and releases immediately after the last audible sample.

```sh
JUST_SPEAK_LATENCY=gemini swift test -c release --filter DictationLatencyTests
JUST_SPEAK_LATENCY=openai swift test -c release --filter DictationLatencyTests
```

The interval ends when the complete text is ready, before insertion. The test checks names, dates,
numbers, corrections and negations. A fallback or a failed fact check counts as a miss even if fast.
Set `JUST_SPEAK_LATENCY_WAVS` to a comma-separated list to upload your own WAVs in place of the
synthetic cases. Custom recordings need manual quality review. In the app log, `ready` measures
key-up to final text and `total` includes insertion.

### Releasing

```sh
git tag v0.2.0 && git push origin v0.2.0
```

`.github/workflows/release.yml` tests, builds and signs the app, attaches `JustSpeak-<version>.zip` to a
GitHub Release and updates `Casks/just-speak.rb` in [jxu-dev-c/homebrew-tap](https://github.com/jxu-dev-c/homebrew-tap).
It needs the secrets listed at the top of that workflow.

## License

MIT — see [LICENSE](LICENSE). Third-party runtimes and models are downloaded at setup time and keep
their own (Apache-2.0 / MIT) licenses; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
