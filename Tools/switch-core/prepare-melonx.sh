#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
src="$root/Vendor/MeloNX"
work="$root/Vendor/build-switch"
revision=13700519f3abc4e6d7ed8a065b118b2cc59bcd67
if [[ ! -d "$src/.git" ]]; then
    git clone --quiet --filter=blob:none --no-checkout --depth 1 https://starforgejo.dev/projects/MeloNX.git "$src"
    git -C "$src" sparse-checkout set --no-cone '/*' '!/src/MeloNX/' '!/distribution/' '/distribution/legal/' '/distribution/linux/' '/distribution/macos/shortcut-*' '/distribution/windows/alsoft.ini'
    git -C "$src" fetch --quiet --filter=blob:none --depth 1 origin "$revision"
    git -C "$src" checkout --quiet --detach "$revision"
fi
[[ $(git -C "$src" rev-parse HEAD) == "$revision" ]] || { echo "Unexpected MeloNX revision" >&2; exit 1; }
# Later patches edit lines from earlier ones, so a patch can't be checked on its own. Find the longest prefix of
# the series that the checkout already contains (comparing only the files the series touches), then apply the rest.
patches=("$root"/Tools/patches/melonx/*.patch)
index=$(mktemp "${TMPDIR:-/tmp}/melonx-index.XXXXXXXX")
trap 'rm -f "$index"' EXIT
paths=()
while IFS= read -r line; do paths+=("$line"); done < <(for patch in "${patches[@]}"; do git -C "$src" apply --numstat "$patch" | cut -f3; done | sort -u)
prefix_matches() {
    GIT_INDEX_FILE=$index git -C "$src" read-tree HEAD
    local patch
    for patch in "${patches[@]:0:$1}"; do GIT_INDEX_FILE=$index git -C "$src" apply --cached "$patch" || return 1; done
    GIT_INDEX_FILE=$index git -C "$src" diff --quiet -- "${paths[@]}" || return 1
    # Files the remaining patches create must not exist yet.
    local path
    for path in "${paths[@]}"; do
        if [[ -e "$src/$path" ]] && ! GIT_INDEX_FILE=$index git -C "$src" ls-files --error-unmatch -- "$path" >/dev/null 2>&1; then return 1; fi
    done
}
applied=-1
for ((count = ${#patches[@]}; count >= 0; count--)); do
    if prefix_matches "$count" 2>/dev/null; then applied=$count; break; fi
done
(( applied >= 0 )) || { echo "Vendor/MeloNX has changes that don't match Tools/patches/melonx" >&2; exit 1; }
for patch in "${patches[@]:$applied}"; do
    git -C "$src" apply --check "$patch"
    git -C "$src" apply "$patch"
done
# Upstream's alpha package feed no longer serves its LibHac dependency.
pkg=ryujinx.libhac.0.21.0-alpha.133.nupkg
sha=554bf2315368f193335c0ac60d73d73fb8c318aaf3f8a13bddf4ef30e160b631
mkdir -p "$work/packages"
if [[ ! -f "$work/packages/$pkg" ]]; then
    temp=$(mktemp "$work/packages/.libhac.XXXXXXXX")
    trap 'rm -f "$temp"' EXIT
    curl -fsSL "https://raw.githubusercontent.com/jhaizhou-ops/S2Arm/d69ab56c0582fd090475ad2c9c9cdeb6fb4b68e2/compat/packages/$pkg" -o "$temp"
    [[ $(shasum -a 256 "$temp" | awk '{print $1}') == "$sha" ]]
    mv "$temp" "$work/packages/$pkg"
fi
[[ $(shasum -a 256 "$work/packages/$pkg" | awk '{print $1}') == "$sha" ]]
cat > "$work/NuGet.Config" <<'XML'
<configuration>
  <packageSources>
    <clear/>
    <add key="public" value="https://api.nuget.org/v3/index.json"/>
    <add key="local" value="packages"/>
  </packageSources>
  <packageSourceMapping>
    <packageSource key="public"><package pattern="*"/></packageSource>
    <packageSource key="local"><package pattern="Ryujinx.LibHac"/></packageSource>
  </packageSourceMapping>
</configuration>
XML
