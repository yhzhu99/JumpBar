#!/usr/bin/env bash
set -euo pipefail

ALLOW_ADHOC=0
for arg in "$@"; do
    case "$arg" in
        --allow-adhoc)
            ALLOW_ADHOC=1
            ;;
        *)
            echo "Unknown argument: $arg" >&2
            echo "Usage: $0 [--allow-adhoc]" >&2
            exit 2
            ;;
    esac
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd -P)"
DIST_APP="$ROOT_DIR/dist/JumpBar.app"
TARGET="/Applications/JumpBar.app"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
EXPECTED_IDENTITY="${JUMPBAR_CODESIGN_IDENTITY:-JumpBar Local Codesign}"

if [[ "$ALLOW_ADHOC" == "1" ]]; then
    "$ROOT_DIR/scripts/build-mac.sh"
else
    "$ROOT_DIR/scripts/build-mac.sh" --require-signed
fi

# Verify expected signing authority before replacing /Applications/JumpBar.app
if [[ "$ALLOW_ADHOC" != "1" ]]; then
    CODESIGN_INFO="$(codesign -dvv "$DIST_APP" 2>&1 || true)"
    if ! printf '%s\n' "$CODESIGN_INFO" | grep -Fq "Authority=$EXPECTED_IDENTITY"; then
        echo "Error: $DIST_APP is not signed with expected identity \"$EXPECTED_IDENTITY\"." >&2
        printf '%s\n' "$CODESIGN_INFO" >&2
        echo "Run ./scripts/setup-codesign.sh or pass --allow-adhoc to override." >&2
        exit 1
    fi
fi

echo "Installing to $TARGET..."

# Gracefully terminate any running JumpBar process and wait reliably for exit before rm -rf
if pgrep -x JumpBar >/dev/null 2>&1; then
    osascript -e 'tell application id "com.yhzhu99.JumpBar" to quit' >/dev/null 2>&1 || true

    # Wait up to 4 seconds for graceful exit
    for _ in $(seq 1 40); do
        if ! pgrep -x JumpBar >/dev/null 2>&1; then
            break
        fi
        sleep 0.1
    done

    # Escalate to SIGTERM if still running
    if pgrep -x JumpBar >/dev/null 2>&1; then
        echo "JumpBar did not exit gracefully; sending SIGTERM..." >&2
        pkill -TERM -x JumpBar >/dev/null 2>&1 || true
        for _ in $(seq 1 20); do
            if ! pgrep -x JumpBar >/dev/null 2>&1; then
                break
            fi
            sleep 0.1
        done
    fi

    # Final SIGKILL fallback so rm -rf never races an active executable
    if pgrep -x JumpBar >/dev/null 2>&1; then
        echo "JumpBar still running; sending SIGKILL..." >&2
        pkill -KILL -x JumpBar >/dev/null 2>&1 || true
        sleep 0.2
    fi
fi

rm -rf "$TARGET"
cp -R "$DIST_APP" "$TARGET"
codesign --verify --deep --strict "$TARGET"

# Unregister dist/JumpBar.app and register /Applications/JumpBar.app so dist never outranks /Applications
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -u "$DIST_APP" >/dev/null 2>&1 || true
    "$LSREGISTER" -f "$TARGET" >/dev/null 2>&1 || true
fi

echo "Installed and registered $TARGET"
echo "Launch with: open /Applications/JumpBar.app"
