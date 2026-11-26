# youtube-stt

A [Pi](https://github.com/badlogic/pi) skill that turns a YouTube URL into a transcript —
**locally, with no API keys and no cloud service**.

- **Captions first**: if the video already has subtitles, they are returned as-is (instant, free).
- **Otherwise real speech-to-text**: audio is downloaded with `yt-dlp` and transcribed offline with
  NVIDIA **Parakeet TDT 0.6B v3** through [`parakeet.cpp`](https://github.com/mudler/parakeet.cpp)
  (GGUF, no Python, no compile step).
- **25 European languages**, including English and French; works on **macOS (Metal/CPU)** and
  **Linux (CPU)**.
- Long videos are split into chunks so memory stays bounded; transcripts are saved to
  `~/Downloads` and long ones come back as a link + summary + preview instead of a wall of text.

## Install

```bash
# the skill itself: copy/symlink this directory into a Pi skills location
ln -s "$PWD" ~/.pi/agent/skills/youtube-stt      # or: ~/.agents/skills/youtube-stt

# dependencies (one time, ~900 MB)
bash scripts/install.sh
```

`scripts/install.sh` asks for nothing (no `sudo`): it downloads the pinned `parakeet.cpp` release
binary into `~/.cache/pi-youtube-stt/bin`, the Q8_0 GGUF model into `~/.cache/pi-youtube-stt/models`,
then smoke-tests them. Requires `yt-dlp` and `ffmpeg`:

```bash
brew install yt-dlp ffmpeg          # macOS
sudo apt install yt-dlp ffmpeg      # Debian/Ubuntu
```

## Use

```
/skill:youtube-stt https://www.youtube.com/watch?v=…
```

or directly:

```bash
bash scripts/transcribe.sh "https://youtu.be/VIDEO_ID"
bash scripts/transcribe.sh "<url>" --timestamps          # word-level timestamps (off by default)
bash scripts/transcribe.sh "<url>" --out "~/notes/talk.txt"
bash scripts/transcribe.sh "<url>" --out none            # print only, save nothing
bash scripts/transcribe.sh "<url>" --force-stt           # ignore existing captions
```

Output goes to `~/Downloads/<channel> - <title> [<id>].txt` (temp dir if `~/Downloads` is missing;
never the current directory). Exit codes: `0` ok, `2` bad URL/args, `3` missing dependencies,
`4` metadata/download failed, `5` transcription failed or no speech.

## French and mixed-language audio

Parakeet v3 has no language conditioning, so it occasionally slips English words into French
speech. For those videos, install the locale-aware Nemotron variant and pass a language:

```bash
bash scripts/install.sh --with-nemotron
bash scripts/transcribe.sh "<url>" --model nemotron-labs-unified-asr-0.6b-q8_0.gguf --lang fr
```

Details, benchmarks and platform assets: [`references/engines.md`](references/engines.md).
Design notes: [`docs/PLAN.md`](docs/PLAN.md).

## Layout

```
SKILL.md              # what Pi loads: workflow, options, exit codes, troubleshooting
scripts/transcribe.sh # URL -> transcript
scripts/install.sh    # binary + GGUF models + smoke test
references/engines.md # models, licenses, measured performance, troubleshooting
docs/PLAN.md          # design/plan record
```

## Licenses

Skill code: GPL-3.0 (see `LICENSE`). Bundled nothing — models are downloaded at install time:
`nvidia/parakeet-tdt-0.6b-v3` and the Nemotron ASR model are **CC-BY-4.0** (attribution required if
you redistribute transcripts/models), Silero VAD is MIT, `parakeet.cpp` is MIT.
