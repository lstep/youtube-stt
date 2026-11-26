---
name: youtube-stt
description: Transcribe a YouTube video, returning existing captions when available and otherwise running local speech-to-text on the downloaded audio (yt-dlp + NVIDIA Parakeet TDT via parakeet.cpp; English, French and 24 other European languages; macOS and Linux). Use when the user asks to transcribe a YouTube URL, wants subtitles or a transcript of a video, or a video has no captions.
---

# YouTube transcription (captions first, then local STT)

Scripts live next to this file: `scripts/transcribe.sh` (work) and `scripts/install.sh` (one-time
setup). Always call them with absolute paths, quoted arguments, from Bash.

## Invocation

```
/skill:youtube-stt <youtube-url> [--force-stt] [--timestamps] [--lang fr] [--model <file.gguf>] [--out <path|none>] [--keep-audio]
```

Defaults: captions are used when they exist, `--timestamps` is off, transcript saved to
`~/Downloads` (or a temp dir if `~/Downloads` is missing — never the current directory),
Parakeet TDT 0.6B v3 with no language hint.

## Workflow

1. **Captions first.** Call the `youtube_transcript` tool with the URL.
   - If it returns a usable transcript and the user did not pass `--force-stt`:
     **return those captions as-is** and say they came from the video's existing captions.
     Do not download audio, do not run STT, do not save a file, do not summarize.
   - If it errors, returns nothing, or the user passed `--force-stt`: continue.

2. **Local speech-to-text.**

   ```bash
   bash "<skill-dir>/scripts/transcribe.sh" "<url>" [passthrough options]
   ```

   Run it in the background if it may exceed a minute (long videos), or normally for short ones.
   stdout = front matter + transcript; stderr = progress.

3. **Missing dependencies (exit code 3).** The script prints `MISSING_DEPS` and the install
   command. Tell the user what will be downloaded (~900 MB model + ~3 MB binary, one time) and
   **ask for confirmation**, then run:

   ```bash
   bash "<skill-dir>/scripts/install.sh"
   ```

   Only then rerun step 2.

4. **Report the result.**

   - Always give the engine (`parakeet-tdt-0.6b-v3`), the video title/channel, and the saved file
     as a markdown link to its absolute path.
   - **Short transcript** (the script prints it in full): return that text as the answer. No summary.
   - **Long transcript** (the script prints only a head preview and says
     `[head preview only ...]`): read the saved file with the `read` tool, then answer with
     the file link, a compact summary (5–10 bullets or a short paragraph) and the first paragraph
     or two as a teaser. Never paste the whole transcript.
   - If the script says `file: none` (`--out none`), report the text without a link.

## Options

| Option | Effect |
|---|---|
| `--force-stt` | ignore captions, always transcribe the audio locally |
| `--timestamps` | word-level timestamps (`<start>-<end> word`), off by default; chunk offsets are marked |
| `--lang fr` | language hint for models that take one (`auto`, `en`, `de`, …); Parakeet v3 ignores it |
| `--model FILE` | another GGUF in the skill cache, e.g. `nemotron-labs-unified-asr-0.6b-q8_0.gguf` |
| `--out PATH` / `--out none` | save location override, or stdout only |
| `--keep-audio` | keep the temp directory (path printed on stderr) for debugging |

## Exit codes

`0` ok · `2` bad URL/arguments · `3` missing dependencies · `4` metadata/download failed ·
`5` transcription failed or no speech detected.

## Troubleshooting

- **French audio with English words mixed in** ("But that is sûr", "and of his …"): a known
  Parakeet v3 multilingual artifact. Retry with the Nemotron variant, which takes a locale:
  `bash scripts/install.sh --with-nemotron` then
  `transcribe.sh "<url>" --model nemotron-labs-unified-asr-0.6b-q8_0.gguf --lang fr`
  (use `--lang auto` if unsure). Keep the better result and tell the user which model produced it.
- **Download errors** (private, age-gated, geo-blocked, YouTube changes): show the yt-dlp message
  and suggest `yt-dlp -U` or `yt-dlp --cookies-from-browser chrome <url>`.
  yt-dlp may warn about the "n challenge" without a JS runtime; audio usually still downloads —
  `brew install deno` silences it.
- **Live streams** are refused on purpose (never-ending audio).
- **macOS "cannot be opened"** for the binary: rerun `install.sh` (it clears the quarantine bit).
- Model licenses and performance details: `references/engines.md`.
