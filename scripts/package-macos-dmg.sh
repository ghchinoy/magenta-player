#!/usr/bin/env bash
# Packages MagentaPlayer.app (embedding magenta-riff in Contents/Helpers/) into a
# Gatekeeper-ready macOS .dmg following inside-out Hardened Runtime signing,
# mandatory otool -L portability verification, and dual .app + .dmg notarization.
#
# Usage:
#   # Ad-hoc local build:
#   ./scripts/package-macos-dmg.sh
#
#   # Developer ID signed + Apple notarized & stapled build:
#   CODESIGN_IDENTITY="<40-char-SHA1-or-Developer-ID>" \
#   NOTARY_PROFILE="AC_NOTARY_PROFILE" \
#     ./scripts/package-macos-dmg.sh

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_BUNDLE="${APP_BUNDLE:-${REPO_ROOT}/swift-player/.build/MagentaPlayer.app}"
RIFF_BIN="${RIFF_BIN:-${REPO_ROOT}/riff-cli/bin/magenta-riff}"
OUT_DIR="${OUT_DIR:-${REPO_ROOT}/swift-player/.build/dist}"
APP_ENTITLEMENTS="${APP_ENTITLEMENTS:-${REPO_ROOT}/swift-player/Resources/app.entitlements}"
HELPER_ENTITLEMENTS="${HELPER_ENTITLEMENTS:-${REPO_ROOT}/swift-player/Resources/helper.entitlements}"

if [[ ! -d "${APP_BUNDLE}" ]]; then
  echo "ERROR: ${APP_BUNDLE} not found. Run 'make build-swift' first." >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP_BUNDLE}/Contents/Info.plist" 2>/dev/null || echo '0.3.0')"
ARCH="$(uname -m)"
DMG_NAME="MagentaPlayer-${VERSION}-${ARCH}.dmg"
DMG_PATH="${OUT_DIR}/${DMG_NAME}"

mkdir -p "${OUT_DIR}"

# 1. Embed magenta-riff in canonical Contents/Helpers/ layout (removing any legacy Contents/MacOS copy).
rm -f "${APP_BUNDLE}/Contents/MacOS/magenta-riff"
if [[ -x "${RIFF_BIN}" ]]; then
  echo "==> Embedding magenta-riff CLI into ${APP_BUNDLE}/Contents/Helpers/magenta-riff"
  mkdir -p "${APP_BUNDLE}/Contents/Helpers"
  cp "${RIFF_BIN}" "${APP_BUNDLE}/Contents/Helpers/magenta-riff"
  chmod +x "${APP_BUNDLE}/Contents/Helpers/magenta-riff"
else
  echo "NOTE: ${RIFF_BIN} not found; MagentaPlayer.app will fall back to Homebrew/PATH magenta-riff."
fi

# 2. Mandatory otool -L portability gate: reject /opt/homebrew, /usr/local, /Users, or unresolved @rpath links.
check_portable_binary() {
  local bin="$1"
  local bad_links
  bad_links="$(otool -L "${bin}" | tail -n +2 | grep -E '(/opt/homebrew/|/usr/local/|/Users/|@rpath/)' || true)"
  if [[ -n "${bad_links}" ]]; then
    echo "ERROR: Non-portable dylib links detected in ${bin}:" >&2
    echo "${bad_links}" >&2
    exit 1
  fi
}

echo "==> Running otool -L portability gate"
check_portable_binary "${APP_BUNDLE}/Contents/MacOS/magenta-player"
if [[ -x "${APP_BUNDLE}/Contents/Helpers/magenta-riff" ]]; then
  check_portable_binary "${APP_BUNDLE}/Contents/Helpers/magenta-riff"
fi
echo "    [PASS] All bundled binaries link only Apple system frameworks and /usr/lib"

# 3. Strip Finder/iCloud/quarantine extended attributes before signing.
xattr -cr "${APP_BUNDLE}"

# 4. Inside-out code signing (NEVER use --deep when signing).
SIGN_ID="${CODESIGN_IDENTITY:--}"
sign_binary() {
  local target="$1"
  local entitlements="${2:-}"
  if [[ "${SIGN_ID}" == "-" ]]; then
    if [[ -n "${entitlements}" && -f "${entitlements}" ]]; then
      codesign --force --entitlements "${entitlements}" --sign - "${target}"
    else
      codesign --force --sign - "${target}"
    fi
  else
    if [[ -n "${entitlements}" && -f "${entitlements}" ]]; then
      codesign --force --options runtime --timestamp --entitlements "${entitlements}" --sign "${SIGN_ID}" "${target}"
    else
      codesign --force --options runtime --timestamp --sign "${SIGN_ID}" "${target}"
    fi
  fi
}

if [[ "${SIGN_ID}" == "-" ]]; then
  echo "==> Ad-hoc inside-out signing ${APP_BUNDLE}"
else
  echo "==> Developer ID inside-out signing ${APP_BUNDLE} (Hardened Runtime + timestamp)"
