#!/bin/bash
set -euo pipefail

# ==============================================================================
# AMR — Audio & Music Remote - Universal DMG Builder (Intel x86_64 + Apple Silicon arm64)
# ==============================================================================

ROOT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
MAC_DIR="$ROOT_DIR/AMRMac"
BUILD_DIR="$MAC_DIR/build"
APP_NAME="Audio & Music Remote"
BIN_STEM="amr-universal"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
MODULE_CACHE="$BUILD_DIR/ModuleCache"
DMG_STAGING="$BUILD_DIR/dmg_staging"
DMG_NAME="AMR-Universal.dmg"
DMG_OUTPUT="$ROOT_DIR/$DMG_NAME"
ENTITLEMENTS_PLIST="$MAC_DIR/Entitlements.plist"

REQUIRE_NOTARIZATION="${REQUIRE_NOTARIZATION:-0}"
for arg in "$@"; do
    case "$arg" in
        --notarize|--require-notarization)
            REQUIRE_NOTARIZATION=1
            ;;
    esac
done

echo "=========================================================="
echo "🚀 Building Universal macOS Application & DMG for AMR"
echo "   Architectures: arm64 (Apple Silicon) + x86_64 (Intel)"
echo "=========================================================="

rm -rf "$BUILD_DIR" "$DMG_OUTPUT"
mkdir -p "$MACOS_DIR"
mkdir -p "$RESOURCES_DIR"
mkdir -p "$MODULE_CACHE"
mkdir -p "$DMG_STAGING"
touch "$BUILD_DIR/.metadata_never_index"

DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export DEVELOPER_DIR
SDK_PATH="$(xcrun --show-sdk-path)"

echo "🔄 Assembling Web/* assets..."
if [ -f "$MAC_DIR/Tools/sync_web_ui.py" ]; then
    python3 "$MAC_DIR/Tools/sync_web_ui.py"
elif [ -f "$ROOT_DIR/Tools/sync_web_ui.py" ]; then
    python3 "$ROOT_DIR/Tools/sync_web_ui.py"
fi

SWIFT_SOURCES=()
while IFS= read -r -d '' file; do
    SWIFT_SOURCES+=("$file")
done < <(find "$MAC_DIR/Sources/AMRMac" -name "*.swift" -print0)


FRAMEWORKS=(
    -I "$MAC_DIR/Sources/CAtomicPrimitives/include"
    -framework Cocoa
    -framework ApplicationServices
    -framework Network
    -framework ScriptingBridge
    -framework iTunesLibrary
    -framework CoreImage
    -framework CoreAudio
    -framework AudioToolbox
    -framework AVFoundation
    -framework Metal
    -framework Accelerate
    -framework NaturalLanguage
    -framework PDFKit
    -framework CryptoKit
    -framework Security
    -framework ServiceManagement
)

echo "⚡ Compiling Universal2 CoreAudio HAL Hi-Res Bridge (AMRHiResBridge.driver)..."
DRIVER_BUNDLE="$RESOURCES_DIR/AMRHiResBridge.driver"
mkdir -p "$DRIVER_BUNDLE/Contents/MacOS"
cp "$MAC_DIR/Sources/AMRHiResBridgeDriver/Info.plist" "$DRIVER_BUNDLE/Contents/Info.plist"
DRIVER_SRC_SHA256="$(cat $(find "$MAC_DIR/Sources/AMRHiResBridgeDriver" -maxdepth 1 \( -name "*.c" -o -name "*.h" \) | LC_ALL=C sort) | shasum -a 256 | awk '{print $1}')"
/usr/libexec/PlistBuddy -c "Delete :AMRDriverSourceSHA256" "$DRIVER_BUNDLE/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :AMRDriverSourceSHA256 string $DRIVER_SRC_SHA256" "$DRIVER_BUNDLE/Contents/Info.plist"
xcrun clang -O3 -Wall -Wextra -Werror \
    -isysroot "$SDK_PATH" \
    -bundle \
    -arch arm64 -arch x86_64 \
    -mmacosx-version-min=14.0 \
    -framework CoreAudio \
    -framework CoreFoundation \
    "$MAC_DIR/Sources/AMRHiResBridgeDriver/AMRHiResBridge.c" \
    -o "$DRIVER_BUNDLE/Contents/MacOS/AMRHiResBridge"
