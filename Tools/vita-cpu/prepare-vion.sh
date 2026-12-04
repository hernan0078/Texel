#!/usr/bin/env bash
# Shared source pins and sparse headers for the Vita CPU and graphics libraries.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
WORK="$ROOT/Vendor/build-vita-tci"
VION="$ROOT/Vendor/vita-vion"
PIN=0e5a61c8ecf7a0c5a9edc34c4b3257885b0d2550
PATCH="$ROOT/Tools/patches/vita/vion-0001-ios-tci-and-thumb-svc.patch"

# Acquire only the requested paths at the pinned revision.
checkout() {
    local dir=$1 url=$2 sha=$3
    shift 3
    if [[ ! -d "$dir/.git" ]]; then
        git init -q "$dir"
        git -C "$dir" remote add origin "$url"
        git -C "$dir" config remote.origin.promisor true
        git -C "$dir" config remote.origin.partialclonefilter blob:none
    fi
    if ! git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1; then
        git -C "$dir" fetch -q --filter=blob:none --depth=1 origin "$sha"
        git -C "$dir" sparse-checkout set --no-cone "$@"
        git -C "$dir" checkout -q --detach "$sha"
    fi
    [[ "$(git -C "$dir" rev-parse HEAD)" == "$sha" ]] || { echo "Wrong revision in $dir (expected $sha)" >&2; return 1; }
}
mkdir -p "$WORK/headers"
checkout "$VION" https://github.com/vion-app-org/Vion.git "$PIN" \
    '/.gitmodules' '/COPYING.txt' '/CMakeLists.txt' '/external/CMakeLists.txt' '/vita3k/cpu/' '/vita3k/mem/' '/vita3k/util/include/'
if ! git -C "$VION" apply --reverse --check "$PATCH" 2>/dev/null; then
    git -C "$VION" apply --check "$PATCH"
    git -C "$VION" apply "$PATCH"
fi
includes=("-I$ROOT/Vendor/vita-unicorn/include")
for lib in cpu mem util; do includes+=("-I$VION/vita3k/$lib/include"); done
for lib in boost capstone fmt spdlog; do
    sha=$(git -C "$VION" ls-tree HEAD "external/$lib" | awk '{print $3}')
    url=$(git -C "$VION" config -f .gitmodules --get "submodule.external/$lib.url")
    dir="$WORK/headers/$lib"
    if [[ "$lib" == boost ]]; then
        checkout "$dir" "$url" "$sha" '/boost/'
        includes+=("-I$dir")
    else
        checkout "$dir" "$url" "$sha" '/include/'
        includes+=("-I$dir/include")
    fi
done
