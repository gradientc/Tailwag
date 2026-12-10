#!/usr/bin/env bash
# shellcheck shell=bash
# =============================================================================
#  smoke-image.sh
#  Runs a locally built Tailwag image with no tailnet and no network, and
#  checks what can be checked there:
#    - tailscale, tailscaled and nextdns run and report the versions pinned by
#      the ARG lines in docker/Dockerfile (a download stage that fetched the
#      wrong tarball, or a COPY of the wrong binary, fails here)
#    - iptables and ip6tables resolve to the legacy backend (tailscale#17854)
#    - an invalid NEXTDNS_PROFILE stops the container in init-config, before
#      tailscaled or nextdns start
#    - without /dev/net/tun the container fails closed: svc-tailscaled prints
#      its FATAL line, tailscale-up gives up after its 30s socket wait, s6
#      stops the container (S6_BEHAVIOUR_IF_STAGE2_FAILS=2) and nextdns never
#      starts. If the runner has /dev/net/tun, the same for a TUN device
#      without CAP_NET_ADMIN
#
#  Not covered (needs a tailnet): tailscale up, the 100.x poll, the health
#  check, a real DNS answer. The auth key below is a dummy that is never sent:
#  every boot here stops before tailscale up, and --network none guarantees
#  nothing leaves the container.
#
#  Usage (needs a Docker daemon and an image for the host's architecture):
#    docker build -t tailwag:ci docker && bash tests/smoke-image.sh tailwag:ci
#  Run by the pull-request job in .github/workflows/docker.yml, amd64 only.
# =============================================================================

set -euo pipefail

IMAGE="${1:?usage: smoke-image.sh IMAGE}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT}"

log() { printf '[smoke] %s\n' "$*"; }
die() { printf '[smoke] FAIL: %s\n' "$*" >&2; exit 1; }

# Containers started by boot(), removed on exit even if a check fails or the
# docker CLI was killed by timeout (which leaves the container running).
CONTAINERS=()
cleanup() {
    local c
    for c in ${CONTAINERS[@]+"${CONTAINERS[@]}"}; do
        docker rm -f "${c}" >/dev/null 2>&1 || true
    done
}
trap cleanup EXIT

pin() { sed -nE "s/^ARG $1=//p" docker/Dockerfile; }

# Run one binary from the image, no network, entrypoint replaced (s6 never
# starts). Prints its combined output.
run_bin() {  # usage: run_bin PATH [ARGS...]
    local bin="$1"
    shift
    docker run --rm --network none --entrypoint "${bin}" "${IMAGE}" "$@" 2>&1
}

# --- Binaries and pins ---------------------------------------------------------

want_ts="$(pin TAILSCALE_VERSION)"
want_nd="$(pin NEXTDNS_VERSION)"
[[ -n "${want_ts}" && -n "${want_nd}" ]] \
    || die "could not read TAILSCALE_VERSION / NEXTDNS_VERSION from docker/Dockerfile"

# Both print the version alone on their first line; a build-suffixed form
# (1.106.4-xyz) is accepted, a different version is not.
for cmd in "tailscale version" "tailscaled --version"; do
    read -r bin arg <<<"${cmd}"
    out="$(run_bin "/usr/local/bin/${bin}" "${arg}")" || die "${cmd} failed: ${out}"
    first="${out%%$'\n'*}"
    [[ "${first}" == "${want_ts}" || "${first}" == "${want_ts}"-* ]] \
        || die "${cmd} reports '${first}', docker/Dockerfile pins ${want_ts}"
    log "ok  ${cmd}: ${first}"
done

out="$(run_bin /usr/local/bin/nextdns version)" || die "nextdns version failed: ${out}"
[[ "${out}" == "nextdns version ${want_nd}" ]] \
    || die "nextdns version reports '${out}', docker/Dockerfile pins ${want_nd}"
log "ok  nextdns version: ${want_nd}"

for bin in iptables ip6tables; do
    out="$(run_bin "/usr/sbin/${bin}" -V)" || die "${bin} -V failed: ${out}"
    [[ "${out,,}" == *legacy* ]] || die "${bin} is not the legacy backend: ${out}"
    log "ok  ${bin}: ${out}"
done

# --- Boots that must fail closed -----------------------------------------------
# The full image with s6 as PID 1. Each boot must stop on its own well inside
# the limit (worst case: 30s socket wait + s6 shutdown); a timeout means
# bring-up hung, which is the failure S6_BEHAVIOUR_IF_STAGE2_FAILS exists to
# prevent. The exit status itself is not asserted, only that it stopped and why.

BOOT_LOG=""
boot() {  # usage: boot NAME [docker run options...]
    local name="tailwag-smoke-$$-$1" rc=0
    shift
    CONTAINERS+=("${name}")
    BOOT_LOG="$(timeout 150 docker run --name "${name}" --network none \
        -e TS_AUTHKEY=tskey-auth-smoke-test-not-a-key "$@" "${IMAGE}" 2>&1)" || rc=$?
    if (( rc == 124 )); then
        tail -n 40 <<<"${BOOT_LOG}" >&2
        die "${name}: still running after 150s; bring-up should have failed and stopped the container"
    fi
    log "${name}: stopped by itself (exit ${rc})"
}
saw()     { [[ "${BOOT_LOG}" == *"$1"* ]] || { tail -n 40 <<<"${BOOT_LOG}" >&2; die "expected in the boot log: $1"; }; }
not_saw() { [[ "${BOOT_LOG}" != *"$1"* ]] || { tail -n 40 <<<"${BOOT_LOG}" >&2; die "not expected in the boot log: $1"; }; }

boot bad-profile -e 'NEXTDNS_PROFILE=bad!id'
saw "Invalid NEXTDNS_PROFILE"
not_saw "tailscaled: kernel TUN mode"
not_saw "Starting NextDNS relay"
log "ok  invalid profile stops the container in init-config"

boot no-tun -e NEXTDNS_PROFILE=abc123
saw "FATAL: /dev/net/tun not found"
saw "tailscaled socket not found after 30s"
not_saw "Starting NextDNS relay"
log "ok  no /dev/net/tun: fails closed, nextdns never starts"

if [[ -c /dev/net/tun ]]; then
    boot no-cap -e NEXTDNS_PROFILE=abc123 --device /dev/net/tun --cap-drop NET_ADMIN
    saw "FATAL: CAP_NET_ADMIN is not in the effective capability set"
    not_saw "Starting NextDNS relay"
    log "ok  TUN without CAP_NET_ADMIN: fails closed, nextdns never starts"
else
    log "skip TUN without CAP_NET_ADMIN: this host has no /dev/net/tun"
fi

log "image ${IMAGE} passed (tailscale ${want_ts}, nextdns ${want_nd})"
