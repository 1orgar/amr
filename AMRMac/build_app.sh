#!/bin/bash
set -e

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
DIR="$SCRIPT_DIR"
ROOT_DIR="$( cd "$SCRIPT_DIR/.." && pwd )"
APP_NAME="Audio & Music Remote"
BUILD_DIR="$SCRIPT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE="$ROOT_DIR/build/ModuleCache"
ENTITLEMENTS_PLIST="$SCRIPT_DIR/Entitlements.plist"

echo "🍎 Building 100% Pure Swift macOS Server: $APP_NAME.app..."

rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
mkdir -p "$MODULE_CACHE"
touch "$BUILD_DIR/.metadata_never_index"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SDK_PATH="$(xcrun --show-sdk-path)"

echo "🔄 Assembling Web/* assets..."
if [ -f "$SCRIPT_DIR/Tools/sync_web_ui.py" ]; then
    python3 "$SCRIPT_DIR/Tools/sync_web_ui.py"
elif [ -f "$ROOT_DIR/Tools/sync_web_ui.py" ]; then
    python3 "$ROOT_DIR/Tools/sync_web_ui.py"
fi

echo "⚡ Compiling Universal2 CoreAudio HAL Hi-Res Bridge (AMRHiResBridge.driver)..."
DRIVER_BUNDLE="$RESOURCES_DIR/AMRHiResBridge.driver"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"
cp "$SCRIPT_DIR/Sources/AMRHiResBridgeDriver/Info.plist" "$DRIVER_BUNDLE/Contents/Info.plist"
DRIVER_SRC_SHA256="$(cat $(find "$SCRIPT_DIR/Sources/AMRHiResBridgeDriver" -maxdepth 1 \( -name "*.c" -o -name "*.h" \) | LC_ALL=C sort) | shasum -a 256 | awk '{print $1}')"
/usr/libexec/PlistBuddy -c "Delete :AMRDriverSourceSHA256" "$DRIVER_BUNDLE/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :AMRDriverSourceSHA256 string $DRIVER_SRC_SHA256" "$DRIVER_BUNDLE/Contents/Info.plist"
xcrun clang -O3 -Wall -Wextra -Werror \
    -isysroot "$SDK_PATH" \
    -bundle \
    -arch arm64 -arch x86_64 \
    -mmacosx-version-min=14.0 \
    -framework CoreAudio \
    -framework CoreFoundation \
    "$SCRIPT_DIR/Sources/AMRHiResBridgeDriver/AMRHiResBridge.c" \
    -o "$DRIVER_BUNDLE/Contents/MacOS/AMRHiResBridge"
chmod +x "$DRIVER_BUNDLE/Contents/MacOS/AMRHiResBridge"

HOST_ARCH="${AMR_TARGET_ARCH:-$(uname -m)}"
echo "⚡ Compiling SDM7 SIMD C kernels (-O3, target=${HOST_ARCH}-apple-macosx14.0)..."
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target "${HOST_ARCH}-apple-macosx14.0" \
    -I "$SCRIPT_DIR/Sources/CAtomicPrimitives/include" \
    -c "$SCRIPT_DIR/Sources/CAtomicPrimitives/shim.c" \
    -o "$BUILD_DIR/sdm7_neon.o"
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target "${HOST_ARCH}-apple-macosx14.0" \
    -I "$SCRIPT_DIR/Sources/CAtomicPrimitives/include" \
    -c "$SCRIPT_DIR/Sources/CAtomicPrimitives/sdmp_probe.c" \
    -o "$BUILD_DIR/sdmp_probe.o"

echo "⚡ Compiling Swift sources with swiftc (target=${HOST_ARCH}-apple-macosx14.0)..."
SWIFT_SOURCES=()
while IFS= read -r -d '' file; do
    SWIFT_SOURCES+=("$file")
done < <(find "$SCRIPT_DIR/Sources/AMRMac" -name "*.swift" -print0)

