#!/bin/bash
# Build Better Note.app — no Xcode required, just Swift Package Manager + Command Line Tools.
#
#   ./build.sh              build the app bundle
#   ./build.sh --open       build, then launch it
#   ./build.sh --install    build, then copy it to /Applications
#   ./build.sh --reset-permissions
#                           forget the app's Microphone / System Audio / Screen Recording
#                           grants first
#                           (one-time use if macOS ever re-asks after a rebuild)
#
# Signing: uses the persistent self-signed identity "Notetaker Local Signing" from the
# login keychain so the app's signature stays stable across rebuilds and macOS keeps the
# Microphone / System Audio permissions. Falls back to ad-hoc (with a warning) if missing.
# Override with NOTETAKER_SIGNING_IDENTITY and NOTETAKER_BUNDLE_ID if you want your own.
set -euo pipefail

cd "$(dirname "$0")"

APP_NAME="Notetaker"          # executable and Swift module name (unchanged)
DISPLAY_NAME="Better Note"    # what people see: bundle, menus, /Applications
BUNDLE_ID="${NOTETAKER_BUNDLE_ID:-com.chriscordon.notetaker}"
BUILD_DIR="build"
APP_DIR="${BUILD_DIR}/${DISPLAY_NAME}.app"
IDENTITY="${NOTETAKER_SIGNING_IDENTITY:-Notetaker Local Signing}"

DO_OPEN=false
DO_INSTALL=false
DO_RESET=false
for arg in "$@"; do
  case "$arg" in
    --open)    DO_OPEN=true ;;
    --install) DO_INSTALL=true ;;
    --reset-permissions) DO_RESET=true ;;
    *) echo "Unknown option: $arg" >&2; exit 1 ;;
  esac
done

if [ "$DO_RESET" = true ]; then
  echo "==> Resetting Microphone / System Audio / Screen Recording permissions for ${BUNDLE_ID}"
  tccutil reset Microphone "$BUNDLE_ID" || true
  tccutil reset ScreenCapture "$BUNDLE_ID" || true
fi

echo "==> Compiling (release)"
swift build -c release

BINARY="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [ ! -x "$BINARY" ]; then
  echo "Build did not produce ${BINARY}" >&2
  exit 1
fi

echo "==> Assembling ${APP_DIR}"
rm -rf "$APP_DIR"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "$BINARY" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_DIR}/Contents/MacOS/${APP_NAME}"

# The DoBetter face: Sora ships inside the app so the skin does not depend on the Mac's fonts.
mkdir -p "${APP_DIR}/Contents/Resources/Fonts"
cp Resources/Fonts/Sora-*.ttf "${APP_DIR}/Contents/Resources/Fonts/"

# App icon (the Better Note logo).
cp Resources/AppIcon.icns "${APP_DIR}/Contents/Resources/AppIcon.icns"

cat > "${APP_DIR}/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${DISPLAY_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Better Note records your side of the meeting.</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>Better Note records the other side of the meeting from your Mac's audio.</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Better Note watches the meeting window so it can write down what was on screen.</string>
</dict>
</plist>
PLIST

cat > "${APP_DIR}/Contents/PkgInfo" <<'PKGINFO'
APPL????
PKGINFO

if security find-identity -v -p codesigning | grep -q "$IDENTITY"; then
  echo "==> Signing with \"${IDENTITY}\""
  codesign --force --deep --sign "$IDENTITY" "$APP_DIR"
else
  echo "WARNING: signing identity \"${IDENTITY}\" not found in the login keychain." >&2
  echo "WARNING: falling back to ad-hoc signing — macOS will re-ask for permissions after every rebuild." >&2
  codesign --force --deep --sign - "$APP_DIR"
fi
codesign --verify --deep --strict --verbose=2 "$APP_DIR"
codesign -dv --verbose=2 "$APP_DIR" 2>&1 | grep -E "^Authority=" || echo "Authority=(ad-hoc, none)"

echo "==> Built ${APP_DIR}"

if [ "$DO_INSTALL" = true ]; then
  echo "==> Installing to /Applications/${DISPLAY_NAME}.app"
  rm -rf "/Applications/${DISPLAY_NAME}.app"
  ditto "$APP_DIR" "/Applications/${DISPLAY_NAME}.app"
  echo "==> Installed /Applications/${DISPLAY_NAME}.app"
  # Remove the build copy so only one Better Note shows up in Spotlight / Launchpad.
  rm -rf "${APP_DIR:?}"
fi

if [ "$DO_OPEN" = true ]; then
  if [ "$DO_INSTALL" = true ]; then
    open "/Applications/${DISPLAY_NAME}.app"
  else
    open "$APP_DIR"
  fi
fi
