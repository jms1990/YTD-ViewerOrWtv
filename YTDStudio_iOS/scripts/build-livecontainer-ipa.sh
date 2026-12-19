#!/bin/bash
set -euo pipefail

# Build on macOS with Xcode installed. Produces a standard unsigned IPA
# (Payload/YTDStudio.app) intended for import into LiveContainer.
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$ROOT_DIR/YTDPocketViewer.xcodeproj"
SCHEME="YTDPocketViewer"
BUILD_DIR="$ROOT_DIR/build-livecontainer"
DERIVED_DATA="$BUILD_DIR/DerivedData"
APP="$DERIVED_DATA/Build/Products/Release-iphoneos/YTDPocketViewer.app"
PACKAGE="$BUILD_DIR/package"
IPA="$BUILD_DIR/YTDStudio-LiveContainer.ipa"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: This build must run on macOS with Apple's Xcode and iOS SDK." >&2
  exit 2
fi
if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "ERROR: Xcode command-line tools are required." >&2
  exit 2
fi

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"
xcodebuild -resolvePackageDependencies -project "$PROJECT" -scheme "$SCHEME"
xcodebuild \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' \
  build

if [[ ! -d "$APP" || ! -f "$APP/Info.plist" ]]; then
  echo "ERROR: Xcode did not produce the expected iOS app bundle: $APP" >&2
  exit 3
fi
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")
if [[ "$BUNDLE_ID" != "com.ytdstudio.ios" ]]; then
  echo "ERROR: Unexpected bundle identifier: $BUNDLE_ID" >&2
  exit 4
fi
EXECUTABLE=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")
if [[ -z "$EXECUTABLE" || ! -f "$APP/$EXECUTABLE" ]]; then
  echo "ERROR: App executable is missing." >&2
  exit 5
fi

mkdir -p "$PACKAGE/Payload"
/usr/bin/ditto "$APP" "$PACKAGE/Payload/YTDStudio.app"
(cd "$PACKAGE" && /usr/bin/zip -qry "$IPA" Payload)
/usr/bin/unzip -t "$IPA"
/usr/bin/unzip -l "$IPA" | grep -F 'Payload/YTDStudio.app/Info.plist' >/dev/null
shasum -a 256 "$IPA" > "$IPA.sha256"
printf 'Created and structurally validated: %s\n' "$IPA"
printf 'Bundle ID: %s\n' "$BUNDLE_ID"
printf 'Executable: %s\n' "$EXECUTABLE"
printf 'This IPA is unsigned; import it into LiveContainer for signing.\n'