swiftc -parse-as-library \
    -O -whole-module-optimization \
    -sdk "$SDK_PATH" \
    -module-cache-path "$MODULE_CACHE" \
    -target "${HOST_ARCH}-apple-macosx14.0" \
    -I "$SCRIPT_DIR/Sources/CAtomicPrimitives/include" \
    -framework Cocoa \
    -framework ApplicationServices \
    -framework Network \
    -framework ScriptingBridge \
    -framework iTunesLibrary \
    -framework CoreImage \
    -framework CoreAudio \
    -framework AudioToolbox \
    -framework AVFoundation \
    -framework Metal \
    -framework Accelerate \
    -framework NaturalLanguage \
    -framework PDFKit \
    -framework CryptoKit \
    -framework Security \
    -framework ServiceManagement \
    "$BUILD_DIR/sdm7_neon.o" \
    "$BUILD_DIR/sdmp_probe.o" \
    "${SWIFT_SOURCES[@]}" \
    -o "$MACOS_DIR/$APP_NAME"

# Copy Web UI Assets into App Bundle
if [ -d "$SCRIPT_DIR/Web" ]; then
    echo "📦 Packaging Web UI assets into Resources/Web..."
    mkdir -p "$RESOURCES_DIR/Web"
    cp -R "$SCRIPT_DIR/Web/"* "$RESOURCES_DIR/Web/"
    rm -rf "$RESOURCES_DIR/Web/src"
fi

# Copy Icon & MusicKit Auth Key
if [ -f "$ROOT_DIR/SharedAssets/Icons/macOS/AppIcon.icns" ]; then
    cp "$ROOT_DIR/SharedAssets/Icons/macOS/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
elif [ -d "$ROOT_DIR/SharedAssets/Assets.xcassets/AppIcon.appiconset" ]; then
    ICONSET_TMP="$BUILD_DIR/AppIcon.iconset"
    rm -rf "$ICONSET_TMP"
    mkdir -p "$ICONSET_TMP"
    for f in "$ROOT_DIR/SharedAssets/Assets.xcassets/AppIcon.appiconset"/mac_icon_*.png; do
        cp "$f" "$ICONSET_TMP/$(basename "$f" | sed 's/^mac_//')"
    done
    iconutil -c icns "$ICONSET_TMP" -o "$RESOURCES_DIR/AppIcon.icns"
    rm -rf "$ICONSET_TMP"
fi
if [ ! -s "$RESOURCES_DIR/AppIcon.icns" ]; then
    echo "❌ Missing AppIcon.icns in bundle Resources!"
    exit 1
fi
if [ -f "$ROOT_DIR/SharedAssets/Icons/macOS/icon_256x256.png" ]; then
    cp "$ROOT_DIR/SharedAssets/Icons/macOS/icon_256x256.png" "$RESOURCES_DIR/icon.png"
elif [ -f "$ROOT_DIR/SharedAssets/Assets.xcassets/AppIcon.appiconset/mac_icon_256x256.png" ]; then
    cp "$ROOT_DIR/SharedAssets/Assets.xcassets/AppIcon.appiconset/mac_icon_256x256.png" "$RESOURCES_DIR/icon.png"
fi
# Ensure private key is NEVER bundled inside the .app Resources or copied to Application Support
rm -f "$RESOURCES_DIR"/AuthKey_*.p8
rm -f "$HOME/Library/Application Support/AMR/AuthKey_MJHWRCSZHH.p8" "$HOME/Library/Application Support/AppleMusicRemoteMac/AuthKey_MJHWRCSZHH.p8"
if [ -f "$ROOT_DIR/AuthKey_MJHWRCSZHH.p8" ]; then
    echo "🎟️ Minting pre-signed public MusicKit Developer JWT into Resources/musickit_dev_token.jwt..."
    xcrun swift -module-cache-path "$MODULE_CACHE" - "$ROOT_DIR/AuthKey_MJHWRCSZHH.p8" "$RESOURCES_DIR/musickit_dev_token.jwt" << 'SWIFTEOF'
import Foundation
import CryptoKit

let args = CommandLine.arguments
guard args.count >= 3 else { exit(1) }
let pem = try String(contentsOfFile: args[1], encoding: .utf8)
let cleaned = pem
    .replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
    .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
    .replacingOccurrences(of: "\n", with: "")
    .replacingOccurrences(of: "\r", with: "")
    .trimmingCharacters(in: .whitespacesAndNewlines)
