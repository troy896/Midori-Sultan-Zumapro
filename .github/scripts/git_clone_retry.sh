#!/usr/bin/env bash
set -euo pipefail

# Usage: git_clone_retry.sh <dest_dir> <git clone args...>
# Retries transient git clone failures (curl 56, early EOF, connection reset),
# cleaning <dest_dir> before each attempt and switching to HTTP/1.1 on retries.
if [ "$#" -lt 2 ]; then
  echo "Usage: $0 <dest_dir> <git-clone-args...>" >&2
  exit 2
fi

DEST="$1"
shift

MAX_ATTEMPTS="${GIT_CLONE_RETRIES:-5}"
DELAY="${GIT_CLONE_RETRY_DELAY:-5}"

for attempt in $(seq 1 "$MAX_ATTEMPTS"); do
  rm -rf "$DEST"
  EXTRA_ARGS=()
  if [ "$attempt" -gt 1 ]; then
    EXTRA_ARGS+=(-c http.version=HTTP/1.1 -c core.compression=0 -c http.postBuffer=524288000)
  fi
  if git "${EXTRA_ARGS[@]}" clone "$@" "$DEST"; then
    exit 0
  fi
  echo "[!] git clone into '$DEST' failed (attempt ${attempt}/${MAX_ATTEMPTS}); retrying in ${DELAY}s..." >&2
  sleep "$DELAY"
  DELAY=$((DELAY * 2))
done

echo "::error::git clone into '$DEST' failed after ${MAX_ATTEMPTS} attempts." >&2
exit 1
