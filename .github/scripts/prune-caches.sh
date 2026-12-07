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
# <key-prefix>, except two: <keep-key>, and the newest entry of the prefix.
#
# The newest entry is kept as well because a run can be older than the cache.
# A re-run at an old SHA, or an experimental and a release run that overlap,
# saves an old key. Keeping only <keep-key> would then delete the current entry.
#
# Only entries of the current ref are deleted. A run from a branch must not
# delete the entries of master, and master cannot read the entries of a branch.
#
# Nothing is deleted unless <keep-key> is in the list. If the save failed
# quietly, the older entries are then the only copy. A failed delete is a
# warning, and the next entry is still tried. The step that calls this script
# has continue-on-error, so a failure here never fails the build.

set -euo pipefail

prefix=${1:-}
keep=${2:-}

if [[ -z $prefix || -z $keep ]]; then
    echo "usage: $0 <key-prefix> <keep-key>" >&2
    exit 2
fi

ref="${GITHUB_REF:?GITHUB_REF is not set}"

# One line per entry: id, key, createdAt (ISO 8601 UTC, so it sorts as text).
list="$(gh cache list --key "$prefix" --ref "$ref" --limit 100 --json id,key,createdAt --jq '.[] | "\(.id) \(.key) \(.createdAt)"')"

found=0
newest_id=""
newest_at=""
while read -r id key created; do
    [[ -z "${id:-}" ]] && continue
    [[ "$key" == "$keep" ]] && found=1
    if [[ -z $newest_at || "$created" > "$newest_at" ]]; then
        newest_at="$created"
        newest_id="$id"
    fi
done <<< "$list"

if [[ $found -eq 0 ]]; then
    echo "Kept key $keep is not in the cache list. Nothing deleted."
    exit 0
fi

while read -r id key created; do
    [[ -z "${id:-}" || "$key" == "$keep" || "$id" == "$newest_id" ]] && continue
    echo "Deleting cache $id: $key"
    gh cache delete "$id" || echo "::warning::could not delete cache $id"
done <<< "$list"
