---
name: build-release
description: Build the ceph-apt packages of a new Ceph release on Hetzner Cloud, for all distributions and for amd64 and arm64, and test the amd64 packages from incoming/ before they are published. Covers new point releases of a series (e.g. 20.2.6) and the first release of a new series (e.g. 22.1.0). Use when the user asks to build or package a new Ceph version.
argument-hint: <version>
---

# Build a new Ceph release

The version to build is `$ARGUMENTS`; ask for it if it is missing. The
scripts are in `.claude/skills/build-release/scripts/` (`$S` below). Run them
from the repository root; each one explains itself with `--help`.

## Ground rules

- **Credentials:** the scripts load the `CEPH_APT_*` credentials from
  `cred.env` themselves.
  - Never print, `cat` or `echo` `cred.env`, `credentials.txt` or the
    variables.
  - Both files are untracked in the repository root, so stage files by name
    and never use `git add -A` or `git add .`.
- **No package builds on this machine** (no `./ceph-apt build`). Patch
  checks and container tests are fine.
- **Long jobs run in the background:** run `cloudbuild-release.sh`,
  `install-test.sh` and `vagrant up` with `run_in_background`. Wait with a
  background watcher (see step 4), never with chained `sleep` calls.
- **Hetzner servers cost money:**
  - report a leftover server immediately;
  - delete servers and keys only by name (`./ceph-apt-cloudbuild cleanup <name>`); without names, `cleanup` also deletes the servers of running builds;
  - don't delete anything in S3: the user does that.
- **Git:** commit only when the user asks, and push only when the user asks.

## 1. Inputs

- **Series and name:**
  - The series is `major.minor` (`20.2.6` → `tentacle/20.2`).
  - The name comes from `ceph_release_name` in `scripts/lib/releases.sh`.
  - `x.1.y` versions are pre-releases with a repository of their own (like `umbrella/21.1`). `x.0.y` development versions are not built.
- **Point release or new series:** if the series has no row in the README table "What's available", do step 2 first.
- **The tarball must exist:** `curl -sfI https://download.ceph.com/tarballs/ceph-<v>.tar.gz`.
- **It must not be built yet:** `$S/check-incoming.sh <v>` and `$S/check-incoming.sh --from repo <v>` should both report "nothing built".
- **Unpushed commits:**
  - The build servers clone the pushed default branch. Only `patches/` comes from this checkout (`--local-patches`).
  - Check for unpushed commits (`git log @{u}..`) and uncommitted changes outside `patches/`.
  - If the build needs any of them, the user has to push first.

## 2. New series only

1. Add the major version to `ceph_release_name` in `scripts/lib/releases.sh`. Take the name from the Ceph release notes, or ask the user.
2. Create `patches/<name>/` as a copy of the previous release's patches, including the distribution directories. Step 3 then drops what is already upstream and shows what needs refreshing.
3. README:
   - add a row to "What's available" and to "Distributions per series";
   - adjust the paragraph about the pre-release series below them.
4. For a stable `x.2` series (not for `x.1` pre-releases), extend `vagrant/`:
   - `CEPH_APT_SERIES` in `Vagrantfile.common` and the subnet comment next to `net_prefix`. The next series gets `192.168.190+`.
   - Six stubs `vagrant/<name>/<dist>/Vagrantfile`, copied from another series with the series and name changed.
   - The `case "$series"` at the end of `cmd_configure` in `vagrant/scripts/ceph-node.sh`.
   - The series list and the network table in `vagrant/README.md`.

## 3. Patches

Run `$S/check-patches.sh <v>` (about a minute, plus the tarball download the
first time). For each problem:

- **UPSTREAM:** the change is already in the tarball. Add `Ceph-Version: < <v>` to the patch header, or add it to an existing condition (`>= 19.2.5, < <v>`).
- **FAILED:** the hunks don't apply any more.
  - Keep the old patch as `NNNN-<name>-<oldest version>.patch` with `Ceph-Version: < <v>`.
  - Add a refreshed copy with `Ceph-Version: >= <v>`. Squid's `0007-mgr-util-cryptotools*.patch` is an example of this pair.
  - The tree with the rejects stays in the path that the script prints.

Repeat until the script ends with "all patches apply". The header format is
described in `patches/README.md`.

## 4. Build

Run `$S/cloudbuild-release.sh <v>` in the background. Check the jobs first
with `--dry-run`. It starts three jobs at once:
- amd64: one ccx63 for all six distributions, about 20–30 minutes per distribution;
- arm64: two cax41, one for bookworm/trixie/forky and one for jammy/noble/resolute, about an hour per distribution.

Getting a server can take hours, because cax41 are often unavailable; the
script keeps retrying. Watch it with a second background command and report
every END line (job, exit code, packages added):

```sh
O=<output file of the cloudbuild-release.sh task>
n=$(grep -cE '^#### .* (END|DONE)' "$O")
until [ "$(grep -cE '^#### .* (END|DONE)' "$O")" -gt "$n" ]; do sleep 60; done
grep -E '^#### .* (END|DONE)' "$O" | tail -2
```

Re-arm the watcher after each END until the `#### ... DONE` line.

