# shellcheck shell=bash disable=SC2034  # the variables are used by the scripts that source this file
# SPDX-License-Identifier: GPL-3.0-only
# Shared by the build-release scripts: paths, release names, credentials and
# S3 access.

set -euo pipefail

SKILL_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REPO_ROOT=$(cd "$SKILL_DIR/../../.." && pwd)
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/ceph-apt-release
ALL_DISTS=(bookworm trixie forky jammy noble resolute)
DEFAULT_S3_URL=https://nbg1.your-objectstorage.com/ceph-apt/incoming
DEFAULT_S3_PUBLISH_URL=https://nbg1.your-objectstorage.com/ceph-apt/repo

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# shellcheck source=../../../../scripts/lib/releases.sh
. "$REPO_ROOT/scripts/lib/releases.sh"
# shellcheck source=../../../../scripts/lib/patches.sh
. "$REPO_ROOT/scripts/lib/patches.sh"

check_version() {
    [[ "$1" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid Ceph version '$1', expected e.g. 20.2.6"
}

# release_of <version> -> squid
release_of() {
    ceph_release_name "$1" \
        || die "no release name for Ceph $1: add its major version to ceph_release_name in scripts/lib/releases.sh"
}

# series_of <version> -> squid/19.2
series_of() {
    local release
    release=$(release_of "$1") || exit 1
    echo "$release/${1%.*}"
}

check_dist() {
    local d
    for d in "${ALL_DISTS[@]}"; do [ "$d" = "$1" ] && return 0; done
    die "unknown distribution '$1', expected one of: ${ALL_DISTS[*]}"
}

# load_credentials: the CEPH_APT_* credentials from the environment, else
# from cred.env in the repository. Never print them.
load_credentials() {
    if [ -z "${CEPH_APT_HCLOUD_TOKEN:-}" ] || [ -z "${CEPH_APT_S3_ACCESS_KEY_ID:-}" ] \
        || [ -z "${CEPH_APT_S3_SECRET_ACCESS_KEY:-}" ]; then
        [ -f "$REPO_ROOT/cred.env" ] \
            || die "set CEPH_APT_HCLOUD_TOKEN, CEPH_APT_S3_ACCESS_KEY_ID and CEPH_APT_S3_SECRET_ACCESS_KEY, or put them into cred.env"
        set -a
        # shellcheck source=/dev/null
        . "$REPO_ROOT/cred.env"
        set +a
    fi
}

# s3_remote <name> <url>: configures the rclone remote <name> for an S3 URL
# from the environment and sets S3_REMOTE to its path, like s3_remote in
# ceph-apt.
s3_remote() {
    local name=$1 url=$2 rest host path region=${CEPH_APT_S3_REGION:-} var
    case "$url" in
        s3://*) host=""; path=${url#s3://} ;;
        http://*/*|https://*/*) rest=${url#*://}; host=${rest%%/*}; path=${rest#*/} ;;
        *) die "unsupported S3 URL $url" ;;
    esac
    var=RCLONE_CONFIG_${name^^}
    export "${var}_TYPE=s3" "${var}_NO_CHECK_BUCKET=true"
    export "${var}_ACCESS_KEY_ID=$CEPH_APT_S3_ACCESS_KEY_ID"
    export "${var}_SECRET_ACCESS_KEY=$CEPH_APT_S3_SECRET_ACCESS_KEY"
    if [ -n "$host" ]; then
        export "${var}_PROVIDER=Other" "${var}_ENDPOINT=${url%%://*}://$host"
        if [ -z "$region" ] && [[ $host =~ ^([a-z0-9]+)\.your-objectstorage\.com$ ]]; then
            region=${BASH_REMATCH[1]}
        fi
    else
        export "${var}_PROVIDER=AWS"
    fi
    [ -z "$region" ] || export "${var}_REGION=$region"
    S3_REMOTE=$name:${path%/}
}

# source_remote <incoming|repo>: sets S3_REMOTE to incoming/ or to the
# published repository.
source_remote() {
    case "$1" in
        incoming) s3_remote incoming "${CEPH_APT_S3_URL:-$DEFAULT_S3_URL}" ;;
        repo) s3_remote published "${CEPH_APT_S3_PUBLISH_URL:-$DEFAULT_S3_PUBLISH_URL}" ;;
        *) die "--from takes incoming or repo, not '$1'" ;;
    esac
}

rclone() { command rclone --config "" "$@"; }

stamp() { date '+%a %H:%M'; }
