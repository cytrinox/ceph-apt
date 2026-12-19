# shellcheck shell=bash
# SPDX-License-Identifier: GPL-3.0-only
# Helpers shared by ceph-deb and the release tooling: which patches apply to a
# Ceph version. The caller provides die().

# patch_version_spec <patch>: the optional "Ceph-Version:" line in a patch
# header (before the first "---").
patch_version_spec() {
    awk '/^---/ { exit } sub(/^Ceph-Version:[ \t]*/, "") { print; exit }' "$1"
}

# version_matches <version> <spec> <patch>: every comma-separated condition
# of <spec> (e.g. ">= 20.2.0, < 20.2.5" or "= 20.2.3") holds for <version>.
version_matches() {
    local version=$1 spec=$2 patch=$3 cond op ver
    local IFS=,
    for cond in $spec; do
        cond=${cond//[[:space:]]/}
        [ -n "$cond" ] || continue
        op=${cond%%[0-9]*}
        ver=${cond#"$op"}
        case "$op" in
            '<') op=lt ;;
            '<=') op=le ;;
            '='|'==') op=eq ;;
            '>=') op=ge ;;
            '>') op=gt ;;
            *) die "invalid Ceph-Version condition '$cond' in $patch" ;;
        esac
        [[ "$ver" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "invalid Ceph-Version condition '$cond' in $patch"
        dpkg --compare-versions "$version" "$op" "$ver" || return 1
    done
}
