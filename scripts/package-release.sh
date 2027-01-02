#!/bin/bash
set -euo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${VERSION:-$(git -C "$HERE" describe --tags --always 2>/dev/null || echo "1.0.0")}"
VERSION="${VERSION#v}"
DIST="$HERE/dist"
OUT_DIR="$HERE/dist/release"
SIGNING_IDENTITY="${SIGNING_IDENTITY:-}"
INSTALLER_IDENTITY="${INSTALLER_IDENTITY:-}"
NOTARIZE="${NOTARIZE:-auto}"
KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-montserrat-notary}"
ENTITLEMENTS="$HERE/Sources/MontserratApp/Montserrat.entitlements"
FSKIT_ENTITLEMENTS="$HERE/Sources/MontserratFSKit/MontserratFSKit.entitlements"
FSKIT_PROVISIONPROFILE_PATH="${FSKIT_PROVISIONPROFILE_PATH:-}"

echo "=========================================="
echo " Montserrat Release Packaging"
echo " Version:  $VERSION"
echo " Output:   $OUT_DIR"
echo "=========================================="

# 1. Automatic Identity Discovery
find_identity() {
    local query="$1"
    security find-identity -p codesigning -v 2>/dev/null | grep "$query" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true
}

if [ -z "$SIGNING_IDENTITY" ]; then
    SIGNING_IDENTITY="$(find_identity "Developer ID Application")"
    if [ -z "$SIGNING_IDENTITY" ]; then
        SIGNING_IDENTITY="$(find_identity "Apple Development")"
    fi
fi

if [ -z "$INSTALLER_IDENTITY" ]; then
    INSTALLER_IDENTITY="$(security find-identity -v 2>/dev/null | grep "Developer ID Installer" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
fi

if [ -n "$SIGNING_IDENTITY" ]; then
    echo "==> Using Code Signing Identity: $SIGNING_IDENTITY"
else
    echo "==> No signing identity found in keychain. Falling back to ad-hoc signing."
fi

if [ -n "$INSTALLER_IDENTITY" ]; then
    echo "==> Using Installer Signing Identity: $INSTALLER_IDENTITY"
fi

# 2. Ensure binaries are built
if [ ! -x "$DIST/bin/montserrat" ] || [ ! -x "$DIST/bin/MontserratApp" ]; then
    echo "==> Building Montserrat release binaries..."
    "$HERE/scripts/build.sh"
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# 3. Assemble Montserrat.app bundle
APP_BUNDLE="$OUT_DIR/Montserrat.app"
APP_CONTENTS="$APP_BUNDLE/Contents"
APP_MACOS="$APP_CONTENTS/MacOS"
APP_RESOURCES="$APP_CONTENTS/Resources"

echo "==> Creating macOS application bundle: Montserrat.app..."
mkdir -p "$APP_MACOS" "$APP_RESOURCES/bin" "$APP_RESOURCES/engines/bin" "$APP_RESOURCES/engines/sbin" "$APP_RESOURCES/conf"

cp -p "$DIST/bin/MontserratApp" "$APP_MACOS/MontserratApp"
cp -p "$DIST/bin/montserrat" "$APP_RESOURCES/bin/montserrat"
cp -RP "$DIST/engines/"* "$APP_RESOURCES/engines/" 2>/dev/null || true
cp -R "$DIST/conf/"* "$APP_RESOURCES/conf/" 2>/dev/null || true

if [ -d "$DIST/FSKit/MontserratFSKit.appex" ]; then
    mkdir -p "$APP_CONTENTS/Extensions"
    cp -R "$DIST/FSKit/MontserratFSKit.appex" "$APP_CONTENTS/Extensions/"
fi