- **Progress, if the user asks:** `tail -3 ~/.cache/ceph-apt-cloudbuild/release-<v>/<job>.out` shows the compile progress.
- **Holding new servers:** `touch ~/.cache/ceph-apt-cloudbuild/release-<v>/pause` stops the script from requesting new ones; delete the file to continue.

**When a job fails:**
- Its `.out` file ends with `ERROR: build failed for: <dists>`. The other distributions of the job were still built and uploaded.
- The full log is `~/.cache/ceph-apt-cloudbuild/<server name>/build.log`. The server name is on the `==> Creating` line of the `.out` file.
- Look for the first real error, e.g. `grep -nE ' error[: ]|Error [0-9]+|FAILED' build.log | head`.
- Fix it with a patch:
  - in `patches/<name>/<dist>/` if only that distribution fails;
  - with a `Ceph-Version:` condition if only some versions need it.
- Run step 3 again, then re-run only what failed, e.g. `$S/cloudbuild-release.sh <v> amd64:forky arm64:forky`.
- If the fix also changes distributions that were already built, they need a rebuild with `-- --rev 2` (rebuild number 2). Rebuild them for **both** architectures: the arch:all packages come from amd64, and the arch-specific ones depend on them at the exact same version.
- If the output says `Delete it with: ./ceph-apt-cloudbuild cleanup <name>`, the server is still there. Run that command.

## 5. Check incoming

`$S/check-incoming.sh <v>` must show `ok` for every distribution:
- amd64, arm64 and `all` packages, with the same arch-specific packages for both arches;
- the source package and the build logs of both arches.

It must also print "no servers or SSH keys left". Delete any that are listed
by name.

## 6. Test before publishing

Only amd64 is tested; arm64 is far too slow under qemu emulation. For arm64,
step 5 checks that the build is complete and has the same packages as amd64.

1. **Install test.** Run `$S/install-test.sh incoming <v>` in the background. For each distribution it downloads about 170 MB, installs all packages except `ceph-test` in a container and starts a mon and a mgr there. It must print `ok` for all six distributions.
2. **`MGR ...` lines** list mgr modules that cannot run. Compare them with the previous point release, e.g. `$S/install-test.sh incoming --from repo <previous version> trixie`. Only new messages are regressions. Known: `influx` everywhere (its optional Python module is not installed), `rook` on forky in builds without the patch `mgr-rook-kubernetes-37` ("cannot run: names"), and for Squid on Python 3.13 and later also `cephadm` and `diskprediction_local` (`cryptography` and `numpy` can't load in the mgr's subinterpreters, an upstream limitation).
3. **A real cluster** for one distribution (trixie, or a distribution whose patches changed). Only stable series have Vagrant directories.
   - Check the free RAM first (`free -g`): the default layout needs about 13.5 GiB, `NUM_OSD_NODES=1` about 6.5 GiB. Other VMs of the user may be running; if there is not enough RAM, ask the user instead of starting the cluster.
   - Look for leftover clusters (`virsh -c qemu:///system list --all`).
   - Then:

   ```sh
   $S/install-test.sh incoming --keep ~/.cache/ceph-apt-release/testrepo --no-cluster <v> trixie
   python3 -m http.server -d ~/.cache/ceph-apt-release/testrepo/trixie --bind 192.168.122.1 8000   # background
   cd vagrant/<name>/trixie
   TEST_REPO=http://192.168.122.1:8000/ CEPH_VERSION=<v> vagrant up                              # background
   vagrant ssh mon1 -c 'sudo ceph -s; sudo ceph versions'    # HEALTH_OK, all daemons on <v>
   vagrant destroy -f
   ```

   - Afterwards, stop the HTTP server and delete `~/.cache/ceph-apt-release/testrepo`.
   - `vagrant/README.md` describes `TEST_REPO` and the other settings.

## 7. Hand over

Tell the user:
- what is in `incoming/`;
- the results of steps 5 and 6;
- the patches that were added or changed: these should be committed and pushed before publishing, so that the repository matches the published source packages. Offer to commit them.

The user publishes on the host with the signing key:

```sh
./ceph-apt fetch-incoming
./ceph-apt publish <name>/<series>
```

## 8. After the user says it is published

1. Run `$S/install-test.sh published <name>/<series>` (a few minutes). Every point release must install at its exact version, on every distribution (amd64).
   - Debian forky is a moving target. When a library transition in testing removes a library the packages were built against (e.g. `libthrift-0.24.0` → `0.25.0`), all forky versions become uninstallable.
   - The log in `~/.cache/ceph-apt-release/install-test/<name>-<series>/forky.log` shows the unmet dependency. apt's `Reached two conflicting assignments` names the missing library.
   - The fix is a forky rebuild of the affected versions with the next `--rev`, for both architectures. Ask the user before starting it.
2. Update the README:
   - the "Point releases" column, e.g. `20.2.0–20.2.5` → `20.2.0–20.2.6`;
   - for a new series, check the rows from step 2.
3. Show the diff and offer to commit it. Commit messages follow the history, e.g. "Update the README for Tentacle 20.2.6".
