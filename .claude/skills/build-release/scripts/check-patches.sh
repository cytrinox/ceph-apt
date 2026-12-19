#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# check-patches.sh [--keep] [--verbose] <version> [dist...]
#
# Checks that the patches apply to the upstream tarball of a Ceph version,
# for each distribution (default: all), without building anything. It picks
# the patches like ceph-deb: patches/<release>/*.patch, then
# patches/<release>/<dist>/*.patch, filtered by their Ceph-Version: header.
# Only the files the patches touch are extracted, and the patches are applied
# to them in order with the same options as ceph-deb.
#
# Per distribution it prints the number of applied and skipped patches and
# the problems; --verbose lists every patch:
#   applied    applies (with "fuzz" if patch needed fuzz)
#   skipped    excluded by its Ceph-Version: header
#   UPSTREAM   all hunks are already in the tarball: add an upper bound
#   FAILED     hunks don't apply (rejects are listed), or a file is missing
#
# The trees of distributions with problems stay in
# ~/.cache/ceph-apt-release/check/<version>/<dist> (all of them with --keep).
# Exits 1 if any patch is UPSTREAM or FAILED. PATCH_DIR overrides patches/.

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

keep=0 verbose=0
args=()
for a in "$@"; do
    case "$a" in
        --keep) keep=1 ;;
        -v|--verbose) verbose=1 ;;
        -h|--help) sed -n '3,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option $a" ;;
        *) args+=("$a") ;;
    esac
done
[ ${#args[@]} -ge 1 ] || die "usage: check-patches.sh [--keep] [--verbose] <version> [dist...]"
version=${args[0]}
check_version "$version"
dists=("${args[@]:1}")
[ ${#dists[@]} -gt 0 ] || dists=("${ALL_DISTS[@]}")
for d in "${dists[@]}"; do check_dist "$d"; done
release=$(release_of "$version")
PATCH_DIR=${PATCH_DIR:-$REPO_ROOT/patches}
[ -d "$PATCH_DIR/$release" ] || die "no $PATCH_DIR/$release/: create it for a new series first"

# ---- tarball -----------------------------------------------------------------
url=${CEPH_DOWNLOAD_URL:-https://download.ceph.com/tarballs}/ceph-$version.tar.gz
tarball=$CACHE/tarballs/ceph-$version.tar.gz
mkdir -p "$CACHE/tarballs"
if [ ! -s "$tarball" ]; then
    log "Downloading $url"
    curl -fsSL --retry 3 -o "$tarball.part" "$url" || die "cannot download $url"
    if sum=$(curl -fsL "$url.sha256" 2>/dev/null) && [ -n "$sum" ]; then
        echo "${sum%% *}  $tarball.part" | sha256sum -c --quiet - || die "checksum mismatch for $url"
    fi
    mv "$tarball.part" "$tarball"
fi
if [ ! -s "$tarball.list" ]; then
    log "Listing $tarball"
    tar -tzf "$tarball" > "$tarball.list.part"
    mv "$tarball.list.part" "$tarball.list"
fi
top=$(head -1 "$tarball.list"); top=${top%%/*}

# ---- patches per distribution --------------------------------------------------
# patches_for <dist>: "<path> <applies:0|1> <spec>" per patch, in order.
patches_for() {
    local dir p spec
    for dir in "$PATCH_DIR/$release" "$PATCH_DIR/$release/$1"; do
        for p in "$dir"/*.patch; do
            [ -e "$p" ] || continue
            spec=$(patch_version_spec "$p")
            if [ -z "$spec" ] || version_matches "$version" "$spec" "$p"; then
                printf '%s\t1\t%s\n' "$p" "$spec"
            else
                printf '%s\t0\t%s\n' "$p" "$spec"
            fi
        done
    done
}

# touched_files <patch>: the paths a patch changes, without the first
# component (patch -p1). Only "--- " lines directly followed by "+++ " count.
touched_files() {
    awk 'prev ~ /^--- / && /^\+\+\+ / {
             split(prev, a, /[ \t]+/); split($0, b, /[ \t]+/)
             f = (b[2] != "/dev/null") ? b[2] : a[2]
             sub(/^[^\/]*\//, "", f); print f
         }
         { prev = $0 }' "$1"
}

work=$CACHE/check/$version
rm -rf "$work"
mkdir -p "$work"

# Extract the union of all touched files once.
for d in "${dists[@]}"; do patches_for "$d"; done | awk -F'\t' '$2 == 1 { print $1 }' | sort -u \
    | while read -r p; do touched_files "$p"; done | sort -u | sed "s|^|$top/|" > "$work/wanted"
grep -Fxf "$work/wanted" "$tarball.list" > "$work/members" || true
mkdir -p "$work/base"
if [ -s "$work/members" ]; then
    log "Extracting $(wc -l < "$work/members") files from ceph-$version.tar.gz"
    tar -xzf "$tarball" -C "$work/base" --strip-components=1 -T "$work/members"
fi

problems=0
for d in "${dists[@]}"; do
    echo "== $d"
    tree=$work/$d
    cp -a "$work/base" "$tree"
    dist_problems=0 applied=0 skipped=0
    exec 3>&1
    [ $verbose = 1 ] || exec 3>/dev/null
    while IFS=$'\t' read -r p applies spec; do
        name=${p#"$PATCH_DIR"/}
        if [ "$applies" = 0 ]; then
            printf '  %-9s %s (Ceph-Version: %s)\n' skipped "$name" "$spec" >&3
            skipped=$((skipped + 1))
            continue
        fi
        if out=$(patch -d "$tree" -p1 --forward --batch < "$p" 2>&1); then
            applied=$((applied + 1))
            if grep -q 'with fuzz' <<< "$out"; then
                printf '  %-9s %s (fuzz)\n' applied "$name"
            else
                printf '  %-9s %s\n' applied "$name" >&3
            fi
            continue
        fi
        dist_problems=$((dist_problems + 1))
        # With --forward, patch skips the files that already have the change
        # ("Reversed (or previously applied)") and still writes rejects.
        files=$(grep -c '^patching file' <<< "$out" || true)
        reversed=$(grep -c 'Reversed (or previously applied)' <<< "$out" || true)
        if [ "$reversed" -gt 0 ] && [ "$reversed" -eq "$files" ] \
            && ! grep -qE 'Hunk #[0-9]+ FAILED|can.t find file|No such file' <<< "$out"; then
            printf '  %-9s %s: already in the tarball, add "Ceph-Version: < %s"%s\n' UPSTREAM "$name" "$version" \
                "${spec:+ to \"$spec\"}"
        else
            printf '  %-9s %s%s%s\n' FAILED "$name" "${spec:+ (Ceph-Version: $spec)}" \
                "$([ "$reversed" -gt 0 ] && echo ", partly already in the tarball")"
            { grep -E 'patching file|FAILED|saving rejects|No such file|can.t find file|Reversed' <<< "$out" || true; } \
                | sed 's/^/              /'
        fi
    done < <(patches_for "$d")
    exec 3>&-
    if [ $dist_problems -eq 0 ]; then
        echo "  ok: $applied applied, $skipped skipped"
        [ $keep = 1 ] || rm -rf "$tree"
    else
        echo "  $dist_problems problem(s), $applied applied, $skipped skipped; tree: $tree"
        problems=$((problems + dist_problems))
    fi
done

rm -rf "$work/base"
if [ $problems -gt 0 ]; then
    echo "#### $problems patch problem(s) for Ceph $version"
    exit 1
fi
echo "#### all patches apply to Ceph $version (${dists[*]})"