# Generate AppIcon.icns using CoreGraphics + iconutil
ICON_WORK="$(mktemp -d -t montserrat_icon)"
ICONSET_DIR="$ICON_WORK/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
if swift - "$ICONSET_DIR" >/dev/null 2>&1 <<'SWIFT_ICON'
import AppKit
import Foundation

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { continue }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let s = CGFloat(px)
    let bgRect = NSRect(x: s * 0.06, y: s * 0.06, width: s * 0.88, height: s * 0.88)
    let path = NSBezierPath(roundedRect: bgRect, xRadius: s * 0.2, yRadius: s * 0.2)
    NSColor(srgbRed: 0x0C / 255.0, green: 0x1F / 255.0, blue: 0x17 / 255.0, alpha: 1.0).setFill()
    path.fill()

    let bodyRect = NSRect(x: s * 0.21, y: s * 0.22, width: s * 0.58, height: s * 0.56)
    let body = NSBezierPath(roundedRect: bodyRect, xRadius: s * 0.09, yRadius: s * 0.09)
    NSColor(srgbRed: 0x2D / 255.0, green: 0x6A / 255.0, blue: 0x4F / 255.0, alpha: 1.0).setStroke()
    body.lineWidth = max(1.0, s * 0.055)
    body.stroke()

    let ledRect = NSRect(x: s * 0.33, y: s * 0.34, width: s * 0.34, height: s * 0.09)
    let led = NSBezierPath(roundedRect: ledRect, xRadius: s * 0.045, yRadius: s * 0.045)
    NSColor(srgbRed: 0x74 / 255.0, green: 0xC6 / 255.0, blue: 0x9D / 255.0, alpha: 1.0).setFill()
    led.fill()

    NSGraphicsContext.restoreGraphicsState()
    if let data = rep.representation(using: .png, properties: [:]) {
        try? data.write(to: outDir.appendingPathComponent(filename))
    }
}
SWIFT_ICON
then
    iconutil -c icns "$ICONSET_DIR" -o "$APP_RESOURCES/AppIcon.icns" 2>/dev/null || true
fi
rm -rf "$ICON_WORK"

ICON_PLIST_ENTRY=""
if [ -f "$APP_RESOURCES/AppIcon.icns" ]; then
    ICON_PLIST_ENTRY="    <key>CFBundleIconFile</key>
    <string>AppIcon</string>"
fi

cat <<EOF > "$APP_CONTENTS/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>MontserratApp</string>
    <key>CFBundleIdentifier</key>
    <string>com.cwmoriarty.montserrat.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Montserrat</string>
    <key>CFBundleDisplayName</key>
    <string>Montserrat</string>
$ICON_PLIST_ENTRY
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Disk Image</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>img</string>
                <string>raw</string>
                <string>iso</string>
                <string>squashfs</string>
                <string>erofs</string>
                <string>dmg</string>
                <string>sparsebundle</string>
                <string>backupbundle</string>
                <string>sparseimage</string>
            </array>
        </dict>
    </array>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Chris Moriarty. MIT License (bundled engines GPL-2.0 / MIT).</string>
</dict>
</plist>
EOF

# 4. Codesign application bundle (inside-out signing)
sign_binary() {
    local target="$1"
    if [ -n "$SIGNING_IDENTITY" ]; then
        codesign --force --options runtime --sign "$SIGNING_IDENTITY" "$target"
    else
        codesign --force -s - "$target"
    fi
}

sign_host_app() {
    local target="$1"
    if [ -n "$SIGNING_IDENTITY" ]; then
        if [ -f "$ENTITLEMENTS" ]; then
            codesign --force --options runtime --entitlements "$ENTITLEMENTS" --sign "$SIGNING_IDENTITY" "$target"
        else
            codesign --force --options runtime --sign "$SIGNING_IDENTITY" "$target"
        fi
    else
        codesign --force -s - "$target"
    fi
}

echo "==> Staging license and third-party notices..."
mkdir -p "$APP_RESOURCES/LICENSES"
cp "$HERE/LICENSE" "$APP_RESOURCES/LICENSES/LICENSE.txt"
[ -f "$HERE/THIRD_PARTY_LICENSES.txt" ] && cp "$HERE/THIRD_PARTY_LICENSES.txt" "$APP_RESOURCES/LICENSES/THIRD_PARTY_LICENSES.txt"
[ -f "$HERE/LICENSES/GPL-2.0.txt" ] && cp "$HERE/LICENSES/GPL-2.0.txt" "$APP_RESOURCES/LICENSES/GPL-2.0.txt"

echo "==> Signing embedded binaries and helper engines..."
find "$APP_RESOURCES/bin" "$APP_RESOURCES/engines" -type f -perm +111 2>/dev/null | while read -r bin; do
    if file "$bin" | grep -q "Mach-O"; then
        sign_binary "$bin"
    fi
done

