#!/usr/bin/env bash
# Builds testflight-stack from upstream main, the TestFlight tooling, every
# open upstream PR by the fork owner and any extra fork branches, then
# force-pushes it to the fork.
#
#   publish-stack.sh [fork-branch ...]
#   NO_PRS=1 publish-stack.sh ...    skip the open PRs
set -euo pipefail

UPSTREAM=Moonfin-Client/Moonfin-Core
FORK=ultramiraculous/Moonfin-Core
FORK_SSH="git@github.com:$FORK.git"
TOOLS_BRANCH=testflight-builds

here="$(cd "$(dirname "$0")" && pwd)"
stack_file="$(mktemp)"
work="$(mktemp -d)/stack"
cleanup() {
  rm -f "$stack_file"
  git worktree remove --force "$work" 2>/dev/null || true
}
trap cleanup EXIT

sha() { git ls-remote "$1" "$2" | cut -f1; }

echo "$(sha "$FORK_SSH" "refs/heads/$TOOLS_BRANCH") $FORK_SSH refs/heads/$TOOLS_BRANCH $TOOLS_BRANCH" > "$stack_file"
if [ -z "${NO_PRS:-}" ]; then
  gh pr list -R "$UPSTREAM" --author "${FORK%%/*}" --state open --limit 100 \
    --json number,headRefOid,title \
    --jq 'sort_by(.number)[] | "\(.headRefOid) https://github.com/'"$UPSTREAM"' pull/\(.number)/head #\(.number)"' \
    >> "$stack_file"
fi
for b in "$@"; do
  s=$(sha "$FORK_SSH" "refs/heads/$b")
  [ -n "$s" ] || { echo "no branch $b on $FORK" >&2; exit 1; }
  echo "$s $FORK_SSH refs/heads/$b $b" >> "$stack_file"
done

echo "Stacking onto upstream main:"
cut -d' ' -f4- "$stack_file" | sed 's/^/  /'

git fetch --quiet "https://github.com/$UPSTREAM" main
git worktree add --quiet --detach "$work" FETCH_HEAD
(cd "$work" && STACK_FILE="$stack_file" "$here/stack.sh" \
  && git push --force "$FORK_SSH" HEAD:refs/heads/testflight-stack)
