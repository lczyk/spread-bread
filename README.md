# spread-bread

<img src="assets/logo.png" alt="Spread-bread logo" align="right" width="300">

[![CI](https://github.com/lczyk/spread-bread/actions/workflows/ci.yaml/badge.svg)](https://github.com/lczyk/spread-bread/actions/workflows/ci.yaml)
[![downloads](https://img.shields.io/github/v/release/lczyk/spread-bread?label=downloads)](https://github.com/lczyk/spread-bread/releases/latest)
[![Ubuntu](https://img.shields.io/badge/Ubuntu-E95420?logo=ubuntu&logoColor=white)](#)
[![bread](https://img.shields.io/badge/%F0%9F%8D%9E-bread-fb83ac)](https://github.com/lczyk/spread-bread/releases/latest)

[![ghcr bread](https://img.shields.io/badge/ghcr-bread-blue?logo=docker)](https://github.com/lczyk/spread-bread/pkgs/container/spread-bread%2Fbread)
[![ghcr bread-chisel-releases](https://img.shields.io/badge/ghcr-bread--chisel--releases-blue?logo=docker)](https://github.com/lczyk/spread-bread/pkgs/container/spread-bread%2Fbread-chisel-releases)
[![ghcr bread-docker](https://img.shields.io/badge/ghcr-bread--docker-blue?logo=docker)](https://github.com/lczyk/spread-bread/pkgs/container/spread-bread%2Fbread-docker)

because it rhymes 🤷🏻‍♀️

prebuilt docker images + ready-to-use spread yamls so you can drop Canonical [`spread`](https://github.com/canonical/spread) into any project without writing a backend or maintaining test infra. images live on ghcr as multiarch manifests; per-version yamls live as github release assets.


> [!WARNING]
> This project has many footguns. The test containers are run with no authentication and in --privileged mode, and some are handed the host's docker socket, which is root on the host's docker. Make sure you know what you are doing.

## flavours

three image flavours, each for ubuntu 22.04, 24.04, 25.10, 26.04, 26.10 x amd64 / arm64 / s390x / ppc64le / riscv64 / armhf, published as multiarch tags at `ghcr.io/lczyk/spread-bread/<flavour>:<ver>`. heads-up: s390x, ppc64le, riscv64 and armhf images build under qemu and ship with only a login check (no native runners); amd64 + arm64 are tested on every release:

- **`bread`** -- base: ubuntu + sshd + curl. general-purpose spread system; the test suite installs whatever else it needs. also ships [peel](https://github.com/canonical/peel) as `/sbin/init`, so the same image boots under LXD (see [lxd](#lxd-opt-in)); docker never runs it.
- **`bread-chisel-releases`** -- `bread-docker` + `chisel` + the shell + container tooling typically needed by [chisel-releases](https://github.com/canonical/chisel-releases) spread tests (wget, git, jq, file, sudo, tree, skopeo). `chisel` and `docker` are built from source (canonical/chisel + docker/cli pinned by version tag) so the bundled binaries are go 1.25+ and survive qemu emulation.
- **`bread-docker`** -- bread + the same from-source `docker` cli, and nothing else. for tests that are shell around `docker build` / `docker run` / `docker cp`, e.g. against rocks. it has no ready-made yaml; see [bread-docker](#bread-docker-bring-your-own-yaml).

## using (the common case)

drop a ready-made spread yaml into your project. no clone, no build. yamls are attached to the rolling [`downloads`](https://github.com/lczyk/spread-bread/releases/latest) release:

```
curl -fsSL https://github.com/lczyk/spread-bread/releases/latest/download/bread-chisel-releases-26.04.yaml -o spread.yaml
spread
```

allocate inside the yaml `docker run`s the matching multiarch ghcr image; `--platform linux/<arch>` picks the right arch from the manifest list. first run pulls the image; subsequent runs hit the local docker cache.

available yamls in the release:

- `bread-{22.04,24.04,25.10,26.04,26.10}.yaml`
- `bread-chisel-releases-{22.04,24.04,25.10,26.04,26.10}.yaml`

### networking (linux vs macOS)

the allocate script reaches the container's sshd in one of two ways, picked automatically from `uname`:

- **`bridge`** (default on linux) -- connects to the container's docker bridge IP. relies on the host sharing the docker bridge network, so `172.17.x.x` is routable.
- **`publish`** (default on macOS) -- publishes sshd to `127.0.0.1:<ephemeral port>` and connects there. Docker Desktop on macOS runs the daemon in a VM, so bridge IPs are not host-routable; publishing a port is.

override the default with `BREAD_NET`:

```
BREAD_NET=publish spread   # force port-publishing (e.g. to test the macOS path on linux)
BREAD_NET=bridge  spread   # force bridge IPs
```

### non-native arches (qemu)

s390x, ppc64le, riscv64 and armhf systems run under qemu-user. Docker Desktop ships the binfmt handlers already; on a linux host register them first (they don't survive a reboot):

```
docker run --privileged --rm tonistiigi/binfmt --install all
```

expect these to be several times slower than native. there are no i386 systems since ubuntu publishes no i386 image. to test i386 slices, `chisel cut --arch i386` from an amd64 system.

### tar under emulation (amd64 on apple silicon)

ubuntu 26.04's patched GNU tar (`1.35+dfsg-4ubuntu0.x`) resolves extraction paths through a syscall Docker Desktop's Rosetta emulation does not implement, so in an amd64 container on apple silicon every archive entry below the top level fails with `Function not implemented`. spread hits this when it unpacks the project, reports `cannot send project content`, and after three tries gives up with `Cannot allocate ... after too many retries`. 26.10 and everything at or below 25.10 are unaffected, as are the qemu-emulated arches.

the images work around it: `/bin/tar` is a shim that probes GNU tar once per container and, if it is broken, routes *extraction* to `bsdtar` (see `images/files/tar-shim.sh`). creation stays on GNU tar, which spread needs for `--sort=name` when it packs artifacts. on unaffected hosts the shim is inert.

### jemalloc under emulation (amd64 on arm64)

x86_64 jemalloc packs pointers into 47 bits, and `qemu-x86_64` on an arm64 host hands the guest addresses above that, so anything linked against `libjemalloc2` segfaults at startup with `qemu: uncaught target signal 11` ([jemalloc#3040](https://github.com/jemalloc/jemalloc/issues/3040), fixed upstream but not yet in a release). Docker Desktop's Rosetta does not have the problem, but it needs `/proc`, so a binary run in a bare `chroot` falls back to qemu and crashes there.

the allocate scripts work around it: for an amd64 system on an arm64 docker host they have the container's sshd set `QEMU_GUEST_BASE=0x800000000000` for every session, which keeps guest addresses below 2^47. where no qemu runs, nothing reads the variable. a fixed guest base can collide with what a large binary wants to map, so `BREAD_QEMU_GUEST_BASE` overrides the value, and setting it empty turns the workaround off:

```
BREAD_QEMU_GUEST_BASE= spread
```

### sshd under emulation (26.10)

since openssh 10.4, sshd drops a connection before auth when it cannot install its pre-auth seccomp filter, and qemu-user (every non-native arch) and Docker Desktop's Rosetta (amd64 on apple silicon) always refuse that filter. 26.10 ships openssh `10.5p1`, so under emulation every connection ends with `ssh_sandbox_child: prctl(PR_SET_SECCOMP): Invalid argument [preauth]` in sshd's log, and spread gives up with `ssh: handshake failed: EOF`.

the 26.10 images work around it: sshd runs with a preloaded shim that reports success for that one refused call (see `images/files/seccomp-shim.c`), so sshd carries on without the sandbox, as openssh did before 10.4. on real hardware the call succeeds and the shim is inert. it only reaches the image's own sshd: one a test starts itself, e.g. from a chisel rootfs under `chroot`, still fails under emulation.

the allocate scripts also wait for a completed ssh handshake (when the host has `ssh-keyscan`) and fail with sshd's log if none comes, so a failure of this kind shows up at allocation rather than as a bare `EOF` from spread.

### lxd (opt-in)

every yaml also has an `lxd` backend that runs the same image as an LXD container instead. it is `manual`, so a bare `spread` keeps running the docker systems only; select it explicitly:

```
spread lxd:
spread lxd:ubuntu-26.04:tests/spread/integration/bash
```

LXD only runs its own arch, so the system is just `ubuntu-<ver>`, on an amd64 or arm64 LXD server.

the server is whatever `lxc` points at, so a remote works the same as a local one (`lxc remote switch <name>`), including from macOS, where there is only the client. the remote has to be added by name or IPv4 address. spread reaches each container's sshd through a port LXD forwards on the server (a proxy device, ports 20000-29999): on loopback for a local LXD, on all the server's interfaces for a remote one. the containers take the yaml's password, so only point this at a remote on a network you trust.

limitation: the container gets neither `--privileged` nor the host's docker socket, which the docker backend gives `bread-chisel-releases`. the `docker` cli in the image has no daemon to talk to, so tests that call it only run on the docker backend.

the images are release assets next to the yamls: each is an LXD split image (`<flavour>-<ver>-<arch>.lxd-meta.tar.gz` + `.lxd-rootfs.tar.zst`) packed from the docker image by `hack/pack_lxd.sh`, plus its `.lxd-fingerprint`. allocate imports the image once per release (workers wait on a lock, where the host has `flock`) and launches it by fingerprint; it drops the copies older releases left behind. `BREAD_LXD_URL` fetches them from elsewhere instead, e.g. a directory of `hack/pack_lxd.sh` output served over http.

peel is the container's init: it brings up `eth0` over DHCP, writes `resolv.conf` and runs the image's `CMD` (sshd), as recorded in `/peel/state.json` at pack time. it never pulls anything: state.json marks the image as already unpacked.

### bread-docker (bring your own yaml)

`bread-docker` ships as images only. a project using it writes its own `spread.yaml` with the backend inline, so there are no scripts to vendor:

```yaml
backends:
  docker:
    type: adhoc
    allocate: |
      set -e
      ver=$(echo "$SPREAD_SYSTEM" | cut -d- -f2)
      arch=${SPREAD_SYSTEM##*-}
      id=$(docker run -d --rm --label spread-bread \
          --platform "linux/$arch" \
          -v /var/run/docker.sock:/var/run/docker.sock \
          -p 127.0.0.1::22 \
          "ghcr.io/lczyk/spread-bread/bread-docker:$ver")
      port=$(docker port "$id" 22/tcp | head -n1 | cut -d: -f2)
      [ -n "$port" ] || FATAL "container $id has no published sshd port"
      deadline=$((SECONDS + 60))
      until ssh-keyscan -T 5 -p "$port" 127.0.0.1 2>/dev/null | grep -q .; do
          if [ "$SECONDS" -ge "$deadline" ]; then
              docker logs "$id" >&2 || true
              docker rm -f "$id" >/dev/null || true
              FATAL "sshd in $id never came up"
          fi
          sleep 1
      done
      ADDRESS "127.0.0.1:$port"
    discard: |
      port=${SPREAD_SYSTEM_ADDRESS##*:}
      docker ps --filter label=spread-bread --format '{{.ID}} {{.Ports}}' \
          | awk -v m=":$port->22/" 'index($0, m) { print $1 }' \
          | xargs -r docker rm -f
    systems:
      - ubuntu-26.04-amd64:
          password: bread
      - ubuntu-26.04-arm64:
          password: bread
```

sshd is always published on `127.0.0.1`, which works on linux and on Docker Desktop alike. the host needs `ssh-keyscan`. the container needs no `--privileged`. a project that wants more than the docker cli builds its own image `FROM ghcr.io/lczyk/spread-bread/bread-docker:<ver>`.

the image has no daemon: the cli talks to the host's through the mounted socket, so whatever a task starts is a sibling of the spread container, not a child. that has consequences:

- **the socket is root on the host's docker** fine on throwaway ci runners, not on a machine you care about.
- **the system's arch is only the cli's** images are built and run by the host daemon at the host's arch. `ubuntu-26.04-arm64` on an amd64 host does not test arm64 images; use a native runner per arch, or `--platform` on your own builds.
- **volumes don't map** a path inside the spread container is not a path on the daemon's host, so `docker run -v "$PWD:..."` mounts the host's directory, not the project copy. feed build contexts over stdin (`tar -c . | docker build -`) and move files with `docker cp`.
- **ports don't map either** `docker run -p 8080:80` publishes on the daemon's host, so `localhost:8080` inside the spread container is not it. `docker exec` into the container, or connect to its bridge address.
- **no buildx** `docker build` uses the legacy builder, so a Dockerfile that needs BuildKit (`RUN --mount`, ...) does not build.
- **no git or jq** the base image is ubuntu + sshd + curl; install what the tests need in `prepare`, or in your own image.

## install spread

prefer a precompiled spread CLI over `go install`? same release ships statically-linked binaries for linux amd64 / arm64 / s390x / ppc64le / riscv64 / armhf:

```
curl -fsSL https://github.com/lczyk/spread-bread/releases/latest/download/spread-linux-amd64 -o /usr/local/bin/spread
chmod +x /usr/local/bin/spread
```

verify the checksum:

```
curl -fsSL https://github.com/lczyk/spread-bread/releases/latest/download/spread-linux-amd64.sha256 | sha256sum -c -
```

verify the cosign signature (keyless OIDC, no account):

```
curl -fsSL https://github.com/lczyk/spread-bread/releases/latest/download/spread-linux-amd64.cosign.bundle -o spread.cosign.bundle
cosign verify-blob --bundle spread.cosign.bundle \
    --certificate-identity-regexp '^https://github\.com/lczyk/spread-bread/' \
    --certificate-oidc-issuer 'https://token.actions.githubusercontent.com' \
    /usr/local/bin/spread
```

the cert-identity regex above is approximate; consult the actual issued cert on the first signed release if `cosign verify-blob` rejects it.

## layout (for contributors)

```
spread-bread/
  makefile                       # build images + generate inlined yamls + run contract tests
  config.yaml                    # version pins + build matrix (versions, arches, published flavours)
  hack/
    build_binaries.sh            # cross-compile chisel + spread + docker cli + peel in an ubuntu/go builder (per arch in ci)
    build_image.sh               # per-image build w/ hash-stamp short-circuit
    build_images.rb              # build every published image for one arch + save them as one OCI layout, with config digests (ci)
    oci_layout.rb                # read + merge OCI image layouts (shared by build_images.rb and publish_images.rb)
    publish_images.rb            # stitch the per-arch layouts into multiarch indexes, push to ghcr only the tags that changed, then sign (ci)
    config_digest.rb             # image identity that survives pushing (shared by the two above)
    build_config.rb              # config.yaml for the other scripts; --make emits it for the makefile
    matrix.rb                    # ci matrix, version / arch / flavour lists + pins from config.yaml, for the workflows and tests
    hash_inputs.rb               # what each build depends on: make stamps, ci cache keys, release inputs
    bump_revision.rb             # bump REVISION + commit "release: r<N>"
    superseded.sh                # has main moved past this REVISION? lets a queued release stop early (ci)
    check_base.sh                # detect upstream ubuntu base digest drift; rewrite @sha256 pins
    inline_scripts.rb            # splice scripts/*.sh into yaml templates
    pack_lxd.sh                  # pack a built image as an LXD split image (release assets for the lxd backend)
  scripts/                       # allocate / discard scripts, one pair per flavour and backend
  images/                        # one Dockerfile per (flavour, ubuntu version)
    files/                       # copied / bind-mounted into the images by the Dockerfiles
      tar-shim.sh                # image /bin/tar; routes extraction to bsdtar where gnu tar is broken
      seccomp-shim.c             # preloaded into 26.10's sshd; lets it log in where emulation refuses seccomp
      apt-mirror.sh              # build-time apt mirror override, bind-mounted into image builds by ci
  templates/                     # yaml templates with `source scripts/...` markers
  inlined/                       # generated self-contained spread yamls (release artefacts)
  cache/binaries/                # gitignored; cross-compiled chisel / spread / docker / peel per arch
  demo/                          # worked example with local builds + a small test suite
    spread.yaml.in               # template, LTS-only (24.04 + 26.04, both arches)
    spread.yaml                  # generated from it by `make inline`, on the locally built images
    makefile
    tests/{unit,integration,lib}/
  tests/                         # spread-in-spread contract tests against the inlined yamls
    spread.yaml                  # outer spread (uses the bread-test image as its system)
    Dockerfile.bread-test-26.04  # test-host image: bread-docker:26.04 + spread (not published)
    contract-{bread,bread-chisel-releases,bread-docker}/run/task.yaml
    _inner-{bread,bread-chisel-releases}/contract/task.yaml
    _inner-bread-docker/         # a whole inner project: bread-docker has no inlined yaml, so it brings its own spread.yaml
    lib/clean-rootfs             # stand-in for the chisel-releases lib the inlined yamls' restore-each calls
    run_lxd.sh                   # the same contract on the yamls' lxd backend (make test-lxd)
  .github/workflows/             # ci (build + test) on PR / push to main; revision bump + release on PR merges that change release inputs; daily base-refresh
```

## using (contributor / dev)

default goal is `help`:

```
make           # list targets
make all       # build all images + generate inlined yamls
```

narrow the matrix via `VER` / `ARCH`:

```
make build-bread VER=24.04
make build-bread VER=24.04 ARCH=amd64
make build-bread-chisel-releases ARCH=arm64
make build-bread-docker VER=26.04
```

regenerate the distribution yamls and `demo/spread.yaml` (already committed, but regenerate after script edits):

```
make inline
```

run the demo (LTS systems only -- 24.04 + 26.04 x amd64 / arm64). builds the required `bread` images first if missing:

```
make demo
```

run the spread-in-spread contract tests against the locally-built images (same as ci):

```
cd tests && spread
```

the outer spreads a `bread-test` container; that container runs an inner spread against each inlined yaml; the inner asserts the contract (ubuntu version + arch match the system name, plus `chisel --version` + tool presence for the chisel flavour). `bread-docker` has no inlined yaml, so its inner spread runs a backend of its own (`tests/_inner-bread-docker/spread.yaml`) and asserts the docker cli reaches the host daemon.

run the same contract on the lxd backend (host arch; needs lxd):

```
make test-lxd
```

it packs the host arch's images with `hack/pack_lxd.sh`, serves them over http the way the release does (`BREAD_LXD_URL`), and runs the inner contract tasks with `spread lxd:`.

## publishing

`release.yaml` triggers on push of an `r[0-9]+` tag. on success it:

- builds the binary cache + all images -- amd64 / arm64 on per-arch native runners, the rest under qemu.
- pushes 15 multiarch OCI image indexes to `ghcr.io/lczyk/spread-bread/{bread,bread-chisel-releases,bread-docker}:<ver>`.
  each arch's images are saved as one OCI layout with gzipped layers, so the push only uploads the blobs ghcr lacks, a few tags at a time.
- attaches `inlined/*.yaml`, plus the LXD images of the native arches, to a rolling github release called `downloads`. older `r*` releases are deleted (release objects only; the underlying tags stay).

releases queue up rather than cancel each other. a run whose `REVISION` main has already moved past stops before building, or before publishing if the newer bump landed while it built (`hack/superseded.sh`); the newer run publishes everything, and the older `r<N>` gets no tag or release.

ci (`ci.yaml`) is build + test on every PR + push to main; no publish.

anyway, here is this project's pet bread:

```
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⣀⣴⣶⣿
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢠⣴⣿⣿⣿⣿⡟
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⢀⠀⠤⣤⣄⣉⠙⢻⡟⠀
⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠴⢿⣷⣦⣤⣈⣉⣀⠀⠀⠀
⠀⠀⠀⠀⠀⠀⠀⠀⠀⡀⠒⠶⣶⣦⣤⣈⠙⢻⡟⠁⠀⠀⠀
⠀⠀⠀⠀⠀⠀⠀⠐⠾⢿⣷⣦⣤⣤⣤⣤⡤⠊⠀⠀⠀⠀⠀
⠀⠀⠀⠀⠀⣀⠐⠶⣶⣤⣄⡉⠻⣿⣿⠏⠀⠀⠀⠀⠀⠀⠀
⠀⠀⠀⠀⠾⢿⣿⣦⣤⣬⣉⣉⣤⠞⠁⠀⠀⠀⠀⠀⠀⠀⠀
⠀⢠⣄⠑⠲⠤⣈⠙⢻⣿⡿⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀
⢀⣿⣿⣿⣶⣦⣤⣤⠞⠉⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀
⠸⣿⣿⣿⠿⠟⠋⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀⠀
```