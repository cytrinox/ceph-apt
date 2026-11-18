#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Node-side steps of assemble-cluster.sh: a traditional Ceph deployment with
# packages and systemd units (no cephadm, no containers), following the
# "Manual Deployment" guide of the Ceph documentation.
#
# Runs as root on a cluster node. The host pipes it in:
#   vagrant ssh mon1 -c "sudo bash -s -- <command> <args>" < ceph-node.sh
#
# Commands:
#   install <role>...             install packages; roles (also separated by
#                                 commas): mon, osd, svc, mds, cephfs (client).
#                                 Checks that they come from ceph-apt and, if
#                                 CEPH_VERSION is set, that it is that version
#   init <network> <size> <min_size> <name=ip>...
#                                 first mon only: create fsid, ceph.conf,
#                                 keyrings and monmap; prints the bootstrap
#                                 bundle (base64) between BUNDLE markers
#   unpack <role> <bundle>        install ceph.conf and the keyrings of the role
#                                 (mon, osd or svc) from the bundle
#   mon <name>                    create and start ceph-mon@<name>
#   wait-quorum <count>           wait until <count> mons are in quorum
#   configure [tuning-tar-b64]    cluster settings, then the tuning files for
#                                 the running Ceph version (see cmd_configure)
#   mgr <name>                    create and start ceph-mgr@<name>
#   dashboard <user> <password>   enable the dashboard with a self-signed
#                                 certificate and an administrator account
#   dashboard-url                 print the URL of the active dashboard
#   osds                          create an OSD on every unused disk
#   wait-osds <count>             wait until <count> OSDs are up
#   cephfs <fs> <meta pool> <data pool> <max_mds>
#                                 create the pools and the CephFS <fs>
#   mds <id>                      create and start ceph-mds@<id>
#   wait-mds <fs> <active> <total>
#                                 wait until <fs> has <active> active MDS
#                                 daemons and <total> active and standby ones
#   status                        ceph -s
set -euo pipefail

BOOT=/root/ceph-bootstrap
export DEBIAN_FRONTEND=noninteractive
APT=(apt-get -q -y -o DPkg::Lock::Timeout=600)

log() { printf '[%s] %s\n' "$(hostname -s)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

cmd_install() {
    local pkgs=(ceph-common) role pkgver version
    # shellcheck disable=SC2048,SC2086 # split "svc,mds" as well as "svc mds"
    for role in ${*//,/ }; do
        case "$role" in
            mon) pkgs+=(ceph-mon ceph-mgr ceph-mgr-dashboard) ;;
            osd) pkgs+=(ceph-osd ceph-volume) ;;
            svc) ;;   # ceph-common, the services add their own packages
            mds) pkgs+=(ceph-mds) ;;
            cephfs) pkgs+=(ceph-fuse) ;;
            *) die "unknown role $role" ;;
        esac
    done
    log "installing ${pkgs[*]}"
    "${APT[@]}" update
    "${APT[@]}" install "${pkgs[@]}"

    pkgver=$(dpkg-query -W -f '${Version}' ceph-common)
    version=$(ceph --version | awk '{ print $3 }')
    log "$(ceph --version), package $pkgver"
    [[ $pkgver =~ ~(deb|ubuntu)[0-9.]+u[0-9]+$ ]] \
        || die "ceph-common $pkgver is not a ceph-apt package"
    [ -z "${CEPH_VERSION:-}" ] || [ "$version" = "$CEPH_VERSION" ] \
        || die "installed Ceph $version, expected $CEPH_VERSION"
}

