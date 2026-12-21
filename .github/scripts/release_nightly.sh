#!/usr/bin/env bash
set -euo pipefail

RELEASE_TAG="${1:?Usage: $0 <release_tag> <dist_dir> <nightly_json> <release_notes>}"
DIST_DIR="${2:?Usage: $0 <release_tag> <dist_dir> <nightly_json> <release_notes>}"
NIGHTLY_JSON="${3:?Usage: $0 <release_tag> <dist_dir> <nightly_json> <release_notes>}"
RELEASE_NOTES="${4:?Usage: $0 <release_tag> <dist_dir> <nightly_json> <release_notes>}"

shopt -s nullglob
FILES=("${DIST_DIR}"/*.zip "${DIST_DIR}"/*.apk)
(( ${#FILES[@]} )) || { echo "::error::No ZIP files found in ${DIST_DIR}"; exit 1; }

printf '%s\n' "$NIGHTLY_JSON" | jq . > "${DIST_DIR}/nightly.json"

if ! gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  echo "[+] Creating release ${RELEASE_TAG}..."
  gh release create "$RELEASE_TAG" \
    --title "$RELEASE_TAG" \
    --notes "$RELEASE_NOTES"
fi

echo "[+] Uploading packages and nightly.json to ${RELEASE_TAG}..."
gh release upload "$RELEASE_TAG" \
  "${FILES[@]}" \
  "${DIST_DIR}/nightly.json" \
  --clobber

echo "[+] Updating release notes for ${RELEASE_TAG}..."
gh release edit "$RELEASE_TAG" \
  --title "$RELEASE_TAG" \
  --notes "$RELEASE_NOTES"
