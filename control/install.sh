#!/bin/bash
# Build the native Blood Awake CLI + Metal Awake.app (with embedded AwakeControl.appex)
# and install them locally.
set -euo pipefail

cd "$(dirname "$0")"
REPO_DIR="$(cd .. && pwd)"

export PATH="$HOME/.blood/bin:$PATH"
if ! command -v blood >/dev/null 2>&1; then
  echo "Blood compiler not found; delegating to ./install.sh..."
  exec "$REPO_DIR/install.sh"
fi

DEFAULT_APP_DIR="$HOME/Applications"
if [ -d "/Applications/Awake.app" ] && [ -w "/Applications" ]; then
  DEFAULT_APP_DIR="/Applications"
fi
APP_DEST="${AWAKE_APP_DIR:-$DEFAULT_APP_DIR}/Awake.app"
BIN_DIR="${AWAKE_BIN_DIR:-$HOME/.local/bin}"

# Detect optional Apple Development signing identity/team in Keychain for Control Center widget
TEAM="${DEVELOPMENT_TEAM:-}"
CERT_CN="${AWAKE_SIGN_IDENTITY:-}"
if [ -z "$CERT_CN" ]; then
  if [ -n "$TEAM" ]; then
    CERT_CN="$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n "s/.*\"\(Apple Development:[^\"()]*($TEAM)\)\".*/\1/p" \
      | head -1 || true)"
    if [ -z "$CERT_CN" ]; then
      while IFS= read -r cand; do
        [ -n "$cand" ] || continue
        cand_ou="$(security find-certificate -c "$cand" -p 2>/dev/null \
          | openssl x509 -noout -subject 2>/dev/null \
          | sed -n 's/.*OU=\([A-Z0-9]\{10\}\).*/\1/p' \
          | head -1 || true)"
        if [ "$cand_ou" = "$TEAM" ]; then
          CERT_CN="$cand"
          break
        fi
      done < <(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p')
    fi
  else
    CERT_CN="$(security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/.*"\(Apple Development:[^"]*\)".*/\1/p' \
      | head -1 || true)"
  fi
fi
if [ -n "$CERT_CN" ] && [ -z "$TEAM" ]; then
  TEAM="$(security find-certificate -c "$CERT_CN" -p 2>/dev/null \
    | openssl x509 -noout -subject 2>/dev/null \
    | sed -n 's/.*OU=\([A-Z0-9]\{10\}\).*/\1/p' \
    | head -1 || true)"
fi

if [ -n "$TEAM" ] && [ -n "$CERT_CN" ]; then
  AWAKE_SIGN_IDENTITY="$CERT_CN" AWAKE_TEAM_ID="$TEAM" "$REPO_DIR/scripts/build-blood.sh"
else
  "$REPO_DIR/scripts/build-blood.sh"
fi

mkdir -p "$BIN_DIR" "$(dirname "$APP_DEST")"
install -m 755 "$REPO_DIR/build/awake" "$BIN_DIR/awake"
ln -sf awake "$BIN_DIR/asleep"

killall Awake AwakeControl 2>/dev/null || true
rm -rf "$APP_DEST"
/usr/bin/ditto "$REPO_DIR/build/Awake.app" "$APP_DEST"
xattr -dr com.apple.quarantine "$APP_DEST" 2>/dev/null || true
open -g "$APP_DEST"
"$APP_DEST/Contents/MacOS/Awake" --reload 2>/dev/null || true

echo "Installed $APP_DEST"
echo "Installed $BIN_DIR/awake and $BIN_DIR/asleep"
if [ -n "$TEAM" ]; then
  echo "Add to Control Center: Control Center > Edit Controls > search \"Awake\"."
fi