# init <public network> <pool size> <pool min_size> <name=ip>...
cmd_init() {
    local network=$1 size=$2 min_size=$3 fsid entry name ip names=() hosts=() addv=()
    shift 3
    [ $# -gt 0 ] || die "init needs at least one mon (name=ip)"
    if [ ! -f "$BOOT/bundle.tar" ]; then
        [ ! -e /etc/ceph/ceph.conf ] || die "/etc/ceph/ceph.conf exists, but $BOOT/bundle.tar does not"
        fsid=$(cat /proc/sys/kernel/random/uuid)
        log "creating cluster $fsid"
        for entry in "$@"; do
            name=${entry%%=*} ip=${entry#*=}
            names+=("$name")
            hosts+=("[v2:$ip:3300,v1:$ip:6789]")
            addv+=(--addv "$name" "[v2:$ip:3300,v1:$ip:6789]")
        done
        install -d -m 0700 "$BOOT"
        install -d -m 0755 /etc/ceph
        cat > /etc/ceph/ceph.conf <<EOF
[global]
fsid = $fsid
mon_initial_members = $(IFS=,; echo "${names[*]}")
mon_host = $(IFS=,; echo "${hosts[*]}")
public_network = $network
auth_cluster_required = cephx
auth_service_required = cephx
auth_client_required = cephx
osd_pool_default_size = $size
osd_pool_default_min_size = $min_size
mon_allow_pool_delete = true
EOF
        # One node: pools without replicas are intended.
        [ "$size" -gt 1 ] || echo "mon_warn_on_pool_no_redundancy = false" >> /etc/ceph/ceph.conf
        ceph-authtool --create-keyring "$BOOT/mon.keyring" --gen-key -n mon. --cap mon 'allow *'
        ceph-authtool --create-keyring /etc/ceph/ceph.client.admin.keyring --gen-key -n client.admin \
            --cap mon 'allow *' --cap osd 'allow *' --cap mds 'allow *' --cap mgr 'allow *'
        install -d -m 0755 /var/lib/ceph/bootstrap-osd
        ceph-authtool --create-keyring /var/lib/ceph/bootstrap-osd/ceph.keyring --gen-key \
            -n client.bootstrap-osd --cap mon 'profile bootstrap-osd' --cap mgr 'allow r'
        ceph-authtool "$BOOT/mon.keyring" --import-keyring /etc/ceph/ceph.client.admin.keyring
        ceph-authtool "$BOOT/mon.keyring" --import-keyring /var/lib/ceph/bootstrap-osd/ceph.keyring
        monmaptool --create --fsid "$fsid" "${addv[@]}" "$BOOT/monmap" >&2
        tar -C / -cf "$BOOT/bundle.tar" etc/ceph/ceph.conf etc/ceph/ceph.client.admin.keyring \
            var/lib/ceph/bootstrap-osd/ceph.keyring "${BOOT#/}/mon.keyring" "${BOOT#/}/monmap"
        chmod 0600 "$BOOT/bundle.tar"
    else
        log "cluster exists ($(awk '$1 == "fsid" {print $3}' /etc/ceph/ceph.conf)), reusing it"
    fi
    echo BUNDLE-BEGIN
    base64 -w0 "$BOOT/bundle.tar"
    echo
    echo BUNDLE-END
}

# unpack <mon|osd|svc> <bundle>
cmd_unpack() {
    local role=$1 files=(etc/ceph/ceph.conf)
    case "$role" in
        # mon nodes: the admin keyring and the mon bootstrap files
        mon) files+=(etc/ceph/ceph.client.admin.keyring "${BOOT#/}/mon.keyring" "${BOOT#/}/monmap") ;;
        # OSD nodes: only the key to create OSDs with
        osd) files+=(var/lib/ceph/bootstrap-osd/ceph.keyring) ;;
        # service nodes: the admin keyring, to set up their services with
        svc) files+=(etc/ceph/ceph.client.admin.keyring) ;;
        *) die "unknown role $role" ;;
    esac
    install -d -m 0755 /etc/ceph
    install -d -m 0700 "$BOOT"
    [ "$role" != osd ] || install -d -m 0755 /var/lib/ceph/bootstrap-osd
    printf '%s' "$2" | base64 -d --ignore-garbage | tar -C / -xf - "${files[@]}"
    if [ "$role" = osd ]; then
        chmod 0600 /var/lib/ceph/bootstrap-osd/ceph.keyring
        chown ceph:ceph /var/lib/ceph/bootstrap-osd/ceph.keyring
    fi
    [ ! -e /etc/ceph/ceph.client.admin.keyring ] || chmod 0600 /etc/ceph/ceph.client.admin.keyring
    log "installed ceph.conf and keyrings ($role)"
}

