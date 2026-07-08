#!/usr/bin/env bash
# Bring up the Timor-Leste X-Road sandbox (Central Server, Test CA, four
# Security Servers, mock providers). Test/dev only. Idempotent: safe to re-run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"   # tools/scripts -> example root
COMPOSE_FILE="${SANDBOX_DIR}/docker-compose.yml"

CS_URL="https://localhost:4000"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-600}"   # seconds to wait for the Central Server UI
# Warning: X-Road central/security server images are memory-heavy, especially on
# Apple Silicon where amd64 images need translation. Colima must use vz +
# Rosetta; otherwise CPU/RAM pressure makes services get OOM-killed and show up
# as "unhealthy".
COLIMA_MIN_MEMORY_GIB="${COLIMA_MIN_MEMORY_GIB:-18}"
# Memory, not CPU, is the binding constraint here. The compose limits are per-cgroup CAPS, not
# reservations: each Security Server settles at ~2.7G and peaks past 3G while booting under
# emulation, so a cap below 3584M makes the kernel SIGKILL proxy-ui-api in a loop and the admin
# API drops connections mid-provisioning ("RemoteDisconnected"). Four simultaneous boot peaks
# plus the CS (~16G) exceed a 16G VM, hence the 18G minimum below.
# CPU is nearly idle during provisioning; a small floor only guards against a 1-2 vCPU VM.
COLIMA_MIN_CPUS="${COLIMA_MIN_CPUS:-4}"

log()  { printf '\033[1;34m[install]\033[0m %s\n' "$*"; }
fail() { printf '\033[1;31m[install] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

require() { command -v "$1" >/dev/null 2>&1 || fail "missing dependency: $1"; }

ensure_colima_resources() {
  local resize="colima stop && colima start --vm-type vz --vz-rosetta --memory ${COLIMA_MIN_MEMORY_GIB} --cpu ${COLIMA_MIN_CPUS}"

  # Read the persisted VM config instead of parsing `colima status` output, whose
  # format/stream varies by version and TTY and caused false negatives here.
  if ! grep -q '^vmType: vz' "${HOME}/.colima/default/colima.yaml" 2>/dev/null; then
    fail "Colima is not using Apple's native Virtualization.framework (vmType != vz). Recreate it with: ${resize}"
  fi

  if ! grep -q '^rosetta: true' "${HOME}/.colima/default/colima.yaml" 2>/dev/null; then
    fail "Colima Rosetta is disabled. Enable it with: ${resize}"
  fi

  colima_memory_gib="$(colima list 2>/dev/null | awk '$1 == "default" {gsub(/GiB/, "", $5); print int($5)}')"
  if [ -n "$colima_memory_gib" ] && [ "$colima_memory_gib" -lt "$COLIMA_MIN_MEMORY_GIB" ]; then
    fail "Colima has ${colima_memory_gib}GiB RAM; X-Road needs at least ${COLIMA_MIN_MEMORY_GIB}GiB. Resize it with: ${resize}"
  fi

  colima_cpus="$(colima list 2>/dev/null | awk '$1 == "default" {print $4}')"
  if [ -n "$colima_cpus" ] && [ "$colima_cpus" -lt "$COLIMA_MIN_CPUS" ]; then
    fail "Colima has ${colima_cpus} vCPUs; the five amd64 JVMs need at least ${COLIMA_MIN_CPUS} or TLS/OCSP handshakes time out. Resize it with: ${resize}"
  fi
}

ensure_docker_daemon() {
  if docker info >/dev/null 2>&1; then
    if [ "$(uname -s)" = "Darwin" ] && command -v colima >/dev/null 2>&1; then
      case "${DOCKER_HOST:-$(docker context show 2>/dev/null || true)}" in
        *colima*) ensure_colima_resources ;;
      esac
    fi
    return
  fi

  if [ "$(uname -s)" = "Darwin" ] && command -v colima >/dev/null 2>&1; then
    log "Docker daemon not reachable; trying Colima"
    if ! colima status >/dev/null 2>&1; then
      colima start --vm-type vz --vz-rosetta --memory "$COLIMA_MIN_MEMORY_GIB" --cpu 4
    fi
    ensure_colima_resources
    export DOCKER_HOST="unix://${HOME}/.colima/default/docker.sock"
    docker info >/dev/null 2>&1 && return
  fi

  if [ "$(uname -s)" = "Linux" ]; then
    fail "Docker daemon is not running. Start it with: sudo systemctl start docker"
  fi

  fail "Docker daemon is not running. Start Docker Desktop or Colima, then retry"
}

log "Checking prerequisites"
require docker
docker compose version >/dev/null 2>&1 || fail "Docker Compose v2 not available (need 'docker compose')"
ensure_docker_daemon
require python3
python3 -c "import venv" >/dev/null 2>&1 || fail "python3-venv module is not installed"

log "Setting up Python virtual environment and installing xrdsst"
if [ ! -d "${SANDBOX_DIR}/.venv" ]; then
  python3 -m venv "${SANDBOX_DIR}/.venv"
fi
_PIP="${SANDBOX_DIR}/.venv/bin/pip"
"$_PIP" install --upgrade pip

# Pre-install build-time deps needed by xrdsst's setup.py and its sub-dependencies.
"$_PIP" install cement setuptools requests

