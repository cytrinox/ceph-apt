# Test clusters with Vagrant

One Vagrantfile per Ceph series and distribution, to check by hand that the
packages from the ceph-apt repositories install and form a working cluster:

```
vagrant/<series>/<distribution>/Vagrantfile
        squid      bookworm trixie forky jammy noble resolute
        tentacle   (same)
        umbrella   (same)
```

`vagrant up` in one of these directories creates one VM per node. Every
node has one role:

- mon nodes (`mon1` …) run a mon and a mgr; the first one also runs the
  dashboard, with the user `admin` and the password `admin`;
- OSD nodes (`osd1` …) get two extra disks, with one OSD each;
- service nodes (`svc1` …) have `ceph-common`, `ceph.conf` and the admin
  keyring, and run the services, see [Services](#services).

By default there is one mon node, three OSD nodes and no service node. Every
VM gets the ceph-apt repository of the series (with the signing key checked
against its fingerprint) and the repository pin from the main
[README](../README.md). Once the last VM is up, a new cluster is bootstrapped
on them.

The cluster is deployed the traditional way, with the packages and their
systemd units, without cephadm and containers, so it runs exactly the
packages from the repository.

## Requirements

- [Vagrant](https://www.vagrantup.com/) with the
  [vagrant-libvirt](https://vagrant-libvirt.github.io/vagrant-libvirt/) plugin.
- Free RAM for all VMs: 3 GiB per mon node, 3.5 GiB per OSD node and 2 GiB
  per service node, about 13.5 GiB with the defaults.
- The boxes come from Vagrant Cloud (`cloud-image/debian-12`, `-13`,
  `cloud-image/ubuntu-22.04`, `-24.04`, `-26.04`) and are downloaded on first
  use.

## Usage

```sh
cd vagrant/squid/trixie
vagrant up
vagrant ssh mon1 -c 'sudo ceph -s'
vagrant destroy -f
```

`vagrant destroy` also deletes the OSD disks from the storage pool:
vagrant-libvirt 0.12 leaves them behind with rexml 3.4 and later, so the
Vagrantfiles delete them themselves.

Other layouts, e.g. two mons, six OSD nodes and a service node:

```sh
NUM_MON_NODES=2 NUM_OSD_NODES=6 NUM_SVC_NODES=1 vagrant up
```

At the end, `vagrant up` prints the cluster status and the dashboard URL,
e.g. `https://192.168.161.11:8443/`. The certificate is self-signed.

To test a specific point release instead of the newest one:

```sh
CEPH_VERSION=19.2.3 vagrant up
```

Running `vagrant up` again on a running cluster repeats the bootstrap. It
reuses what already exists, so it only completes a bootstrap that failed
halfway.

## Settings

Environment variables for `vagrant up`. `vagrant up` saves them in
`.vagrant/ceph-apt-layout.json`, and later `vagrant` commands of the cluster
(`ssh`, `status`, `destroy`, …) use the saved values, so they see the same
machines without setting the variables again. A variable that is set wins over
the saved value; with `vagrant up`, it also replaces it. When the last machine
is destroyed, the file is removed, and the next `vagrant up` starts from the
defaults.

| Variable | Default | Meaning |
|---|---|---|
| `NUM_MON_NODES` | 1 | mon nodes `mon1` … (mon + mgr), 1 to 9 |
| `NUM_OSD_NODES` | 3 | OSD nodes `osd1` …, 0 to 79 |
| `NUM_SVC_NODES` | 0 | service nodes `svc1` …, 0 to 49 |
| `SVC_CEPHFS` | false | `true`: CephFS with MDS daemons on the service nodes, see [Services](#services) |
| `SVC_MDS_COUNT` | 2 | MDS daemons in total, 1 to 20 |
| `SVC_MDS_ACTIVE` | 1 | active MDS daemons (`max_mds`), the others are standbys |
| `NUM_OSD_DISKS` | 2 | extra disks per OSD node, one OSD each |
| `OSD_DISK_SIZE` | 10 | size of each extra disk in GiB |
| `MON_MEMORY` | 3072 | RAM per mon node in MiB |
| `OSD_MEMORY` | 1024 + 1280 per disk | RAM per OSD node in MiB, 3584 with two disks |
| `SVC_MEMORY` | 2048 | RAM per service node in MiB |
| `NODE_CPUS` | 2 | CPUs per VM |
| `CEPH_VERSION` | newest | point release to install, e.g. `19.2.3`; must belong to the series |
| `TEST_REPO` | none | URL of an unsigned repository with packages that are not published yet, see [Unpublished packages](#unpublished-packages) |
| `STORAGE_POOL` | libvirt's `default` | libvirt storage pool for the box image and the VM disks, e.g. one on a disk with more space |
| `CEPH_ASSEMBLE` | 1 | `0` only prepares the VMs and adds the repository, without installing Ceph |
| `OSD_DMCRYPT` | false | `true` encrypts the OSDs with dm-crypt |
| `SSH_PUB_KEY` | none | public key to add to root's `authorized_keys` |

Pools get one replica per OSD node, at most three. With a single OSD node,
the warning about pools without replicas is turned off.

## Services

Services run on the service nodes. When there are more daemons than service
nodes, they are spread over the nodes in turn, several on one node.

### CephFS

`SVC_CEPHFS=true` creates the pools `cephfs_metadata` and `cephfs_data`
and the CephFS `cephfs` on them, and starts `SVC_MDS_COUNT` MDS daemons
on the service nodes, of which `SVC_MDS_ACTIVE` are active. The daemons
are named after their node, `<node>-<n>`. For example, three MDS daemons on
two service nodes:

```sh
NUM_SVC_NODES=2 SVC_CEPHFS=true SVC_MDS_COUNT=3 vagrant up
# mds.svc1-1 and mds.svc1-2 on svc1, mds.svc2-1 on svc2
```

The service nodes have the admin keyring and `ceph-fuse`, so the filesystem
can be mounted there directly:

```sh
vagrant ssh svc1
sudo mkdir -p /mnt/cephfs && sudo ceph-fuse /mnt/cephfs
```

The kernel client (`mount -t ceph`) of the boxes' kernels can't use the
32-byte keys that Tentacle and later create ("libceph: secret too big"), so
the examples use `ceph-fuse`.

The variables can also be set later: `vagrant up` with the new values adds
missing service nodes, the filesystem and the MDS daemons to the running
cluster, and saves the new layout.

## Unpublished packages

To try packages before they are published, e.g. the ones that
`ceph-apt-cloudbuild` uploaded to `incoming/`, put them into a flat apt
repository, serve it over HTTP from the host and point `TEST_REPO` at it.
The VMs add it next to the ceph-apt repository, without a signature check.
Its `Release` file needs the origin `ceph-apt`, so that the repository pin
applies to it:

```sh
cd /path/to/debs     # the packages of one distribution: amd64 and all
apt-ftparchive packages . > Packages
apt-ftparchive -o APT::FTPArchive::Release::Origin=ceph-apt release . > ../Release && mv ../Release .
python3 -m http.server --bind 192.168.122.1 8000 &

cd vagrant/tentacle/trixie
TEST_REPO=http://192.168.122.1:8000/ CEPH_VERSION=20.2.6 vagrant up
```

The VMs reach the host on any of its addresses, here the one in libvirt's
`default` network. Pin the new version with `CEPH_VERSION`, so that the
cluster fails to provision if the packages don't come from the test
repository. `install-test.sh incoming --keep` of the
[build-release skill](../.claude/skills/build-release/SKILL.md) builds such a
repository from `incoming/`.

## Networks

Each cluster has a network of its own, so several clusters can run at the
same time. Within it, `mon<n>` gets the address `.10+n`, `osd<n>` `.20+n` and
`svc<n>` `.100+n`:

| Series | bookworm | trixie | forky | jammy | noble | resolute |
|---|---|---|---|---|---|---|
| squid | 192.168.160.0/24 | .161 | .162 | .163 | .164 | .165 |
| tentacle | 192.168.170.0/24 | .171 | .172 | .173 | .174 | .175 |
| umbrella | 192.168.180.0/24 | .181 | .182 | .183 | .184 | .185 |

The libvirt domains and networks are named after the cluster, e.g.
`squid-trixie-mon1` and `ceph-apt-squid-trixie`.

## Tuning

Before the first OSD is created, the bootstrap reads the running Ceph version
and imports the matching files from [tuning/](tuning/) into the config
database, in this order:

1. `all.conf`: for every version, a small memory footprint (1 GiB OSD memory
   target, 512 MiB MDS cache) and throttled recovery;
2. `<series>.conf`, e.g. `19.2.conf`;
3. `<version>.conf`, e.g. `19.2.3.conf`.

Only the files that exist are imported, and later files win. Steps that are
not config options go into the `case` block at the end of `cmd_configure` in
[scripts/ceph-node.sh](scripts/ceph-node.sh).

## Debian 14 forky

There is no Vagrant box for forky. The forky clusters start from the Debian
13 box and upgrade it to forky while provisioning. The VMs keep running the
Debian 13 kernel until they are rebooted, which doesn't matter for Ceph.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `Vagrantfile.common` | host | shared Vagrantfile, loaded by every `<series>/<dist>/Vagrantfile` |
| `scripts/provision-node.sh` | each VM | hosts entries, forky upgrade, base packages, ceph-apt repository |
| `scripts/assemble-cluster.sh` | host | bootstraps the cluster once the last VM is up |
| `scripts/ceph-node.sh` | each VM | the steps on the nodes, called by `assemble-cluster.sh` |
| `tuning/*.conf` | | tuning imported for the running Ceph version |