if [ -d "$APP_CONTENTS/Extensions/MontserratFSKit.appex" ]; then
    echo "==> Signing embedded FSKit extension..."
    APPEX_PATH="$APP_CONTENTS/Extensions/MontserratFSKit.appex"
    if [ -n "$FSKIT_PROVISIONPROFILE_PATH" ] && [ -f "$FSKIT_PROVISIONPROFILE_PATH" ]; then
        echo "    Embedding provisioned FSKit profile: $FSKIT_PROVISIONPROFILE_PATH"
        cp -p "$FSKIT_PROVISIONPROFILE_PATH" "$APPEX_PATH/Contents/embedded.provisionprofile"
    fi
    if [ -n "$SIGNING_IDENTITY" ] && [ -f "$APPEX_PATH/Contents/embedded.provisionprofile" ] && [ -f "$FSKIT_ENTITLEMENTS" ]; then
        MERGED_ENT="$(mktemp -t montserrat_fskit_ent).plist"
        cp "$FSKIT_ENTITLEMENTS" "$MERGED_ENT"
        PROFILE_PLIST="$(mktemp -t montserrat_fskit_prof).plist"
        if security cms -D -i "$APPEX_PATH/Contents/embedded.provisionprofile" > "$PROFILE_PLIST" 2>/dev/null; then
            APP_ID="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' "$PROFILE_PLIST" 2>/dev/null || true)"
            TEAM_ID="$(/usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.developer.team-identifier' "$PROFILE_PLIST" 2>/dev/null || true)"
            if [ -n "$APP_ID" ]; then
                /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $APP_ID" "$MERGED_ENT" 2>/dev/null || \
                /usr/libexec/PlistBuddy -c "Set :com.apple.application-identifier $APP_ID" "$MERGED_ENT"
            fi
            if [ -n "$TEAM_ID" ]; then
                /usr/libexec/PlistBuddy -c "Add :com.apple.developer.team-identifier string $TEAM_ID" "$MERGED_ENT" 2>/dev/null || \
                /usr/libexec/PlistBuddy -c "Set :com.apple.developer.team-identifier $TEAM_ID" "$MERGED_ENT"
            fi
        fi
        rm -f "$PROFILE_PLIST"
        codesign --force --options runtime --entitlements "$MERGED_ENT" --sign "$SIGNING_IDENTITY" "$APPEX_PATH"
        rm -f "$MERGED_ENT"
        if ! codesign -d --entitlements :- "$APPEX_PATH" 2>/dev/null | grep -q "com.apple.developer.fskit.fsmodule"; then
            echo "Error: Signed FSKit extension is missing com.apple.developer.fskit.fsmodule entitlement." >&2
            exit 1
        fi
    else
        sign_binary "$APPEX_PATH"
    fi
fi

echo "==> Signing main application executable..."
sign_host_app "$APP_MACOS/MontserratApp"

echo "==> Signing application bundle..."
sign_host_app "$APP_BUNDLE"

# 5. Create Distributable DMG
DMG_STAGING="$(mktemp -d -t montserrat_dmg)"
DMG_OUTPUT="$OUT_DIR/Montserrat-$VERSION.dmg"

echo "==> Assembling DMG staging directory..."
cp -R "$APP_BUNDLE" "$DMG_STAGING/"
ln -s /Applications "$DMG_STAGING/Applications"
cp "$HERE/LICENSE" "$DMG_STAGING/LICENSE.txt"
[ -f "$HERE/THIRD_PARTY_LICENSES.txt" ] && cp "$HERE/THIRD_PARTY_LICENSES.txt" "$DMG_STAGING/THIRD_PARTY_LICENSES.txt"
if [ -f "$HERE/LICENSES/GPL-2.0.txt" ]; then
    mkdir -p "$DMG_STAGING/LICENSES"
    cp "$HERE/LICENSES/GPL-2.0.txt" "$DMG_STAGING/LICENSES/GPL-2.0.txt"
fi

echo "==> Generating compressed DMG: $DMG_OUTPUT..."
hdiutil create \
    -volname "Montserrat" \
    -srcfolder "$DMG_STAGING" \
    -ov \
    -format UDZO \
    "$DMG_OUTPUT" >/dev/null

rm -rf "$DMG_STAGING"

if [ -n "$SIGNING_IDENTITY" ]; then
    echo "==> Signing DMG image..."
    codesign --force --sign "$SIGNING_IDENTITY" "$DMG_OUTPUT"
fi

# 6. Create Installer PKG
PKG_STAGING="$(mktemp -d -t montserrat_pkg)"
PKG_SCRIPTS="$(mktemp -d -t montserrat_pkg_scripts)"
PKG_OUTPUT="$OUT_DIR/Montserrat-$VERSION.pkg"

