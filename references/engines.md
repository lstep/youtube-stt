# Engines, models, performance and troubleshooting

Reference for the `youtube-stt` skill. Everything here was measured on a Mac Studio (macOS 27.2.1,
arm64) unless stated otherwise.

## Runtime: parakeet.cpp

[`mudler/parakeet.cpp`](https://github.com/mudler/parakeet.cpp) is a C/C++ (ggml) runtime for
NVIDIA's Parakeet/Nemotron ASR checkpoints. No Python, no build step when using the prebuilt
binaries.

- Pinned release: **v0.6.1** (`install.sh --tag` to move).
- Release assets actually used by the installer:

| Platform | Asset | Backend |
|---|---|---|
| macOS arm64 | `parakeet-v0.6.1-bin-macos-metal-arm64.tar.gz` | Metal |
| macOS x86_64 | `parakeet-v0.6.1-bin-macos-cpu-x64.tar.gz` | CPU |
| Linux x86_64 | `parakeet-v0.6.1-bin-linux-cpu-x64.tar.gz` | CPU |
| Linux arm64 | `parakeet-v0.6.1-bin-linux-cpu-arm64.tar.gz` | CPU |

Vulkan builds (`bin-linux-vulkan-*`) and CUDA builds exist for Linux; swap the asset name in
`install.sh` if you want GPU offload. The Vulkan build needs the Vulkan loader installed.

- License: parakeet.cpp is MIT; see the `LICENSE`/`README.md` copied next to the binary.
- After a manual download on macOS, clear Gatekeeper:
  `xattr -dr com.apple.quarantine <dir>/parakeet-cli`.

### CLI used by the skill

```bash
parakeet-cli transcribe --model <model.gguf> --input <16kHz mono wav> \
    [--timestamps] [--lang fr|en|auto] [--vad --vad-model silero-vad-f16.gguf] [--json]
```

- Input must be WAV; the skill converts with `ffmpeg -ar 16000 -ac 1`.
- Text goes to stdout, ggml/Metal logs to stderr.
- `--json` returns `{"text":…, "words":[…], "tokens":[…]}`.
- `--vad` cuts long audio at Silero VAD pauses: lower peak memory, ~1.5× slower.
- `parakeet-cli info <model.gguf>` prints architecture info; `parakeet-server` offers an
  OpenAI-compatible `/v1/audio/transcriptions` endpoint (WAV only) if you want a persistent service.

## Models

All downloaded from [`mudler/parakeet-cpp-gguf`](https://huggingface.co/mudler/parakeet-cpp-gguf)
into `~/.cache/pi-youtube-stt/models/`.

| File | Size | Languages | Notes |
|---|---|---|---|
| `tdt-0.6b-v3-q8_0.gguf` (**default**) | 897 MB | 25 European languages (en, fr, de, es, it, pt, nl, pl, ru, uk, …) | same WER as F16 per upstream; no language prompt, `--lang` is ignored |
| `tdt-0.6b-v3-f16.gguf` | 1.44 GB | same | installer `--model f16` |
| `tdt-0.6b-v3-q4_k.gguf` | 675 MB | same | smallest, slightly worse |
| `nemotron-labs-unified-asr-0.6b-q8_0.gguf` (optional) | 896 MB | 25 European languages | **takes `--lang fr|en|auto`**; installer `--with-nemotron` |
| `silero-vad-f16.gguf` | 1.2 MB | – | VAD fallback for long/failing chunks |

Licenses: NVIDIA parakeet-tdt-0.6b-v3 and nemotron models are **CC-BY-4.0** (attribution required
when redistributing transcripts or models); Silero VAD is MIT.

Accuracy, mean WER over FLEURS+MLS+CommonVoice23
([TheWhisper benchmark](https://github.com/TheStageAI/TheWhisper/blob/main/benchmark/README.md)):

| Language | parakeet-tdt-0.6b-v3 | whisper-large-v3-turbo |
|---|---|---|
| French | **5.39** | 7.97 |
| English | 4.85 | 4.80 |
| German | 5.04 | 4.91 |
| Spanish | 3.75 | 3.94 |

### Known French weakness (important)

Parakeet v3 has no language conditioning, so on some real-world French audio it inserts English
function words ("But that is sûr", "and of his 70 millions"). Observed on an Amnesty Switzerland
short; a National Geographic clip and synthesized French speech came out clean.

`nemotron-labs-unified-asr-0.6b` with `--lang fr` (or `--lang auto`) transcribed the affected clip
correctly — but was slightly *worse* than v3 on the clean National Geographic clip, so it is an
escape hatch, not the default. The skill documents this retry in `SKILL.md`.

## Measured performance (macOS arm64, Metal, q8_0)

| Audio | Model | Time | Peak RSS |
|---|---|---|---|
| 3 s clip | v3 | 0.7 s | — |
| 18.6 min (3Blue1Brown) | v3, one pass | 15 s | ~1.5 GB |
| 18.6 min | nemotron, `--lang auto` | 20 s | ~1.5 GB |
| 71 min (looped) | v3, one pass | 72 s | **5.2 GB** |
| 71 min | v3, `--vad` | 112 s | 2.8 GB |
| 18.6 min | v3, 900 s chunks | ~10 s transcribe | bounded |

The offline encoder uses full self-attention, so memory grows roughly quadratically with length.
That is why `transcribe.sh` splits anything longer than `--chunk-secs` (default 900 s). A 25 min
YouTube download plus transcription end-to-end took ~30 s here.

## Why not other engines

| Candidate | Why not |
|---|---|
| whisper.cpp | Older, slower per accuracy on en/fr; kept out to keep one install path (Parakeet covers en+fr) |
| faster-whisper / CTranslate2 | Needs a Python venv, no Metal on macOS, slower CPU |
| NeMo toolkit | Python + PyTorch, heavy, needs GPUs for good throughput |
| MLX / FluidAudio / Apple Speech | macOS-only, breaks the Linux path |
| sherpa-onnx | Works, but onnxruntime distribution and model plumbing are heavier than one tarball + GGUF |

## Troubleshooting

- **`MISSING_DEPS`** — run `scripts/install.sh` (asks before ~900 MB).
- **Binary won't start on Linux** — old glibc or missing Vulkan loader. Build from source:
  `git clone https://github.com/mudler/parakeet.cpp && cmake -B build -DPARAKEET_BUILD_CLI=ON && cmake --build build -j`
  then point `PI_YOUTUBE_STT_MODEL` / copy the binary into `~/.cache/pi-youtube-stt/bin/`.
- **`cannot be opened because the developer cannot be verified`** — `xattr -dr com.apple.quarantine`
  on the binary (install.sh does this).
- **Empty output** — the audio has no speech (music only, silent track); the script exits 5.
- **Truncated/odd transcripts on a chunk** — rerun with `--keep-audio`, then experiment manually:
  `parakeet-cli transcribe --model … --input chunk-001.wav --vad --vad-model silero-vad-f16.gguf`.
- **Cache location** — `PI_YOUTUBE_STT_CACHE` overrides `~/.cache/pi-youtube-stt`;
  `PI_YOUTUBE_STT_MODEL` overrides the default model file name.
