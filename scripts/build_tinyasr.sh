#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="$HOME/.cargo/bin:$PATH"

TINYASR_DIR="$ROOT/vendor/tinyasr"
TINYASR_REPO="https://github.com/dkaraush/tinyasr.git"
TINYASR_COMMIT="8bdecc4d2bdd3eb53f3c7961372f8b102ea86dd0"

if [ ! -f "$TINYASR_DIR/Cargo.toml" ]; then
  echo "vendor/tinyasr not found; cloning pinned upstream commit $TINYASR_COMMIT..."
  mkdir -p "$ROOT/vendor"
  TMP_CLONE="$ROOT/vendor/.tinyasr-clone.$$"
  rm -rf "$TMP_CLONE"
  trap 'rm -rf "$TMP_CLONE"' EXIT
  git clone --filter=blob:none "$TINYASR_REPO" "$TMP_CLONE"
  git -C "$TMP_CLONE" checkout --detach "$TINYASR_COMMIT"
  # Preserve any CI-cached target/ directory if vendor/tinyasr already existed.
  if [ -d "$TINYASR_DIR/target" ]; then
    mv "$TINYASR_DIR/target" "$TMP_CLONE/target"
  fi
  rm -rf "$TINYASR_DIR"
  mv "$TMP_CLONE" "$TINYASR_DIR"
  trap - EXIT
fi

# Portable across all Apple Silicon Macs (M1/M2/M3/M4+): enables NEON, dotprod, fp16, lse
# without emitting M2-only ARMv8.6 instructions unconditionally.
# TinyASR still uses runtime feature detection for newer cores.
RUST_CPU="${RUST_TARGET_CPU:-apple-m1}"
RUST_TARGET="${RUST_TARGET:-aarch64-apple-darwin}"

echo "Building libtinyasr.a (target=${RUST_TARGET}, target-cpu=${RUST_CPU})..."
cd "$TINYASR_DIR"
CARGO_PROFILE_RELEASE_LTO=off \
CARGO_PROFILE_RELEASE_STRIP=symbols \
RUSTFLAGS="-C target-cpu=${RUST_CPU} -C opt-level=3 -C embed-bitcode=no" \
cargo build --release --target "$RUST_TARGET" --features c-api

BUILT_LIB="$TINYASR_DIR/target/${RUST_TARGET}/release/libtinyasr.a"
COMPAT_DIR="$TINYASR_DIR/target/release"
mkdir -p "$COMPAT_DIR"
cp -f "$BUILT_LIB" "$COMPAT_DIR/libtinyasr.a"

ls -lh "$COMPAT_DIR/libtinyasr.a"
