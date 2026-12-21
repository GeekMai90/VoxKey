#!/bin/bash
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
EXPECTED_VERSION=""
OUTPUT_DIR="$REPO_ROOT/build"


while [[ $# -gt 0 ]]; do
    case "$1" in
        --expected-version)
            EXPECTED_VERSION="${2:?missing value for --expected-version}"
            shift 2
            ;;
        --output-dir)
            OUTPUT_DIR="${2:?missing value for --output-dir}"
            shift 2
            ;;
        --isolated)
            shift
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/voxkey-pkg.XXXXXX")"
trap 'rm -rf "$TMP_WORK"' EXIT
BUILD_ROOT="$TMP_WORK/src"
mkdir -p "$BUILD_ROOT"
cp -R "$REPO_ROOT/Sources" "$REPO_ROOT/Packages" "$REPO_ROOT/project.yml" "$BUILD_ROOT/"
rm -rf "$BUILD_ROOT/Packages/VoxKeyKit/.build"
(
    cd "$BUILD_ROOT"
    xcodegen generate
    xcodebuild -quiet -project VoxKey.xcodeproj -scheme VoxKey -configuration Release \
        -derivedDataPath "$TMP_WORK/dd" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO \
        CODE_SIGNING_ALLOWED=NO build
)
APP_BUNDLE="$TMP_WORK/dd/Build/Products/Release/VoxKey.app"
PLIST="$APP_BUNDLE/Contents/Info.plist"
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$PLIST")"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$PLIST")"

if [[ "$BUNDLE_ID" != "com.geekmai.VoxKey" ]]; then
    echo "ERROR: Unexpected CFBundleIdentifier: $BUNDLE_ID" >&2
    exit 1
fi
if [[ ! "$VERSION" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "ERROR: CFBundleShortVersionString is not strict X.Y.Z: $VERSION" >&2
    exit 1
fi
if [[ -n "$EXPECTED_VERSION" && "$VERSION" != "$EXPECTED_VERSION" ]]; then
    echo "ERROR: Info.plist version ($VERSION) does not match expected version ($EXPECTED_VERSION)" >&2
    exit 1
fi

codesign --force --sign "${SIGN_ID:--}" --entitlements "$BUILD_ROOT/Sources/VoxKey/VoxKey.entitlements" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

ARCH_INFO="$(lipo -info "$APP_BUNDLE/Contents/MacOS/VoxKey")"
echo "    $ARCH_INFO"
if [[ "$ARCH_INFO" != *"arm64"* || "$ARCH_INFO" != *"x86_64"* ]]; then
    echo "ERROR: Built binary is not universal (arm64 + x86_64): $ARCH_INFO" >&2
    exit 1
fi

mkdir -p "$OUTPUT_DIR"
DMG_STAGE="$TMP_WORK/dmg-stage"
mkdir -p "$DMG_STAGE"
ditto "$APP_BUNDLE" "$DMG_STAGE/VoxKey.app"
ln -s /Applications "$DMG_STAGE/Applications"

DMG_NAME="VoxKey-${VERSION}-universal.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
SHA_PATH="$OUTPUT_DIR/${DMG_NAME}.sha256"

rm -f "$DMG_PATH" "$SHA_PATH"
hdiutil create -volname "VoxKey ${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH" >/dev/null

SHA256_HEX="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
printf '%s  %s\n' "$SHA256_HEX" "$DMG_NAME" > "$SHA_PATH"

echo "==> Packaged:"
echo "    DMG: $DMG_PATH"
echo "    SHA-256: $SHA256_HEX"
echo "    SHA file: $SHA_PATH"