chmod +x "$DRIVER_BUNDLE/Contents/MacOS/AMRHiResBridge"

echo "🔨 Compiling for arm64 (Apple Silicon)..."
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target arm64-apple-macosx14.0 \
    -I "$MAC_DIR/Sources/CAtomicPrimitives/include" \
    -c "$MAC_DIR/Sources/CAtomicPrimitives/shim.c" \
    -o "$BUILD_DIR/sdm7_neon-arm64.o"
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target arm64-apple-macosx14.0 \
    -I "$MAC_DIR/Sources/CAtomicPrimitives/include" \
    -c "$MAC_DIR/Sources/CAtomicPrimitives/sdmp_probe.c" \
    -o "$BUILD_DIR/sdmp_probe-arm64.o"
swiftc -parse-as-library \
    -O -whole-module-optimization \
    -sdk "$SDK_PATH" \
    -module-cache-path "$MODULE_CACHE" \
    -target arm64-apple-macosx14.0 \
    "${FRAMEWORKS[@]}" \
    "$BUILD_DIR/sdm7_neon-arm64.o" \
    "$BUILD_DIR/sdmp_probe-arm64.o" \
    "${SWIFT_SOURCES[@]}" \
    -o "$BUILD_DIR/${BIN_STEM}-arm64"

echo "🔨 Compiling for x86_64 (Intel)..."
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target x86_64-apple-macosx14.0 \
    -I "$MAC_DIR/Sources/CAtomicPrimitives/include" \
    -c "$MAC_DIR/Sources/CAtomicPrimitives/shim.c" \
    -o "$BUILD_DIR/sdm7_neon-x86_64.o"
xcrun clang -O3 \
    -isysroot "$SDK_PATH" \
    -target x86_64-apple-macosx14.0 \
    -I "$MAC_DIR/Sources/CAtomicPrimitives/include" \
    -c "$MAC_DIR/Sources/CAtomicPrimitives/sdmp_probe.c" \
    -o "$BUILD_DIR/sdmp_probe-x86_64.o"
swiftc -parse-as-library \
    -O -whole-module-optimization \
    -sdk "$SDK_PATH" \
    -module-cache-path "$MODULE_CACHE" \
    -target x86_64-apple-macosx14.0 \
    "${FRAMEWORKS[@]}" \
    "$BUILD_DIR/sdm7_neon-x86_64.o" \
    "$BUILD_DIR/sdmp_probe-x86_64.o" \
    "${SWIFT_SOURCES[@]}" \
    -o "$BUILD_DIR/${BIN_STEM}-x86_64"

echo "🧬 Merging with lipo into Universal 2 binary..."
lipo -create \
    "$BUILD_DIR/${BIN_STEM}-arm64" \
    "$BUILD_DIR/${BIN_STEM}-x86_64" \
    -output "$MACOS_DIR/$APP_NAME"

lipo -info "$MACOS_DIR/$APP_NAME"

echo "📦 Packaging bundle resources..."
if [ -d "$MAC_DIR/Web" ]; then
    mkdir -p "$RESOURCES_DIR/Web"
    cp -R "$MAC_DIR/Web/"* "$RESOURCES_DIR/Web/"
    rm -rf "$RESOURCES_DIR/Web/src"
fi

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
    echo "ℹ️ AuthKey_MJHWRCSZHH.p8 not found on build host; building DMG without pre-signed dev token"
fi

GIT_COMMIT_SHORT="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo "7278dab")"
GIT_COMMIT_DATE="$(git -C "$ROOT_DIR" log -1 --format="%cs" 2>/dev/null || echo "2026-11-04")"

