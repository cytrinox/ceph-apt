# ceph-apt: Ceph packages for Debian and Ubuntu

Apt repositories with [Ceph](https://ceph.io) packages for Debian and Ubuntu,
built from the upstream Ceph release tarballs. Base URL of the repositories:

**https://ceph.apt.cytrinox.net/repo/**

This is not an official Ceph project, and it is not affiliated with the Ceph
Foundation or the upstream Ceph packaging.

## What's available

There is one repository per Ceph series (`major.minor`), e.g.
`repo/tentacle/20.2`. A repository only contains the point releases of its
series: with the Tentacle 20.2 repository you get 20.2.x updates, but never
21.x. Pre-releases of a future Ceph release (e.g. 21.1.x) get a repository of
their own. Each repository keeps every point release, so you can stay on a
point release or go back to one.

| Ceph series | Repository URL | Point releases |
|---|---|---|
| Squid 19.2 | `https://ceph.apt.cytrinox.net/repo/squid/19.2` | 19.2.0–19.2.7 |
| Tentacle 20.2 | `https://ceph.apt.cytrinox.net/repo/tentacle/20.2` | 20.2.0–20.2.5 |
| Umbrella 21.2 | `https://ceph.apt.cytrinox.net/repo/umbrella/21.2` | 21.2.0 |
| Umbrella 21.1 (pre-release) | `https://ceph.apt.cytrinox.net/repo/umbrella/21.1` | 21.1.0–21.1.2 |

Distributions per series:

| Ceph series | Debian 12 bookworm | Debian 13 trixie | Debian 14 forky | Ubuntu 22.04 jammy | Ubuntu 24.04 noble | Ubuntu 26.04 resolute |
|---|---|---|---|---|---|---|
| Squid 19.2 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Tentacle 20.2 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Umbrella 21.2 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |
| Umbrella 21.1 | ✓ | ✓ | ✓ | ✓ | ✓ | ✓ |

All point releases of a series are available for each of its distributions,
for both `amd64` and `arm64`. Umbrella 21.1 contains the pre-releases of
Umbrella 21.2 and is not a stable release; use Umbrella 21.2 instead, which
gets the 21.2.x point releases. Debian 14 (forky) is Debian's
current testing release. Debug (`-dbg`) packages are not provided. Source
packages are available, see [Building the packages yourself](#building-the-packages-yourself).

## Setup

The examples use Tentacle 20.2. For another series, replace `tentacle/20.2`
with its path from the table.

### 1. Install the signing key

```sh
sudo apt install curl ca-certificates gpg
sudo curl -fsSL https://ceph.apt.cytrinox.net/repo/ceph-apt.asc -o /usr/share/keyrings/ceph-apt.asc
gpg --show-keys /usr/share/keyrings/ceph-apt.asc
```

Check that the fingerprint of the key matches:

```
F844 037D BE0E 9385 6475  B95A 9FDA 52CB 9EDE 279E
```

### 2. Add the repository

This picks up your Debian or Ubuntu release automatically:

```sh
sudo tee /etc/apt/sources.list.d/ceph-apt.sources <<EOF
Types: deb
URIs: https://ceph.apt.cytrinox.net/repo/tentacle/20.2
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: main
Signed-By: /usr/share/keyrings/ceph-apt.asc
EOF
```

Or, in the classic one-line `sources.list` format:

```sh
echo "deb [signed-by=/usr/share/keyrings/ceph-apt.asc] https://ceph.apt.cytrinox.net/repo/tentacle/20.2 $(. /etc/os-release && echo "$VERSION_CODENAME") main" \
    | sudo tee /etc/apt/sources.list.d/ceph-apt.list
```

Use only one of the two files.

Remove any other Ceph repositories (e.g. `download.ceph.com`) so packages from
different sources don't get mixed.

### 3. Prefer this repository over the distribution's own Ceph packages

Debian and Ubuntu ship their own `ceph` packages, and backports (or Ubuntu's
cloud archive) may carry others.
Mixing them with these packages breaks dependencies, so give this repository
priority:

```sh
sudo tee /etc/apt/preferences.d/ceph-apt.pref <<EOF
Package: *
Pin: release o=ceph-apt
Pin-Priority: 1001
EOF
```

### 4. Install

```sh
sudo apt update
apt policy ceph-common           # candidate should be …~deb13u<N>, …~ubuntu24.04u<N>, …
sudo apt install ceph-common     # client tools
sudo apt install ceph            # mon, mgr, osd
```

## Versions

Package versions look like this:

```
20.2.4-1~deb12u1
│      │ │    └─ rebuild number (bumped when a version is rebuilt)
│      │ └────── distribution: deb12 = bookworm, deb13 = trixie, deb14 = forky,
│      │         ubuntu22.04 = jammy, ubuntu24.04 = noble, ubuntu26.04 = resolute
│      └──────── upstream packaging revision
└─────────────── Ceph version
```

A rebuild of the same point release (e.g. `…u1` → `…u2`) has a higher
version, so `apt upgrade` installs it like any other update, also with a
version pin (see below). The older builds stay in the repository.

List all point releases that are available:

```sh
apt list -a ceph-common
```

### Staying on a point release

To stay on a specific point release instead of the newest one, add a version
pin. It has a higher priority than the repository pin from step 3:

```sh
sudo tee /etc/apt/preferences.d/ceph-apt-version.pref <<'EOF'
Package: /^(ceph|libcephfs|librados|librbd|librgw|libsqlite3-mod-ceph|python3-(ceph|rados|rbd|rgw)|rados|rbd-)/
Pin: version 20.2.3-1~*
Pin-Priority: 1002
EOF
sudo apt update
apt policy ceph-common           # candidate is now 20.2.3-1~…
```

The `Package:` pattern covers all Ceph packages. apt doesn't allow
`Package: *` together with a version pin. Packages from other sources are not
affected, because they don't have a `20.2.3-1~…` version.

If the pinned version is older than what's installed, `apt upgrade` offers a
downgrade (and refuses under `-y` without `--allow-downgrades`). Ceph doesn't
support downgrading a running cluster, so only pin a version that is the same
as or newer than the installed one. Delete the file to follow the newest point
release again.

## Upgrading

### To the next Ceph release (e.g. Squid → Tentacle)

1. Read the [Ceph release notes](https://docs.ceph.com/en/latest/releases/)
   for the supported upgrade paths and the required order (usually mons, then
   mgrs, OSDs, MDS, RGW).
2. Change the URL in `/etc/apt/sources.list.d/ceph-apt.sources` (or
   `ceph-apt.list`) to the new series, e.g. from `…/squid/19.2` to
   `…/tentacle/20.2`.
3. `sudo apt update && sudo apt full-upgrade` on each node, in the order the
   release notes describe, and restart the daemons.

### To the next distribution release (e.g. bookworm → trixie, noble → resolute)

Change the suite in `/etc/apt/sources.list.d/ceph-apt.sources` (`Suites:`) or
`ceph-apt.list` (the word after the URL), e.g. from `bookworm` to `trixie`,
together with the rest of your sources. The packages for the newer release
(`…~deb13u1`, `…~ubuntu26.04u1`) have higher version numbers than the older
ones (`…~deb12u1`, `…~ubuntu24.04u1`), so they are upgraded as part of the
distribution upgrade. Check the table above that your series is available for
the new release.

## Building the packages yourself

The repositories also contain the source packages, so you can rebuild the
packages with the usual Debian tools. The binary packages in the repository
are built from exactly these source packages.

Add `deb-src` to the repository entry from step 2, i.e. `Types: deb deb-src`
in `ceph-apt.sources`, or a second line in `ceph-apt.list`:

```
deb-src [signed-by=/usr/share/keyrings/ceph-apt.asc] https://ceph.apt.cytrinox.net/repo/tentacle/20.2 trixie main
```

Then, as a normal user:

```sh
sudo apt update
sudo apt install dpkg-dev
apt-cache showsrc ceph | grep ^Version     # available versions
apt-get source ceph=20.2.4-1~deb13u1       # or just "ceph" for the newest
sudo apt-get build-dep ./ceph-20.2.4
cd ceph-20.2.4
DEB_BUILD_OPTIONS="parallel=8" dpkg-buildpackage -b -us -uc
```

The `.deb` files end up in the parent directory. Ceph needs about 3 GB of RAM
per compile job (set `parallel=` accordingly), about 60 GB of disk, and
several hours on an 8-core machine.

## How the packages are built

The packages are built from the unmodified upstream Ceph release tarballs,
using the `debian/` packaging that ships with them. Changes are limited to
build fixes and to fixes that make the packages install and run on newer
distributions. They are kept in [patches/](patches/) and end up in the
`.diff.gz` of the source package, together with the changelog entry. Building
and publishing are described in [BUILD.md](BUILD.md). To try the packages in a
throwaway cluster, see the Vagrant test clusters in [vagrant/](vagrant/README.md).

## License

The tooling in this repository (scripts, Containerfile, documentation) is
licensed under the [GNU General Public License v3.0](LICENSE)
(`GPL-3.0-only`).

The patches in [patches/](patches/) modify Ceph and its bundled libraries,
and the packages are built from Ceph. Both are covered by the licenses of the
code they apply to; see Ceph's
[COPYING](https://github.com/ceph/ceph/blob/main/COPYING) and
`/usr/share/doc/<package>/copyright` in the packages.
