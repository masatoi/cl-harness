#!/usr/bin/env bash
# tools/bench/snapshot.sh REPO-DIR REV
#
# Print the directory of an immutable source snapshot of REPO-DIR at REV,
# creating it with `git archive` when missing. Benchmarks load cl-harness,
# cl-mcp and cl-spec from such snapshots (pinned through CL_SOURCE_REGISTRY)
# so that editing a working tree never leaks into a sweep that is running.
#
# Snapshot root: $CLH_SNAPSHOT_ROOT (default ~/.cache/cl-harness/snapshots).
set -euo pipefail

if [ $# -ne 2 ]; then
  echo "usage: $0 REPO-DIR REV" >&2
  exit 2
fi
repo=$1
rev=$2
full=$(git -C "$repo" rev-parse --verify --quiet "${rev}^{commit}") || {
  echo "snapshot.sh: $rev is not a commit in $repo" >&2
  exit 2
}
name=$(basename "$(git -C "$repo" rev-parse --show-toplevel)")
root=${CLH_SNAPSHOT_ROOT:-$HOME/.cache/cl-harness/snapshots}
dir=$root/$name/${full:0:12}
if [ ! -f "$dir/.snapshot-commit" ]; then
  rm -rf "$dir.tmp"
  mkdir -p "$dir.tmp"
  git -C "$repo" archive "$full" | tar -x -C "$dir.tmp"
  echo "$full" > "$dir.tmp/.snapshot-commit"
  rm -rf "$dir"
  mv "$dir.tmp" "$dir"
fi
echo "$dir"
