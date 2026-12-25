#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
crate="$root/rust/pulse-dvt-core"
target=aarch64-apple-ios
export CARGO_TARGET_DIR="$root/build/cargo"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
mkdir -p build
xcrun --sdk macosx swiftc ios/PulseApp/DeviceEndpoint.swift scripts/EndpointTests.swift -o build/endpoint-tests
build/endpoint-tests -AppleLocale tr_TR
build/endpoint-tests -AppleLocale en_US
xcrun --sdk macosx swiftc ios/PulseApp/Session.swift scripts/ReportTests.swift -o build/report-tests
build/report-tests
# Inspect rustc's own LLVM objects with the matching reader. Apple's nm
# may lag the LLVM version used to build compiler_builtins.
rustup component add llvm-tools-preview
host="$(rustc -vV | sed -n 's/^host: //p')"
nm="$(rustc --print sysroot)/lib/rustlib/$host/bin/llvm-nm"
test -x "$nm"
(
  cd "$crate"
  if [[ ! -f Cargo.lock ]]; then cargo generate-lockfile; fi
  cargo tree --locked --target "$target" -e normal,build --prefix none > "$root/build/dependencies.txt"
  if grep -E '^(openssl(-sys|-src)?|native-tls|tokio-openssl|aws-lc-(sys|rs)) v' "$root/build/dependencies.txt"; then
    echo "Unexpected TLS backend" >&2
    exit 1
  fi
  grep '^ring v' "$root/build/dependencies.txt"
  cargo test --locked --lib
  CARGO_PROFILE_RELEASE_LTO=off SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)" cargo build --locked --release --target "$target" --lib
)
lib="$CARGO_TARGET_DIR/$target/release/libpulse_dvt.a"
xcrun lipo "$lib" -verify_arch arm64
"$nm" --extern-only --defined-only "$lib" > build/symbols.txt
for name in pulse_validate pulse_start pulse_mock pulse_snapshot pulse_tcp_error pulse_app_name pulse_frames pulse_single_frames pulse_apps pulse_want_icons pulse_icon pulse_launch pulse_launch_status pulse_game_status pulse_calibrate pulse_calibration_count pulse_calibration pulse_set_powers pulse_stop; do
  grep -E "[[:space:]]_?${name}$" build/symbols.txt
done
xcrun --sdk iphoneos clang -target arm64-apple-ios17.0 -x objective-c -fsyntax-only \
  -I "$crate/include" ios/PulseApp/Pulse-Bridging-Header.h
if [[ -d PulseDVT.xcframework ]]; then rm -rf -- "$root/PulseDVT.xcframework"; fi
xcodebuild -create-xcframework -library "$lib" -headers "$crate/include" \
  -output "$root/PulseDVT.xcframework"
test -f PulseDVT.xcframework/ios-arm64/Headers/PulseDVT.h
cmp "$crate/include/PulseDVT.h" PulseDVT.xcframework/ios-arm64/Headers/PulseDVT.h