cat << PLIST > "$CONTENTS_DIR/Info.plist"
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
    <string>3.1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>3.1.0</string>
    <key>AMRGitCommit</key>
    <string>$GIT_COMMIT_SHORT</string>
    <key>AMRGitCommitDate</key>
    <string>$GIT_COMMIT_DATE</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleSignature</key>
    <string>????</string>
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
    <string>AMR — Audio &amp; Music Remote requires AppleEvents permission to control Music.app playback.</string>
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
PLIST

chmod +x "$MACOS_DIR/$APP_NAME"

echo "🧹 Stripping Finder .DS_Store and extended attributes before signing..."
find "$APP_BUNDLE" -name ".DS_Store" -delete 2>/dev/null || true
xattr -cr "$APP_BUNDLE" 2>/dev/null || true

SIGN_IDENTITY="${APPLE_SIGN_IDENTITY:-}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep "Developer ID Application" | head -n 1 | awk -F'"' '{print $2}' || true)"
fi
if [ -z "$SIGN_IDENTITY" ] && [ "$REQUIRE_NOTARIZATION" != "1" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | grep "Apple Development" | head -n 1 | awk -F'"' '{print $2}' || true)"
fi

if [ "$REQUIRE_NOTARIZATION" = "1" ] && [[ "$SIGN_IDENTITY" != *"Developer ID Application"* ]]; then
    echo "❌ ERROR: Сертификат 'Developer ID Application' не найден в Связке ключей!"
    echo "   Apple Notary Service принимает только сборки, подписанные 'Developer ID Application'."
    echo "   Откройте Xcode → Settings (⌘,) → Accounts → Manage Certificates… → '+' → Developer ID Application."
    exit 1
fi

