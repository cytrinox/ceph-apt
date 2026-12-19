#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# cloudbuild-release.sh [--dry-run] <version> [<arch>:<dist,...> ...] [-- <ceph-apt build options>]
#
# Builds a Ceph version for all distributions and both architectures on
# Hetzner Cloud with ./ceph-apt-cloudbuild, one server per job, all jobs at
# the same time. The packages end up in incoming/. Default jobs:
#
#   amd64:bookworm,trixie,forky,jammy,noble,resolute    one ccx63
#   arm64:bookworm,trixie,forky                         one cax41
#   arm64:jammy,noble,resolute                          one cax41
#
# Give jobs to build only those, e.g. "amd64:forky arm64:forky,resolute" to
# repeat the distributions that failed (finished ones are refused by
# ceph-apt-cloudbuild's check for existing packages anyway). Options after
# -- go to ./ceph-apt build, e.g. -- --rev 2 --changelog "...".
#
# The patches come from this checkout (--local-patches), the scripts from the
# pushed default branch. When Hetzner has no server of the type in a location
# (or the account's core limit is reached), the next location is tried, and
# after each round of locations the job waits 10 minutes, for up to 30 hours.
# Network errors before the server exists are retried after 2 minutes. Other
# errors end the job.
#
# Prints "#### <time> START|END <job> ..." lines and finally
# "#### DONE <version> ok=<jobs> failed=<jobs>"; exits 1 if a job failed.
# Logs: ~/.cache/ceph-apt-cloudbuild/release-<version>/<job>.out, the full
# build logs are in ~/.cache/ceph-apt-cloudbuild/<server name>/build.log.
# While a file "pause" exists in the log directory, no new servers are
# requested.

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# shellcheck disable=SC2034  # read through ${!type_var}
TYPE_amd64=ccx63 TYPE_arm64=cax41
LOCATIONS=(nbg1 fsn1 hel1)
ROUNDS=180            # rounds of all locations, 10 minutes apart

dry_run=0
args=() build_opts=()
while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) dry_run=1 ;;
        --) shift; build_opts=("$@"); break ;;
        -h|--help) sed -n '3,30p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) args+=("$1") ;;
    esac
    shift
done
[ ${#args[@]} -ge 1 ] || die "usage: cloudbuild-release.sh [--dry-run] <version> [<arch>:<dist,...> ...] [-- build options]"
version=${args[0]}
check_version "$version"
series=$(series_of "$version")
jobs=("${args[@]:1}")
[ ${#jobs[@]} -gt 0 ] || jobs=("amd64:bookworm,trixie,forky,jammy,noble,resolute"
                                "arm64:bookworm,trixie,forky" "arm64:jammy,noble,resolute")
for j in "${jobs[@]}"; do
    [[ "$j" =~ ^(amd64|arm64):[a-z,]+$ ]] || die "invalid job '$j', expected <amd64|arm64>:<dist,...>"
    IFS=, read -ra ds <<< "${j#*:}"
    for d in "${ds[@]}"; do check_dist "$d"; done
done

LOGDIR=$HOME/.cache/ceph-apt-cloudbuild/release-$version
CLOUDBUILD=$REPO_ROOT/ceph-apt-cloudbuild

job_name() { local j=$1 dl=${1#*:}; echo "${j%%:*}-${dl//,/-}"; }

# set_cmd <job> <location>: sets CMD to the ceph-apt-cloudbuild command.
set_cmd() {
    local j=$1 ds type_var=TYPE_${1%%:*}
    IFS=, read -ra ds <<< "${j#*:}"
    CMD=("$CLOUDBUILD" build "${!type_var}" "$version" "${ds[@]}" --location "$2" --local-patches)
    [ ${#build_opts[@]} -eq 0 ] || CMD+=(-- "${build_opts[@]}")
}

if [ $dry_run = 1 ]; then
    echo "Ceph $version ($series), logs in $LOGDIR"
    for j in "${jobs[@]}"; do
        set_cmd "$j" "${LOCATIONS[0]}"
        echo "$(job_name "$j"): $(printf '%q ' "${CMD[@]}")"
    done
    exit 0
fi

load_credentials
mkdir -p "$LOGDIR"

# start_build <out> <cmd...>: runs ceph-apt-cloudbuild in the background and
# waits for it. Starts are serialized until the server name is chosen: the
# name has a timestamp with second resolution, and two jobs of the same
# server type must not get the same name.
start_build() {
    local out=$1 pid lock rc
    shift
    exec {lock}> "$LOGDIR/.start.lock"
    flock "$lock"
    "$@" > "$out" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2> /dev/null && ! grep -q '^==> Creating ' "$out"; do sleep 2; done
    sleep 2
    flock -u "$lock"
    exec {lock}>&-
    rc=0
    wait "$pid" || rc=$?
    return $rc
}

job() {
    local j=$1 name out rc loc _
    name=$(job_name "$j")
    out=$LOGDIR/$name.out
    for _ in $(seq 1 $ROUNDS); do
        for loc in "${LOCATIONS[@]}"; do
            while [ -e "$LOGDIR/pause" ]; do sleep 60; done
            echo "#### $(stamp) START $name: Ceph $version ${j#*:} in $loc"
            set_cmd "$j" "$loc"
            rc=0
            start_build "$out" "${CMD[@]}" || rc=$?
            if ! grep -q '^==> Server ' "$out"; then
                if grep -qE 'resource_unavailable|resource_limit_exceeded|core limit exceeded' "$out"; then
                    echo "  $name: no ${CMD[2]} available in $loc"
                    continue
                fi
                if grep -qE 'timed out|Connection (reset|refused)|Temporary failure in name resolution|Name or service not known|Network is unreachable|No route to host|Remote end closed' "$out"; then
                    echo "  $name: preflight failed ($(grep -m1 '^ERROR' "$out" || echo network)), retrying in 2 minutes"
                    sleep 120
                    continue
                fi
            fi
            grep -E '^==> (Server |Building Ceph|Added|Uploading)|^ERROR|Delete it with' "$out" | sed "s/^/  $name: /" || true
            echo "#### $(stamp) END $name exit $rc"
            echo "$rc" > "$LOGDIR/$name.rc"
            return "$rc"
        done
        echo "  $name: no server in ${LOCATIONS[*]}, next round in 10 minutes"
        sleep 600
    done
    echo "#### $(stamp) END $name exit 1 (gave up after $ROUNDS rounds)"
    echo 1 > "$LOGDIR/$name.rc"
    return 1
}

echo "#### $(stamp) Ceph $version ($series): ${jobs[*]}"
rm -f "$LOGDIR"/*.rc
pids=()
for j in "${jobs[@]}"; do
    job "$j" &
    pids+=($!)
done
for p in "${pids[@]}"; do wait "$p" || true; done

ok=() failed=()
for j in "${jobs[@]}"; do
    name=$(job_name "$j")
    if [ "$(cat "$LOGDIR/$name.rc" 2> /dev/null)" = 0 ]; then ok+=("$name"); else failed+=("$name"); fi
done
echo "#### $(stamp) DONE $version ok=${ok[*]:-none} failed=${failed[*]:-none}"
[ ${#failed[@]} -eq 0 ]
