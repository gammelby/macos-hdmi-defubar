#!/bin/bash
# Builds hdmi-defubar and wraps it into an app bundle. A real bundle is
# required for user notifications and launch-at-login registration.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release

APP="build/HDMI Defubar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/hdmi-defubar "$APP/Contents/MacOS/hdmi-defubar"
# Regenerate from assets/icon.svg with rsvg-convert + iconutil if it changes.
cp assets/icon.icns "$APP/Contents/Resources/icon.icns"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>dk.ulrik.hdmi-defubar</string>
    <key>CFBundleName</key>
    <string>HDMI Defubar</string>
    <key>CFBundleDisplayName</key>
    <string>HDMI Defubar</string>
    <key>CFBundleExecutable</key>
    <string>hdmi-defubar</string>
    <key>CFBundleIconFile</key>
    <string>icon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST

# Sign with a real identity when there is one. macOS ties the Accessibility
# permission to the code signature: An ad hoc signature changes with every
# build, so each rebuild silently lost the permission and window positions
# stopped being saved. A certificate-based signature keeps the same identity
# across rebuilds. Override with SIGN_IDENTITY; "-" forces ad hoc.
SIGN_IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1)}"
if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="-"
    echo "warning: No Apple Development identity found; signing ad hoc. Accessibility" >&2
    echo "         access must be granted again after every rebuild." >&2
fi
codesign --force --sign "$SIGN_IDENTITY" "$APP"
echo "Signed with: $SIGN_IDENTITY"
echo "Built $APP"
echo "Install with: cp -R \"$APP\" /Applications/"