cmd_mon() {
    local name=$1 dir=/var/lib/ceph/mon/ceph-$1 tmp
    if [ ! -e "$dir/done" ]; then
        log "creating mon.$name"
        install -d -o ceph -g ceph "$dir"
        # $BOOT is root-only; ceph-mon --mkfs runs as the ceph user.
        tmp=$(mktemp -d)
        install -o ceph -g ceph -m 0600 "$BOOT/mon.keyring" "$BOOT/monmap" "$tmp/"
        chown ceph:ceph "$tmp"
        runuser -u ceph -- ceph-mon --mkfs -i "$name" --monmap "$tmp/monmap" --keyring "$tmp/mon.keyring"
        rm -rf "$tmp"
        touch "$dir/done"
    fi
    systemctl enable --now ceph.target "ceph-mon@$name"
    log "mon.$name: $(systemctl is-active "ceph-mon@$name")"
}

cmd_wait_quorum() {
    local want=$1 have=0 i
    for i in $(seq 1 60); do
        have=$(timeout 10 ceph quorum_status -f json 2>/dev/null \
            | python3 -c 'import json, sys; print(len(json.load(sys.stdin)["quorum_names"]))' 2>/dev/null || echo 0)
        [ "$have" -ge "$want" ] && { log "$have mons in quorum"; return 0; }
        [ $((i % 6)) -eq 0 ] && log "waiting for quorum: $have/$want"
        sleep 5
    done
    die "only $have of $want mons in quorum after 5 minutes"
}

# configure [tuning-tar-b64]: cluster settings and version-specific tuning.
# The tarball holds the vagrant/tuning/ directory. Of its files, all.conf,
# <series>.conf and <version>.conf (e.g. 19.2.conf, 19.2.3.conf) are imported
# into the config database in this order, if they exist. Run before any OSD
# exists, so the OSDs start with these settings.
cmd_configure() {
    local version series tmp f applied=()
    version=$(ceph version | awk '{ print $3 }')
    series=${version%.*}
    log "cluster runs Ceph $version"

    log "enabling msgr2 and disabling insecure global_id reclaim"
    ceph mon enable-msgr2
    ceph config set mon auth_allow_insecure_global_id_reclaim false

    if [ -n "${1:-}" ]; then
        tmp=$(mktemp -d)
        printf '%s' "$1" | base64 -d --ignore-garbage | tar -C "$tmp" -xf -
        : > "$tmp/combined.conf"
        for f in all.conf "$series.conf" "$version.conf"; do
            [ -f "$tmp/$f" ] || continue
            cat "$tmp/$f" >> "$tmp/combined.conf"
            applied+=("$f")
        done
        if [ ${#applied[@]} -gt 0 ]; then
            log "importing tuning/{$(IFS=,; echo "${applied[*]}")} into the config database"
            ceph config assimilate-conf -i "$tmp/combined.conf" -o "$tmp/rest.conf"
            if grep -q '=' "$tmp/rest.conf"; then
                log "not imported (unknown or local-only options):"
                grep '=' "$tmp/rest.conf" >&2
            fi
        fi
        rm -rf "$tmp"
    fi

    # Version-specific steps that are not config options go here.
    case "$series" in
        19.2) ;;   # Squid
        20.2) ;;   # Tentacle
        21.2) ;;   # Umbrella
        *) log "no version-specific steps for Ceph $series" ;;
    esac
}