# Install xrdsst itself without dependency resolution.
# xrdsst 4.0.0 pins jq~=1.1.1 which fails to compile on Python 3.12+
# (uses longintrepr.h, removed in CPython 3.12). We bypass the broken pin
# and supply a compatible jq manually below.
"$_PIP" install --no-build-isolation --no-deps \
  --extra-index-url https://artifactory.niis.org/artifactory/xroad-extensions-release-pypi/ \
  xrdsst --trusted-host artifactory.niis.org

# Install xrdsst runtime dependencies, replacing jq~=1.1.1 with jq>=1.7.0
# (the first version that supports Python 3.12+).
# cement==3.0.4 (pinned by xrdsst) also uses the removed 'imp' module on Python 3.12+;
# we keep cement 3.0.14 (installed above) which has a compatible API and no imp usage.
"$_PIP" install --no-build-isolation \
  pyyaml "networkx~=2.5" "tabulate~=0.8.7" \
  "confuse~=1.3.0" "certifi>=14.05.14" "six>=1.10" \
  "python-dateutil~=2.8.1" \
  "gitpython~=3.1.11" "docker~=4.1.0" "yq~=2.11.1" \
  "jq>=1.7.0" "urllib3<2"

_SITE_PACKAGES="$("${SANDBOX_DIR}/.venv/bin/python" -c 'import site; print(site.getsitepackages()[0])')"
mkdir -p "${_SITE_PACKAGES}/config"
ln -sf "${SANDBOX_DIR}/xroad/config/xrdsst-config.yaml" "${_SITE_PACKAGES}/config/xrdsst.yml"
"${SANDBOX_DIR}/.venv/bin/python" - <<'PY'
from pathlib import Path
import site

profile = Path(site.getsitepackages()[0]) / "xrdsst/core/profile/fi_auth_certificate_profile.py"
text = profile.read_text()
old = '"CN": profile_data.security_server_dns\n'
new = '"CN": profile_data.security_server_dns,\n            "subjectAltName": profile_data.security_server_dns\n'
if old in text and "subjectAltName" not in text:
    profile.write_text(text.replace(old, new))

profile = Path(site.getsitepackages()[0]) / "xrdsst/core/profile/fi_sign_certificate_profile.py"
text = profile.read_text()
old = '"CN": profile_data.member_code\n'
new = '"CN": profile_data.member_code,\n            "subjectAltName": profile_data.security_server_dns\n'
if old in text and "subjectAltName" not in text:
    profile.write_text(text.replace(old, new))
PY

# Images are pinned (tag or digest), so a re-pull never changes anything; skip the registry
# round-trips when everything is already local. FORCE_PULL=1 overrides after a tag bump.
have_all_images() {
  local img
  while read -r img; do
    [ -z "$img" ] && continue
    docker image inspect "$img" >/dev/null 2>&1 || return 1
  done < <(docker compose -f "${COMPOSE_FILE}" config --images)
}

if [ -n "${FORCE_PULL:-}" ] || ! have_all_images; then
  log "Pulling images (test/dev only)"
  docker compose -f "${COMPOSE_FILE}" pull
else
  log "All pinned images already present locally (FORCE_PULL=1 to re-pull)"
fi

log "Starting all services (Docker Compose will natively wait for healthchecks)"
# --build so locally-built images (the One-Stop-Shop portal) pick up code changes on every run;
# without it, `up -d` reuses a stale portal image and new services/UI never appear.
docker compose -f "${COMPOSE_FILE}" up -d --build

log "Ecosystem is up:"
docker compose -f "${COMPOSE_FILE}" ps

# Best-effort: fetch the global-configuration anchor if the Central Server is already
# initialized and a CS_API_KEY is provided. Otherwise this prints how to obtain it.
log "Attempting to generate the configuration anchor"
"${SCRIPT_DIR}/generate-anchor.sh" || true

cat <<EOF

Access (login xrd / secret):
  Central Server   ${CS_URL}
  ss-mj  (Justica) https://localhost:1000
  ss-serve (SERVE)  https://localhost:2000
  ss-mtc (DNTT)    https://localhost:3000
  ss-oss (OSS)     https://localhost:5000
  Test CA          http://localhost:8888/testca/
  eID (OIDC mock)  http://localhost:9080/default/.well-known/openid-configuration
  e-KYC mock       http://localhost:9081/verify
  One-Stop-Shop    http://localhost:8000     <- citizen portal

Next: preferred full bootstrap from the example root:
  cd ${SANDBOX_DIR}
  ./init.sh

Manual bootstrap, if debugging one phase at a time:
  cd ${SANDBOX_DIR}
  source .venv/bin/activate
  tools/scripts/provision-cs.sh
  tools/scripts/generate-anchor.sh
  tools/scripts/generate-ss-api-keys.sh
  set -a; source .env; set +a
  xrdsst -c xroad/config/xrdsst-config.yaml init
  xrdsst -c xroad/config/xrdsst-config.yaml token login
  xrdsst -c xroad/config/xrdsst-config.yaml timestamp init
  xrdsst -c xroad/config/xrdsst-config.yaml client add
  xrdsst -c xroad/config/xrdsst-config.yaml token init-keys
  tools/scripts/provision-ss.sh
  tools/scripts/provision-mgmt.sh

Tear down with: ${SCRIPT_DIR}/down.sh
EOF
