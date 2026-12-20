#!/usr/bin/env bash
set -euo pipefail

REQUIRE_SIGNED="${JUMPBAR_REQUIRE_SIGNED:-0}"
for arg in "$@"; do
    case "$arg" in
        --require-signed)
            REQUIRE_SIGNED=1
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            echo "Usage: $0 [--require-signed]" >&2
            exit 2
            ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
cd "$ROOT_DIR"

APP_NAME="JumpBar"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

if [[ ! -f "$ROOT_DIR/Resources/AppIcon.icns" ]]; then
    echo "Generating AppIcon.icns..."
    swift "$ROOT_DIR/scripts/gen-icon.swift"
fi

echo "Building $APP_NAME (release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/$APP_NAME"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: compiled binary not found at $BIN_PATH" >&2
    exit 1
fi

echo "Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$ROOT_DIR/Resources/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"

# Select signing identity strictly in priority order (never borrow unrelated keychain certs):
# 1. Explicit JUMPBAR_CODESIGN_IDENTITY env var
# 2. Exact "JumpBar Local Codesign" certificate if present
# 3. Ad-hoc signing ("-") with an explicit warning (rejected when --require-signed is set)
SIGN_IDENTITY="${JUMPBAR_CODESIGN_IDENTITY:-}"

if [[ -z "$SIGN_IDENTITY" ]]; then
    if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"JumpBar Local Codesign"'; then
        SIGN_IDENTITY="JumpBar Local Codesign"
    else
        SIGN_IDENTITY="-"
    fi
fi

if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "========================================================================" >&2
    echo "WARNING: Signing identity \"JumpBar Local Codesign\" was NOT found." >&2
    echo "Falling back to ad-hoc signing ('-'). Ad-hoc builds produce a new CDHash" >&2
    echo "on every rebuild, invalidating macOS Accessibility and Finder Automation" >&2
    echo "TCC grants. Run ./scripts/setup-codesign.sh to create a stable local cert." >&2
    echo "========================================================================" >&2
    if [[ "$REQUIRE_SIGNED" == "1" ]]; then
        echo "Error: --require-signed is enabled; refusing ad-hoc signature." >&2
        exit 1
    fi
fi

echo "Signing $APP_BUNDLE with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep \
        --entitlements "$ROOT_DIR/Resources/JumpBar.entitlements" \
        --sign - "$APP_BUNDLE"
else
    codesign --force --deep --options runtime \
        --entitlements "$ROOT_DIR/Resources/JumpBar.entitlements" \
        --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
fi

codesign --verify --deep --strict "$APP_BUNDLE"
echo "Built and verified: $APP_BUNDLE"
