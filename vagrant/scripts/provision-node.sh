#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Prepares a Vagrant VM for Ceph; Vagrantfile.common runs it as root on every
# node. It does not install Ceph, that is scripts/assemble-cluster.sh.
#
#   1. /etc/hosts entries for all nodes, optionally an SSH key for root
#   2. forky only: upgrade the Debian 13 box to Debian 14
#   3. base packages (chrony, lvm2, python3, ...)
#   4. the ceph-apt repository of the series, with the signing key checked
#      against its fingerprint, the repository pin and, if CEPH_VERSION is
#      set, a pin to that point release (as in the main README); with
#      CEPH_APT_TEST_REPO also an unsigned repository with unpublished packages
#
# Configuration (env vars, set by Vagrantfile.common):
#   CEPH_HOSTS       "ip name" entries, separated by commas
#   CEPH_DIST        distribution codename the VM should run
#   CEPH_APT_SERIES  repository path, e.g. squid/19.2
#   CEPH_VERSION     point release to pin, e.g. 19.2.3 (empty: the newest)
#   CEPH_APT_TEST_REPO  URL of a flat repository to test packages from before
#                    publishing them (empty: none)
#   SSH_PUB_KEY      public key for root's authorized_keys (empty: none)
set -euo pipefail

CEPH_APT_URL=https://ceph.apt.cytrinox.net/repo
CEPH_APT_KEY_FPR=F844037DBE0E93856475B95A9FDA52CB9EDE279E
DONE=/var/lib/ceph-apt-vagrant.provisioned

export DEBIAN_FRONTEND=noninteractive APT_LISTCHANGES_FRONTEND=none
# Ubuntu runs apt in the background after the first boot; wait for its lock.
APT=(apt-get -q -y -o DPkg::Lock::Timeout=600)

log() { printf '[provision %s] %s\n' "$(hostname -s)" "$*"; }
die() { log "ERROR: $*" >&2; exit 1; }

# shellcheck source=/dev/null
codename() { (. /etc/os-release && echo "$VERSION_CODENAME"); }

rm -f "$DONE"

# ---- 1. hosts and SSH key ------------------------------------------------------
IFS=, read -ra entries <<< "$CEPH_HOSTS"
for entry in "${entries[@]}"; do
    grep -qxF "$entry" /etc/hosts || echo "$entry" >> /etc/hosts
done
if [ -n "${SSH_PUB_KEY:-}" ]; then
    install -d -m 0700 /root/.ssh
    grep -qxF "$SSH_PUB_KEY" /root/.ssh/authorized_keys 2>/dev/null \
        || echo "$SSH_PUB_KEY" >> /root/.ssh/authorized_keys
    chmod 0600 /root/.ssh/authorized_keys
fi

# No unattended upgrades on a test cluster: they hold the apt lock and change
# packages behind our back.
systemctl disable --now apt-daily.timer apt-daily-upgrade.timer unattended-upgrades.service \
    > /dev/null 2>&1 || true

# ---- 2. Debian 14 forky ----------------------------------------------------------
# The VM keeps running the Debian 13 kernel until it is rebooted, which is
# fine for Ceph.
if [ "$CEPH_DIST" = forky ] && [ "$(codename)" != forky ]; then
    log "upgrading Debian $(codename) to forky"
    install -d -m 0755 /root/apt-sources.orig
    for f in /etc/apt/sources.list /etc/apt/sources.list.d/*; do
        [ -f "$f" ] && mv "$f" /root/apt-sources.orig/
    done
    cat > /etc/apt/sources.list.d/debian.sources <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian
Suites: forky forky-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://deb.debian.org/debian-security
Suites: forky-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
    "${APT[@]}" update
    "${APT[@]}" -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade
    "${APT[@]}" autoremove --purge
fi
[ "$(codename)" = "$CEPH_DIST" ] || die "the VM runs $(codename), expected $CEPH_DIST"

# ---- 3. base packages ------------------------------------------------------------
log "installing the base packages"
"${APT[@]}" update
"${APT[@]}" install chrony lvm2 python3 curl gnupg ca-certificates
systemctl enable --now chrony   # Ceph needs synchronized clocks

# ---- 4. ceph-apt repository ------------------------------------------------------
log "adding the ceph-apt repository $CEPH_APT_SERIES"
key=$(mktemp)
curl -fsSL "$CEPH_APT_URL/ceph-apt.asc" -o "$key"
fpr=$(gpg --show-keys --with-colons "$key" | awk -F: '$1 == "fpr" { print $10; exit }')
[ "$fpr" = "$CEPH_APT_KEY_FPR" ] || die "the ceph-apt signing key has fingerprint $fpr, expected $CEPH_APT_KEY_FPR"
install -m 0644 "$key" /usr/share/keyrings/ceph-apt.asc
rm -f "$key"

cat > /etc/apt/sources.list.d/ceph-apt.sources <<EOF
Types: deb
URIs: $CEPH_APT_URL/$CEPH_APT_SERIES
Suites: $CEPH_DIST
Components: main
Signed-By: /usr/share/keyrings/ceph-apt.asc
EOF

# Packages that are not published yet, e.g. from ceph-apt-cloudbuild's
# incoming/. Its Release file has the origin ceph-apt, so the pin below
# applies to it as well.
if [ -n "${CEPH_APT_TEST_REPO:-}" ]; then
    log "adding the unsigned test repository $CEPH_APT_TEST_REPO"
    cat > /etc/apt/sources.list.d/ceph-apt-test.sources <<EOF
Types: deb
URIs: $CEPH_APT_TEST_REPO
Suites: ./
Trusted: yes
EOF
else
    rm -f /etc/apt/sources.list.d/ceph-apt-test.sources
fi

# Prefer these packages over the distribution's own Ceph packages.
cat > /etc/apt/preferences.d/ceph-apt.pref <<EOF
Package: *
Pin: release o=ceph-apt
Pin-Priority: 1001
EOF

if [ -n "${CEPH_VERSION:-}" ]; then
    log "pinning Ceph $CEPH_VERSION"
    cat > /etc/apt/preferences.d/ceph-apt-version.pref <<EOF
Package: /^(ceph|libcephfs|librados|librbd|librgw|libsqlite3-mod-ceph|python3-(ceph|rados|rbd|rgw)|rados|rbd-)/
Pin: version $CEPH_VERSION-1~*
Pin-Priority: 1002
EOF
else
    rm -f /etc/apt/preferences.d/ceph-apt-version.pref
fi

"${APT[@]}" update
candidate=$(apt-cache policy ceph-common | awk '$1 == "Candidate:" { print $2 }')
case "$candidate" in
    "" | "(none)") die "ceph-common has no installation candidate" ;;
    "${CEPH_VERSION:-}"*~deb*u* | "${CEPH_VERSION:-}"*~ubuntu*u*) log "ceph-common candidate: $candidate" ;;
    *) die "the ceph-common candidate $candidate is not from ceph-apt${CEPH_VERSION:+ $CEPH_VERSION}" ;;
esac

touch "$DONE"
log "done"
