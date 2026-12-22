#!/usr/bin/env bash
set -euo pipefail

# Build & package Freefall.app (with lightweight Sidecar scripts bundled inside
# Contents/Resources/Sidecar/) into a distributable Freefall.dmg for Apple Silicon Macs.
#
# Usage:
#   ./scripts/build_dmg.sh
#
# Optional environment variables for Gatekeeper-clean GitHub Releases:
#   DEVELOPER_ID="Developer ID Application: Your Name (TEAMID)"
#   NOTARY_PROFILE="freefall-notary"   # created via `xcrun notarytool store-credentials`
#   VERSION="1.0.0"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${VERSION:-1.0.0}"
APP_NAME="Freefall"
SCHEME="Freefall"
DERIVED_DATA="${ROOT_DIR}/.derivedData-release"
DIST_DIR="${ROOT_DIR}/dist"
STAGING_DIR="${DIST_DIR}/dmg-staging"
DMG_NAME="${APP_NAME}-${VERSION}-arm64.dmg"
DMG_PATH="${DIST_DIR}/${DMG_NAME}"
ENTITLEMENTS="${ROOT_DIR}/Freefall/Freefall.entitlements"

echo "==> Building ${APP_NAME} V${VERSION} (Release, arm64)..."
xcodebuild \
  -project "${ROOT_DIR}/Freefall.xcodeproj" \
  -scheme "${SCHEME}" \
  -configuration Release \
  -arch arm64 \
  -derivedDataPath "${DERIVED_DATA}" \
  CODE_SIGNING_ALLOWED=NO \
  MARKETING_VERSION="${VERSION}" \
  clean build

BUILT_APP="${DERIVED_DATA}/Build/Products/Release/${APP_NAME}.app"
if [ ! -d "${BUILT_APP}" ]; then
  echo "ERROR: Built app not found at ${BUILT_APP}"
  exit 1
fi

rm -rf "${STAGING_DIR}" "${DMG_PATH}"
mkdir -p "${STAGING_DIR}"
cp -R "${BUILT_APP}" "${STAGING_DIR}/${APP_NAME}.app"

# Bundle lightweight Sidecar scripts (NO .venv / .tools / __pycache__).
# At runtime SidecarSupervisor syncs these to ~/Library/Application Support/Freefall/Sidecar/
# so one-click setup never mutates the signed .app bundle.
APP_SIDECAR="${STAGING_DIR}/${APP_NAME}.app/Contents/Resources/Sidecar"
mkdir -p "${APP_SIDECAR}"
for f in server.py setup.sh requirements.txt mcp_client.py mcp_builtins.py mcp_web_search.py mcp_servers.json; do
  if [ -f "${ROOT_DIR}/Sidecar/${f}" ]; then
    cp "${ROOT_DIR}/Sidecar/${f}" "${APP_SIDECAR}/${f}"
  fi
done
chmod 755 "${APP_SIDECAR}/setup.sh"

# Sign the bundle
TARGET_APP="${STAGING_DIR}/${APP_NAME}.app"
if [ -n "${DEVELOPER_ID:-}" ]; then
  echo "==> Signing with Developer ID: ${DEVELOPER_ID}..."
  codesign --force --deep --options runtime --timestamp \
    --entitlements "${ENTITLEMENTS}" \
    --sign "${DEVELOPER_ID}" \
    "${TARGET_APP}"
else
  echo "==> Ad-hoc signing (set DEVELOPER_ID for notarized GitHub Releases)..."
  codesign --force --deep \
    --entitlements "${ENTITLEMENTS}" \
    --sign - \
    "${TARGET_APP}"
fi

codesign --verify --deep --strict "${TARGET_APP}"

# Add /Applications drag-and-drop symlink
ln -s /Applications "${STAGING_DIR}/Applications"

echo "==> Creating ${DMG_PATH}..."
hdiutil create \
  -volname "${APP_NAME} ${VERSION}" \
  -srcfolder "${STAGING_DIR}" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "${DMG_PATH}"

rm -rf "${STAGING_DIR}"

# Optional Apple notarization & stapling
if [ -n "${DEVELOPER_ID:-}" ] && [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "==> Submitting to Apple Notary Service (profile: ${NOTARY_PROFILE})..."
  xcrun notarytool submit "${DMG_PATH}" \
    --keychain-profile "${NOTARY_PROFILE}" \
    --wait
  echo "==> Stapling notarization ticket..."
  xcrun stapler staple "${DMG_PATH}"
fi

SHA256="$(shasum -a 256 "${DMG_PATH}" | awk '{print $1}')"
SIZE="$(du -sh "${DMG_PATH}" | awk '{print $1}')"

echo ""
echo "==> Done!"
echo "    DMG:    ${DMG_PATH} (${SIZE})"
echo "    SHA256: ${SHA256}"
if [ -z "${DEVELOPER_ID:-}" ]; then
  echo ""
  echo "NOTE: This DMG is ad-hoc signed. For smooth Gatekeeper-free installs from GitHub Releases,"
  echo "      set DEVELOPER_ID and NOTARY_PROFILE and re-run (see Apple Developer Program)."
  echo "      Users of an ad-hoc build may need: Right-click -> Open (or xattr -cr /Applications/Freefall.app)."
fi
