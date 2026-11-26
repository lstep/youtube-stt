#!/usr/bin/env bash
# youtube-stt :: install parakeet-cli + Parakeet TDT 0.6B v3 GGUF into the skill cache.
# No sudo, idempotent. Run: bash install.sh [--model q8_0|f16|q4_k] [--force] [--tag vX.Y.Z]
set -euo pipefail

CACHE_DIR="${PI_YOUTUBE_STT_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pi-youtube-stt}"
BIN_DIR="$CACHE_DIR/bin"
MODEL_DIR="$CACHE_DIR/models"

TAG="v0.6.1"                # pinned parakeet.cpp release (CLI flags are documented per version)
MODEL_VARIANT="q8_0"        # f16 | q8_0 | q4_k  (q8_0 == F16 WER per upstream table, less RAM)
FORCE=0
WITH_NEMOTRON=0

usage() {
  cat <<'EOF'
Usage: install.sh [--model f16|q8_0|q4_k] [--with-nemotron] [--force] [--tag vX.Y.Z]

Downloads (once, into the skill cache):
  - parakeet-cli prebuilt binary for this platform   (~3 MB)
  - tdt-0.6b-v3 GGUF model                           (~0.9 GB q8_0, 1.4 GB f16)
  - silero VAD GGUF (long-audio fallback)            (~1.2 MB)
Optional (--with-nemotron), for audio where Parakeet v3 mixes in English words on French speech:
  - nemotron-labs-unified-asr-0.6b Q8_0               (~0.9 GB, takes --lang fr|en|auto)
Then runs a smoke test transcribing a 1 second English sample.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --model) MODEL_VARIANT="${2:?--model needs a value}"; shift 2 ;;
    --tag)   TAG="${2:?--tag needs a value}"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --with-nemotron) WITH_NEMOTRON=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$MODEL_VARIANT" in
  f16|q8_0|q4_k) ;;
  *) echo "unsupported --model '$MODEL_VARIANT' (use f16, q8_0 or q4_k)" >&2; exit 2 ;;
esac

MODEL_FILE="tdt-0.6b-v3-${MODEL_VARIANT}.gguf"
HF_BASE="https://huggingface.co/mudler/parakeet-cpp-gguf/resolve/main"
VAD_FILE="silero-vad-f16.gguf"
GH_BASE="https://github.com/mudler/parakeet.cpp/releases/download"

say()  { printf '%s\n' "==> $*"; }
warn() { printf '%s\n' "warning: $*" >&2; }
die()  { printf '%s\n' "error: $*" >&2; exit 1; }

need() {
  command -v "$1" >/dev/null 2>&1 || die "'$1' not found. $2"
}

need curl "Install curl or use your package manager."
CURL_Q="--progress-bar"; [ -t 1 ] || CURL_Q="-sS"
need tar  "Install tar."

OS="$(uname -s)"
ARCH="$(uname -m)"

# Vulkan variants are available too, but CPU/Metal builds are the safe default everywhere.
case "$OS/$ARCH" in
  Darwin/arm64)  ASSET="parakeet-${TAG}-bin-macos-metal-arm64.tar.gz" ;;
  Darwin/x86_64) ASSET="parakeet-${TAG}-bin-macos-cpu-x64.tar.gz" ;;
  Linux/x86_64)  ASSET="parakeet-${TAG}-bin-linux-cpu-x64.tar.gz" ;;
  Linux/aarch64|Linux/arm64) ASSET="parakeet-${TAG}-bin-linux-cpu-arm64.tar.gz" ;;
  *) die "unsupported platform: $OS/$ARCH (macOS arm64/x86_64 and Linux x86_64/arm64 are supported)" ;;
esac

mkdir -p "$BIN_DIR" "$MODEL_DIR"
TMPBASE="${TMPDIR:-/tmp}"; TMPBASE="${TMPBASE%/}"
TMP="$(mktemp -d "$TMPBASE/youtube-stt-install.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- binary
CLI="$BIN_DIR/parakeet-cli"
if [ -x "$CLI" ] && [ "$FORCE" -eq 0 ]; then
  say "parakeet-cli already installed at $CLI (use --force to reinstall)"