guard let der = Data(base64Encoded: cleaned) else { exit(1) }
let key = try P256.Signing.PrivateKey(derRepresentation: der)
func b64url(_ d: Data) -> String {
    d.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
let now = Int(Date().timeIntervalSince1970)
let exp = now + 86400 * 180
let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": "MJHWRCSZHH"])
let payload = try JSONSerialization.data(withJSONObject: ["iss": "886CSW93R8", "iat": now, "exp": exp])
let signingInput = "\(b64url(header)).\(b64url(payload))"
let sig = try key.signature(for: Data(signingInput.utf8))
let jwt = "\(signingInput).\(b64url(sig.rawRepresentation))"
try jwt.write(toFile: args[2], atomically: true, encoding: .utf8)
SWIFTEOF
else
    echo "ℹ️ AuthKey_MJHWRCSZHH.p8 not found on build host; building without pre-signed dev token"
fi

# Resolve latest Git Commit for Info.plist
GIT_COMMIT_SHORT="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo "7278dab")"
GIT_COMMIT_DATE="$(git -C "$ROOT_DIR" log -1 --format="%cs" 2>/dev/null || echo "2026-11-04")"

# Create Info.plist
cat << EOF > "$CONTENTS_DIR/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>Audio &amp; Music Remote</string>
    <key>CFBundleDisplayName</key>
    <string>AMR — Audio &amp; Music Remote</string>
    <key>CFBundleIdentifier</key>
    <string>org.ksholokhov.amr.mac</string>
    <key>CFBundleVersion</key>
    <string>3.1.1</string>
    <key>CFBundleShortVersionString</key>
    <string>3.1.1</string>
    <key>AMRGitCommit</key>
    <string>$GIT_COMMIT_SHORT</string>
    <key>AMRGitCommitDate</key>
    <string>$GIT_COMMIT_DATE</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>Audio &amp; Music Remote</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSFileQuarantineEnabled</key>
    <false/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppleMusicUsageDescription</key>
    <string>AMR — Audio &amp; Music Remote needs access to your media library to control playback and browse your collection.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>AMR — Audio &amp; Music Remote needs permission to control the Music app.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>AMR — Audio &amp; Music Remote needs audio capture access to perform real-time spectral quality verification and studio DSP processing.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>AMR — Audio &amp; Music Remote uses microphone access for Room Acoustic Auto-PEQ measurement (Continuity iPhone or USB calibration microphone) and real-time spectral verification.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>AMR — Audio &amp; Music Remote uses the local network for Web UI, UPnP/DLNA, and mobile remote control.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_amr._tcp</string>
        <string>_musc._tcp</string>
        <string>_sdmlink._tcp</string>
    </array>
</dict>
</plist>
EOF

chmod +x "$MACOS_DIR/$APP_NAME"

# Strip Finder .DS_Store and extended attributes so strict codesign / notarization never fails
find "$APP_BUNDLE" -name ".DS_Store" -delete 2>/dev/null || true
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

# Prefer Developer ID Application if installed, otherwise Apple Development, otherwise ad-hoc
DEV_ID_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -n 1 | awk -F'"' '{print $2}')
DEV_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | head -n 1 | awk -F'"' '{print $2}')
if [ -n "$DEV_ID_IDENTITY" ]; then
    echo "🔏 Signing macOS App & Hi-Res HAL Driver with Developer ID Application: $DEV_ID_IDENTITY"
    codesign --force --options runtime --timestamp -s "$DEV_ID_IDENTITY" "$DRIVER_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime -s "$DEV_ID_IDENTITY" "$DRIVER_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime -s - "$DRIVER_BUNDLE"
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS_PLIST" -s "$DEV_ID_IDENTITY" "$APP_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" -s "$DEV_ID_IDENTITY" "$APP_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" -s - "$APP_BUNDLE"
elif [ -n "$DEV_IDENTITY" ]; then
    echo "🔏 Signing macOS App & Hi-Res HAL Driver with Apple Developer identity: $DEV_IDENTITY"
    codesign --force --options runtime -s "$DEV_IDENTITY" "$DRIVER_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime -s - "$DRIVER_BUNDLE"
    codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" -s "$DEV_IDENTITY" "$APP_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" -s - "$APP_BUNDLE"
else
    echo "🔏 Signing macOS App & Hi-Res HAL Driver ad-hoc with hardened runtime & entitlements..."
    codesign --force --options runtime -s - "$DRIVER_BUNDLE"
    codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" -s - "$APP_BUNDLE"
fi

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
fi

echo "✅ Pure Swift macOS App built successfully at:"
echo "👉 $APP_BUNDLE"
