#!/bin/bash
#
# Usage: .github/scripts/reuse-kernel.sh <arch> <asset>...
#
# Puts the Latest release's kernel assets in dist/ when nothing the kernel
# build reads has changed since that release's commit. Writes reuse=true or
# reuse=false to $GITHUB_OUTPUT. The build steps of the kernel job run only on
# reuse=false.
#
# Why: a release rebuilt all three kernels every time, even for a change to
# the init alone. With a cold ccache the x64 kernel took 12 to 15 minutes and
# produced the kernel the last release already shipped (fos#260).
#
# The kernel inputs are the files buildKernel() reads: build.sh (it holds
# KERNEL_VERSION and the build steps), the two scripts it sources
# (dependencies.sh picks the toolchain, package-funcs.sh), the arch's
# configs/kernel<arch>.config, patch/kernel/ and KernelPackages/. A change to
# any of them builds.
#
# The workflow file is not an input, so a workflow edit does not rebuild every
# kernel. A change to how the kernel job runs build.sh (a new flag, a signing
# key) must therefore also change a kernel input, or the release reuses the
# old kernel. The build steps in create_release.yml say so too.
#
# buildKernel() also pulls the newest linux-firmware into the tree. A reused
# kernel keeps the firmware of the release it came from. New firmware arrives
# with the next change to a kernel input.
#
# Every failure of the check (no Latest release, a release that names no
# commit, a failed fetch, a missing asset, a bad checksum) builds the kernel.
# Reuse is only ever the fast path, never a reason to fail the release. A
# usage error or an unset GITHUB_REPOSITORY is a workflow bug, and fails.
#
# The arm64 dtbs are not in the release step's files: list. The release
# step's verify loop uploads every file in dist/, so they ship anyway.
#
# Needs GH_TOKEN (contents: read) and GITHUB_REPOSITORY, in a git checkout.

# No -e, unlike prune-caches.sh: git diff --quiet exits 1 on a change, and
# every failure must reach build(), not end the script.
set -uo pipefail

arch=${1:-}
shift || true
if [[ -z $arch || $# -eq 0 ]]; then
    echo "usage: $0 <arch> <asset>..." >&2
    exit 2
fi
out=${GITHUB_OUTPUT:-/dev/stdout}

build() {
    echo "$1 Building the $arch kernel."
    rm -f "${assets[@]/#/dist/}"
    echo "reuse=false" >> "$out"
    exit 0
}

assets=("$@")

latest=$(gh api "repos/$GITHUB_REPOSITORY/releases/latest" --jq '.tag_name + " " + .target_commitish') \
    || build "Could not read the Latest release."
tag=${latest% *}
sha=${latest#* }

# A release tagged by this workflow names the commit it built
# (target_commitish: github.sha). An older one may name a branch.
[[ $sha =~ ^[0-9a-f]{40}$ ]] || build "Latest release $tag names no commit ($sha)."

git fetch -q --no-tags --depth=1 origin "$sha" || build "Could not fetch $sha, the commit of $tag."

inputs=(build.sh dependencies.sh package-funcs.sh "configs/kernel$arch.config" patch/kernel KernelPackages)
git diff --quiet "$sha" HEAD -- "${inputs[@]}"
rc=$?
[[ $rc -eq 0 ]] || build "The kernel inputs changed since $tag (git diff exit $rc)."

mkdir -p dist
patterns=()
for a in "${assets[@]}"; do
    patterns+=(-p "$a")
done
gh release download "$tag" -R "$GITHUB_REPOSITORY" -D dist "${patterns[@]}" \
    || build "Could not download the $arch kernel from $tag."

for a in "${assets[@]}"; do
    [[ -s dist/$a ]] || build "$tag has no $a."
done
(cd dist && sha256sum -c ./*.sha256) || build "The $arch kernel from $tag failed its checksum."

echo "Reused the $arch kernel from $tag ($sha): no kernel input changed."
echo "reuse=true" >> "$out"
