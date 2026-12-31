#!/usr/bin/env bash
# Packages MagentaPlayer.app (embedding magenta-riff CLI if built) into a
# drag-to-Applications macOS .dmg with optional Developer ID signing & notarization.
#
# Usage:
#   ./scripts/package-macos-dmg.sh
#   CODESIGN_IDENTITY="Developer ID Application: ..." NOTARY_PROFILE="magenta-notary" ./scripts/package-macos-dmg.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${APP_BUNDLE:-${REPO_ROOT}/swift-player/.build/MagentaPlayer.app}"
RIFF_BIN="${RIFF_BIN:-${REPO_ROOT}/riff-cli/bin/magenta-riff}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/swift-player/.build/dist}"

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "ERROR: ${APP_BUNDLE} not found. Run 'make build-swift' first." >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo '0.3.0')"
ARCH="$(uname -m)"
DMG_NAME="MagentaPlayer-${VERSION}-${ARCH}.dmg"
DMG_PATH="${OUT_DIR}/${DMG_NAME}"

mkdir -p "${OUT_DIR}"

# Embed magenta-riff inside MagentaPlayer.app/Contents/MacOS/ so Voice Memo transcription works zero-terminal.
if [[ -x "${RIFF_BIN}" ]]; then
  echo "==> Embedding magenta-riff CLI into ${APP_BUNDLE}/Contents/MacOS/magenta-riff"
  cp "${RIFF_BIN}" "${APP_BUNDLE}/Contents/MacOS/magenta-riff"
  chmod +x "${APP_BUNDLE}/Contents/MacOS/magenta-riff"
else
  echo "NOTE: ${RIFF_BIN} not found; MagentaPlayer.app will fall back to Homebrew/PATH magenta-riff."
fi

# Code signing (Developer ID if CODESIGN_IDENTITY is provided, else ad-hoc local signature).
SIGN_ID="${CODESIGN_IDENTITY:--}"
if [[ "${SIGN_ID}" == "-" ]]; then
  echo "==> Ad-hoc signing ${APP_BUNDLE}"
  codesign --force --deep --sign - "${APP_BUNDLE}"
else
  echo "==> Signing ${APP_BUNDLE} with ${SIGN_ID} (hardened runtime)"
  codesign --force --deep --options runtime --timestamp --sign "${SIGN_ID}" "${APP_BUNDLE}"
fi
codesign --verify --deep --strict "${APP_BUNDLE}"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/magenta-dmg-stage.XXXXXX")"
trap 'rm -rf "${STAGE_DIR}"' EXIT

cp -R "${APP_BUNDLE}" "${STAGE_DIR}/MagentaPlayer.app"
ln -s /Applications "${STAGE_DIR}/Applications"
cat > "${STAGE_DIR}/Quickstart.txt" <<'EOF'
Magenta Player — Musician-Creator macOS Bundle
==============================================

1. Drag MagentaPlayer.app into Applications.
2. Open Magenta Player from Applications or Spotlight.
3. Click "Start Mic → MIDI" (or use the Magenta Ear menu bar icon) to stream
   live 40 ms MIDI notes to Logic Pro, Ableton Live, GarageBand, or MuseScore
   via the virtual CoreMIDI port "Music Specializer Ear".
4. Drag any Voice Memo (.m4a, .wav, .mp3) onto the Voice Memo panel to extract
   Key, Mode, Meter, Chords, playable .mid, and .musicxml sheet music.
   (Optional: run `magenta-riff setup --adapter-only --yes` to cache the 21 MB
   Hugging Face Path A v4 MLX LoRA locally:
   https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx)
EOF

rm -f "${DMG_PATH}" "${DMG_PATH}.sha256"
echo "==> Creating compressed DMG: ${DMG_PATH}"
hdiutil create \
  -volname "Magenta Player ${VERSION}" \
  -srcfolder "${STAGE_DIR}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}" >/dev/null

if [[ "${SIGN_ID}" != "-" ]]; then
  codesign --force --timestamp --sign "${SIGN_ID}" "${DMG_PATH}"
fi

if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  echo "==> Submitting ${DMG_NAME} for Apple notarization (profile: ${NOTARY_PROFILE})"
  xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
  xcrun stapler staple "${DMG_PATH}"
fi

(cd "${OUT_DIR}" && shasum -a 256 "${DMG_NAME}" > "${DMG_NAME}.sha256")
echo ""
echo "✓ DMG packaged successfully:"
ls -lh "${DMG_PATH}" "${DMG_PATH}.sha256"
cat "${DMG_PATH}.sha256"
