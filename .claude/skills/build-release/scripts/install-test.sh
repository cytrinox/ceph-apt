#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# install-test.sh incoming [--from incoming|repo] [--keep DIR] [--no-cluster] <version> [dist...]
#
#   Tests the amd64 packages of a Ceph version before they are published.
#   For each distribution (default: all) it downloads the newest build of the
#   version from incoming/ (or, with --from repo, from the published
#   repository), without ceph-test, makes a flat apt repository of it and runs
#   container-test.sh in a fresh debian:<dist> or ubuntu:<dist> container: a
#   real installation of all its packages, version, binary and Python checks,
#   and a mon + mgr that reports the mgr modules that cannot run (not with
#   --no-cluster).
#
#   --keep DIR keeps the flat repositories in DIR/<dist>, e.g. to serve one
#   to a Vagrant cluster as TEST_REPO; otherwise they are deleted.
#
# install-test.sh published <release/series> [dist...]
#
#   Checks that every point release in the published repository installs
#   ("apt-get install -s") at exactly its version on amd64, for each
#   distribution.
#
# arm64 is not tested: emulated with qemu-user it is far too slow. Its
# packages are checked by check-incoming.sh only.
#
# Prints one line per distribution, "ok" or "FAIL: ...", plus "MGR ..." lines;
# the logs are in ~/.cache/ceph-apt-release/install-test/. Exits 1 if a test
# failed.

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

mode=${1:-}
[ $# -eq 0 ] || shift
from=incoming keep="" cluster=1
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --from) from=${2:-}; shift ;;
        --keep) keep=${2:-}; shift ;;
        --no-cluster) cluster=0 ;;
        -h|--help) mode=--help ;;
        -*) die "unknown option $1" ;;
        *) args+=("$1") ;;
    esac
    shift
done
command -v podman > /dev/null || die "podman is needed"
[ "$(uname -m)" = x86_64 ] || die "the install test runs amd64 containers and needs an amd64 host"
CONTAINER_TEST=$SKILL_DIR/scripts/container-test.sh

image_of() { case "$1" in jammy|noble|resolute) echo "docker.io/library/ubuntu:$1" ;; *) echo "docker.io/library/debian:$1" ;; esac; }

# run_test <dist> <log> [podman options...] -- <container-test.sh args...>:
# runs container-test.sh in a fresh container and prints the summary lines.
run_test() {
    local dist=$1 logf=$2 result opts=()
    shift 2
    while [ $# -gt 0 ] && [ "$1" != -- ]; do opts+=("$1"); shift; done
    shift
    podman run --rm --pull=always --platform linux/amd64 \
        -v "$CONTAINER_TEST:/container-test.sh:ro,z" "${opts[@]}" "$(image_of "$dist")" \
        bash /container-test.sh "$@" > "$logf" 2>&1 < /dev/null || true
    { grep '^MGR ' "$logf" || true; } | sed "s|^|$dist |"
    result=$(grep '^RESULT ' "$logf" | tail -1)
    if [ "$result" = "RESULT ok" ]; then
        echo "$dist ok"
    else
        result=${result#RESULT FAIL: }
        echo "$dist FAIL: ${result:-no result, see $logf}"
        return 1
    fi
}

cmd_incoming() {
    [ ${#args[@]} -ge 1 ] || die "usage: install-test.sh incoming [options] <version> [dist...]"
    local version=${args[0]} series dists d dir revs rev tag debver failed=0 logdir extra=()
    check_version "$version"
    series=$(series_of "$version")
    dists=("${args[@]:1}")
    [ ${#dists[@]} -gt 0 ] || dists=("${ALL_DISTS[@]}")
    for d in "${dists[@]}"; do check_dist "$d"; done
    command -v apt-ftparchive > /dev/null || die "apt-ftparchive is needed (apt-utils)"
    load_credentials
    source_remote "$from"
    logdir=$CACHE/install-test/$version
    mkdir -p "$logdir"
    [ $cluster = 1 ] || extra=(--no-cluster)

    for d in "${dists[@]}"; do
        tag=$(codename_tag "$d")
        revs=$(rclone lsf --files-only --include "ceph-common_$version-1~${tag}u*_amd64.deb" \
            "$S3_REMOTE/$series/pool/$d/main/c/ceph/" 2> /dev/null \
            | sed -n "s/^ceph-common_$version-1~${tag}u\([0-9]*\)_.*/\1/p" | sort -n | uniq || true)
        if [ -z "$revs" ]; then
            echo "$d FAIL: no amd64 packages of $version in $from"
            failed=$((failed + 1))
            continue
        fi
        rev=$(tail -1 <<< "$revs")
        debver=$version-1~${tag}u$rev
        if [ -n "$keep" ]; then dir=$keep/$d; else dir=$logdir/repo-$d; fi
        rm -rf "$dir"
        mkdir -p "$dir"
        log "$d: downloading $debver from $from"
        rclone copy --filter "- ceph-test_*" --filter "+ *_${debver}_amd64.deb" \
            --filter "+ *_${debver}_all.deb" --filter "- *" \
            "$S3_REMOTE/$series/pool/$d/main/c/ceph/" "$dir" \
            || { echo "$d FAIL: download failed"; failed=$((failed + 1)); continue; }
        (
            cd "$dir"
            apt-ftparchive packages . > Packages 2> /dev/null
            gzip -9kf Packages
            apt-ftparchive -o APT::FTPArchive::Release::Origin=ceph-apt \
                -o APT::FTPArchive::Release::Label=ceph-apt-test release . > ../Release.$$
            mv ../Release.$$ Release
        )
        log "$d: testing $debver"
        run_test "$d" "$logdir/$d.log" -v "$dir:/repo:ro,z" -- repo --expect "$debver" "${extra[@]}" \
            || failed=$((failed + 1))
        [ -n "$keep" ] || rm -rf "$dir"
    done
    [ -z "$keep" ] || log "flat repositories kept in $keep/<dist>"
    log "logs in $logdir"
    [ $failed = 0 ] || { echo "#### $failed install test(s) failed for Ceph $version"; return 1; }
    echo "#### install tests passed for Ceph $version (${dists[*]})"
}

cmd_published() {
    [ ${#args[@]} -ge 1 ] || die "usage: install-test.sh published <release/series> [dist...]"
    local series=${args[0]} dists d logdir failed=0 pids=()
    [[ "$series" =~ ^[a-z]+/[0-9]+\.[0-9]+$ ]] || die "invalid series '$series', expected e.g. tentacle/20.2"
    dists=("${args[@]:1}")
    [ ${#dists[@]} -gt 0 ] || dists=("${ALL_DISTS[@]}")
    for d in "${dists[@]}"; do check_dist "$d"; done
    logdir=$CACHE/install-test/${series//\//-}
    mkdir -p "$logdir"
    for d in "${dists[@]}"; do
        run_test "$d" "$logdir/$d.log" -- published --series "$series" &
        pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p" || failed=$((failed + 1)); done
    log "logs in $logdir"
    [ $failed = 0 ] || { echo "#### $failed install test(s) failed for $series"; return 1; }
    echo "#### every point release of $series installs (${dists[*]})"
}

case "$mode" in
    incoming) cmd_incoming ;;
    published) cmd_published ;;
    -h|--help|"") sed -n '3,29p' "$0" | sed 's/^# \{0,1\}//'; [ -n "$mode" ] ;;
    *) die "unknown mode '$mode', expected incoming or published" ;;
esac
