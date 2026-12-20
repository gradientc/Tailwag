# AGENTS.md

> Guidance for AI coding agents and human contributors working on Tailwag.

**Tailwag** turns a Linux host with systemd or OpenRC (Debian, Ubuntu, Alpine, the Fedora/RHEL family and derivatives) or a Docker host on your Tailscale tailnet into a [NextDNS](https://nextdns.io)-powered caching DNS relay — with proper boot ordering, dual-stack, firewall rules, and loop prevention.

**Core philosophy (read this first):**  
Every run must produce a *known-good, identical* state. The project exists because "just point Tailscale DNS at NextDNS" is full of race conditions, firewall quirks, and reboot surprises. All code comments that look overly long exist because someone (or their users) hit the exact failure mode they describe.

There are two supported delivery mechanisms that share the same principles:

- `tailwag.sh` — single-file Bash installer for bare hosts: NextDNS from its official apt, apk or dnf repository, boot gate for systemd (drop-in) or OpenRC (`tailwag-gate` service + `rc_need` in `/etc/conf.d/nextdns`), firewall rules for UFW or firewalld
- `docker/` — self-contained Alpine + s6-overlay container (Tailscale + NextDNS, no host systemd required)

---

## Quick Reference for Agents ("I want to...")

| Goal | Files you will almost certainly touch | Special warnings |
|------|---------------------------------------|------------------|
| Add / change a config variable (cache size, TTL, listen addr, etc.) | `docker/rootfs/etc/s6-overlay/scripts/init-config.sh`, `docker/.env.example`, `docker/Dockerfile` (ENV), `docker/docker-compose.yml`, `docker/fly.toml`, and the corresponding section in `tailwag.sh` (the `TAILWAG_*` env override and its validation) + its README table | Update both the container *and* host paths; keep defaults consistent |
| Modify boot / race-condition logic | `tailwag.sh` (systemd drop-in **and** the OpenRC `tailwag-gate` heredoc, both fed by the `<<'WAIT'` helper), `docker/rootfs/etc/s6-overlay/scripts/tailscale-up.sh`, the s6-rc.d dependency files | You are touching the heart of the project. Re-read the 90-second poll and the `scripts/wait-listen-addrs` boot gate before writing code. The host wait logic lives in the helper only; the two gates just call it |
| Change Tailscale, NextDNS or Alpine version | `docker/Dockerfile` (the four `ARG` version lines, `ALPINE_DIGEST`, download stages) | Keep the SHA256 verification pattern for all three downloads: s6 and Tailscale (`.sha256` sidecars), NextDNS (`checksums.txt`) |
| Add a new shell script | The new file + both duplication locations if applicable + `.github/workflows/shellcheck.yml` `additional_files` | See "Duplication" section below |
| Improve firewall / exit-node behavior | `docker/Dockerfile` (iptables-legacy symlinks), `docker/rootfs/etc/s6-overlay/s6-rc.d/svc-tailscaled/run` (TS_DEBUG_FIREWALL_MODE) | This is the #1 source of "it works on my machine but not in the container" bugs |
| Update docs or examples | `README.md`, `docker/README.md`, `.env.example`, `fly.toml` comments | Keep the ASCII diagrams and "Why?" sections in sync |

**Before you propose any change to a `.sh` file:**

1. Run the full **ShellCheck command** listed in the Development section.
2. Re-read the race-condition and "why this exists" comments in the files you are editing.
3. Ask yourself: "Does this still produce a clean state on a fresh boot with no Tailscale IP for the first 60 seconds?"

---

## Repository Layout (with notes)

```
.
├── tailwag.sh                 # Host installer. Idempotent, strict mode, self-contained for curl|bash; apt/apk/dnf, systemd/OpenRC
├── scripts/
│   └── wait-listen-addrs      # Host boot gate helper (systemd ExecStartPre, OpenRC tailwag-gate). DUPLICATE of the heredoc inside tailwag.sh
├── tests/
│   ├── verify-relay-invariants.sh # Static gates: pins, checksums, shared conf lines, duplicate identity, loop guard
│   └── smoke-image.sh         # Runs a built image without a tailnet: pinned versions, legacy iptables, fail-closed boots
├── LICENSE, SECURITY.md, README.md
├── .github/workflows/
│   ├── shellcheck.yml         # Enforces ShellCheck on a curated list of scripts (update when adding files)
│   ├── checks.yml             # Runs tests/verify-relay-invariants.sh; on release, checks the tag is X.Y.Z and attaches tailwag.sh stamped with it
│   ├── docker.yml             # Multi-arch build (PRs: plus an amd64 smoke test); publishes :edge (main, image paths only) and semver + :latest (releases)
│   └── ghcr-cleanup.yml       # Manual, dry-run-by-default pruning of orphaned GHCR versions (multi-arch aware)
├── .github/dependabot.yml     # Daily Actions and weekly Docker update PRs, 2-day cooldown (see the update policy below)
├── .agents/
│   ├── setup                  # One-time agent sandbox bootstrap (shellcheck, dnsutils, Docker); linted with the rest
│   └── resume                 # Fast checks on every sandbox wake (Docker daemon up); installs nothing
├── docs/                      # repo-audit-2026-08-04.md and an index; operator docs stay in the two READMEs
└── docker/
    ├── Dockerfile             # 4-stage build, checksums, Alpine 3.24, s6-overlay v3, pinned Tailscale/NextDNS
    ├── docker-compose.yml
    ├── .env.example           # All user-configurable knobs documented here
    ├── .dockerignore          # Keeps a local .env (TS_AUTHKEY) out of the build context
    ├── fly.toml               # Fly.io deployment (full kernel networking, cheap geo distribution)
    ├── init-config.sh         # DUPLICATE (see below)
    ├── tailscale-up.sh        # DUPLICATE
    ├── run                    # DUPLICATE (the svc-tailscaled run script)
    └── rootfs/                # What actually ends up in the image (COPY rootfs /)
        ├── usr/local/bin/tailwag-health # HEALTHCHECK: 100.x address + NOERROR with an answer via NextDNS
        └── etc/s6-overlay/
            ├── scripts/           # Real init-config.sh and tailscale-up.sh (authoritative)
            ├── s6-rc.d/
            │   ├── init-config/   # oneshot – validates + writes /etc/nextdns.conf
            │   ├── svc-tailscaled/ # longrun – the daemon (fatal without /dev/net/tun unless TS_USERSPACE=true, firewall mode override)
            │   ├── tailscale-up/   # oneshot – waits for socket, bounded `tailscale up --reset`, then polls for a 100. IP
            │   └── svc-nextdns/    # longrun – `nextdns run -config-file /etc/nextdns.conf`
            └── user-bundles.d/user/contents.d/ # declares the startup set
```

**s6 `user` bundle location:** the startup set lives in `user-bundles.d/user/contents.d/`, **not** `s6-rc.d/user/`. s6-overlay ≥ 3.2.3 ships `user-bundles.d/user` (with its own `type` file) and prints a deprecation warning on every boot if `s6-rc.d/user` exists. When adding a service, create its source dir under `s6-rc.d/` and an empty file named after it in `user-bundles.d/user/contents.d/`.

**Duplication reality check**  
`docker/{init-config.sh,tailscale-up.sh,run}` are currently byte-identical copies of files under `rootfs/`. The top-level copies are not packaged into the image; only `rootfs/` is.  

`scripts/wait-listen-addrs` is the same kind of duplicate on the host side: `tailwag.sh` must stay self-contained for `curl | bash`, so it carries the helper as a `<<'WAIT'` heredoc and writes it to `/usr/local/libexec/tailwag/`. The committed file exists so ShellCheck can lint it. Edit both together.

**Rule for agents:** When editing, make the change in the `rootfs/...` location first. Then mirror it to the top-level copy so the two stay in sync. If you are adding a brand-new script, place the source of truth under `rootfs/`, update the s6-rc.d files that reference it, and decide whether a convenience copy at `docker/` level is still needed.

---

## Local Development & Testing

### Mandatory: ShellCheck

```bash
# From repo root – canonical list of every managed shell script
shellcheck \
  tailwag.sh \
  scripts/wait-listen-addrs \
  docker/run \
  docker/init-config.sh \
  docker/tailscale-up.sh \
  docker/rootfs/etc/s6-overlay/s6-rc.d/svc-nextdns/run \
  docker/rootfs/etc/s6-overlay/scripts/init-config.sh \
  docker/rootfs/etc/s6-overlay/scripts/tailscale-up.sh \
  docker/rootfs/etc/s6-overlay/s6-rc.d/svc-tailscaled/run \
  docker/rootfs/usr/local/bin/tailwag-health \
  .agents/setup \
  .agents/resume \
  tests/verify-relay-invariants.sh \
  tests/smoke-image.sh
```

CI runs ShellCheck **v0.12.0**, pinned with `version:` in `.github/workflows/shellcheck.yml` (the action's default, "stable", moved to 0.12.0 on its own and its new SC2337 broke main). Lint locally with the same version: pip's `shellcheck-py` stops at 0.11.0, so take `shellcheck-v0.12.0.linux.x86_64.tar.xz` from https://github.com/koalaman/shellcheck/releases. Moving to a newer ShellCheck is a deliberate PR that bumps the pin, fixes what it finds and updates this paragraph.

If you add a new `.sh` file, add it to the command above. Extensionless scripts must also be listed by **basename** in `.github/workflows/shellcheck.yml` `additional_files` (the action uses `find -name`, so path-valued entries are ignored).

### Mandatory: relay invariants

```bash
bash tests/verify-relay-invariants.sh
```

CI runs it on every push and PR (`.github/workflows/checks.yml`). It fails if a duplicated script drifts from its source of truth, if either `nextdns.conf` generator loses a shared invariant line (`forwarder ts.net=…`, `discovery-dns`, `bogus-priv true`, `auto-activate false`, `mdns disabled`), if the host and container profile-ID patterns differ or refuse a 6-10 character ID, if the host loop guard turns back into a prompt, if `tailwag.sh` sources os-release (the check runs the `os_release_field` reader and the whole detection block, call sites included, against fixtures with `VERSION` readonly, because only running it catches that), if the OpenRC gate or `/etc/conf.d/nextdns` lines exist only in comments, if firewalld loses either the runtime or the permanent rich-rule write or gets a bare port/service or a reload, or if the Dockerfile pins and the table below disagree.

### Testing the host script

Requires a machine with Tailscale already up and a NextDNS profile ID. Debian/Ubuntu (systemd, apt) is the path run in production; Alpine (OpenRC, apk) and the Fedora/RHEL family (systemd, dnf, firewalld) follow NextDNS's installer step for step and have so far been exercised only against command shims (fake `apk`, `rc-service`, `firewall-cmd` and so on, with a fake PID 1 in a private PID and mount namespace), not on live hosts. Treat a report from a real Alpine or Rocky host as the test that is still owed.

```bash
sudo ./tailwag.sh abc123
# Re-run to prove idempotency
sudo ./tailwag.sh abc123
journalctl -u nextdns -f          # systemd
rc-service tailwag-gate status    # OpenRC: the gate, then rc-service nextdns status
```

On OpenRC, `rc-service nextdns start` must print the gate starting first, and `rc-update show` must list `nextdns` in `default` (the gate is started on demand through `rc_need` and need not be in a runlevel).

### Testing the Docker path (recommended for most changes)

```bash
cd docker
cp .env.example .env
# Edit .env with real TS_AUTHKEY (or OAuth) + NEXTDNS_PROFILE
docker compose up -d --build
docker compose logs -f
# Inside the container
docker compose exec tailwag tailscale status
docker compose exec tailwag dig +short @127.0.0.1 example.com
docker compose exec tailwag cat /etc/nextdns.conf
```

Without a tailnet, `bash tests/smoke-image.sh <image>` (after `docker build -t tailwag:ci docker`) checks that the image's tailscale, tailscaled and nextdns report the Dockerfile pins, that iptables is the legacy backend, and that an invalid profile, a missing `/dev/net/tun` and (if the host has one) a TUN device without `CAP_NET_ADMIN` each stop the container before nextdns starts. The pull-request job in `docker.yml` runs it on an amd64 build; it does not replace the tailnet test above.

Healthcheck is defined in the Dockerfile and runs `/usr/local/bin/tailwag-health`: it requires a `100.x` Tailscale IPv4, queries NextDNS where it listens (the first `listen` line of `/etc/nextdns.conf`, i.e. `NEXTDNS_LISTEN`, with the port passed to `dig -p`; a wildcard host such as `:53` is probed on the `100.x` address, or `127.0.0.1` when `TS_USERSPACE=true`) and demands `status: NOERROR` with a non-empty answer. Keep its interface (exit 0/1, output optional) so a future `tailwag-check --quick` can replace it in one line.

Fly.io deployments are fully supported (see `fly.toml` and the docker README).

---

## Coding Standards

### All Bash files

- Line 1-2 must be:
  ```bash
  #!/usr/bin/env bash
  # shellcheck shell=bash
  ```
  or (for s6 longrun/oneshot scripts)
  ```bash
  #!/command/with-contenv bash
  # shellcheck shell=bash
  ```
- `set -euo pipefail` near the top (after any early env setup).
- Provide `log()` and `die()` helpers. Host script uses timestamps; container scripts use `[tailwag] <component>:`.
- Every file begins with a 15–40 line header comment block explaining purpose, architecture, and gotchas.
- Build complex commands with arrays:
  ```bash
  ARGS=(--foo bar)
  ARGS+=(--baz)
  cmd "${ARGS[@]}"
  ```
- Early validation + `die` with actionable message + URL to docs.
- `ip addr show | grep -q "100\."` style checks are intentional and have been battle-tested.

### Docker / s6-overlay specifics

- `init-config` (oneshot) is the only thing allowed to write `/etc/nextdns.conf`.
- `tailscale-up` (oneshot) **must** complete successfully (with a `100.` IPv4) before `svc-nextdns` is allowed to start. This is expressed both via `dependencies.d/` and the explicit polling loop inside the script.
- `S6_BEHAVIOUR_IF_STAGE2_FAILS=2` in the Dockerfile stops the container when **bring-up** fails (a oneshot exits non-zero), so Docker's restart policy retries cleanly. It does not cover longruns that crash after boot: s6 restarts those in place and the container stays up. Do not document it as more than that.
- `svc-tailscaled` fails closed: no `/dev/net/tun`, or a TUN device without `CAP_NET_ADMIN` (bit 12 of `CapEff` in `/proc/self/status`), and `TS_USERSPACE` not `true` → FATAL, `sleep 5`, exit 1 → `tailscale-up` gives up after its 30 s socket wait → container stops. The capability check exists because tailscaled otherwise crash-loops under s6 (`tstun.New("tailscale0"): operation not permitted`, measured 15 restarts and 1201 log lines in 33 s) and buries the cause. Never reintroduce a silent userspace fallback (audit P0).
- `tailscale-up` runs `tailscale up --reset`, bounded by `timeout 120`. The env is the source of truth for node prefs; `tailscale set` inside the container is reverted on restart. Detect the timeout by elapsed time, not exit code: measured in the image, the tailscale CLI catches BusyBox `timeout`'s SIGTERM, prints `context canceled` and exits **1** after 120.0 s (GNU would give 124, an unhandled SIGTERM 143). `tailscale-up` treats a non-zero exit after `UP_TIMEOUT` seconds, or 124/143, as the "did not finish within 120s" failure and anything else as "tailscale up failed (exit N)".
- An OAuth client secret (`tskey-client-…`) without `--advertise-tags` in `TS_EXTRA_ARGS` is rejected by `tailscale-up` before it contacts the control plane.
- The `with-contenv` wrapper is how s6 injects the `.env` variables into every service script.

### Documentation & comments

- Prefer tables for variables, steps, and component roles (see READMEs).
- Every workaround (iptables-legacy, 90 s timeout, `forwarder ts.net=...`) must have a comment explaining the concrete failure it prevents.
- Keep the "How it works" ASCII diagrams in sync with reality.

**High-signal locations whose style and logic you should internalize**

Each one is named by a comment heading or symbol you can `grep -n` for, not by line numbers: the numbers listed here before went stale as the files grew (`tailwag.sh:66-68` had drifted to 96-98, `:238-388` to 530-803).

- [tailwag.sh](/tailwag.sh), `log()` / `warn()` / `die()` at the top of the internals – host helpers + timestamp
- [tailwag.sh](/tailwag.sh), from `# -- Fix boot ordering` to the end of the `openrc)` branch – the boot gate helper, the systemd drop-in and the OpenRC gate that wait for the Tailscale listen addresses (original motivation for the whole project)
- [scripts/wait-listen-addrs](/scripts/wait-listen-addrs) – the same helper as a lintable file; must stay byte-identical to the `<<'WAIT'` heredoc in `tailwag.sh`
- [docker/Dockerfile](/docker/Dockerfile) – `iptables-legacy` package + `/usr/sbin` symlinks (Alpine 3.19+; tailscale#17854). Build-time `iptables -V | grep -qi legacy` guard.
- [docker/rootfs/etc/s6-overlay/scripts/tailscale-up.sh](/docker/rootfs/etc/s6-overlay/scripts/tailscale-up.sh), `# --- Wait for a routable Tailscale IP` – the post-`tailscale up` 90-second poll for a routable `100.` IP ("the critical fix")
- [docker/rootfs/etc/s6-overlay/s6-rc.d/svc-tailscaled/run](/docker/rootfs/etc/s6-overlay/s6-rc.d/svc-tailscaled/run), `# Firewall mode override` – "the #1 source of container deployment failures"
- Checksum download pattern in Dockerfile stages 1–3 (s6, Tailscale, NextDNS)

---

## Critical Subsystems – "Do Not Regress" Areas

1. **Tailscale IP readiness**
   - The container version waits in `tailscale-up.sh` after `tailscale up` returns.
   - The host version runs `/usr/local/libexec/tailwag/wait-listen-addrs` before nextdns starts: as `ExecStartPre=` in the systemd drop-in, or as the `start()` of the OpenRC `tailwag-gate` service that `/etc/conf.d/nextdns` declares in `rc_need`. It waits until **every** `listen` address in `/etc/nextdns.conf` is on the Tailscale interface (exact match, IPv4 and IPv6). systemd: 120 s deadline, `TimeoutStartSec=150` above it, `Restart=on-failure` retries. OpenRC: `/etc/conf.d/nextdns` also sets `supervisor=supervise-daemon`, `respawn_delay=5`, `respawn_max=0`, so the gate waits only 30 s and then returns 0; `nextdns run` exits 1 on a failed bind and is respawned until the address is there. Without `supervise-daemon` the gate falls back to 120 s and fails, unretried. On OpenRC `svc_active` also checks `/proc/net/udp` for the bound listener, because a supervised service reads as started while its child crash-loops. The config is the single source of truth; never bake an address into a service file again. Neither gate edits NextDNS's own service file: every package upgrade re-runs `nextdns install`, which rewrites it (`service.go` upstream), while the drop-in directory and `/etc/conf.d/nextdns` survive.
   - Both poll for an address matching `^100\.` (IPv4) or the `fd7a:115c:...` prefix (IPv6).

2. **iptables backend compatibility**
   - Install the `iptables-legacy` package and point `/usr/sbin/iptables` + `/usr/sbin/ip6tables` at the legacy multi-call binary (see Dockerfile and tailscale#17854). Paths are `/usr/sbin`, **not** `/sbin` — the old `/sbin/iptables-legacy` links were dangling and broke exit-node/subnet NAT. Removing or regressing this silently breaks users on Synology and other legacy-iptables hosts.

3. **MagicDNS preservation**
   - `forwarder ts.net=100.100.100.100` and `discovery-dns 100.100.100.100` in the generated `nextdns.conf` are mandatory. Clients on the tailnet must still resolve `.ts.net` names.

4. **State persistence**
   - `/var/lib/tailscale` (volume in compose, fly.toml mount, or host) must survive restarts. Without it every container launch creates a brand-new Tailscale node.

5. **DNS loop prevention**
   - `TS_ACCEPT_DNS=false` (env) / `tailscale set --accept-dns=false` (host script, applied automatically on every run) is not optional for relay nodes. The only host opt-out is `TAILWAG_KEEP_ACCEPT_DNS=1`; never turn it back into a prompt.

---

## Security & Supply Chain

See the full [SECURITY.md](/SECURITY.md).

- The NextDNS repository key is fetched over HTTPS on first install (apt: dearmored GPG key; apk: `/etc/apk/keys/nextdns.pub`; dnf: the `.repo` file names its gpgkey), with no fingerprint pin (known limitation documented).
- s6-overlay and NextDNS binaries are SHA256-checked against upstream checksum files.
- Tailscale Linux tarballs are SHA256-checked against the `.tgz.sha256` sidecars published on `pkgs.tailscale.com` (raw hex; verified before extract).
- The `curl ... | sudo bash` one-liner is convenient but carries the usual transport risks — the script itself validates inputs aggressively.

When touching any download or key-handling code, preserve or strengthen the existing verification steps.

---

## Dependency & Supply-Chain Update Policy

The container image (the only thing that ships to production) is built from four manually-pinned versions defined as build args at the top of the Dockerfile. The host `tailwag.sh` has **no** CLI pins (it uses the system Tailscale + the official NextDNS apt, apk or rpm repository).

**Current pins (source of truth)**

| Component              | Current Pin | Latest (all four re-queried 2026-12-10) | Risk / Notes |
|------------------------|-------------|-----------------------------|--------------|
| `ALPINE_VERSION`      | 3.24.4     | 3.24.4, the newest 3.24.x. Alpine 3.25.0 (2026-12-03) is deliberately not taken: a base-branch move is its own decision and needs the BusyBox `timeout` behaviour in `tailscale-up` re-measured. 3.24.4 (announced 2026-11-05, Docker Hub amd64 and arm64/v8 images pushed 2026-11-05T20:24Z (ppc64le 23:24Z), tag re-pushed 2026-11-08T14:24Z to add riscv64) | Patch bump 3.24.3 -> 3.24.4, taken 3 days after the image push (2-day cooldown met). The announcement (alpinelinux.org/posts, 2026-11-05, "Alpine 3.21.10, 3.22.8, 3.23.8 and 3.24.4 released") names two fixes: `openssh-server` password-authentication bypass (not in this image, which runs no sshd) and `apk-tools` 3.0.9 / 2.14.13 hardening against malformed data; it links git logs rather than a CVE list. Read from the pinned image's `/lib/apk/db/installed` on 2026-11-08: `apk-tools` 3.0.9-r0, `ca-certificates-bundle` 20261020-r0, `libcrypto3`/`libssl3` 3.5.9-r0, `musl` 1.2.6-r3, `zlib` 1.3.2-r1, `busybox` 1.37.0-r31 (all but apk-tools unchanged from 3.24.3). Build-time `iptables -V \| grep -qi legacy` guard is unchanged. **Safe**. |
| `ALPINE_DIGEST`       | sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf | n/a | Multi-arch index digest of `alpine:3.24.4` as the tag stood on 2026-11-14 (last pushed 2026-11-08T14:24Z), read from the `Docker-Content-Digest` header of registry-1.docker.io. It replaces sha256:93b41ef4… (the 2026-11-05 push): the re-push only added the riscv64 image, and the linux/amd64 (sha256:0f49f331…) and linux/arm64/v8 (sha256:18298934…) manifests are byte-identical in both indexes, so the built image does not change; the new digest just matches what `crane digest alpine:3.24.4` returns today. The amd64 layer's `/etc/alpine-release` reads `3.24.4`. Every `FROM` uses `alpine:${ALPINE_VERSION}@${ALPINE_DIGEST}`. Change it in the same commit as `ALPINE_VERSION`; the invariants test fails on a bare tag. |
| `S6_OVERLAY_VERSION`  | 3.2.3.2    | 3.2.3.2 (2026-07-16)       | Already at latest non-prerelease. Same tarball layout + SHA256 sidecars for noarch + x86_64 + aarch64. Written in C (skarnet.org), so the Go CVE rounds do not apply. **Safe**. |
| `TAILSCALE_VERSION`   | 1.106.4    | 1.106.4 (stable 2026-12-03 per tailscale.com/changelog; tag v1.106.4 2026-12-04T03:34Z on proxy.golang.org; listed on pkgs.tailscale.com/stable 2026-12-04) | Bumped from 1.104.7. 1.106.0, 1.106.1 and 1.106.2 were release candidates only (changelog note on 1.106.3); 1.106.3 was the first stable 1.106 (2026-12-02). Cooldown: tag 2026-12-04T03:34Z, so the 2-day window closed 2026-12-06 ~03:35Z. Still **Go 1.27.4** (`go 1.27.4` in go.mod at the tag). go.mod moves `github.com/klauspost/compress` v1.20.0 -> v1.20.2, which clears GO-2026-6865 / CVE-2026-116591, the one reachable finding in 1.104.7; `govulncheck -mode=binary` on tailscaled built from the tag with stock go1.27.4 (CGO off, not Tailscale's toolchain fork, so an approximation) reported no vulnerabilities on 2026-12-04. Linux changes read in `git diff v1.104.7 v1.106.4` over `util/linuxfw`, `net/dns`, `wgengine/router`: 92f396d (#22362) runs without IPv6 rules when ip6tables is present but fails to initialise, instead of exiting; a new opt-out knob `TS_DEBUG_DISABLE_SRC_VALID_MARK` (default unchanged); b62885d (#20829) quad-100 no longer retries an upstream REFUSED or SERVFAIL over TCP. Nothing changes how tailscaled picks the legacy or nft backend, so the forced iptables-legacy symlinks (tailscale#17854) and `TS_DEBUG_FIREWALL_MODE` override still apply. 1.106 adds ML-KEM-768 to WireGuard handshakes between 1.106+ peers. TS-2026-019 (fixed 1.106.3) and TS-2026-018 (fixed 1.104.7) are the Kubernetes operator's API-server proxy only and do not affect this image; TS-2026-014..017 (SSH and Serve, fixed 1.104.4) apply only if `TS_EXTRA_ARGS` adds `--ssh` or someone runs `tailscale serve`/`funnel` inside the container. pkgs.tailscale.com `.tgz.sha256` sidecars on 2026-12-04: amd64 b2ed0c7b..., arm64 60f93381... (read from the sidecars, tarballs not downloaded: the sandbox proxy refuses pkgs.tailscale.com; the build verifies them). **Known publish-lag risk** (see commit 7ddcec9 history): tagged releases can sit weeks before reaching the stable track, so pin only what pkgs.tailscale.com/stable lists. Watch list: tailscale#21708 and #21728. `iptables-legacy` 1.8.13-r0 is still in v3.24 main for x86_64 and aarch64. |
| `NEXTDNS_VERSION`     | 1.50.2     | 1.50.2 (tag 2026-11-15T22:57Z; still latest on 2026-12-04 per proxy.golang.org) | Bumped from 1.49.0 on 2026-12-05 (via 1.47.3 -> 1.49.0 on 2026-11-07). `v1.48.0` (2026-08-05) and `v1.50.0` (2026-11-14) never got release assets (`checksums.txt` 404); 1.50.1 and 1.50.2 have them, and 1.50.2 differs from 1.50.1 only in CI (RPM signature verification). The `linux_amd64` tarball matched `checksums.txt` (df65a100...) on 2026-12-05; arm64 is 5f81368b... per `checksums.txt`. Relay-relevant change in `git log v1.49.0..v1.50.2` upstream: b7e6d3b (#1155, fixes #1154) sends well-formed truncated UDP replies (header, question, OPT, TC) instead of cutting mid-record, which strict resolvers rejected instead of retrying over TCP. `config/` is unchanged between v1.49.0 and v1.50.2, so the 1.49.0 rule still holds: `max-inflight-upstream-requests` (default 32 per upstream) must not exceed half of `max-inflight-requests`, else nextdns refuses to start (`config.Validate`); Tailwag sets neither, and a `NEXTDNS_EXTRA_ARGS` that lowers `max-inflight-requests` below 64 breaks startup. `golang.org/x/net` v0.61.0 -> v0.62.0 clears GO-2026-6860 and GO-2026-6866. **Still built with go1.26.4** (`go version` on the verified amd64 binary, 2026-12-05; `.github/actions/setup-go/action.yaml` at v1.50.2 pins go-version "1.26.4"): `govulncheck -mode=binary` on 2026-11-27 reported 24 reachable findings, all Go standard library, fixed in go1.26.5 to go1.26.11 (1.49.0 had 26); the Go vuln DB index was last modified 2026-11-24, so the count stood on 2026-12-04. Only an upstream rebuild clears them; the relay's exposure is its DoH client to NextDNS and its DNS53 listener on the tailnet. Re-check every round. |

**GitHub Actions** (pins in `.github/workflows/`). The real pins are full 40-character commit SHAs, written as `uses: owner/repo@<sha> # <version>`; the versions below are what those SHAs resolved to on 2026-12-10, after Dependabot #43 and #44 merged (`git ls-remote --tags` on each action repository; a workflow comment that names only the major, such as `# v4`, carries the SHA of the release listed here). All nine were the newest release of their action that day:

- `actions/checkout` v7.0.1
- `docker/setup-qemu-action` v4.4.0
- `docker/setup-buildx-action` v4.4.1
- `docker/login-action` v4.8.0
- `docker/metadata-action` v6.2.0
- `docker/build-push-action` v7.4.0
- `ludeeus/action-shellcheck` 2.0.0
- `actions/attest-build-provenance` v4.2.2 (`v4` is an annotated tag; dereference it with `v4^{}`)
- `dataaxiom/ghcr-cleanup-action` v1.3.0

A tag like `@v4` is mutable: whoever controls the action repo can re-point it at malicious code that runs with this repo's token (the tj-actions/changed-files incident, March 2025). A SHA cannot be re-pointed. Never replace a SHA with a tag; when adding an action, resolve the tag to its commit SHA and keep the `# version` comment. **Dependabot + the 2-day cooldown** (see below) will open PRs for them after the aging period and update the SHA and the comment together.

**The 2-day supply-chain cooldown (the feature you asked about)**

Yes, it is a real, recommended practice and is now **natively supported** by Dependabot via the `cooldown` key (added to address exactly the "new malicious/buggy release" timing attack).

- `cooldown.default-days: 2` tells Dependabot: do **not** create a PR for a newly published version until 2 days after its `published_at` timestamp.
- Supported for both `github-actions` and `docker` ecosystems.
- We have configured it in `.github/dependabot.yml` (created as part of this work).

This is the mechanism behind the "wait 48 h before merging Dependa PRs" advice you heard.

**Policy for this repo**

- Automated parts (the 9 Actions, pinned by commit SHA): Dependabot will propose updates only after the 2-day cooldown. Review + merge normally; check that the PR keeps the SHA pin and the `# version` comment.
- Manual parts (the 4 ARGs): humans must still wait **≥2 days after the upstream release date** before merging any version bump, even if a colleague or Dependabot (for other reasons) opens a PR early.
- The recent Tailscale publish-lag incident is the canonical example of why the extra human check is required.

**Bump checklist (for the four ARGs)**

1. Confirm the new versions exist for **both** `linux/amd64` and `linux/arm64` (especially Tailscale tars).
2. Run a full multi-arch build locally or via the CI workflow in a PR.
3. Inside the resulting image: `dig +short @127.0.0.1 example.com` + basic Tailscale status / exit-node test if applicable.
4. Update **all four** ARGs in one PR (they are meant to move together). An Alpine bump also changes `ALPINE_DIGEST`: look it up (`crane digest alpine:<version>` or the registry's `Docker-Content-Digest` header), never type it in by hand.
5. Update the table above in this file (the duplication rule that already applies to the s6 scripts also applies here).
6. Run the project's ShellCheck command on any touched scripts.

**How to enable Dependabot**

Settings → Code security and analysis → Dependabot → "Enable" (or "Add Dependabot security updates" + version updates). The file `.github/dependabot.yml` is all that is required.

**Future / more automation**

If we ever want automatic age-based bumps for the exact `ARG` lines (Dependabot's docker parser has only partial support for `${VAR}` indirection today), we can evaluate Renovate with a custom regex manager + `minimumReleaseAge: "2 days"`. For now the native Dependabot + documented manual process is the right fit.

When you touch any of the four ARG lines, you **must** also update this table and re-read the Tailscale publish-lag warning.

---

## Release & Versioning

- Release tags are bare `X.Y.Z` (prereleases `X.Y.Z-suffix`), never `vX.Y.Z`. `checks.yml` and `docker.yml` both fail a release whose tag is anything else: `docker.yml`'s `latest` selection and `:0` guard only understand the bare form (a `v0.3.1` release published a stray `:0` and skipped `latest`). Editing a published release's tag fires no `published` event, so nothing re-runs; to fix a bad tag, delete the release and tag and publish again.
- `tailwag.sh` keeps `readonly VERSION="dev"` in the source; do not bump it. On release, `checks.yml` stamps the tag into the attached copy before computing `SHA256SUMS` and the attestation. `tests/verify-relay-invariants.sh` fails if the source line is anything but `"dev"`.
- On release, `checks.yml` attaches `tailwag.sh`, `SHA256SUMS` and an artifact attestation to the GitHub release. The README install commands use `releases/latest/download/`, so a release without these assets breaks them.
- Docker image component versions are controlled by the four `ARG` lines at the top of the Dockerfile.
- Image tags (`docker.yml`): a full release gets `X.Y.Z`, `X.Y` and `latest`; a prerelease gets `X.Y.Z` and `X.Y` only; the bare major tag starts at 1.0. A push to `main` that touches `docker/**` (Markdown excluded) or the workflow publishes `edge`; nothing else on `main` publishes. `latest` follows the highest `X.Y.Z` full release (`sort -V`), never the most recently created one, so a patch to an older line does not take it. A weekly scheduled run (and `workflow_dispatch`) rebuilds that highest release tag with no cache and re-pushes its semver tags and `latest`, so the image picks up Alpine security updates (`apk upgrade` in the Dockerfile) without waiting for a release; it builds the release tag's own Dockerfile, so the `apk upgrade` only takes effect for releases cut after it was added. Every release publish and rebuild also pushes an immutable `X.Y.Z-YYYYMMDD.HHMM` tag (UTC); `ghcr-cleanup.yml` keeps the newest 12. Concurrency: `publish-edge` for pushes to main, `publish-release` for releases and rebuilds (they share tags), both `queue: max` so a queued publish is never dropped. Provenance is a GitHub artifact attestation (`provenance: false` in BuildKit), so GHCR does not fill up with `unknown/unknown` attestation manifests.
- Never delete untagged GHCR versions by hand: the per-platform manifests of every tagged image are untagged. Use `ghcr-cleanup.yml` (dry run first).
- The version badges in both README files read the latest release from GitHub through shields.io (`github/v/release`), so a release needs no badge edit.

---

## Common Pitfalls (learned the hard way)

- Assuming `tailscale up` returning means the `100.` address is immediately usable on the interface — it isn't. Always poll.
- Forgetting that modern Alpine/Ubuntu default to nftables while Tailscale's firewall code still expects iptables-legacy inside the container.
- Hooking the host boot gate into `/etc/systemd/system/nextdns.service` or `/etc/init.d/nextdns` directly: both are rewritten by `nextdns install` on every package upgrade. Use the drop-in and `/etc/conf.d/nextdns`.
- Detecting OpenRC differently from `nextdns install` (PID 1 named `init`, `/sbin/openrc-run`, runlevel `default`): the gate would then attach to a service the package never created.
- Starting NextDNS before the Tailscale interface has an address (the exact bug the whole project was written to solve).
- Editing only one of the duplicated script copies.
- Adding a new environment variable but forgetting to document it in `.env.example` and the README tables.
- Using `exec` incorrectly in s6 longrun scripts (must be the last thing, and `exec 2>&1` is intentional for log capture).

---

## References

- NextDNS CLI configuration & cache: https://github.com/nextdns/nextdns/wiki
- s6-overlay v3 service definition semantics (oneshot/longrun, dependencies, `with-contenv`)
- Tailscale's own container images and known issues with iptables/nftables on Alpine
- The original Tailwag motivation in the systemd drop-in comment block

---

**When in doubt, re-read the comments that look "too verbose". They are the accumulated wisdom of every user who hit the exact edge case you are about to re-introduce.**

This `AGENTS.md` was generated after a complete exploration of the 2026-05-23 worktree. Keep it up to date when architecture or process changes occur.