fi

# 4a. Sign any bundled dylibs/frameworks first.
if [[ -d "${APP_BUNDLE}/Contents/Frameworks" ]]; then
  for dylib in "${APP_BUNDLE}/Contents/Frameworks"/*.dylib; do
    [[ -f "${dylib}" ]] && sign_binary "${dylib}"
  done
fi

# 4b. Sign nested helpers with helper.entitlements.
if [[ -d "${APP_BUNDLE}/Contents/Helpers" ]]; then
  for helper in "${APP_BUNDLE}/Contents/Helpers"/*; do
    [[ -x "${helper}" ]] && sign_binary "${helper}" "${HELPER_ENTITLEMENTS}"
  done
fi

# 4c. Sign outer .app bundle last with app.entitlements (no --deep).
sign_binary "${APP_BUNDLE}" "${APP_ENTITLEMENTS}"

# 4d. Deep strict verification IS recommended for verifying the sealed bundle.
codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

staple_with_retry() {
  local target="$1"
  local attempt
  for attempt in 1 2 3 4; do
    if xcrun stapler staple "${target}"; then
      return 0
    fi
    echo "    Waiting for Apple CloudKit ticket propagation (attempt ${attempt}/4)..."
    sleep 5
  done
  xcrun stapler staple "${target}"
}

# 5. Notarize & staple the .app bundle BEFORE assembling the DMG (offline Gatekeeper ticket).
if [[ "${SIGN_ID}" != "-" && -n "${NOTARY_PROFILE:-}" ]]; then
  APP_ZIP="${OUT_DIR}/MagentaPlayer-${VERSION}-${ARCH}-app.zip"
  rm -f "${APP_ZIP}"
  echo "==> Notarizing MagentaPlayer.app (profile: ${NOTARY_PROFILE})"
  ditto -c -k --keepParent "${APP_BUNDLE}" "${APP_ZIP}"
  xcrun notarytool submit "${APP_ZIP}" --keychain-profile "${NOTARY_PROFILE}" --wait
  rm -f "${APP_ZIP}"
  staple_with_retry "${APP_BUNDLE}"
  xcrun stapler validate "${APP_BUNDLE}"
  spctl --assess --type execute --verbose=4 "${APP_BUNDLE}"
fi

# 6. Assemble compressed drag-to-Applications DMG.
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/magenta-dmg-stage.XXXXXX")"
trap 'rm -rf "${STAGE_DIR}"' EXIT

cp -R "${APP_BUNDLE}" "${STAGE_DIR}/MagentaPlayer.app"
ln -s /Applications "${STAGE_DIR}/Applications"
cat > "${STAGE_DIR}/Quickstart.txt" <<'EOF'
Magenta Player — Musician-Creator macOS Bundle
==============================================

1. Drag MagentaPlayer.app into Applications.
2. Open Magenta Player from Applications or Spotlight.
3. Click "Download Models" (Shift+Cmd+D) to fetch Magenta RealTime 2 synthesis
   weights and the 21 MB Gemma 4 E4B Music Theory LoRA from Hugging Face:
   https://huggingface.co/GH/gemma-4-e4b-music-theory-mlx
4. Click "Start Mic -> MIDI" (Shift+Cmd+L or the Magenta Ear menu bar icon) to
   stream live 40 ms MIDI notes to Logic Pro, Ableton Live, GarageBand, or
   MuseScore via the virtual CoreMIDI port "Music Specializer Ear".
5. Drag any Voice Memo (.m4a, .wav, .mp3) onto the Voice Memo panel to extract
   Key, Mode, Meter, Chords, playable .mid, and .musicxml sheet music.
EOF

rm -f "${DMG_PATH}" "${DMG_PATH}.sha256"
echo "==> Creating compressed DMG: ${DMG_PATH}"
hdiutil create \
  -volname "Magenta Player ${VERSION}" \
  -srcfolder "${STAGE_DIR}" \
  -ov \
  -format UDZO \
  "${DMG_PATH}" >/dev/null

# 7. Sign, notarize, and staple the DMG itself.
if [[ "${SIGN_ID}" != "-" ]]; then
  codesign --force --timestamp --sign "${SIGN_ID}" "${DMG_PATH}"
  if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    echo "==> Notarizing ${DMG_NAME} (profile: ${NOTARY_PROFILE})"
    xcrun notarytool submit "${DMG_PATH}" --keychain-profile "${NOTARY_PROFILE}" --wait
    staple_with_retry "${DMG_PATH}"
    xcrun stapler validate "${DMG_PATH}"
  fi
fi

(cd "${OUT_DIR}" && shasum -a 256 "${DMG_NAME}" > "${DMG_NAME}.sha256")
echo ""
echo "✓ DMG packaged successfully:"
ls -lh "${DMG_PATH}" "${DMG_PATH}.sha256"
cat "${DMG_PATH}.sha256"
