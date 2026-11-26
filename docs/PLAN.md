# Plan — `youtube-stt` skill (YouTube URL → local transcription)

Status: **draft for review**. Nothing implemented yet except the experiments listed under
"Verified on this machine".

## 1. Goal

A Pi skill that takes a YouTube URL and returns a transcript, using:

1. existing YouTube captions when available (fast, free, no download), else
2. **local STT**: download audio with `yt-dlp` into a temp dir, transcribe with
   **NVIDIA Parakeet TDT 0.6B v3** via `parakeet.cpp` (GGUF, no Python, CPU/Metal/Vulkan).

Free, offline after setup, multilingual (25 European languages incl. **English + French**),
works on macOS (arm64 + x64) and Linux (x64 + arm64).

## 2. Engine research — why Parakeet instead of Whisper

| Candidate                                                                                           | Multi-lang                          | Speed                                                                            | Install                                                                     | Verdict                          |
| --------------------------------------------------------------------------------------------------- | ----------------------------------- | -------------------------------------------------------------------------------- | --------------------------------------------------------------------------- | -------------------------------- |
| **NVIDIA Parakeet TDT 0.6B v3** via [`parakeet.cpp`](https://github.com/mudler/parakeet.cpp) (GGUF) | 25 EU langs (en, fr, de, es, it, …) | Prebuilt Metal (mac arm64), CPU/Vulkan (linux) — **~75× realtime measured here** | One prebuilt tarball (~2.6 MB) + one GGUF (~0.9 GB). No Python, no compile. | ✅ **chosen**                     |
| whisper.cpp (`brew install whisper.cpp`)                                                            | ~99 langs                           | Metal/CPU, good but slower per WER                                               | brew on mac; build on linux                                                 | Not used (Parakeet covers en+fr) |
| faster-whisper (CTranslate2)                                                                        | ~99 langs                           | ~2× slower than whisper.cpp on CPU, no Metal                                     | `pip install` in venv                                                       | Not used                         |
| Apple Speech / FluidAudio / parakeet-mlx                                                            | —                                   | fast                                                                             | macOS only                                                                  | Rejected (not cross-platform)    |
| NeMo toolkit (`pip install nemo_toolkit['asr']`)                                                    | 25                                  | needs Python+PyTorch, slow CPU                                                   | heavy                                                                       | Rejected                         |

Accuracy (mean WER, FLEURS+MLS+CommonVoice23, [TheWhisper benchmark](https://github.com/TheStageAI/TheWhisper/blob/main/benchmark/README.md)):
**French 5.39 (parakeet v3) vs 7.97 (whisper-large-v3-turbo)**; English 4.85 vs 4.80.

Parakeet v3 has no language prompt: it auto-handles all 25 languages, so no `--lang` is
needed for en/fr. (`--lang` exists for other GGUF models such as Nemotron.)

### Verified on this machine (macOS 27.2.1, arm64, M-series)

- `parakeet-cli-v0.6.1` macOS metal arm64 tarball runs after
  `xattr -dr com.apple.quarantine` (Gatekeeper).
- Model `tdt-0.6b-v3-q8_0.gguf` (897 MB) — same WER as F16 per upstream table, less RAM.
- French + English test clips: correct transcription, ~0.7 s for a 3 s clip.
- Real 18.6-min YouTube video (`yt-dlp -x`, 16 kHz mono wav): **transcribed in 15 s**, clean text on stdout, logs on stderr.
- 71-min audio in one shot: 72 s, **peak RSS 5.2 GB** (full-attention encoder → memory grows
  with length). With `--vad --vad-model silero-vad-f16.gguf`: 112 s, 2.8 GB, same word count.
  ⇒ **chunk long audio** (see §6) to keep memory bounded.

## 3. Files to create

```
~/.pi/agent/skills/youtube-stt/
├── SKILL.md              # routing + workflow instructions for the model
├── scripts/
│   ├── transcribe.sh     # main entry: URL -> transcript text on stdout, logs on stderr
│   └── install.sh        # idempotent installer (parakeet-cli + model + VAD model)
└── references/
    └── engines.md        # engine/model matrix, licenses, troubleshooting, manual install
```

Data/cache (not in the skill dir, survives skill updates):

```
${XDG_CACHE_HOME:-~/.cache}/pi-youtube-stt/
├── bin/<platform>/parakeet-cli
└── models/tdt-0.6b-v3-q8_0.gguf, silero-vad-f16.gguf
```

## 4. SKILL.md outline

- frontmatter: `name: youtube-stt`, description mentioning "transcribe a YouTube video /
  no captions / speech-to-text locally, en+fr, yt-dlp + parakeet".
- Invocation: `/skill:youtube-stt <url> [--force-stt] [--out path] [--lang fr] [--timestamps]`.
- Step 1 — **captions first**: call the built-in `youtube_transcript` tool.
  If it returns a usable transcript and `--force-stt` is not set → **return those captions as-is**
  (no STT, no download, no extra file, no summary). Mention they came from existing captions.
- Step 2 — otherwise run `bash scripts/transcribe.sh "<url>" …` (absolute path resolved from the
  skill dir).
- Step 3 — if the script reports `MISSING_DEPS`, **ask the user before installing**
  (≈900 MB download), then run `scripts/install.sh`.
- Step 4 — return the transcript (local STT path):
  - always report the engine/model and the saved file as a **markdown link**;
  - short transcript (≤ ~15k chars) → print it in full in the reply, no summary;
  - long transcript (> ~15k chars) → print the **link to the file, a short summary, and the first
    few hundred words** as a head preview; the full text stays in the saved file. Read the file
    (or the head/tail the script prints) to write the summary — do not paste the whole thing.

## 5. `transcribe.sh` behaviour

1. `set -euo pipefail`; parse args (`--out`, `--keep-audio`, `--lang`, `--timestamps`, `--model`, `--chunk-min`).
2. Validate the URL (youtube.com/watch, youtu.be, /shorts/, /live/); reject others.
3. Preflight: `yt-dlp`, `ffmpeg` required (clear install hints: `brew install yt-dlp ffmpeg`,
   `sudo apt install yt-dlp ffmpeg`). Get `parakeet-cli` + models from cache dir; if absent →
   exit code 3 with message `MISSING_DEPS` + the exact `install.sh` command.
4. Temp dir: `mktemp -d` (respects `$TMPDIR`), trap cleanup unless `--keep-audio`.
5. Download audio only:
   `yt-dlp -f bestaudio/best -x --audio-format wav --postprocessor-args "-ar 16000 -ac 1" -o "$tmp/audio.%(ext)s" --print-json …`
   Capture title/id/duration/uploader for naming and the header.
   (Note: yt-dlp prints an "n challenge" warning without a JS runtime — audio still works;
   document `brew install deno` as an optional fix.)
6. Chunk if duration > `--chunk-min` (default 15): `ffmpeg -f segment -segment_time 900 -c copy`
   on the wav → `chunk-%03d.wav`. Short videos: single pass.
7. Transcribe each chunk: `parakeet-cli transcribe --model <gguf> --input <wav>` (add
   `--timestamps` only when the user asked for it), stdout = text, stderr = ggml logs.
   Join chunks with `\n\n`; on chunk failure retry once with
   `--vad --vad-model silero-vad-f16.gguf`.
8. Emit to stdout: `---` front matter (title, id, uploader, duration, engine, model, chunk count,
   timestamp, `chars=N`) then the transcript **body**: full text when ≤ ~15k chars, otherwise a
   head preview (~2k chars) plus the saved file path, so the caller never has to buffer a huge
   reply. Always write the full text to the output file.
9. Output file (user choice "print + save"): default
   `~/Downloads/<channel> - <title> [<id>].txt`.
   - **Never** write into the current directory or the Pi skill dir.
   - `$HOME/Downloads` is resolved at runtime (no hardcoded `/Users/...`).
   - If `~/Downloads` does not exist or is not writable, fall back to a temp dir:
     `$(mktemp -d)/transcript-<id>.txt`, and print that path explicitly.
   - `--out <path>` overrides; `--out none` for stdout only.
   - Filename slugging: strip `/ : * ? " < > |`, collapse whitespace, cap at 120 chars.
10. Exit codes: 0 ok, 2 bad URL/args, 3 missing deps, 4 download failed, 5 STT failed.

## 6. Long-video / memory strategy

| Audio length | Strategy | Expected |
|---|---|---|
| < 15 min | one pass | ~75× realtime, < 1.5 GB |
| 15 min – 2 h | ffmpeg chunks of 10–15 min, sequential transcribe, join | bounded ≈1.5 GB, ~60–70× realtime |
| chunk failing / noisy | retry with `--vad --vad-model silero-vad-f16.gguf` | ~50× realtime, lower memory |

Optional later: parallel chunk transcription (`-j`) if it turns out Metal serialises fine.

## 7. `install.sh` behaviour (idempotent, no sudo)

- Detect OS/arch → pick release asset:
  `darwin-arm64 → bin-macos-metal-arm64`, `darwin-x86_64 → bin-macos-cpu-x64`,
  `linux-x86_64 → bin-linux-cpu-x64` (or `vulkan` if requested), `linux-aarch64 → bin-linux-cpu-arm64`.
- Download latest `parakeet.cpp` release tarball → `cache/bin/<platform>/`, `xattr -dr com.apple.quarantine`
  when on macOS, `chmod +x`.
- Download `tdt-0.6b-v3-q8_0.gguf` (~897 MB) + `silero-vad-f16.gguf` (1.3 MB) with `curl -L --progress-bar`,
  verify size, atomic rename via `.part`.
- Run `parakeet-cli transcribe` on a bundled 2-second wav fixture (or `say` on macOS) to smoke-test;
  fail loudly with the resolution path if the binary cannot load.
- Optional flags: `--model f16|q8_0|q4_k`, `--force`, `--tag <release>` (default: pinned v0.6.1).
- Print a summary (versions, sizes, licenses: parakeet model **CC-BY-4.0** — attribution note).

## 8. Error handling / fallbacks

- `yt-dlp` failure (age-gate, members-only, geo, JS challenge): report the exact yt-dlp error and
  suggest `yt-dlp -U`, `--cookies-from-browser <browser>`, `brew install deno`. No engine switch
  (the download is the failing step).
- `youtube_transcript` tool returns nothing (captions absent) → normal STT path (the expected main case).
- `parakeet-cli` will not start (old Linux glibc, missing Vulkan loader, blocked by a security
  policy) → report the binary's own error verbatim and point to `references/engines.md`
  (build-from-source `cmake` instructions, and the alternative engines listed as rejected options).
- Live streams: refuse with a clear message (endless).
- No narration / silent audio: report "no speech detected" instead of an empty file.

## 9. Language handling

Default: no flag; parakeet v3 handles en/fr/de/es/… jointly. `--lang fr` is accepted only to
force a language for models that support it (Nemotron GGUF); for v3 it is ignored with a note.
The transcript header records the detected/declared language.

## 10. Testing plan

1. Short English video with captions → captions returned as-is (no download, no file, no summary).
2. `--force-stt` same video → local STT, compare.
3. Short French video → French text sanity check (accents preserved), printed in full, no summary.
4. ~20 min video → single-pass timing/memory, full text in reply.
5. ~70 min video → chunking path, boundary quality, memory < 2 GB, reply = link + summary + head.
6. `--timestamps` → word timestamps present; default run → plain text only, no timestamps.
7. Bad URL / non-YouTube URL / live stream → correct exit codes and messages.
8. Fresh cache dir (deps missing) → `MISSING_DEPS` + install flow.
9. `--out` custom path, `--out none`, path with spaces, filename slugging.
10. Output directory: `$HOME/Downloads` present → file lands there and the CWD stays empty;
    `HOME`/`Downloads` missing (`env -i`) → temp-dir fallback path printed and file exists.

## 11. Decisions

1. ~~Output file location~~ **decided:** `~/Downloads`; temp dir when it does not exist; never CWD.
2. **decided:** captions are returned as-is when available; local STT only when there are none
   (`--force-stt` opts out of captions).
3. **decided:** plain text by default; `--timestamps` (word-level, from `parakeet-cli --timestamps`)
   is opt-in. No SRT/VTT export in v1.
4. **decided:** Parakeet only — no whisper.cpp/faster-whisper fallback in the skill.
5. **decided:** full transcripts always saved to the text file; replies carry the file link, and
   long transcripts get link + summary + head preview instead of the full text.

Remaining minor choices (can decide during implementation): the exact long-transcript threshold
(~15k chars) and whether the saved file is `.txt` (plan) or `.md`.

## 12. Risks

- `parakeet.cpp` is young (v0.6.1); a future release could change CLI flags → pin the release tag
  in `install.sh` and note the pinned version in `references/engines.md`.
- Model download ~900 MB one-time on a fresh machine (install is user-approved, never silent).
- YouTube downloader breakage is the most likely recurring failure (not an STT problem).
- CC-BY-4.0 model: attribution required if transcripts/models are redistributed.

## 13. Implementation status — built and tested

Created:

```
SKILL.md                    # routing, captions-first workflow, options, exit codes, troubleshooting
scripts/transcribe.sh       # URL -> transcript (chunking, saving, head preview for long videos)
scripts/install.sh          # pinned parakeet.cpp v0.6.1 binary + GGUF models, smoke test
references/engines.md       # models, platform assets, licenses, measured perf, troubleshooting
```

Installed on this machine into `~/.cache/pi-youtube-stt/` (binary + `tdt-0.6b-v3-q8_0.gguf` +
`silero-vad-f16.gguf`; `nemotron-labs-unified-asr-0.6b-q8_0.gguf` was installed while testing the
French fallback).

Verified: captions-free English 18.6 min video (2 chunks, 30 s end-to-end, saved to `~/Downloads`,
head preview at 18542 chars), French video (full text, accents preserved), `--timestamps`,
`--out <path with spaces>`, `--out none` (full text printed since there is no file to summarize),
temp-dir fallback when `$HOME/Downloads` is missing, exit codes 2/3, idempotent installer, and
`pi` correctly discovers the skill (`youtube-stt`).

### Finding that changed the engine story

Parakeet v3 has no language conditioning and **code-switches on some real French audio**
("But that is sûr", "and of his 70 millions") — reproduced on an Amnesty Switzerland short, while a
National Geographic clip and TTS French were clean.

`nemotron-labs-unified-asr-0.6b` with `--lang fr` produced near-perfect French on the affected clip
but was slightly worse on the clean clip, so it stays an opt-in escape hatch:
`install.sh --with-nemotron`, then
`transcribe.sh <url> --model nemotron-labs-unified-asr-0.6b-q8_0.gguf --lang fr`.

Default remains Parakeet v3, exactly as decided; the skill tells the model to retry with Nemotron
when it sees English words inside French output.