if [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
    echo "🔏 Signing Universal .app & Hi-Res HAL Driver with Developer ID Application (Hardened Runtime + Secure Timestamp):"
    echo "   Identity: $SIGN_IDENTITY"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$DRIVER_BUNDLE"
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS_PLIST" --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
    echo "🔍 Verifying strict code signature of .app bundle..."
    codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
elif [ -n "$SIGN_IDENTITY" ]; then
    echo "🔏 Signing with development identity: $SIGN_IDENTITY"
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$DRIVER_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --sign "$SIGN_IDENTITY" "$DRIVER_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --sign - "$DRIVER_BUNDLE"
    codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS_PLIST" --sign "$SIGN_IDENTITY" "$APP_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" --sign "$SIGN_IDENTITY" "$APP_BUNDLE" 2>/dev/null \
        || codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" --sign - "$APP_BUNDLE"
else
    echo "🔏 Ad-hoc codesigning Universal binary with hardened runtime & entitlements..."
    codesign --force --options runtime --sign - "$DRIVER_BUNDLE"
    codesign --force --options runtime --entitlements "$ENTITLEMENTS_PLIST" --sign - "$APP_BUNDLE"
fi

echo "🎨 Rendering Retina @1x/@2x DMG installer background in AMR style..."
DMG_BG_DIR="$DMG_STAGING/.background"
mkdir -p "$DMG_BG_DIR"
xcrun swift -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/Tools/generate_dmg_background.swift" \
    "$BUILD_DIR/dmg_bg_1x.png" \
    "$BUILD_DIR/dmg_bg_2x.png"
tiffutil -cathidpicheck "$BUILD_DIR/dmg_bg_1x.png" "$BUILD_DIR/dmg_bg_2x.png" -out "$DMG_BG_DIR/background.tiff"
rm -f "$BUILD_DIR/dmg_bg_1x.png" "$BUILD_DIR/dmg_bg_2x.png"

echo "📦 Staging DMG layout & custom volume icon..."
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
cp "$RESOURCES_DIR/AppIcon.icns" "$DMG_STAGING/.VolumeIcon.icns"
find "$DMG_STAGING" -name ".DS_Store" -delete 2>/dev/null || true

DMG_VOL_NAME="Audio & Music Remote"
DMG_MOUNT_POINT="/Volumes/$DMG_VOL_NAME"
DMG_RW="$BUILD_DIR/${BIN_STEM}-rw.dmg"
rm -f "$DMG_RW"
hdiutil detach "$DMG_MOUNT_POINT" -force >/dev/null 2>&1 || true

echo "💿 Creating writable HFS+ staging image for Finder window styling..."
hdiutil create \
    -volname "$DMG_VOL_NAME" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDRW \
    -fs HFS+ \
    "$DMG_RW"

ATTACH_INFO="$(hdiutil attach -readwrite -noverify -noautoopen -mountpoint "$DMG_MOUNT_POINT" "$DMG_RW")"
DMG_DEV="$(echo "$ATTACH_INFO" | awk 'NR==1{print $1}')"

cleanup_dmg_mount() {
    if [ -n "${DMG_DEV:-}" ]; then
        hdiutil detach "$DMG_DEV" -force >/dev/null 2>&1 || hdiutil detach "$DMG_MOUNT_POINT" -force >/dev/null 2>&1 || true
    fi
}
trap cleanup_dmg_mount EXIT

echo "✨ Writing deterministic Finder .DS_Store layout (660x428 Retina canvas, drag-to-Applications pedestals)..."
xcrun swift -module-cache-path "$MODULE_CACHE" "$ROOT_DIR/Tools/configure_dmg_dsstore.swift" \
    "$DMG_MOUNT_POINT" \
    "$DMG_VOL_NAME" \
    "$APP_NAME.app"

if xcrun -f SetFile >/dev/null 2>&1; then
    xcrun SetFile -a V "$DMG_MOUNT_POINT/.background" "$DMG_MOUNT_POINT/.VolumeIcon.icns" "$DMG_MOUNT_POINT/.DS_Store" || true
    xcrun SetFile -a C "$DMG_MOUNT_POINT" || true
fi
rm -rf "$DMG_MOUNT_POINT/.fseventsd" 2>/dev/null || true
sync

echo "💿 Detaching & compressing final UDZO disk image ($DMG_OUTPUT)..."
hdiutil detach "$DMG_DEV" -force
DMG_DEV=""
trap - EXIT

hdiutil convert "$DMG_RW" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "$DMG_OUTPUT"

rm -rf "$DMG_STAGING" "$DMG_RW"

# Sign the DMG container itself when Developer ID Application is available
if [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
    echo "🔏 Signing DMG container with Developer ID Application..."
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_OUTPUT"
    codesign --verify --verbose=2 "$DMG_OUTPUT"
fi

# Apple Notarization & Stapling when Developer ID credentials are configured
NOTARIZED_OK=0
if [[ "$SIGN_IDENTITY" == *"Developer ID Application"* ]]; then
    NOTARY_PROFILE="${APPLE_NOTARIZE_KEYCHAIN_PROFILE:-}"
    if [ -z "$NOTARY_PROFILE" ] && [ "$REQUIRE_NOTARIZATION" = "1" ]; then
        if [ -z "${APPLE_NOTARIZE_API_KEY_PATH:-}" ] && [ -z "${APPLE_NOTARIZE_APPLE_ID:-}" ]; then
            NOTARY_PROFILE="AMR-Notary"
        fi
    fi

    NOTARY_AUTH_ARGS=()
    if [ -n "$NOTARY_PROFILE" ]; then
        echo "🛡️ Submitting DMG to Apple Notary Service (Keychain profile: $NOTARY_PROFILE)..."
        NOTARY_AUTH_ARGS=(--keychain-profile "$NOTARY_PROFILE")
    elif [ -n "${APPLE_NOTARIZE_API_KEY_PATH:-}" ] && [ -n "${APPLE_NOTARIZE_API_KEY_ID:-}" ] && [ -n "${APPLE_NOTARIZE_API_ISSUER_ID:-}" ]; then
        echo "🛡️ Submitting DMG to Apple Notary Service (App Store Connect API Key: $APPLE_NOTARIZE_API_KEY_ID)..."
        NOTARY_AUTH_ARGS=(
            --key "$APPLE_NOTARIZE_API_KEY_PATH"
            --key-id "$APPLE_NOTARIZE_API_KEY_ID"
            --issuer "$APPLE_NOTARIZE_API_ISSUER_ID"
        )
    elif [ -n "${APPLE_NOTARIZE_APPLE_ID:-}" ] && [ -n "${APPLE_NOTARIZE_TEAM_ID:-}" ] && [ -n "${APPLE_NOTARIZE_APP_PASSWORD:-}" ]; then
        echo "🛡️ Submitting DMG to Apple Notary Service (Apple ID: $APPLE_NOTARIZE_APPLE_ID, Team: $APPLE_NOTARIZE_TEAM_ID)..."
        NOTARY_AUTH_ARGS=(
            --apple-id "$APPLE_NOTARIZE_APPLE_ID"
            --team-id "$APPLE_NOTARIZE_TEAM_ID"
            --password "$APPLE_NOTARIZE_APP_PASSWORD"
        )
    elif [ "$REQUIRE_NOTARIZATION" = "1" ]; then
        echo "❌ ERROR: Не заданы учётные данные для xcrun notarytool!"
        echo "   Запустите ./notarize_release.sh для сохранения профиля 'AMR-Notary' в Связку ключей."
        exit 1
    fi

    if [ "${#NOTARY_AUTH_ARGS[@]}" -gt 0 ]; then
        NOTARY_TXT_OUT="$BUILD_DIR/notary_result.txt"
        set +e
        xcrun notarytool submit "$DMG_OUTPUT" "${NOTARY_AUTH_ARGS[@]}" --wait 2>&1 | tee "$NOTARY_TXT_OUT"
        SUBMIT_EXIT=${PIPESTATUS[0]}
        set -e

        NOTARY_ID="$(grep -E "^[[:space:]]*id:[[:space:]]*" "$NOTARY_TXT_OUT" | tail -n 1 | awk '{print $2}' || true)"
        NOTARY_STATUS="$(grep -E "^[[:space:]]*status:[[:space:]]*" "$NOTARY_TXT_OUT" | tail -n 1 | awk '{print $2}' || true)"

        if [ "$SUBMIT_EXIT" -ne 0 ] || [ "$NOTARY_STATUS" != "Accepted" ]; then
            echo "❌ Apple Notarization failed (status: $NOTARY_STATUS, id: $NOTARY_ID)"
            if [ -n "$NOTARY_ID" ]; then
                echo "📄 Fetching detailed Apple Notary diagnostic log..."
                xcrun notarytool log "$NOTARY_ID" "${NOTARY_AUTH_ARGS[@]}" || true
            fi
            exit 1
        fi

        echo "📎 Stapling Apple Notarization ticket to DMG and .app..."
        xcrun stapler staple "$DMG_OUTPUT"
        xcrun stapler validate "$DMG_OUTPUT"
        xcrun stapler staple "$APP_BUNDLE" >/dev/null 2>&1 || true

        echo "🛡️ Verifying macOS Gatekeeper acceptance (spctl)..."
        spctl -a -t open --context context:primary-signature -v "$DMG_OUTPUT" || true
        NOTARIZED_OK=1
    fi
fi

# Prevent macOS LaunchServices / Spotlight from registering or launching the intermediate build-directory .app bundle
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -u "$APP_BUNDLE" >/dev/null 2>&1 || true
fi
rm -rf "$APP_BUNDLE"

echo ""
echo "=========================================================="
if [ "$NOTARIZED_OK" = "1" ]; then
    echo "✅ Notarized & Stapled Universal DMG Created Successfully!"
else
    echo "✅ Universal DMG Created Successfully!"
fi
echo "   Output:    $DMG_OUTPUT"
echo "   Notarized: $([ "$NOTARIZED_OK" = "1" ] && echo "YES (Developer ID + Stapled Ticket)" || echo "NO")"
echo "   Size:      $(du -h "$DMG_OUTPUT" | cut -f1)"
echo "   SHA256:    $(shasum -a 256 "$DMG_OUTPUT" | cut -d' ' -f1)"
echo "=========================================================="
