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
        DEAD_CODE_STRIPPING=YES DEBUG_INFORMATION_FORMAT=dwarf-with-dsym CODE_SIGNING_ALLOWED=NO build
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

mkdir -p "$OUTPUT_DIR"
DSYM="$APP_BUNDLE.dSYM"
# dSYM 必须来自同一次链接，在剥离前留存，单独归档，不放入用户安装包。
SYMBOLS="$OUTPUT_DIR/VoxKey-${VERSION}.app.dSYM.zip"
ditto -c -k --keepParent "$DSYM" "$TMP_WORK/symbols.zip"
mv "$TMP_WORK/symbols.zip" "$SYMBOLS"

for arch in arm64 x86_64; do
    STAGE="$TMP_WORK/$arch"
    APP="$STAGE/VoxKey.app"
    BIN="$APP/Contents/MacOS/VoxKey"
    mkdir "$STAGE"
    ditto "$APP_BUNDLE" "$APP"
    ln -s /Applications "$STAGE/Applications"

    # 拆分和剥离都会改变可执行文件，必须在最终签名前完成。
    lipo "$APP_BUNDLE/Contents/MacOS/VoxKey" -thin "$arch" -output "$BIN"
    xcrun strip -S -x "$BIN"
    codesign --force --sign "${SIGN_ID:--}" --entitlements "$BUILD_ROOT/Sources/VoxKey/VoxKey.entitlements" "$APP"
    codesign --verify --deep --strict "$APP"
    [[ "$(lipo -archs "$BIN")" == "$arch" ]] || { echo "Wrong architecture: $arch" >&2; exit 1; }
    uuid="$(xcrun dwarfdump --uuid "$BIN" | awk '{print $2}')"
    if [[ -z "$uuid" ]] || ! xcrun dwarfdump --uuid "$DSYM" | grep -F "UUID: $uuid ($arch) " >/dev/null; then
        echo "Missing matching dSYM for $arch" >&2
        exit 1
    fi

    DMG_NAME="VoxKey-${VERSION}-$arch.dmg"
    DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
    hdiutil create -volname "VoxKey $VERSION $arch" -srcfolder "$STAGE" -ov -format ULMO "$DMG_PATH" >/dev/null
    (cd "$OUTPUT_DIR" && shasum -a 256 "$DMG_NAME" > "$DMG_NAME.sha256")
    echo "==> Packaged $DMG_PATH ($arch, UUID $uuid)"
done
echo "==> Symbols: $SYMBOLS"