cmd_mgr() {
    local name=$1 dir=/var/lib/ceph/mgr/ceph-$1
    if [ ! -e "$dir/keyring" ]; then
        log "creating mgr.$name"
        install -d -o ceph -g ceph "$dir"
        ceph auth get-or-create "mgr.$name" mon 'allow profile mgr' osd 'allow *' mds 'allow *' \
            -o "$dir/keyring"
        chown ceph:ceph "$dir/keyring"
    fi
    systemctl enable --now ceph.target "ceph-mgr@$name"
    log "mgr.$name: $(systemctl is-active "ceph-mgr@$name")"
}

dashboard_url() {
    ceph mgr services -f json | python3 -c 'import json, sys; print(json.load(sys.stdin).get("dashboard", ""))'
}

# dashboard <user> <password>
cmd_dashboard() {
    local user=$1 password=$2 i pwfile url=""
    log "enabling the dashboard module"
    # A freshly started mgr reports its modules to the mons with a delay, and
    # then loads an enabled module asynchronously; both commands fail until then.
    for i in $(seq 1 60); do
        ceph mgr module enable dashboard > /dev/null 2>&1 && break
        [ "$i" -lt 60 ] || die "the mgr does not offer the dashboard module (is ceph-mgr-dashboard installed?)"
        sleep 5
    done
    for i in $(seq 1 60); do
        ceph dashboard create-self-signed-cert > /dev/null 2>&1 && break
        [ "$i" -lt 60 ] || die "the dashboard module did not start within 5 minutes"
        sleep 5
    done
    log "created a self-signed certificate"
    # The password is passed as a file; --force-password skips the password
    # policy, which rejects short passwords like "admin".
    pwfile=$(mktemp)
    printf '%s' "$password" > "$pwfile"
    if ceph dashboard ac-user-show "$user" > /dev/null 2>&1; then
        ceph dashboard ac-user-set-password "$user" -i "$pwfile" --force-password > /dev/null
        log "reset the password of dashboard user $user"
    else
        ceph dashboard ac-user-create "$user" -i "$pwfile" administrator --force-password > /dev/null
        log "created dashboard user $user (administrator)"
    fi
    rm -f "$pwfile"
    for i in $(seq 1 24); do
        url=$(dashboard_url)
        [ -n "$url" ] && break
        sleep 5
    done
    log "dashboard: ${url:-not listed yet, see 'ceph mgr services'}"
}

# Disks without partitions, filesystem signatures or LVM: on the Vagrant
# VMs these are the extra disks (/dev/vdb, /dev/vdc, ...).
free_disks() {
    local dev
    lsblk -dnpo NAME,TYPE | awk '$2 == "disk" {print $1}' | while read -r dev; do
        [ "$(lsblk -npo NAME "$dev" | wc -l)" -eq 1 ] || continue
        [ -z "$(lsblk -dno FSTYPE "$dev")" ] || continue
        echo "$dev"
    done
}

cmd_osds() {
    local dev created=0 opts=()
    [ "${CEPH_OSD_DMCRYPT:-0}" = 1 ] && opts+=(--dmcrypt)
    for dev in $(free_disks); do
        log "creating OSD on $dev${opts:+ (encrypted)}"
        ceph-volume lvm create --data "$dev" "${opts[@]}"
        created=$((created + 1))
    done
    log "created $created OSDs, $(ceph-volume lvm list --format json | python3 -c 'import json, sys; print(len(json.load(sys.stdin)))') on this host"
}

cmd_wait_osds() {
    local want=$1 up=0 i
    for i in $(seq 1 60); do
        up=$(ceph osd stat -f json | python3 -c 'import json, sys; print(json.load(sys.stdin)["num_up_osds"])')
        [ "$up" -ge "$want" ] && { log "$up OSDs up"; return 0; }
        [ $((i % 6)) -eq 0 ] && log "waiting for OSDs: $up/$want up"
        sleep 5
    done
    die "only $up of $want OSDs up after 5 minutes"
}

