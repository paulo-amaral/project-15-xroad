#!/usr/bin/env bash
# Ensure Security Server management API keys exist and persist them to
# sandboxes/timor-leste/.env. Uses the supported UI session flow (POST /login, then
# POST /api/v1/api-keys) against each server's published admin port. Idempotent: a key
# from a previous run that still authenticates is kept, so re-runs do not leak keys.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_TAG=ss-keys
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib.sh"   # ss_topology / api_key_valid / create_api_key_via_session / env_set

[ -f "${ENV_FILE}" ] || cp "${SANDBOX_DIR}/../../.env.example" "${ENV_FILE}"
set -a
# shellcheck disable=SC1090
. "${ENV_FILE}"
set +a

log() { printf '\033[1;34m[ss-keys]\033[0m %s\n' "$*"; }

ensure_key() {
  local port=$1 var=$2 name=$3 base="https://127.0.0.1:$1" key i tries="${KEY_TRIES:-8}"
  if api_key_valid "$base" "${!var:-}" /tokens/0; then
    log "${name}: existing ${var} still valid — keeping it"
    return 0
  fi
  log "creating API key for ${name}"
  # The admin API (proxy-ui-api) intermittently drops the connection ("Empty reply from
  # server") under the emulated runtime. Creating a key is safe to retry (a lost response
  # at worst leaves an unused key in this dev sandbox), so retry before failing.
  for i in $(seq 1 "$tries"); do
    key="$(create_api_key_via_session "$base" "$SS_API_ROLES")"
    [ -n "$key" ] && { env_set "$var" "$key"; export "$var=$key"; return 0; }
    pwarn "${name}: admin API dropped the connection (attempt $i/$tries)"
    sleep 8
  done
  pfail "${name}: no API key after ${tries} attempts"
  return 1
}

rc=0
while read -r port var name _client; do
  ensure_key "$port" "$var" "$name" || rc=1
done < <(ss_topology)

[ "$rc" -eq 0 ] || { log "some API keys could not be created"; exit 1; }
log "API keys ready in ${ENV_FILE}"
