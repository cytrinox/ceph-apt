#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Runs inside a fresh debian:<dist> or ubuntu:<dist> container, started by
# install-test.sh. Prints progress, then "MGR ..." lines for mgr modules that
# cannot run, and a last line "RESULT ok" or "RESULT FAIL: <reason>".
#
#   container-test.sh repo --expect <deb version> [--no-cluster]
#       Installs every package of the flat repository mounted at /repo for
#       real, except ceph-test, and checks the versions, that the daemons and
#       tools start, and the Python bindings. Unless --no-cluster: starts a
#       mon and a mgr on localhost and reports the mgr modules that cannot run.
#
#   container-test.sh published --series <release/series>
#       Checks with "apt-get install -s" that every point release in the
#       published repository installs at exactly its version.

set -uo pipefail
export DEBIAN_FRONTEND=noninteractive

mode=${1:-}
shift || true
expect="" series="" cluster=1
while [ $# -gt 0 ]; do
    case "$1" in
        --expect) expect=$2; shift ;;
        --series) series=$2; shift ;;
        --no-cluster) cluster=0 ;;
        *) echo "RESULT FAIL: unknown argument $1"; exit 1 ;;
    esac
    shift
done

fail() { echo "RESULT FAIL: $*"; exit 1; }
step() { echo "--- $*"; }

# A stale image of another architecture would run emulated, and very slowly.
[ "$(dpkg --print-architecture)" = amd64 ] \
    || fail "the container runs $(dpkg --print-architecture), not amd64"
# shellcheck source=/dev/null
codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
APT=(apt-get -q -y -o Dpkg::Use-Pty=0)
# No services in the container.
printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d
chmod +x /usr/sbin/policy-rc.d
step "apt-get update ($codename)"
"${APT[@]}" update > /tmp/update.log 2>&1 || fail "apt-get update: $(tail -2 /tmp/update.log | tr '\n' ' ')"

PIN='Package: *
Pin: release o=ceph-apt
Pin-Priority: 1001'
VERSION_PIN_PACKAGES='/^(ceph|libcephfs|librados|librbd|librgw|libsqlite3-mod-ceph|python3-(ceph|rados|rbd|rgw)|rados|rbd-)/'
# What the published test installs; the repo test installs everything.
PACKAGES=(ceph ceph-common ceph-mds ceph-fuse radosgw ceph-volume ceph-mgr-dashboard cephadm python3-rgw)

# apt_problems <log>: the reasons apt gives for a failed installation.
apt_problems() {
    grep -E '^E: |Depends:|not installable|has no installation candidate|Breaks:|Conflicts:' "$1" \
        | sed 's/^ *//; s/  */ /g' | head -8 | tr '\n' ';'
}

