#!/bin/sh
# Builds ankikobo for the Kobo. Output: dist/ankikobo
# Tuned like KOReader's own Kobo build: ARMv7, Cortex-A9 scheduling, NEON.
set -e
ROOT=$(cd "$(dirname "$0")/.." && pwd)
docker build -q -t ankikobo-cross "$ROOT/build" >/dev/null
docker run --rm -v "$ROOT":/src -v "$HOME/.cargo/registry":/root/.cargo/registry -w /src/ankikobo \
  -e CARGO_TARGET_DIR=/src/ankikobo/target-arm \
  -e DESCRIPTORS_BIN=/src/ankikobo/target-arm/anki_descriptors.bin \
  -e CARGO_TARGET_ARMV7_UNKNOWN_LINUX_MUSLEABIHF_RUSTFLAGS="-C target-cpu=cortex-a9 -C target-feature=+crt-static" \
  -e CFLAGS_armv7_unknown_linux_musleabihf="-O2 -march=armv7-a -mtune=cortex-a9 -mfpu=neon -mfloat-abi=hard -mthumb" \
  ankikobo-cross sh -c "cargo build --release --bin ankikobo; s=\$?; chown -R $(id -u):$(id -g) /src/ankikobo/target-arm /root/.cargo/registry; exit \$s"
mkdir -p "$ROOT/dist"
cp "$ROOT/ankikobo/target-arm/armv7-unknown-linux-musleabihf/release/ankikobo" "$ROOT/dist/ankikobo"
ls -la "$ROOT/dist/ankikobo"
