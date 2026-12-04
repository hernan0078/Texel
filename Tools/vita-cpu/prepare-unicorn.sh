#!/usr/bin/env bash
# Shared pinned source and patches for the signed interpreter and its CPU comparison.
prepare_vita_unicorn() {
    local source_dir=$1 patch_dir=$2 revision=a2dfdfa01546f57f45e6afec2384ef34b4de9044
    local patch
    if [[ ! -d "$source_dir/.git" ]]; then
        git clone --quiet --no-checkout --filter=blob:none --depth=1 --no-tags https://github.com/justjake/unicorn.git "$source_dir"
        git -C "$source_dir" sparse-checkout set --cone cmake glib_compat include qemu
        git -C "$source_dir" fetch --quiet --filter=blob:none --depth=1 origin "$revision"
        git -C "$source_dir" checkout --quiet --detach "$revision"
    fi
    [[ "$(git -C "$source_dir" rev-parse HEAD)" == "$revision" ]] || { echo "Expected Unicorn $revision in $source_dir" >&2; exit 1; }
    for patch in "$patch_dir"/unicorn-*.patch; do
        if ! git -C "$source_dir" apply --reverse --check "$patch" 2>/dev/null; then
            git -C "$source_dir" apply --check "$patch"
            git -C "$source_dir" apply "$patch"
        fi
    done
    # QEMU's configure probes require pkg-config on the build host.
    PKG_CONFIG=${PKG_CONFIG:-$(command -v pkg-config || command -v pkgconf || true)}
    [[ -x "$PKG_CONFIG" ]] || { echo 'Set PKG_CONFIG to the host pkg-config or pkgconf executable.' >&2; exit 1; }
    export PKG_CONFIG
}
