#!/usr/bin/env bash
# Merges each "<sha> <repo url> <ref> <label>" line of STACK_FILE onto HEAD.
set -euo pipefail
: "${STACK_FILE:?}"

while read -r sha url ref label; do
  [ -n "$sha" ] || continue
  git fetch --no-tags --quiet "$url" "$ref"
  fetched=$(git rev-parse FETCH_HEAD)
  if [ "$fetched" != "$sha" ]; then
    echo "::error::$label moved from $sha to $fetched while stacking"
    exit 1
  fi
  if ! git merge --no-ff --no-edit -m "Merge $label into testflight-stack" "$sha"; then
    echo "::error::$label doesn't merge cleanly onto the stack"
    git diff --name-only --diff-filter=U
    exit 1
  fi
done < "$STACK_FILE"
