#!/usr/bin/env bash
set -euo pipefail

RELEASE_TAG="${RELEASE_TAG:-Nightly}"
FORCE_BUILD="${FORCE_BUILD:-false}"

github_commit_info() {
  local repo="$1"
  local branch="$2"
  local path="${3:-}"
  gh api \
    "repos/${repo}/commits?sha=${branch}&path=${path}&per_page=1" \
    --jq '.[0] | [.sha, (.commit.message | split("\n")[0])] | @tsv'
}

gitlab_commit_info() {
  local project="$1"
  local branch="$2"
  local encoded="${project//\//%2F}"
  if curl -fsSL "https://gitlab.com/api/v4/projects/${encoded}/repository/branches/${branch}" -o /tmp/gl_branch.json 2>/dev/null; then
    jq -r '[.commit.id, .commit.title] | @tsv' /tmp/gl_branch.json
  else
    github_commit_info "midori01/susfs4ksu" "$branch"
  fi
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

NOTES_FILE="${TMP_DIR}/release_notes.md"
OLD_JSON="${TMP_DIR}/old_nightly.json"

cat > "$NOTES_FILE" <<EOF
## Automated Build (${RELEASE_TAG})

This build was triggered by upstream changes.

EOF

if gh release view "$RELEASE_TAG" >/dev/null 2>&1; then
  ASSET_URL="$(gh api "repos/${GITHUB_REPOSITORY}/releases/tags/${RELEASE_TAG}" \
    --jq '.assets[] | select(.name=="nightly.json") | .url' || true)"
  if [ -n "${ASSET_URL:-}" ]; then
    gh api -H "Accept: application/octet-stream" "$ASSET_URL" > "$OLD_JSON" || rm -f "$OLD_JSON"
  fi
fi


NEW_SOURCE="$(git rev-parse HEAD)"
SOURCE_MSG="$(git log -1 --pretty=%s)"

IFS=$'\t' read -r NEW_REXXSU REXXSU_MSG < <(github_commit_info "RexxSU/KernelSU" "rebase" "kernel")
IFS=$'\t' read -r NEW_MIDORI_KSU MIDORI_KSU_MSG < <(github_commit_info "midori01/KernelSU" "xx")
IFS=$'\t' read -r NEW_SUSFS SUSFS_MSG < <(gitlab_commit_info "simonpunk/susfs4ksu" "gki-android14-6.1")
IFS=$'\t' read -r NEW_NOMOUNT NOMOUNT_MSG < <(github_commit_info "maxsteeel/nomount" "master" "kernel")
IFS=$'\t' read -r NEW_VPNHIDE VPNHIDE_MSG < <(github_commit_info "soranerai/vpnhide_next_backend" "main")
IFS=$'\t' read -r NEW_FGETPRIORITY FGETPRIORITY_MSG < <(github_commit_info "aerath-stuff/fgetpriority" "master" "kernel")
IFS=$'\t' read -r NEW_OTG_SHIM OTG_SHIM_MSG < <(github_commit_info "leegarchat/twrp_device_google_pixels" "R12_16" "include/source/otg_host_shim")

NIGHTLY_JSON="$(jq -cn \
  --arg source "$NEW_SOURCE" \
  --arg rexxsu "$NEW_REXXSU" \
  --arg midori_ksu "$NEW_MIDORI_KSU" \
  --arg susfs "$NEW_SUSFS" \
  --arg nomount "$NEW_NOMOUNT" \
  --arg vpnhide_next "$NEW_VPNHIDE" \
  --arg fgetpriority "$NEW_FGETPRIORITY" \
  --arg otg_shim "$NEW_OTG_SHIM" \
  '{source:$source, rexxsu:$rexxsu, midori_ksu:$midori_ksu, susfs:$susfs, nomount:$nomount, vpnhide_next:$vpnhide_next, fgetpriority:$fgetpriority, otg_shim:$otg_shim}')"

SUSFS_CHANGED="false"

add_note() {
  local title="$1"
  local sha="$2"
  local msg="$3"
  cat >> "$NOTES_FILE" <<EOF
### ${title}
- \`${sha:0:7}\` — ${msg}

EOF
}

SHOULD_BUILD="false"
add_shared_variants() {
  SHOULD_BUILD="true"
}

if [ "$FORCE_BUILD" = "true" ] || [ ! -s "$OLD_JSON" ]; then
  echo "[+] First run or force_build=true: scheduling MidoriSU-XX."
  add_shared_variants
  if [ ! -s "$OLD_JSON" ]; then
    SUSFS_CHANGED="true"
  fi
  add_note "Kernel Source" "$NEW_SOURCE" "$SOURCE_MSG"
else
  OLD_SOURCE="$(jq -r '.source // ""' "$OLD_JSON")"
  OLD_REXXSU="$(jq -r '.rexxsu // ""' "$OLD_JSON")"
  OLD_MIDORI_KSU="$(jq -r '.midori_ksu // ""' "$OLD_JSON")"
  OLD_SUSFS="$(jq -r '.susfs // ""' "$OLD_JSON")"
  OLD_NOMOUNT="$(jq -r '.nomount // ""' "$OLD_JSON")"
  OLD_VPNHIDE="$(jq -r '.vpnhide_next // ""' "$OLD_JSON")"
  OLD_FGETPRIORITY="$(jq -r '.fgetpriority // ""' "$OLD_JSON")"
  OLD_OTG_SHIM="$(jq -r '.otg_shim // ""' "$OLD_JSON")"

  if [ "$OLD_SOURCE" != "$NEW_SOURCE" ]; then
    add_shared_variants
    add_note "Kernel Source" "$NEW_SOURCE" "$SOURCE_MSG"
  fi
  if [ "$OLD_SUSFS" != "$NEW_SUSFS" ]; then
    add_shared_variants
    SUSFS_CHANGED="true"
    add_note "SUSFS" "$NEW_SUSFS" "$SUSFS_MSG"
  fi
  if [ "$OLD_NOMOUNT" != "$NEW_NOMOUNT" ]; then
    add_shared_variants
    add_note "NoMount" "$NEW_NOMOUNT" "$NOMOUNT_MSG"
  fi
  if [ "$OLD_VPNHIDE" != "$NEW_VPNHIDE" ]; then
    add_shared_variants
    add_note "VPNHide Next" "$NEW_VPNHIDE" "$VPNHIDE_MSG"
  fi
  if [ "$OLD_FGETPRIORITY" != "$NEW_FGETPRIORITY" ]; then
    add_shared_variants
    add_note "fgetpriority" "$NEW_FGETPRIORITY" "$FGETPRIORITY_MSG"
  fi
  if [ "$OLD_OTG_SHIM" != "$NEW_OTG_SHIM" ]; then
    add_shared_variants
    add_note "otg_host_shim" "$NEW_OTG_SHIM" "$OTG_SHIM_MSG"
  fi
  if [ "$OLD_REXXSU" != "$NEW_REXXSU" ]; then
    SHOULD_BUILD="true"
    add_note "RexxSU/KernelSU" "$NEW_REXXSU" "$REXXSU_MSG"
  fi
  if [ "$OLD_MIDORI_KSU" != "$NEW_MIDORI_KSU" ]; then
    SHOULD_BUILD="true"
    add_note "MidoriSU-XX" "$NEW_MIDORI_KSU" "$MIDORI_KSU_MSG"
  fi
fi

if [ "$SHOULD_BUILD" = "true" ]; then
  echo "[+] Upstream changes detected; scheduling MidoriSU-XX build."
else
  echo "[+] No upstream changes detected."
fi

{
  echo "should_build=$SHOULD_BUILD"
  echo "susfs_changed=$SUSFS_CHANGED"
  echo "nightly_json=$NIGHTLY_JSON"
  echo "release_tag=$RELEASE_TAG"
  echo "release_notes<<EOF"
  cat "$NOTES_FILE"
  echo "EOF"
} >> "$GITHUB_OUTPUT"
