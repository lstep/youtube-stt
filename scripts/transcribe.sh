#!/usr/bin/env bash
# youtube-stt :: transcribe a YouTube video locally with Parakeet TDT 0.6B v3 (parakeet.cpp).
#
# stdout : front matter + transcript (or head preview for long videos)
# stderr : progress and ggml logs
# exit   : 0 ok, 2 bad args/url, 3 missing deps, 4 download failed, 5 transcription failed
set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE_DIR="${PI_YOUTUBE_STT_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/pi-youtube-stt}"
BIN="$CACHE_DIR/bin/parakeet-cli"
MODEL_DIR="$CACHE_DIR/models"
MODEL="${PI_YOUTUBE_STT_MODEL:-tdt-0.6b-v3-q8_0.gguf}"
VAD_MODEL="$MODEL_DIR/silero-vad-f16.gguf"

CHUNK_SECS=900        # split audio longer than this (bounds memory: ~O(n^2) attention)
LONG_CHARS=15000      # above this the reply gets head preview + summary instead of full text
HEAD_CHARS=2000

URL=""
OUT=""
KEEP_AUDIO=0
TIMESTAMPS=0
LANG=""
WANT_MODEL=""

die()  { printf '%s\n' "error: $*" >&2; exit "${2:-1}"; }
log()  { printf '%s\n' ":: $*" >&2; }

usage() {
  cat <<'EOF'
Usage: transcribe.sh <youtube-url> [options]

Options:
  --out PATH        save the transcript here (default: ~/Downloads/<channel> - <title> [id].txt)
  --out none        do not save a file, print to stdout only
  --timestamps      include word-level timestamps (off by default)
  --lang CODE       language hint for models that take one (auto|fr|en|de|es|it|...); Parakeet v3
                    ignores it, nemotron-labs-unified-asr needs it (pass auto to auto-detect)
  --model NAME      GGUF model file name inside the cache (default tdt-0.6b-v3-q8_0.gguf)
  --chunk-secs N    audio chunk length for long videos (default 900)
  --keep-audio      keep the temporary directory (path printed on stderr)
  -h, --help        this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --out)        OUT="${2:?--out needs a value}"; shift 2 ;;
    --timestamps) TIMESTAMPS=1; shift ;;
    --lang)       LANG="${2:?--lang needs a value}"; shift 2 ;;
    --model)      WANT_MODEL="${2:?--model needs a value}"; shift 2 ;;
    --chunk-secs) CHUNK_SECS="${2:?--chunk-secs needs a value}"; shift 2 ;;
    --keep-audio) KEEP_AUDIO=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    -*)           printf 'unknown option: %s\n\n' "$1" >&2; usage >&2; exit 2 ;;
    *)            [ -z "$URL" ] || { printf 'only one URL is supported\n' >&2; exit 2; }; URL="$1"; shift ;;
  esac
done

[ -n "$URL" ] || { usage >&2; exit 2; }
if [ -n "$WANT_MODEL" ]; then MODEL="$WANT_MODEL"; fi

