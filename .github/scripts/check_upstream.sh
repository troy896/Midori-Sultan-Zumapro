#!/usr/bin/env bash
set -euo pipefail

RELEASE_TAG="${RELEASE_TAG:-auto-$(date -u +%Y%m%d)-${GITHUB_RUN_NUMBER:-0}}"
FORCE_BUILD="${FORCE_BUILD:-false}"
NOMOUNT_BRANCH="${NOMOUNT_BRANCH:-dev}"

github_commit_info() {
  local repo="$1"
  local branch="$2"
  local path="${3:-}"
  gh api \
    "repos/${repo}/commits?sha=${branch}&path=${path}&per_page=1" \
    --jq '.[0] | [.sha, (.commit.message | split("\n")[0])] | @tsv'
}

github_release_or_commit_info() {
  local repo="$1"
  local branch="${2:-main}"
  local out
  out="$(gh api "repos/${repo}/releases?per_page=1" \
    --jq 'if length > 0 then [(.[0].tag_name + "@" + ((.[0].assets | map(.updated_at) | max) // .[0].published_at // .[0].created_at // "")), (.[0].name // .[0].tag_name)] | @tsv else empty end' 2>/dev/null || true)"
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
  else
    github_commit_info "$repo" "$branch"
  fi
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

This build was triggered by upstream changes (SUSFS, kernel, or companion modules).

EOF

# Find the newest release carrying nightly.json (supports both versioned auto-* releases and legacy Nightly).
ASSET_URL="$(gh api "repos/${GITHUB_REPOSITORY}/releases?per_page=20" \
  --jq 'sort_by(.published_at // .created_at // "") | reverse | map(.assets[] | select(.name == "nightly.json") | .url) | .[0] // empty' || true)"
if [ -n "${ASSET_URL:-}" ]; then
  gh api -H "Accept: application/octet-stream" "$ASSET_URL" > "$OLD_JSON" || rm -f "$OLD_JSON"
fi

NEW_SOURCE="$(git rev-parse HEAD)"
SOURCE_MSG="$(git log -1 --pretty=%s)"

IFS=$'\t' read -r NEW_REXXSU REXXSU_MSG < <(github_commit_info "RexxSU/KernelSU" "rebase" "kernel")
IFS=$'\t' read -r NEW_MIDORI_KSU MIDORI_KSU_MSG < <(github_commit_info "midori01/KernelSU" "xx")
IFS=$'\t' read -r NEW_MIDORISU_APK MIDORISU_APK_MSG < <(github_release_or_commit_info "midori01/KernelSU" "main")
IFS=$'\t' read -r NEW_SUSFS SUSFS_MSG < <(gitlab_commit_info "simonpunk/susfs4ksu" "gki-android14-6.1")
IFS=$'\t' read -r NEW_NOMOUNT NOMOUNT_MSG < <(github_commit_info "maxsteeel/nomount" "$NOMOUNT_BRANCH")
IFS=$'\t' read -r NEW_TOSYA TOSYA_MSG < <(github_commit_info "Rouyashiki/Tosya" "main")
IFS=$'\t' read -r NEW_KRIZYGISK KRIZYGISK_MSG < <(github_release_or_commit_info "krilikd-factory/KriZygisk" "main")
IFS=$'\t' read -r NEW_KRISUSFS KRISUSFS_MSG < <(github_release_or_commit_info "krilikd-factory/KriSUSFS" "main")
IFS=$'\t' read -r NEW_KRINTEGRITY KRINTEGRITY_MSG < <(github_release_or_commit_info "krilikd-factory/KRINTEGRITY" "main")
IFS=$'\t' read -r NEW_RKPSCOPE RKPSCOPE_MSG < <(github_release_or_commit_info "midori01/RkpScope" "main")
IFS=$'\t' read -r NEW_OTG_SHIM OTG_SHIM_MSG < <(github_commit_info "leegarchat/twrp_device_google_pixels" "R12_16" "include/source/otg_host_shim")

NIGHTLY_JSON="$(jq -cn \
  --arg source "$NEW_SOURCE" \
  --arg rexxsu "$NEW_REXXSU" \
  --arg midori_ksu "$NEW_MIDORI_KSU" \
  --arg midorisu_apk "$NEW_MIDORISU_APK" \
  --arg susfs "$NEW_SUSFS" \
  --arg nomount "$NEW_NOMOUNT" \
  --arg tosya "$NEW_TOSYA" \
  --arg krizygisk "$NEW_KRIZYGISK" \
  --arg krisusfs "$NEW_KRISUSFS" \
  --arg krintegrity "$NEW_KRINTEGRITY" \
  --arg rkpscope "$NEW_RKPSCOPE" \
  --arg otg_shim "$NEW_OTG_SHIM" \
  '{source:$source, rexxsu:$rexxsu, midori_ksu:$midori_ksu, midorisu_apk:$midorisu_apk, susfs:$susfs, nomount:$nomount, tosya:$tosya, krizygisk:$krizygisk, krisusfs:$krisusfs, krintegrity:$krintegrity, rkpscope:$rkpscope, otg_shim:$otg_shim}')"

SUSFS_CHANGED="false"
SHOULD_BUILD="false"

add_note() {
  local title="$1"
  local ref="$2"
  local msg="$3"
  local short_ref="$ref"
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    short_ref="${ref:0:7}"
  fi
  cat >> "$NOTES_FILE" <<EOF
### ${title}
- \`${short_ref}\` — ${msg}

EOF
}

check_field() {
  local key="$1"
  local title="$2"
  local new_val="$3"
  local msg="$4"
  local is_susfs="${5:-false}"
  local old_val
  old_val="$(jq -r --arg k "$key" '.[$k] // ""' "$OLD_JSON")"
  if [ "$old_val" != "$new_val" ]; then
    SHOULD_BUILD="true"
    if [ "$is_susfs" = "true" ]; then
      SUSFS_CHANGED="true"
    fi
    add_note "$title" "$new_val" "$msg"
  fi
}

if [ "$FORCE_BUILD" = "true" ] || [ ! -s "$OLD_JSON" ]; then
  echo "[+] First run or force_build=true: scheduling MidoriSU-XX."
  SHOULD_BUILD="true"
  if [ ! -s "$OLD_JSON" ]; then
    SUSFS_CHANGED="true"
  fi
  add_note "Kernel Source" "$NEW_SOURCE" "$SOURCE_MSG"
else
  check_field "source" "Kernel Source" "$NEW_SOURCE" "$SOURCE_MSG"
  check_field "susfs" "SUSFS" "$NEW_SUSFS" "$SUSFS_MSG" "true"
  check_field "rexxsu" "RexxSU/KernelSU" "$NEW_REXXSU" "$REXXSU_MSG"
  check_field "midori_ksu" "MidoriSU-XX" "$NEW_MIDORI_KSU" "$MIDORI_KSU_MSG"
  check_field "midorisu_apk" "MidoriSU APK" "$NEW_MIDORISU_APK" "$MIDORISU_APK_MSG"
  check_field "nomount" "NoMount (${NOMOUNT_BRANCH})" "$NEW_NOMOUNT" "$NOMOUNT_MSG"
  check_field "tosya" "Tosya" "$NEW_TOSYA" "$TOSYA_MSG"
  check_field "krizygisk" "KriZygisk" "$NEW_KRIZYGISK" "$KRIZYGISK_MSG"
  check_field "krisusfs" "KriSUSFS" "$NEW_KRISUSFS" "$KRISUSFS_MSG"
  check_field "krintegrity" "KRINTEGRITY" "$NEW_KRINTEGRITY" "$KRINTEGRITY_MSG"
  check_field "rkpscope" "RKP-Scope" "$NEW_RKPSCOPE" "$RKPSCOPE_MSG"
  check_field "otg_shim" "otg_host_shim" "$NEW_OTG_SHIM" "$OTG_SHIM_MSG"
fi

if [ "$SHOULD_BUILD" = "true" ]; then
  echo "[+] Upstream changes detected; scheduling MidoriSU-XX build (susfs_changed=${SUSFS_CHANGED})."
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
