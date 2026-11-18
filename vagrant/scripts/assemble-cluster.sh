#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
#
# Bootstraps a Ceph cluster on the Vagrant VMs the traditional way: packages
# from the ceph-apt repository (set up by scripts/provision-node.sh) and
# systemd units, no cephadm and no containers. Vagrantfile.common runs it on
# the HOST once the last VM is up, with the settings below in the
# environment. To run it again by hand, run "vagrant up" again in the
# cluster's directory.
#
# Every VM has one role: mon nodes run a mon and a mgr, OSD nodes carry the
# disks, service nodes are clients for now (MDS and the like go there later).
#
#   1. install the packages of each node's role
#   2. create fsid, ceph.conf, keyrings and monmap on the first mon node
#   3. distribute ceph.conf and the keyrings each role needs
#   4. create the mons and wait for quorum
#   5. enable msgr2 and import the tuning for the running Ceph version
#      (vagrant/tuning/, before any OSD exists)
#   6. create a mgr on every mon node, enable the dashboard
#   7. create an OSD on every unused disk of every OSD node
#   8. services on the service nodes: CephFS with its MDS daemons
#
# Safe to run again: an existing cluster, mon, mgr or OSD is reused.
# The node-side steps are in scripts/ceph-node.sh.
#
# Configuration (env vars, set by Vagrantfile.common):
#   VAGRANT_CWD          directory of the cluster's Vagrantfile        (required)
#   CEPH_HOSTS           "ip name" entries of all nodes, separated by commas
#                                                                      (required)
#   CEPH_MON_NODES       mon nodes, separated by spaces, at least one  (required)
#   CEPH_OSD_NODES       OSD nodes                                  (default: none)
#   CEPH_SVC_NODES       service nodes                              (default: none)
#   CEPH_DISKS_PER_NODE  expected OSD disks per OSD node          (default: 2)
#   CEPH_PUBLIC_NETWORK  public network                              (required)
#   CEPH_VERSION         expected Ceph version, e.g. 19.2.3 (default: any)
#   CEPH_OSD_DMCRYPT     1 = encrypt the OSDs with dm-crypt        (default: 0)
#   CEPH_DASHBOARD_USER  dashboard administrator account       (default: admin)
#   CEPH_DASHBOARD_PASSWORD  its password                      (default: admin)
#   CEPH_SVC_CEPHFS      1 = create the CephFS "cephfs" with MDS daemons on
#                        the service nodes                         (default: 0)
#   CEPH_SVC_MDS_COUNT   MDS daemons in total                      (default: 2)
#   CEPH_SVC_MDS_ACTIVE  active MDS daemons (max_mds)              (default: 1)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE_SCRIPT="$SCRIPT_DIR/ceph-node.sh"
TUNING_DIR="$SCRIPT_DIR/../tuning"

log() { printf '[assemble] %s\n' "$*"; }
die() { printf '[assemble] ERROR: %s\n' "$*" >&2; exit 1; }

# vagrant ssh needs the cluster's directory; vagrant reads it from VAGRANT_CWD.
for var in VAGRANT_CWD CEPH_HOSTS CEPH_MON_NODES CEPH_PUBLIC_NETWORK; do
    [ -n "${!var:-}" ] || die "$var is not set; run \"vagrant up\" in the cluster's directory"
done
export VAGRANT_CWD

CEPH_DISKS_PER_NODE="${CEPH_DISKS_PER_NODE:-2}"
CEPH_VERSION="${CEPH_VERSION:-}"
CEPH_OSD_DMCRYPT="${CEPH_OSD_DMCRYPT:-0}"
CEPH_DASHBOARD_USER="${CEPH_DASHBOARD_USER:-admin}"
CEPH_DASHBOARD_PASSWORD="${CEPH_DASHBOARD_PASSWORD:-admin}"
CEPH_SVC_CEPHFS="${CEPH_SVC_CEPHFS:-0}"
CEPH_SVC_MDS_COUNT="${CEPH_SVC_MDS_COUNT:-2}"
CEPH_SVC_MDS_ACTIVE="${CEPH_SVC_MDS_ACTIVE:-1}"
CEPHFS_NAME=cephfs CEPHFS_META_POOL=cephfs_metadata CEPHFS_DATA_POOL=cephfs_data

