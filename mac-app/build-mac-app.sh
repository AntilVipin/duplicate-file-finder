#!/bin/bash
# Build "Duplicate File Finder.app" on macOS: compile the Swift source,
# bundle it, ad-hoc sign it, and install it into ~/Applications.
# Ad-hoc signing + building on your own Mac means Gatekeeper lets it run
# locally with no warnings. No network is used at build or run time.
set -euo pipefail
cd "$(dirname "$0")"

APP_NAME="Duplicate File Finder"
BUILD_DIR="${1:-$HOME/Applications}"
APP="$BUILD_DIR/$APP_NAME.app"
SRC="DuplicateFileFinder.swift"

# NOTE: -Onone is deliberate. swiftc -O/-Osize (Swift 6.0.3) miscompiles
# the across-Mac search-roots computation in this file (roots end up empty
# and the scan silently finds nothing). Unoptimized Swift is plenty fast
# here: hashing is CryptoKit, enumeration is Foundation.
echo "Compiling (this can take a minute)..."
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Universal binary when possible, native-only as fallback.
if swiftc -Onone -parse-as-library -target arm64-apple-macos13.0 "$SRC" -o /tmp/dff-arm64 2>/tmp/dff-arm64.log \
   && swiftc -Onone -parse-as-library -target x86_64-apple-macos13.0 "$SRC" -o /tmp/dff-x86_64 2>/tmp/dff-x86.log; then
    lipo -create /tmp/dff-arm64 /tmp/dff-x86_64 -output "$APP/Contents/MacOS/DuplicateFileFinder"
    echo "Built universal binary (Apple Silicon + Intel)."
else
    echo "Universal build unavailable, building native only."
    swiftc -Onone -parse-as-library "$SRC" -o "$APP/Contents/MacOS/DuplicateFileFinder"
fi
chmod +x "$APP/Contents/MacOS/DuplicateFileFinder"
cp Info.plist "$APP/Contents/Info.plist"

# App icon from icon.png (1024x1024), if present.
if [ -f icon.png ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    for size in 16 32 64 128 256 512; do
        sips -z $size $size icon.png --out "$ICONSET/icon_${size}x${size}.png" >/dev/null
        double=$((size * 2))
        sips -z $double $double icon.png --out "$ICONSET/icon_${size}x${size}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Ad-hoc sign and clear any quarantine flag so it runs locally.
codesign --force --deep --sign - "$APP"
xattr -cr "$APP" 2>/dev/null || true
codesign --verify --verbose=1 "$APP"

echo "Installed: $APP"
echo "Run it from ~/Applications, or: open \"$APP\""