# cephfs <fs> <metadata pool> <data pool> <max_mds>: create the pools and the
# filesystem, unless they exist already.
cmd_cephfs() {
    local fs=$1 meta=$2 data=$3 max_mds=$4 pool
    for pool in "$meta" "$data"; do
        if ceph osd pool ls | grep -qxF "$pool"; then
            log "pool $pool exists"
        else
            ceph osd pool create "$pool" > /dev/null
            log "created pool $pool"
        fi
    done
    if ceph fs ls -f json | python3 -c 'import json, sys; sys.exit(sys.argv[1] not in [f["name"] for f in json.load(sys.stdin)])' "$fs"; then
        log "CephFS $fs exists"
    else
        ceph fs new "$fs" "$meta" "$data" > /dev/null
        log "created CephFS $fs (metadata: $meta, data: $data)"
    fi
    ceph fs set "$fs" max_mds "$max_mds"
    log "CephFS $fs: max_mds $max_mds"
}

# mds <id>: create and start an MDS daemon, as in the "Manual Deployment"
# guide. Needs the admin keyring, which the service nodes have.
cmd_mds() {
    local id=$1 dir=/var/lib/ceph/mds/ceph-$1
    if [ ! -e "$dir/keyring" ]; then
        log "creating mds.$id"
        install -d -o ceph -g ceph "$dir"
        ceph auth get-or-create "mds.$id" mon 'profile mds' mgr 'profile mds' mds 'allow *' osd 'allow *' \
            -o "$dir/keyring"
        chown ceph:ceph "$dir/keyring"
    fi
    systemctl enable --now ceph.target "ceph-mds@$id"
    log "mds.$id: $(systemctl is-active "ceph-mds@$id")"
}

# wait-mds <fs> <active> <total>: wait until <fs> has <active> MDS daemons in
# up:active and <total> daemons including the standbys.
cmd_wait_mds() {
    local fs=$1 want_active=$2 want_total=$3 counts active=0 total=0 i
    for i in $(seq 1 60); do
        counts=$(ceph fs dump -f json 2>/dev/null | python3 -c '
import json, sys
d = json.load(sys.stdin)
fs = [f for f in d["filesystems"] if f["mdsmap"]["fs_name"] == sys.argv[1]]
info = fs[0]["mdsmap"]["info"].values() if fs else []
active = sum(1 for m in info if m["state"] == "up:active")
print(active, len(list(info)) + len(d.get("standbys", [])))' "$fs" || echo "0 0")
        read -r active total <<< "$counts"
        if [ "$active" -ge "$want_active" ] && [ "$total" -ge "$want_total" ]; then
            log "CephFS $fs: $active active MDS, $((total - active)) standby"
            return 0
        fi
        [ $((i % 6)) -eq 0 ] && log "waiting for MDS daemons of $fs: $active/$want_active active, $total/$want_total in total"
        sleep 5
    done
    die "CephFS $fs: only $active of $want_active MDS active and $total of $want_total in total after 5 minutes"
}

cmd=${1:-}
[ $# -eq 0 ] || shift
case "$cmd" in
    install) cmd_install "$@" ;;
    init) cmd_init "$@" ;;
    unpack) cmd_unpack "$@" ;;
    mon) cmd_mon "$@" ;;
    wait-quorum) cmd_wait_quorum "$@" ;;
    configure) cmd_configure "$@" ;;
    mgr) cmd_mgr "$@" ;;
    dashboard) cmd_dashboard "$@" ;;
    dashboard-url) dashboard_url ;;
    osds) cmd_osds ;;
    wait-osds) cmd_wait_osds "$@" ;;
    cephfs) cmd_cephfs "$@" ;;
    mds) cmd_mds "$@" ;;
    wait-mds) cmd_wait_mds "$@" ;;
    status) ceph -s ;;
    *) die "unknown command '$cmd', see the header of this script" ;;
esac
