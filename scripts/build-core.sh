#!/usr/bin/env bash
# Builds coura-core for the iOS simulator and generates its Swift binding.
#
# Run on a Mac (locally or in CI). Prerequisites:
#   rustup target add aarch64-apple-ios-sim aarch64-apple-ios
#   protoc (for libsignal): `brew install protobuf`
#
# Output, where the Xcode project (ios/project.yml) expects it:
#   ios/Libs/libcoura_core.a          static library (the core and everything it uses)
#   ios/Generated/coura.swift         Swift side of the binding, compiled into the app
#   ios/Generated/include/            C header + module map the binding imports (couraFFI)
#
# TARGET=aarch64-apple-ios builds for a real iPhone instead of the simulator.

set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
TARGET=${TARGET:-aarch64-apple-ios-sim}
PROFILE=${PROFILE:-debug}

if [ -z "${PROTOC:-}" ]; then export PROTOC="$(command -v protoc)"; fi
echo "==> protoc: $PROTOC"

cd core/crates/coura-core
echo "==> Building coura-core for $TARGET ($PROFILE)"
if [ "$PROFILE" = "release" ]; then
    cargo build --lib --release --target "$TARGET"
else
    cargo build --lib --target "$TARGET"
fi

echo "==> Generating the Swift binding"
rm -rf "$ROOT/ios/Generated"
cargo run -q --bin uniffi-bindgen -- generate uniffi/coura.udl \
    --language swift --out-dir "$ROOT/ios/Generated" --no-format

# The Swift file is compiled with the app; the header and module map are found through
# SWIFT_INCLUDE_PATHS, under the name Clang expects (module.modulemap).
mkdir -p "$ROOT/ios/Generated/include"
mv "$ROOT/ios/Generated/couraFFI.h" "$ROOT/ios/Generated/include/"
mv "$ROOT/ios/Generated/couraFFI.modulemap" "$ROOT/ios/Generated/include/module.modulemap"

mkdir -p "$ROOT/ios/Libs"
cp "$ROOT/core/target/$TARGET/$PROFILE/libcoura_core.a" "$ROOT/ios/Libs/"
echo "==> Done: ios/Libs/libcoura_core.a, ios/Generated/"