echo "==> Creating component package: $PKG_OUTPUT..."
mkdir -p "$PKG_STAGING/Applications"
cp -R "$APP_BUNDLE" "$PKG_STAGING/Applications/"

cat <<'POSTINSTALL' > "$PKG_SCRIPTS/postinstall"
#!/bin/sh
CLI_SRC="/Applications/Montserrat.app/Contents/Resources/bin/montserrat"
CLI_DST="/usr/local/bin/montserrat"
if [ -x "$CLI_SRC" ]; then
    mkdir -p /usr/local/bin 2>/dev/null || true
    if [ ! -e "$CLI_DST" ] || [ -L "$CLI_DST" ]; then
        ln -sf "$CLI_SRC" "$CLI_DST" 2>/dev/null || true
    fi
fi
APPEX="/Applications/Montserrat.app/Contents/Extensions/MontserratFSKit.appex"
if [ -d "$APPEX" ]; then
    /usr/bin/pluginkit -a "$APPEX" >/dev/null 2>&1 || true
fi
exit 0
POSTINSTALL
chmod 755 "$PKG_SCRIPTS/postinstall"

if [ -n "$INSTALLER_IDENTITY" ]; then
    echo "==> Building signed installer package..."
    pkgbuild \
        --root "$PKG_STAGING" \
        --scripts "$PKG_SCRIPTS" \
        --identifier "com.cwmoriarty.montserrat.pkg" \
        --version "$VERSION" \
        --install-location "/" \
        --sign "$INSTALLER_IDENTITY" \
        "$PKG_OUTPUT" >/dev/null
else
    pkgbuild \
        --root "$PKG_STAGING" \
        --scripts "$PKG_SCRIPTS" \
        --identifier "com.cwmoriarty.montserrat.pkg" \
        --version "$VERSION" \
        --install-location "/" \
        "$PKG_OUTPUT" >/dev/null
fi

rm -rf "$PKG_STAGING" "$PKG_SCRIPTS"

# 7. Notarization
should_notarize="false"
if [ "$NOTARIZE" = "true" ]; then
    should_notarize="true"
elif [ "$NOTARIZE" = "auto" ]; then
    if security find-generic-password -s "notarytool" -a "$KEYCHAIN_PROFILE" >/dev/null 2>&1 || \
       security find-generic-password -s "$KEYCHAIN_PROFILE" >/dev/null 2>&1; then
        should_notarize="true"
    fi
fi

if [ "$should_notarize" = "true" ]; then
    echo "==> Submitting DMG to Apple Notary Service (profile: $KEYCHAIN_PROFILE)..."
    if xcrun notarytool submit "$DMG_OUTPUT" --keychain-profile "$KEYCHAIN_PROFILE" --wait; then
        echo "==> Stapling and validating notarization ticket on DMG..."
        xcrun stapler staple "$DMG_OUTPUT"
        xcrun stapler validate "$DMG_OUTPUT"
    elif [ "$NOTARIZE" = "true" ]; then
        echo "Error: Notarization of DMG failed." >&2
        exit 1
    else
        echo "Warning: Notarization of DMG reported issues."
    fi

    if [ -n "$INSTALLER_IDENTITY" ]; then
        echo "==> Submitting PKG to Apple Notary Service (profile: $KEYCHAIN_PROFILE)..."
        if xcrun notarytool submit "$PKG_OUTPUT" --keychain-profile "$KEYCHAIN_PROFILE" --wait; then
            echo "==> Stapling and validating notarization ticket on PKG..."
            xcrun stapler staple "$PKG_OUTPUT"
            xcrun stapler validate "$PKG_OUTPUT"
        elif [ "$NOTARIZE" = "true" ]; then
            echo "Error: Notarization of PKG failed." >&2
            exit 1
        else
            echo "Warning: Notarization of PKG reported issues."
        fi
    else
        echo "==> Skipping PKG notarization (no Developer ID Installer certificate configured)."
    fi
else
    echo "==> Notarization profile not detected or requested. Skipping notary submission."
    echo "    To store Apple ID credentials, execute: ./scripts/setup-apple-notary.sh"
fi

# 8. Generate Checksums
echo "==> Calculating SHA-256 checksums..."
(
    cd "$OUT_DIR"
    shasum -a 256 "Montserrat-$VERSION.dmg" "Montserrat-$VERSION.pkg" > checksums.txt
)

echo "=========================================="
echo " Release Packaging Completed"
echo " Artifacts in: $OUT_DIR"
cat "$OUT_DIR/checksums.txt"
echo "=========================================="
