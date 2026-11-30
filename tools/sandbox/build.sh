#!/usr/bin/env bash
# tools/sandbox/build.sh — build the docker image a mission's stdio cl-mcp runs in.
#
#   tools/sandbox/build.sh
#
# Environment:
#   CLH_CL_MCP_DIR       the cl-mcp tree to bake (default: the local-projects checkout)
#   CLH_CL_SPEC_DIR      the cl-spec tree to bake (default: the local-projects checkout)
#   CLH_SANDBOX_SYSTEMS  more systems to bake, e.g. a project's test dependencies
#   CLH_SANDBOX_TAG      the image's name (default cl-harness-sandbox), tagged
#                        :latest and :<cl-mcp revision>
#   CLH_SANDBOX_BASE     the base image (default ubuntu:24.04)
#
# The context is assembled on the host: tools/sandbox/collect.lisp resolves the
# systems in the host's Lisp, this script copies their source trees and the
# host's SBCL, and the image is built without Quicklisp or network (beyond the
# base image). Missions find it as CL_HARNESS_SANDBOX_IMAGE (default
# cl-harness-sandbox:latest). Design: docs/superpowers/specs/2026-11-30-sandbox-design.md.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
mcp_dir=$(cd "${CLH_CL_MCP_DIR:-$HOME/.roswell/local-projects/cl-ai-project/cl-mcp}" && pwd)
spec_dir=$(cd "${CLH_CL_SPEC_DIR:-$HOME/.roswell/local-projects/cl-spec}" && pwd)
tag=${CLH_SANDBOX_TAG:-cl-harness-sandbox}
base=${CLH_SANDBOX_BASE:-ubuntu:24.04}
# What cl-mcp and its tools load, at start or later: the server and its worker
# (cl-mcp/worker from cl-mcp #497 on), the providers of the tool groups a mission
# enables (cl-mcp/ext/clhs, cl-mcp/ext/cl-spec and its worker side, #497 on),
# cl-spec (the contract tools tell the model to load cl-spec/check-it), rove and
# the reporters it loads only when it runs tests, and clhs for clhs-lookup. A
# trailing ? bakes a system only when it exists. The running image cannot compile
# anything under /opt/clh/, so a system loaded later must be baked now; the
# Dockerfile's warm-up pass then catches what this list misses. Word-split on
# purpose: one line of names (with globbing off, for the ?).
# shellcheck disable=SC2086
set -f
systems=$(echo cl-mcp cl-mcp/src/worker/main cl-mcp/worker? \
               cl-mcp/ext/clhs? cl-mcp/ext/cl-spec? cl-mcp/ext/cl-spec/worker? \
               cl-spec cl-spec/check-it cl-spec/instrument cl-spec/tests \
               rove rove/reporter/none rove/reporter/dot rove/reporter/spec clhs \
               ${CLH_SANDBOX_SYSTEMS:-})
set +f

revision() {  # DIR: its HEAD, -dirty when a tracked file has changed
  local sha
  sha=$(git -C "$1" rev-parse --short=7 HEAD 2>/dev/null) || { echo unknown; return; }
  if [ -n "$(git -C "$1" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    sha="$sha-dirty"
  fi
  echo "$sha"
}

context=$(mktemp -d "${TMPDIR:-/tmp}/clh-sandbox.XXXXXX")
trap 'rm -rf "$context"' EXIT

echo ";; resolving: $systems" >&2
env CL_SOURCE_REGISTRY="(:source-registry (:directory \"$mcp_dir/\") (:directory \"$spec_dir/\") :inherit-configuration)" \
    CLH_SANDBOX_CONTEXT="$context" CLH_SANDBOX_SYSTEMS="$systems" \
    ros run --load "$here/collect.lisp"

while IFS=$'\t' read -r source name; do
  mkdir -p "$context/lib/$name"
  rsync -a --exclude=.git --exclude='*.fasl' --exclude='*~' "$source/" "$context/lib/$name/"
done < "$context/trees.tsv"
IFS=$'\t' read -r sbcl_root sbcl_version < "$context/sbcl.tsv"
rsync -a "$sbcl_root/" "$context/sbcl/"
cp "$here/Dockerfile" "$here/bake.lisp" "$here/cl-mcp-stdio" "$context/"

mcp_rev=$(revision "$mcp_dir")
spec_rev=$(revision "$spec_dir")
harness_rev=$(revision "$repo")
echo ";; building $tag (cl-mcp $mcp_rev, cl-spec $spec_rev, SBCL $sbcl_version, $(du -sh "$context" | cut -f1))" >&2
docker build --progress=plain --build-arg BASE="$base" \
  --label cl-harness.sandbox=1 \
  --label "cl-harness.cl-mcp=$mcp_rev" \
  --label "cl-harness.cl-spec=$spec_rev" \
  --label "cl-harness.harness=$harness_rev" \
  --label "cl-harness.sbcl=$sbcl_version" \
  --label "cl-harness.systems=$systems" \
  -t "$tag:latest" -t "$tag:$mcp_rev" "$context"
echo ";; built $tag:latest and $tag:$mcp_rev" >&2