read -ra MON_NODES <<< "$CEPH_MON_NODES"
read -ra OSD_NODES <<< "${CEPH_OSD_NODES:-}"
read -ra SVC_NODES <<< "${CEPH_SVC_NODES:-}"
ALL_NODES=("${MON_NODES[@]}" "${OSD_NODES[@]}" "${SVC_NODES[@]}")
FIRST_MON=${MON_NODES[0]}

# Replicas: one per OSD node, at most 3.
POOL_SIZE=$(( ${#OSD_NODES[@]} < 3 ? ${#OSD_NODES[@]} : 3 ))
[ "$POOL_SIZE" -ge 1 ] || POOL_SIZE=1
POOL_MIN_SIZE=$(( POOL_SIZE >= 3 ? 2 : 1 ))

# MDS placement: round-robin over the service nodes, several daemons on a node
# when there are more daemons than nodes. MDS_IDS[i] runs on MDS_HOSTS[i] and
# is named <host>-<k> for the k-th daemon on that host.
MDS_IDS=() MDS_HOSTS=()
if [ "$CEPH_SVC_CEPHFS" = 1 ]; then
    [ ${#SVC_NODES[@]} -gt 0 ] || die "CEPH_SVC_CEPHFS needs at least one service node"
    declare -A per_host=()
    for i in $(seq 0 $(( CEPH_SVC_MDS_COUNT - 1 ))); do
        host=${SVC_NODES[$(( i % ${#SVC_NODES[@]} ))]}
        per_host[$host]=$(( ${per_host[$host]:-0} + 1 ))
        MDS_HOSTS+=("$host")
        MDS_IDS+=("$host-${per_host[$host]}")
    done
fi

# node <host> <command> [args...]: run a ceph-node.sh command as root on <host>.
node() {
    local host=$1 args
    shift
    printf -v args ' %q' "$@"
    vagrant ssh "$host" -c "sudo CEPH_OSD_DMCRYPT=$CEPH_OSD_DMCRYPT CEPH_VERSION=$CEPH_VERSION bash -s --$args" < "$NODE_SCRIPT"
}

# host_ip <host>: the node's address from CEPH_HOSTS
host_ip() {
    local entry entries
    IFS=, read -ra entries <<< "$CEPH_HOSTS"
    for entry in "${entries[@]}"; do
        [ "${entry#* }" = "$1" ] && { echo "${entry%% *}"; return 0; }
    done
    return 1
}

role_of() {
    local host
    for host in "${MON_NODES[@]}"; do [ "$host" = "$1" ] && { echo mon; return; }; done
    for host in "${OSD_NODES[@]}"; do [ "$host" = "$1" ] && { echo osd; return; }; done
    echo svc
}

# roles_of <host>: the node's role plus the services placed on it, e.g.
# "svc,cephfs,mds"; this decides which packages the node gets. With CephFS,
# every service node is a CephFS client (ceph-fuse).
roles_of() {
    local roles host
    roles=$(role_of "$1")
    [ "$roles" != svc ] || [ "$CEPH_SVC_CEPHFS" != 1 ] || roles+=",cephfs"
    for host in "${MDS_HOSTS[@]}"; do
        [ "$host" = "$1" ] && { roles+=",mds"; break; }
    done
    echo "$roles"
}

# parallel <step> <host>... -- <command> [args...]: run a ceph-node.sh command
# on all hosts at once, "{roles}" in the arguments is replaced by each host's
# roles (see roles_of). Logs go to $LOGDIR/<step>-<host>.log.
parallel() {
    local step=$1 hosts=() host i pids=() failed=() args a
    shift
    while [ "$1" != -- ]; do hosts+=("$1"); shift; done
    shift
    for host in "${hosts[@]}"; do
        args=()
        for a in "$@"; do args+=("${a//\{roles\}/$(roles_of "$host")}"); done
        node "$host" "${args[@]}" > "$LOGDIR/$step-$host.log" 2>&1 &
        pids+=("$!")
    done
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || failed+=("${hosts[$i]}"); done
    for host in "${failed[@]}"; do echo "---- $host:" >&2; tail -20 "$LOGDIR/$step-$host.log" >&2; done
    [ ${#failed[@]} -eq 0 ] || die "$step failed on ${failed[*]}"
}

MON_ARGS=()
for host in "${ALL_NODES[@]}"; do
    ip=$(host_ip "$host") || die "$host is not in CEPH_HOSTS"
    [ "$(role_of "$host")" != mon ] || MON_ARGS+=("$host=$ip")
done

LOGDIR=$(mktemp -d "${TMPDIR:-/tmp}/assemble-cluster.XXXXXX")
log "per-node logs in $LOGDIR"
log "mon: ${MON_NODES[*]}; osd: ${OSD_NODES[*]:-none}; service: ${SVC_NODES[*]:-none}"
[ ${#MDS_IDS[@]} -eq 0 ] \
    || log "CephFS $CEPHFS_NAME, mds: ${MDS_IDS[*]} ($CEPH_SVC_MDS_ACTIVE active)"

# ---- 0. wait for all VMs ----------------------------------------------------------
# From the Vagrant trigger, the other VMs may still be booting or provisioning
# (vagrant-libvirt brings them up in parallel). scripts/provision-node.sh
# creates the marker file when it is done.
log "waiting for ${ALL_NODES[*]} to finish provisioning"
for host in "${ALL_NODES[@]}"; do
    for i in $(seq 1 180); do
        vagrant ssh "$host" -c 'test -f /var/lib/ceph-apt-vagrant.provisioned' > /dev/null 2>&1 && break
        [ "$i" -lt 180 ] || die "$host is not provisioned after 30 minutes"
        sleep 10
    done
done

# ---- 1. packages ------------------------------------------------------------
log "installing packages on ${ALL_NODES[*]}"
parallel install "${ALL_NODES[@]}" -- install "{roles}"
log "installed: $(grep -h 'ceph version' "$LOGDIR"/install-*.log | sed 's/^\[[^]]*\] //' | sort -u | tr '\n' ' ')"

# ---- 2. cluster bootstrap files -----------------------------------------------
log "creating fsid, ceph.conf, keyrings and monmap on $FIRST_MON"
node "$FIRST_MON" init "$CEPH_PUBLIC_NETWORK" "$POOL_SIZE" "$POOL_MIN_SIZE" "${MON_ARGS[@]}" \
    > "$LOGDIR/init.log" 2>&1 \
    || { cat "$LOGDIR/init.log" >&2; die "init failed"; }
# vagrant ssh merges stdout and stderr, so log lines of the node can end up
# between the markers; keep only the base64 lines.
BUNDLE=$(tr -d '\r' < "$LOGDIR/init.log" | sed -n '/^BUNDLE-BEGIN$/,/^BUNDLE-END$/p' | sed '1d;$d' \
    | grep -E '^[A-Za-z0-9+/=]+$' | tr -d '\n')
[ -n "$BUNDLE" ] || { cat "$LOGDIR/init.log" >&2; die "no bootstrap bundle from $FIRST_MON"; }
grep -v '^BUNDLE-\|^[A-Za-z0-9+/=]\{200,\}' "$LOGDIR/init.log" | tr -d '\r' | sed 's/^/  /'

# ---- 3. distribute ceph.conf and keyrings ---------------------------------------
log "distributing ceph.conf and keyrings"
for host in "${ALL_NODES[@]}"; do
    node "$host" unpack "$(role_of "$host")" "$BUNDLE" 2>&1 | tr -d '\r' | sed 's/^/  /'
done

# ---- 4. mons ----------------------------------------------------------------------
for host in "${MON_NODES[@]}"; do
    node "$host" mon "$host" 2>&1 | tr -d '\r' | sed 's/^/  /'
done
log "waiting for ${#MON_NODES[@]} mons in quorum"
node "$FIRST_MON" wait-quorum "${#MON_NODES[@]}" 2>&1 | tr -d '\r' | sed 's/^/  /'

# ---- 5. cluster settings and tuning -------------------------------------------
# The node picks the files that match the running Ceph version.
tuning=$(tar -C "$TUNING_DIR" -cf - --exclude='*~' . | base64 -w0)
node "$FIRST_MON" configure "$tuning" 2>&1 | tr -d '\r' | sed 's/^/  /'

# ---- 6. mgrs ----------------------------------------------------------------------
for host in "${MON_NODES[@]}"; do
    node "$host" mgr "$host" 2>&1 | tr -d '\r' | sed 's/^/  /'
done

log "enabling the dashboard"
node "$FIRST_MON" dashboard "$CEPH_DASHBOARD_USER" "$CEPH_DASHBOARD_PASSWORD" 2>&1 | tr -d '\r' | sed 's/^/  /'

# ---- 7. OSDs ------------------------------------------------------------------------
expected=$(( ${#OSD_NODES[@]} * CEPH_DISKS_PER_NODE ))
if [ ${#OSD_NODES[@]} -gt 0 ]; then
    log "creating OSDs on all unused disks of ${OSD_NODES[*]}$([ "$CEPH_OSD_DMCRYPT" = 1 ] && echo " (dm-crypt)")"
    parallel osds "${OSD_NODES[@]}" -- osds
    for host in "${OSD_NODES[@]}"; do tr -d '\r' < "$LOGDIR/osds-$host.log" | grep "^\[$host\]" | sed 's/^/  /'; done
    log "waiting for $expected OSDs to come up"
    node "$FIRST_MON" wait-osds "$expected" 2>&1 | tr -d '\r' | sed 's/^/  /'
else
    log "no OSD nodes, so no OSDs"
fi

# ---- 8. services on the service nodes -----------------------------------------------
# The service nodes have ceph-common, ceph.conf and the admin keyring, plus the
# packages of the services placed on them (see roles_of).
if [ "$CEPH_SVC_CEPHFS" = 1 ]; then
    log "creating CephFS $CEPHFS_NAME"
    node "$FIRST_MON" cephfs "$CEPHFS_NAME" "$CEPHFS_META_POOL" "$CEPHFS_DATA_POOL" "$CEPH_SVC_MDS_ACTIVE" \
        2>&1 | tr -d '\r' | sed 's/^/  /'
    log "starting ${#MDS_IDS[@]} MDS daemons"
    for i in "${!MDS_IDS[@]}"; do
        node "${MDS_HOSTS[$i]}" mds "${MDS_IDS[$i]}" 2>&1 | tr -d '\r' | sed 's/^/  /'
    done
    if [ ${#OSD_NODES[@]} -gt 0 ]; then
        log "waiting for the MDS daemons"
        node "$FIRST_MON" wait-mds "$CEPHFS_NAME" "$CEPH_SVC_MDS_ACTIVE" "${#MDS_IDS[@]}" \
            2>&1 | tr -d '\r' | sed 's/^/  /'
    else
        log "no OSDs, so the MDS daemons can't become active"
    fi
fi
[ ${#SVC_NODES[@]} -eq 0 ] || log "service nodes ready: ${SVC_NODES[*]}"

# ---- summary --------------------------------------------------------------------------
node "$FIRST_MON" status 2>&1 | tr -d '\r'
[ "$CEPH_SVC_CEPHFS" != 1 ] \
    || vagrant ssh "$FIRST_MON" -c "sudo ceph fs status $CEPHFS_NAME" 2>/dev/null \
        | tr -d '\r' | sed 's/\x1b\[[0-9;]*m//g'
admin_nodes=("${MON_NODES[@]}" "${SVC_NODES[@]}")
log "done; the admin keyring is on ${admin_nodes[*]} (e.g. vagrant ssh $FIRST_MON -c 'sudo ceph -s')"
# The URL names the active mgr's host, which the host can't resolve.
url=$(node "$FIRST_MON" dashboard-url 2>/dev/null | tr -d '\r')
if [[ $url =~ ^(https?://)([^:/.]+)(\.[^:/]*)?(.*)$ ]] && ip=$(host_ip "${BASH_REMATCH[2]}"); then
    url="${BASH_REMATCH[1]}$ip${BASH_REMATCH[4]}"
fi
log "dashboard: ${url:-not available}, user $CEPH_DASHBOARD_USER, password $CEPH_DASHBOARD_PASSWORD"
