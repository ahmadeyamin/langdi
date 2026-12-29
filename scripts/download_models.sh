#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="$ROOT/models"
BASE="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

HELPERS_ONLY=false
for arg in "$@"; do
  case "$arg" in
    --helpers-only)
      HELPERS_ONLY=true
      ;;
    -h|--help)
      echo "Usage: $0 [--helpers-only]"
      echo "  --helpers-only  Download only the 3 tiny core helpers bundled into Langdi.app (~7.1 MB)."
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

expected_sha256() {
  case "$1" in
    silero_vad.onnx) echo "f6f4407b41e05e277e7f5cfd9b9ae957b1dfe763c6076a934734c0b448e09b31" ;;
    tinylid.bin)     echo "fd4535843d26625a3267b5ca269e145007c62188da718672930bb409653e64bc" ;;
    tinypar.tpar)    echo "0a1d94dd4580a67ba3a38946ff66681e2640bf02e411604410a12b6103896ac9" ;;
    *)               echo "" ;;
  esac
}

verify_checksum() {
  local file="$1"
  local name="$2"
  local expected
  expected="$(expected_sha256 "$name")"
  if [ -z "$expected" ]; then
    return 0
  fi
  local actual
  actual="$(shasum -a 256 "$file" | awk '{print $1}')"
  if [ "$actual" != "$expected" ]; then
    echo "ERROR: SHA-256 mismatch for $name!" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    rm -f "$file"
    return 1
  fi
}

mkdir -p "$MODELS_DIR"

if [ "$HELPERS_ONLY" = true ]; then
  FILES=(silero_vad.onnx tinylid.bin tinypar.tpar)
else
  FILES=(silero_vad.onnx tinylid.bin tinypar.tpar en-ru-uk.tzf bn.tzf)
fi

for name in "${FILES[@]}"; do
  dest="$MODELS_DIR/$name"
  if [ -f "$dest" ]; then
    verify_checksum "$dest" "$name"
    echo "Verified existing: $name"
    continue
  fi

  echo "Downloading $name.gz..."
  tmp_gz="$MODELS_DIR/.${name}.gz.tmp.$$"
  tmp_out="$MODELS_DIR/.${name}.tmp.$$"
  trap 'rm -f "$tmp_gz" "$tmp_out"' EXIT

  curl -fsSL --retry 3 --retry-delay 2 -o "$tmp_gz" "$BASE/$name.gz"
  gunzip -c "$tmp_gz" > "$tmp_out"
  rm -f "$tmp_gz"
  verify_checksum "$tmp_out" "$name"
  mv -f "$tmp_out" "$dest"
  trap - EXIT
done

ls -lh "$MODELS_DIR"