case "$URL" in
  *youtube.com/watch*|*youtu.be/*|*youtube.com/shorts/*|*youtube.com/live/*|*m.youtube.com/watch*) ;;
  *) printf '%s\n' "error: not a supported YouTube URL: $URL" >&2; exit 2 ;;
esac

# ------------------------------------------------------------------ preflight
for tool in yt-dlp ffmpeg ffprobe curl; do
  command -v "$tool" >/dev/null 2>&1 || {
    printf '%s\n' "error: MISSING_DEPS '$tool' not found. Install it first:" >&2
    printf '%s\n' "  macOS : brew install yt-dlp ffmpeg" >&2
    printf '%s\n' "  Linux : sudo apt install yt-dlp ffmpeg   (or pipx install yt-dlp)" >&2
    exit 3
  }
done
if [ ! -x "$BIN" ] || [ ! -f "$MODEL_DIR/$MODEL" ]; then
  printf '%s\n' "error: MISSING_DEPS parakeet-cli or model not installed in $CACHE_DIR" >&2
  printf '%s\n' "Run this first (asks the user, ~900 MB download):" >&2
  printf '%s\n' "  bash \"$SKILL_DIR/scripts/install.sh\"" >&2
  exit 3
fi

TMPBASE="${TMPDIR:-/tmp}"; TMPBASE="${TMPBASE%/}"
TMP="$(mktemp -d "$TMPBASE/youtube-stt.XXXXXX")"
cleanup() {
  if [ "$KEEP_AUDIO" -eq 1 ]; then
    log "kept temp dir: $TMP"
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

# ------------------------------------------------------------------ metadata
log "reading video metadata"
if ! yt-dlp --no-warnings --skip-download \
      --print "%(id)s" --print "%(title)s" --print "%(uploader)s" \
      --print "%(duration)s" --print "%(is_live)s" --print "%(webpage_url)s" \
      "$URL" > "$TMP/meta.txt" 2> "$TMP/meta.err"; then
  sed -n '1,6p' "$TMP/meta.err" >&2 || true
  printf '%s\n' "error: yt-dlp could not read this video (private, age-gated, geo-blocked or the" >&2
  printf '%s\n' "downloader is out of date). Try: yt-dlp -U ; yt-dlp --cookies-from-browser chrome <url>" >&2
  exit 4
fi

VIDEO_ID="$(sed -n 1p "$TMP/meta.txt")"
TITLE="$(sed -n 2p "$TMP/meta.txt")"
UPLOADER="$(sed -n 3p "$TMP/meta.txt")"
SECONDS_HINT="$(sed -n 4p "$TMP/meta.txt")"
IS_LIVE="$(sed -n 5p "$TMP/meta.txt")"
CANON_URL="$(sed -n 6p "$TMP/meta.txt")"

case "$IS_LIVE" in
  True|true) printf '%s\n' "error: live streams are not supported (the audio has no end)" >&2; exit 4 ;;
esac

# ------------------------------------------------------------------ download
log "downloading audio"
if ! yt-dlp -q --no-warnings -f "bestaudio/best" -x --audio-format wav \
      --postprocessor-args "-ar 16000 -ac 1" \
      -o "$TMP/audio.%(ext)s" "$URL" 2> "$TMP/dl.err"; then
  sed -n '1,6p' "$TMP/dl.err" >&2 || true
  printf '%s\n' "error: audio download failed (see yt-dlp output above)" >&2
  exit 4
fi

AUDIO="$TMP/audio.wav"
[ -f "$AUDIO" ] || AUDIO="$(find "$TMP" -maxdepth 1 -name 'audio.*' | head -n 1)"
[ -f "$AUDIO" ] || { printf '%s\n' "error: yt-dlp produced no audio file" >&2; exit 4; }

DURATION="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$AUDIO" | cut -d. -f1)"
[ -n "$DURATION" ] || DURATION="${SECONDS_HINT:-0}"

# ------------------------------------------------------------------ chunking
CHUNKS=()
if [ "$DURATION" -gt "$CHUNK_SECS" ]; then
  log "splitting ${DURATION}s of audio into ${CHUNK_SECS}s chunks"
  ffmpeg -nostdin -loglevel error -i "$AUDIO" -f segment -segment_time "$CHUNK_SECS" \
    -reset_timestamps 1 -c:a pcm_s16le "$TMP/chunk-%03d.wav" \
    || { printf '%s\n' "error: ffmpeg could not split the audio" >&2; exit 5; }
  while IFS= read -r f; do CHUNKS+=("$f"); done < <(find "$TMP" -maxdepth 1 -name 'chunk-*.wav' | sort)
else
  CHUNKS=("$AUDIO")
fi
[ "${#CHUNKS[@]}" -gt 0 ] || { printf '%s\n' "error: no audio chunks to transcribe" >&2; exit 5; }

# ------------------------------------------------------------------ transcribe
FULL="$TMP/transcript.txt"
: > "$FULL"
INDEX=0
for chunk in "${CHUNKS[@]}"; do
  INDEX=$((INDEX + 1))
  OFFSET=$(( (INDEX - 1) * CHUNK_SECS ))
  OUTCHUNK="$TMP/text-$INDEX.txt"
  log "transcribing chunk $INDEX/${#CHUNKS[@]} (offset ${OFFSET}s)"

  args=(transcribe --model "$MODEL_DIR/$MODEL" --input "$chunk")
  if [ "$TIMESTAMPS" -eq 1 ]; then args+=(--timestamps); fi
  # Parakeet v3 ignores --lang (it is multilingual without a prompt); models such as
  # nemotron-labs-unified-asr take a locale (fr, en, de, ..., auto).
  if [ -n "$LANG" ]; then args+=(--lang "$LANG"); fi

  if ! "$BIN" "${args[@]}" > "$OUTCHUNK" 2> "$TMP/stt-$INDEX.err" || [ ! -s "$OUTCHUNK" ]; then
    log "chunk $INDEX failed, retrying with VAD"
    if [ -f "$VAD_MODEL" ] && "$BIN" "${args[@]}" --vad --vad-model "$VAD_MODEL" \
        > "$OUTCHUNK" 2> "$TMP/stt-$INDEX.err" && [ -s "$OUTCHUNK" ]; then
      :
    else
      tail -n 8 "$TMP/stt-$INDEX.err" >&2 || true
      printf '%s\n' "error: transcription failed on chunk $INDEX (audio: $chunk)" >&2
      exit 5
    fi
  fi

  if [ "$TIMESTAMPS" -eq 1 ]; then
    printf '=== chunk %d (offset %ss) ===\n\n' "$INDEX" "$OFFSET" >> "$FULL"
  else
    if [ "$INDEX" -gt 1 ]; then printf '\n\n' >> "$FULL"; fi
  fi
  cat "$OUTCHUNK" >> "$FULL"
  printf '\n' >> "$FULL"
done

CHARS="$(wc -m < "$FULL" | tr -d ' ')"
if [ "${CHARS:-0}" -lt 20 ]; then
  printf '%s\n' "error: no speech detected in this video (transcript is empty)" >&2
  exit 5
fi

# ------------------------------------------------------------------ save
slug() {
  printf '%s' "$1" | tr -d '/\\:*?"<>|' | sed -e 's/[[:space:]]\{1,\}/ /g' -e 's/^ //' -e 's/ $//' \
    | cut -c 1-120
}
CREATED="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
SAVED="none"
SAVED_DIR=""

if [ "$OUT" = "none" ]; then
  log "not saving a file (--out none)"
else
  if [ -n "$OUT" ]; then
    SAVED="$OUT"
    SAVED_DIR="$(dirname "$OUT")"
  else
    if [ -n "${HOME:-}" ] && [ -d "$HOME/Downloads" ] && [ -w "$HOME/Downloads" ]; then
      SAVED_DIR="$HOME/Downloads"
    else
      # Never write into the current directory; fall back to a temp dir.
      SAVED_DIR="$(mktemp -d "$TMPBASE/youtube-stt-out.XXXXXX")"
      log "~/Downloads not available, saving into $SAVED_DIR"
    fi
    NAME="$(slug "${UPLOADER:-youtube} - ${TITLE:-$VIDEO_ID} [$VIDEO_ID]")"
    SAVED="$SAVED_DIR/$NAME.txt"
  fi
  mkdir -p "$SAVED_DIR"
  {
    printf 'title: %s\n' "${TITLE:-unknown}"
    printf 'video_id: %s\n' "$VIDEO_ID"
    printf 'channel: %s\n' "${UPLOADER:-unknown}"
    printf 'url: %s\n' "${CANON_URL:-$URL}"
    printf 'duration_sec: %s\n' "${DURATION:-unknown}"
    printf 'engine: parakeet-tdt-0.6b-v3 (parakeet.cpp)\n'
    printf 'model: %s\n' "$MODEL"
    printf 'chunks: %s\n' "${#CHUNKS[@]}"
    printf 'timestamps: %s\n' "$([ "$TIMESTAMPS" -eq 1 ] && echo yes || echo no)"
    printf 'transcribed_at: %s\n' "$CREATED"
    printf 'chars: %s\n' "$CHARS"
    printf '\n'
    cat "$FULL"
  } > "$SAVED"
  log "saved transcript: $SAVED"
fi

# ------------------------------------------------------------------ stdout
printf 'title: %s\n' "${TITLE:-unknown}"
printf 'video_id: %s\n' "$VIDEO_ID"
printf 'channel: %s\n' "${UPLOADER:-unknown}"
printf 'url: %s\n' "${CANON_URL:-$URL}"
printf 'duration: %s\n' "${DURATION}"
printf 'engine: parakeet-tdt-0.6b-v3\n'
printf 'model: %s\n' "$MODEL"
printf 'chunks: %s\n' "${#CHUNKS[@]}"
printf 'chars: %s\n' "$CHARS"
printf 'file: %s\n' "$SAVED"
printf '\n--- transcript ---\n'

# Without a file there is nothing to summarize from later, so always print the full text.
if [ "${CHARS:-0}" -le "$LONG_CHARS" ] || [ "$SAVED" = "none" ]; then
  cat "$FULL"
else
  head -c "$HEAD_CHARS" "$FULL" | sed -E 's/[[:space:]]+$//' | sed -E 's/ [^[:space:]]+$//'
  printf '\n\n[head preview only: full transcript is %s chars, saved at %s]\n' "$CHARS" "$SAVED"
  printf '[To answer: summarize from the full file (read it with the read tool); do not paste the whole transcript.]\n'
fi
