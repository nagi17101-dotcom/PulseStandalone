#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
app="$PWD/build/DerivedData/Build/Products/Release-iphoneos/Pulse.app"
test -x "$app/Pulse"
xcrun lipo "$app/Pulse" -verify_arch arm64
plutil -lint "$app/Info.plist"
if codesign -d "$app" 2>/dev/null; then
  echo "Expected an unsigned app" >&2
  exit 1
fi
stage="$(mktemp -d "$PWD/build/staging.XXXXXX")"
mkdir "$stage/Payload"
ditto --norsrc --noextattr "$app" "$stage/Payload/Pulse.app"
(
  cd "$stage"
  /usr/bin/zip -q -X -r -y Pulse-unsigned.ipa Payload
)
mv -f "$stage/Pulse-unsigned.ipa" build/Pulse-unsigned.ipa
python3 scripts/verify.py ipa
shasum -a 256 build/Pulse-unsigned.ipa