# ---- repo: install from /repo and run it ---------------------------------------
test_repo() {
    local upstream=${expect%%-*} wrong b out pkgs
    [ -n "$expect" ] || fail "--expect is missing"
    cat > /etc/apt/sources.list.d/ceph-apt-test.sources <<EOF
Types: deb
URIs: file:/repo
Suites: ./
Trusted: yes
EOF
    echo "$PIN" > /etc/apt/preferences.d/ceph-apt.pref
    "${APT[@]}" update > /tmp/update.log 2>&1 || fail "apt-get update with /repo: $(tail -2 /tmp/update.log | tr '\n' ' ')"

    # ceph-test is left out: it is only for Ceph's own test suites, and big.
    mapfile -t pkgs < <(awk '/^Package: / { print $2 }' /repo/Packages | grep -vx ceph-test | sort -u)
    [ ${#pkgs[@]} -gt 0 ] || fail "no packages in /repo"
    step "installing all ${#pkgs[@]} packages of /repo except ceph-test"
    echo "${pkgs[*]}"
    "${APT[@]}" install "${pkgs[@]}" > /tmp/install.log 2>&1 \
        || fail "apt-get install: $(apt_problems /tmp/install.log)"
    echo "$(grep -c '^Setting up ' /tmp/install.log) packages set up"

    step "versions"
    wrong=$(dpkg-query -W -f '${source:Package} ${Package} ${Version}\n' \
        | awk -v v="$expect" '$1 == "ceph" && $3 != v { printf "%s=%s ", $2, $3 }')
    [ -z "$wrong" ] || fail "not $expect: $wrong"
    echo "all packages of source ceph are $expect"

    step "binaries"
    for b in ceph ceph-mon ceph-mgr ceph-osd ceph-mds radosgw ceph-fuse; do
        out=$("$b" --version 2>&1)
        grep -q "ceph version $upstream " <<< "$out" || fail "$b --version: $(head -2 <<< "$out" | tr '\n' ' ')"
    done
    echo "ceph, ceph-mon, ceph-mgr, ceph-osd, ceph-mds, radosgw and ceph-fuse report $upstream"
    out=$(python3 -c 'import rados, rbd, cephfs, rgw' 2>&1) || fail "Python bindings: $(tail -1 <<< "$out")"
    out=$(ceph-volume --help 2>&1) || fail "ceph-volume --help: $(tail -2 <<< "$out" | tr '\n' ' ')"
    out=$(cephadm --help 2>&1) || fail "cephadm --help: $(tail -2 <<< "$out" | tr '\n' ' ')"
    echo "python3 bindings, ceph-volume and cephadm work"

    [ $cluster = 1 ] || { echo "RESULT ok"; exit 0; }
    test_cluster
}

# One mon and one mgr on localhost, without authentication, to see which mgr
# modules load (e.g. the PyO3 modules in the mgr's subinterpreters).
test_cluster() {
    local fsid _
    step "starting a mon and a mgr"
    fsid=$(cat /proc/sys/kernel/random/uuid)
    cat > /etc/ceph/ceph.conf <<EOF
[global]
fsid = $fsid
mon_host = 127.0.0.1
public_addr = 127.0.0.1
auth_cluster_required = none
auth_service_required = none
auth_client_required = none
# The mon data is in the container's overlay, on the host's disk.
mon_data_avail_crit = 0
EOF
    mkdir -p /var/lib/ceph/mon/ceph-a /var/lib/ceph/mgr/ceph-x /var/run/ceph /var/log/ceph
    monmaptool --create --addv a '[v2:127.0.0.1:3300,v1:127.0.0.1:6789]' --fsid "$fsid" /tmp/monmap > /dev/null \
        || fail "monmaptool failed"
    ceph-mon --mkfs -i a --monmap /tmp/monmap > /tmp/mon-mkfs.log 2>&1 || fail "ceph-mon --mkfs: $(tail -2 /tmp/mon-mkfs.log | tr '\n' ' ')"
    ceph-mon -i a || fail "ceph-mon does not start"
    timeout 300 ceph -s > /dev/null 2>&1 || fail "the mon does not answer: $(tail -3 /var/log/ceph/ceph-mon.a.log | tr '\n' ' ')"
    ceph config set mgr mgr/dashboard/ssl false > /dev/null 2>&1
    ceph mgr module enable dashboard --force > /dev/null 2>&1
    ceph-mgr -i x || fail "ceph-mgr does not start"
    for _ in $(seq 1 120); do
        ceph mgr stat -f json 2> /dev/null | grep -q '"available": *true' && break
        sleep 5
    done
    ceph mgr stat -f json 2> /dev/null | grep -q '"available": *true' \
        || fail "the mgr does not become available: $(grep -i error /var/log/ceph/ceph-mgr.x.log | tail -2 | tr '\n' ' ')"
    echo "mgr available"
    # Give the modules time to load and report their health.
    sleep 60
    ceph mgr module ls -f json > /tmp/modules.json 2> /dev/null
    ceph health detail -f json > /tmp/health.json 2> /dev/null
    python3 - <<'EOF'
import json
mods = json.load(open("/tmp/modules.json"))
for m in mods.get("disabled_modules", []):
    if not m.get("can_run", True):
        print(f"MGR {m['name']}: cannot run: {m.get('error_string', '')}")
health = json.load(open("/tmp/health.json"))
for name, check in health.get("checks", {}).items():
    if name.startswith("MGR_"):
        for d in check.get("detail", []) or [{"message": check["summary"]["message"]}]:
            print(f"MGR {name}: {d['message']}")
EOF
    echo "RESULT ok"
}

# ---- published: every point release installs ---------------------------------------
test_published() {
    local versions up v got
    [ -n "$series" ] || fail "--series is missing"
    "${APT[@]}" install curl ca-certificates > /tmp/install.log 2>&1 || fail "installing curl: $(apt_problems /tmp/install.log)"
    curl -fsSL https://ceph.apt.cytrinox.net/repo/ceph-apt.asc -o /usr/share/keyrings/ceph-apt.asc \
        || fail "cannot download the signing key"
    cat > /etc/apt/sources.list.d/ceph-apt.sources <<EOF
Types: deb
URIs: https://ceph.apt.cytrinox.net/repo/$series
Suites: $codename
Components: main
Signed-By: /usr/share/keyrings/ceph-apt.asc
EOF
    echo "$PIN" > /etc/apt/preferences.d/ceph-apt.pref
    "${APT[@]}" update > /tmp/update.log 2>&1 || fail "apt-get update: $(tail -2 /tmp/update.log | tr '\n' ' ')"
    # The newest build (rebuild number) of each point release.
    versions=$(apt-cache madison ceph-common | awk -F'|' '/cytrinox/ { gsub(/ /, "", $2); print $2 }' \
        | sort -V | awk -F- '{ newest[$1] = $0 } END { for (u in newest) print newest[u] }' | sort -V)
    [ -n "$versions" ] || fail "no ceph-common in $series for $codename"
    local failed=0
    for v in $versions; do
        up=${v%%-*}
        printf 'Package: %s\nPin: version %s-1~*\nPin-Priority: 1002\n' "$VERSION_PIN_PACKAGES" "$up" \
            > /etc/apt/preferences.d/ceph-apt-version.pref
        "${APT[@]}" install -s "${PACKAGES[@]}" > /tmp/sim.log 2>&1
        got=$(awk '/^Inst ceph-common / { gsub(/[()]/, "", $3); print $3 }' /tmp/sim.log)
        if [ "$got" = "$v" ]; then
            echo "VERSION $up ok ($v)"
        elif [ -n "$got" ]; then
            echo "VERSION $up FAIL: ceph-common $got instead of $v"; failed=$((failed + 1))
        else
            echo "VERSION $up FAIL: $(apt_problems /tmp/sim.log)"; failed=$((failed + 1))
        fi
    done
    [ $failed = 0 ] || fail "$failed point release(s) do not install"
    echo "RESULT ok"
}

case "$mode" in
    repo) test_repo ;;
    published) test_published ;;
    *) fail "unknown mode '$mode'" ;;
esac
