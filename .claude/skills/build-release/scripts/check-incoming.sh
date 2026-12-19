#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# check-incoming.sh [--from incoming|repo] <version>
#
# Checks that incoming/ (or, with --from repo, the published repository) has
# a complete build of a Ceph version: for every distribution the amd64,
# arm64 and arch:all packages, the same arch-specific packages for amd64 and
# arm64, the source package and the build logs of both architectures. Then
# lists the Hetzner servers and SSH keys of ceph-apt-cloudbuild that are
# still there. Exits 1 if something is missing or left over.

. "$(dirname "${BASH_SOURCE[0]}")/common.sh"

from=incoming
args=()
while [ $# -gt 0 ]; do
    case "$1" in
        --from) from=${2:-}; shift ;;
        --from=*) from=${1#*=} ;;
        -h|--help) sed -n '3,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option $1" ;;
        *) args+=("$1") ;;
    esac
    shift
done
[ ${#args[@]} -eq 1 ] || die "usage: check-incoming.sh [--from incoming|repo] <version>"
version=${args[0]}
check_version "$version"
series=$(series_of "$version")

load_credentials
source_remote "$from"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

log "Listing Ceph $version in $from ($series)"
rclone lsf -R --files-only --include "*_$version-1~*" --include "ceph_$version.orig.tar.gz" \
    "$S3_REMOTE/$series/pool" > "$tmp/pool" 2> "$tmp/err" || { cat "$tmp/err" >&2; die "cannot list $from"; }
rclone lsf -R --files-only --include "*_$version-1~*" \
    "$S3_REMOTE/$series/buildlogs" > "$tmp/logs" 2> "$tmp/err" || true

tags=()
for d in "${ALL_DISTS[@]}"; do tags+=("$d=$(codename_tag "$d")"); done

rc=0
python3 -I - "$version" "$tmp/pool" "$tmp/logs" "${tags[@]}" <<'EOF' || rc=1
import collections, re, sys

version, pool_file, logs_file, *tagargs = sys.argv[1:]
tags = dict(t.split("=", 1) for t in tagargs)
by_tag = {tag: dist for dist, tag in tags.items()}
files = [l.strip() for l in open(pool_file) if l.strip()]
logs = [l.strip() for l in open(logs_file) if l.strip()]

# pool files are <dist>/main/c/ceph/<file>, build logs <dist>/<file>
builds = collections.defaultdict(lambda: {"amd64": set(), "arm64": set(), "all": set(),
                                          "src": set(), "logs": set()})
orig = set()
deb_re = re.compile(rf"^([a-z0-9.+-]+)_{re.escape(version)}-1~(\S+?)u(\d+)_(amd64|arm64|all)\.deb$")
src_re = re.compile(rf"^ceph_{re.escape(version)}-1~(\S+?)u(\d+)\.(dsc|diff\.gz)$")
log_re = re.compile(rf"^ceph_{re.escape(version)}-1~(\S+?)u(\d+)_(amd64|arm64)\.(build\.xz|buildinfo|changes)$")
for f in files:
    dist, name = f.split("/", 1)[0], f.rsplit("/", 1)[-1]
    if name == f"ceph_{version}.orig.tar.gz":
        orig.add(dist)
    elif m := deb_re.match(name):
        builds[(dist, m[2], m[3])][m[4]].add(m[1])
    elif m := src_re.match(name):
        builds[(dist, m[1], m[2])]["src"].add(m[3])
for f in logs:
    dist, name = f.split("/", 1)[0], f.rsplit("/", 1)[-1]
    if m := log_re.match(name):
        builds[(dist, m[1], m[2])]["logs"].add(f"{m[3]}.{m[4]}")

problems = 0
print(f"{'dist':<9} {'version':<26} {'amd64':>5} {'arm64':>5} {'all':>4}  {'source':<8} {'logs':<11} problems")
for dist in tags:
    keys = sorted(k for k in builds if k[0] == dist)
    if not keys:
        print(f"{dist:<9} {'-':<26} {0:>5} {0:>5} {0:>4}  {'-':<8} {'-':<11} nothing built")
        problems += 1
        continue
    for key in keys:
        _, tag, rev = key
        b = builds[key]
        issues = []
        if tag != tags[dist]:
            issues.append(f"tag {tag} instead of {tags[dist]}")
        for arch in ("amd64", "arm64", "all"):
            if not b[arch]:
                issues.append(f"no {arch} packages")
        if b["amd64"] and b["arm64"] and b["amd64"] != b["arm64"]:
            if only := sorted(b["amd64"] - b["arm64"]):
                issues.append("only amd64: " + " ".join(only))
            if only := sorted(b["arm64"] - b["amd64"]):
                issues.append("only arm64: " + " ".join(only))
        src = {"dsc", "diff.gz"} <= b["src"] and dist in orig
        if not src:
            issues.append("source package incomplete")
        arches_logged = {l.split(".")[0] for l in b["logs"]}
        if missing := sorted({"amd64", "arm64"} - arches_logged):
            issues.append("no build logs for " + " ".join(missing))
        problems += bool(issues)
        debver = f"{version}-1~{tag}u{rev}"
        print(f"{dist:<9} {debver:<26} {len(b['amd64']):>5} {len(b['arm64']):>5} {len(b['all']):>4}  "
              f"{'ok' if src else 'MISSING':<8} {','.join(sorted(arches_logged)) or '-':<11} "
              f"{'; '.join(issues) or 'ok'}")
sys.exit(1 if problems else 0)
EOF

log "Hetzner servers and SSH keys of ceph-apt-cloudbuild"
python3 -I - <<'EOF' || rc=1
import json, os, sys, urllib.request

def get(path):
    req = urllib.request.Request("https://api.hetzner.cloud/v1" + path,
                                 headers={"Authorization": "Bearer " + os.environ["CEPH_APT_HCLOUD_TOKEN"]})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)

servers = [s for s in get("/servers?per_page=50")["servers"] if s["name"].startswith("ceph-apt-")]
keys = [k for k in get("/ssh_keys?per_page=50")["ssh_keys"] if k["name"].startswith("ceph-apt-")]
for s in servers:
    print(f"server   {s['name']} ({s['status']}, {s['public_net']['ipv4']['ip']})")
for k in keys:
    print(f"ssh key  {k['name']}")
if not servers and not keys:
    print("no servers or SSH keys left")
sys.exit(1 if servers or keys else 0)
EOF
exit $rc