else
  say "downloading $ASSET"
  curl -fL $CURL_Q -o "$TMP/pk.tar.gz" "$GH_BASE/$TAG/$ASSET" \
    || die "download failed: $GH_BASE/$TAG/$ASSET"
  tar -xzf "$TMP/pk.tar.gz" -C "$TMP" || die "could not extract $ASSET"
  FOUND="$(find "$TMP" -type f -name parakeet-cli 2>/dev/null | head -n 1)"
  [ -n "$FOUND" ] || die "parakeet-cli not found inside $ASSET"
  install -m 0755 "$FOUND" "$CLI"
  # macOS Gatekeeper blocks downloaded unsigned binaries until the quarantine bit is cleared.
  if [ "$OS" = "Darwin" ]; then xattr -dr com.apple.quarantine "$CLI" 2>/dev/null || true; fi
  for extra in LICENSE README.md; do
    [ -f "$(dirname "$FOUND")/$extra" ] && cp "$(dirname "$FOUND")/$extra" "$BIN_DIR/" || true
  done
  say "installed $CLI"
fi

[ -x "$CLI" ] || die "parakeet-cli is not executable: $CLI"

# ---------------------------------------------------------------- models
gguf_ok() { [ -f "$1" ] && [ "$(head -c 4 "$1" 2>/dev/null)" = "GGUF" ]; }

download_model() {
  file="$1"; url="$2"; min_bytes="$3"
  dest="$MODEL_DIR/$file"
  if gguf_ok "$dest" && [ "$FORCE" -eq 0 ]; then
    say "model present: $dest"
    return 0
  fi
  say "downloading $file"
  rm -f "$dest.part"
  curl -fL $CURL_Q -o "$dest.part" "$url" || die "download failed: $url"
  size="$(wc -c < "$dest.part" | tr -d ' ')"
  [ "$size" -ge "$min_bytes" ] || die "$file looks truncated ($size bytes)"
  [ "$(head -c 4 "$dest.part")" = "GGUF" ] || die "$file is not a GGUF file"
  mv -f "$dest.part" "$dest"
  say "saved $dest ($((size / 1024 / 1024)) MB)"
}

case "$MODEL_VARIANT" in
  f16)   MIN=$((1200 * 1000 * 1000)) ;;
  q8_0)  MIN=$((800  * 1000 * 1000)) ;;
  q4_k)  MIN=$((550  * 1000 * 1000)) ;;
esac
download_model "$MODEL_FILE" "$HF_BASE/$MODEL_FILE" "$MIN"
download_model "$VAD_FILE"   "$HF_BASE/$VAD_FILE"   500000
if [ "$WITH_NEMOTRON" -eq 1 ]; then
  download_model "nemotron-labs-unified-asr-0.6b-q8_0.gguf" \
    "$HF_BASE/nemotron-labs-unified-asr-0.6b-q8_0.gguf" $((800 * 1000 * 1000))
fi

# ---------------------------------------------------------------- smoke test
SAMPLE="$TMP/jfk.wav"
SAMPLE_URL="https://github.com/ggml-org/whisper.cpp/raw/refs/heads/master/samples/jfk.wav"
if command -v ffmpeg >/dev/null 2>&1; then
  say "smoke test (1 s English sample)"
  if curl -fsL -o "$SAMPLE" "$SAMPLE_URL" 2>/dev/null && "$CLI" transcribe --model "$MODEL_DIR/$MODEL_FILE" \
      --input "$SAMPLE" > "$TMP/smoke.txt" 2>/dev/null; then
    printf '%s\n' "  transcript: $(head -c 120 "$TMP/smoke.txt")"
  else
    warn "smoke test failed; try: $CLI info $MODEL_DIR/$MODEL_FILE"
  fi
else
  warn "ffmpeg not found: the skill needs it (brew install ffmpeg / sudo apt install ffmpeg)"
fi

cat <<EOF

Installed into $CACHE_DIR
  binary : $CLI
  model  : $MODEL_DIR/$MODEL_FILE
  vad    : $MODEL_DIR/$VAD_FILE
  models : $(ls "$MODEL_DIR" | tr '\n' ' ')

Model license: NVIDIA parakeet-tdt-0.6b-v3 is CC-BY-4.0 (attribution required if you redistribute
transcripts/models). parakeet.cpp and the GGUF conversion are MIT / see the bundled LICENSE files.

Next: /skill:youtube-stt <youtube-url>
EOF
