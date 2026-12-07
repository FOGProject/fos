#!/bin/bash
#
# Usage: .github/scripts/prune-caches.sh <key-prefix> <keep-key>
#
# Needs GH_TOKEN (with actions: write) and GH_REPO or a git checkout. Run it
# after the cache save step.
#
# Every content key (br-tree-*, ccache-*, kernel-ccache-*, buildroot-dl-*)
# leaves the old entries behind when its hash changes. They counted against the
# 10 GB repo cache limit until GitHub evicted the least recently used entries,
# and that removed the kernel ccache. This deletes every entry that starts with
# <key-prefix> and is not <keep-key>.
#
# Only entries of the current ref are deleted. A run from a branch must not
# delete the entries of master, and master cannot read the entries of a branch.
#
# Nothing is deleted unless <keep-key> is in the list. If the save failed
# quietly, the older entries are then the only copy. The step that calls this
# script has continue-on-error, so a failure here never fails the build.

set -eu

prefix="$1"
keep="$2"
ref="${GITHUB_REF:?GITHUB_REF is not set}"

list="$(gh cache list --key "$prefix" --ref "$ref" --limit 100 --json id,key --jq '.[] | "\(.id) \(.key)"')"

found=0
while read -r id key; do
  [[ "$key" == "$keep" ]] && found=1
done <<< "$list"

if [[ $found -eq 0 ]]; then
  echo "Kept key $keep is not in the cache list. Nothing deleted."
  exit 0
fi

while read -r id key; do
  [[ -z "${id:-}" || "$key" == "$keep" ]] && continue
  echo "Deleting cache $id: $key"
  gh cache delete "$id"
done <<< "$list"
