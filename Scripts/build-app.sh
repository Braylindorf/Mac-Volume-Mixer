#!/usr/bin/env bash
#
# build-app.sh — Builds a release arm64 macOS 27 .app bundle for Volume Mixer.
#
# Usage:
#   Scripts/build-app.sh
#   VERSION="1.0.0" Scripts/build-app.sh
#   SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" Scripts/build-app.sh
#   APP_NAME="My Mixer" Scripts/build-app.sh
#
# Output:
#   dist/<APP_NAME>.app (default: dist/Volume Mixer.app)
#   dist/<ZIP_BASENAME>-<VERSION>-arm64.zip (VERSION defaults to the one in App/Info.plist)
#   dist/<ZIP_BASENAME>-<VERSION>-arm64.zip.sha256
#
# Notes:
#   - Unsandboxed macOS 27 app. The release binary is stripped so it carries no paths from the
#     build machine. No entitlements file is needed: Core Audio process taps are gated by TCC
#     (NSAudioCaptureUsageDescription), SMAppService.mainApp only requires a signed bundle, and
#     Carbon RegisterEventHotKey requires no entitlements or Accessibility permission.
#   - Defaults to ad-hoc signing (`codesign --force --sign -`) when SIGN_IDENTITY is unset.
#   - Idempotent: rebuilds in a clean staging directory and replaces dist/<APP_NAME>.app.
#   - Regenerates App/AppIcon.icon from Scripts/generate-icon.swift and compiles it with
#     xcrun actool into Assets.car (macOS 27 layered Liquid Glass icon) + AppIcon.icns.

set -euo pipefail

# Single source of truth for the app bundle's display name.
APP_NAME="${APP_NAME:-Volume Mixer}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SCRATCH_PATH="${REPO_ROOT}/.build-shell"
DIST_DIR="${REPO_ROOT}/dist"
INFO_PLIST_SRC="${REPO_ROOT}/App/Info.plist"
ICON_SOURCE="${REPO_ROOT}/App/AppIcon.icon"

PLIST_VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${INFO_PLIST_SRC}")"
VERSION="${VERSION:-${PLIST_VERSION}}"
ZIP_BASENAME="${APP_NAME// /-}"

APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
APP_ZIP="${DIST_DIR}/${ZIP_BASENAME}-${VERSION}-arm64.zip"
APP_ZIP_SHA256="${APP_ZIP}.sha256"

STAGING_DIR="$(mktemp -d "${TMPDIR:-/tmp}/volume-mixer-pkg.XXXXXX")"
trap 'rm -rf "${STAGING_DIR}"' EXIT

echo "==> Building ${APP_NAME} (release, arm64)..."
cd "${REPO_ROOT}"
swift build \
  --scratch-path "${SCRATCH_PATH}" \
  -c release \
  --arch arm64 \
  --product VolumeMixer

BIN_DIR="$(swift build \
  --scratch-path "${SCRATCH_PATH}" \
  -c release \
  --arch arm64 \
  --show-bin-path)"
EXECUTABLE="${BIN_DIR}/VolumeMixer"

if [[ ! -x "${EXECUTABLE}" ]]; then
  echo "error: expected built executable at ${EXECUTABLE}" >&2
  exit 1
fi

echo "==> Generating and compiling Liquid Glass app icon..."
swift "${SCRIPT_DIR}/generate-icon.swift" "${ICON_SOURCE}"

ICON_OUT="${STAGING_DIR}/icon-compiled"
mkdir -p "${ICON_OUT}"
xcrun actool "${ICON_SOURCE}" \
  --compile "${ICON_OUT}" \
  --output-format human-readable-text \
  --notices --warnings --errors \
  --output-partial-info-plist "${STAGING_DIR}/icon-partial.plist" \
  --app-icon AppIcon \
  --include-all-app-icons \
  --enable-on-demand-resources NO \
  --development-region en \
  --target-device mac \
  --minimum-deployment-target 27.0 \
  --platform macosx

if [[ ! -f "${ICON_OUT}/Assets.car" || ! -f "${ICON_OUT}/AppIcon.icns" ]]; then
  echo "error: actool did not produce Assets.car and AppIcon.icns" >&2
  exit 1
fi

echo "==> Assembling ${APP_NAME}.app..."
STAGED_BUNDLE="${STAGING_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${STAGED_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${EXECUTABLE}" "${MACOS_DIR}/VolumeMixer"
chmod 755 "${MACOS_DIR}/VolumeMixer"
# Drop the debug map and local symbols. The debug map holds absolute paths from this Mac
# (the source folder, the home folder's name), which must not travel with a shared copy.
strip -S -x "${MACOS_DIR}/VolumeMixer"

cp "${INFO_PLIST_SRC}" "${CONTENTS_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName ${APP_NAME}" "${CONTENTS_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName ${APP_NAME}" "${CONTENTS_DIR}/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "${CONTENTS_DIR}/Info.plist"
plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

cp "${ICON_OUT}/Assets.car" "${RESOURCES_DIR}/Assets.car"
cp "${ICON_OUT}/AppIcon.icns" "${RESOURCES_DIR}/AppIcon.icns"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

echo "==> Code signing (${SIGN_IDENTITY})..."
CODESIGN_ARGS=(--force --deep --sign "${SIGN_IDENTITY}")
if [[ "${SIGN_IDENTITY}" != "-" ]]; then
  CODESIGN_ARGS+=(--options runtime --timestamp)
fi
codesign "${CODESIGN_ARGS[@]}" "${STAGED_BUNDLE}"

echo "==> Verifying bundle signature..."
codesign --verify --deep --strict "${STAGED_BUNDLE}"

mkdir -p "${DIST_DIR}"
rm -rf "${APP_BUNDLE}"
mv "${STAGED_BUNDLE}" "${APP_BUNDLE}"

# The copy to distribute. ditto keeps the bundle's signature intact while stripping extended
# attributes such as macOS provenance tags.
echo "==> Packaging $(basename "${APP_ZIP}")..."
rm -f "${APP_ZIP}" "${APP_ZIP_SHA256}"
ditto -c -k --keepParent --norsrc --noextattr "${APP_BUNDLE}" "${APP_ZIP}"
(cd "${DIST_DIR}" && shasum -a 256 "$(basename "${APP_ZIP}")" > "$(basename "${APP_ZIP_SHA256}")")

echo "==> Built:"
echo "${APP_BUNDLE}"
echo "${APP_ZIP}"
echo "${APP_ZIP_SHA256}"
