#!/usr/bin/env bash
# Shared topology, HTTP helpers, failure tracking and a read-only state report for the
# provisioning scripts. Source it AFTER the SS_*_API_KEY / CS_API_KEY environment is loaded.
# Bash only (uses arrays + indirect expansion). Test/dev only.
#
# Why this exists: the provisioning steps talk to the admin APIs with
# `curl ... -w '%{http_code}'`, which returns exit 0 even on HTTP 4xx/5xx, so `set -e`
# never fires and a failed step is skipped silently. These helpers make failures both
# tolerated (retry) and visible (recorded + reported).

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_DIR="${SANDBOX_DIR:-$(cd "${LIB_DIR}/../.." && pwd)}"
ENV_FILE="${ENV_FILE:-${SANDBOX_DIR}/.env}"
CS_URL="${CS_URL:-https://localhost:4000}"

# ── topology: the ONE place that lists the Security Servers ──────────────────
# host port | api-key env var | container hostname | subsystem client id
SS_TOPOLOGY=(
  "1000 SS_MJ_API_KEY    ss-mj    TL-TEST:GOV:MJ:JUSTICE"
  "2000 SS_SERVE_API_KEY ss-serve TL-TEST:GOV:SERVE:REGISTRY"
  "3000 SS_MTC_API_KEY   ss-mtc   TL-TEST:GOV:MTC:DNTT"
  "5000 SS_OSS_API_KEY   ss-oss   TL-TEST:GOV:OSS:PORTAL"
)
# Iterate with: while read -r port keyvar host client; do ...; done < <(ss_topology)
ss_topology() { printf '%s\n' "${SS_TOPOLOGY[@]}"; }

CS_API_ROLES='["XROAD_SYSTEM_ADMINISTRATOR","XROAD_SECURITY_OFFICER","XROAD_REGISTRATION_OFFICER","XROAD_MANAGEMENT_SERVICE"]'
SS_API_ROLES='["XROAD_SYSTEM_ADMINISTRATOR","XROAD_SERVICE_ADMINISTRATOR","XROAD_SECURITY_OFFICER","XROAD_REGISTRATION_OFFICER"]'

PROV_FAILURES=()

# pfail MESSAGE — record a failure and print it in red. Never aborts the caller.
pfail() { printf '\033[1;31m[%s] FAIL:\033[0m %s\n' "${LOG_TAG:-prov}" "$*" >&2; PROV_FAILURES+=("$*"); }
pwarn() { printf '\033[1;33m[%s] retry:\033[0m %s\n' "${LOG_TAG:-prov}" "$*" >&2; }

# json_field NAME — print .NAME from the JSON object on stdin, or "" on empty/invalid input.
json_field() { python3 -c 'import json,sys
raw=sys.stdin.read()
try: print((json.loads(raw) if raw.strip() else {}).get(sys.argv[1],"") or "")
except Exception: print("")' "$1"; }

# env_set NAME VALUE — create or update NAME=VALUE in the sandbox .env.
env_set() {
  touch "${ENV_FILE}"
  if grep -q "^$1=" "${ENV_FILE}"; then
    sed -i.bak "s|^$1=.*|$1=$2|" "${ENV_FILE}" && rm -f "${ENV_FILE}.bak"
  else
    printf '%s=%s\n' "$1" "$2" >> "${ENV_FILE}"
  fi
}

# req_code LABEL METHOD URL [curl-args...] — resilient request that RETRIES on an empty
# body / 000 (timeout|connection) / 5xx, and on the transient 4xx that X-Road returns
# while the global configuration propagates. Prints the final HTTP code. Returns 0 on
# 2xx/409 (idempotent success); otherwise records a failure via pfail and returns 1.
# Safe under `set -e` only when used as `if req_code ...; then` or `req_code ... || :`.
req_code() {
  local label=$1 method=$2 url=$3; shift 3
  local tries=${REQ_TRIES:-10} timeout=${REQ_TIMEOUT:-30} backoff=${REQ_BACKOFF:-6}
  local out http body i
  for ((i=1; i<=tries; i++)); do
    out="$(curl -sk -m "$timeout" -w $'\n%{http_code}' -X "$method" "$url" "$@" 2>/dev/null || true)"
    if [[ "$out" == *$'\n'* ]]; then http="${out##*$'\n'}"; body="${out%$'\n'*}"; else http=000; body=""; fi
    case "$http" in
      2*|409) echo "$http"; return 0 ;;
      000)    pwarn "$label: no response (timeout/connection) [$i/$tries]" ;;
      5*)     pwarn "$label: HTTP $http [$i/$tries] ${body:0:200}" ;;
      *)      pwarn "$label: HTTP $http (transient?) [$i/$tries] ${body:0:200}" ;;
    esac
    sleep "$backoff"
  done
  pfail "$label: gave up after $tries tries (last HTTP ${http}) ${body:0:200}"
  echo "${http:-000}"; return 1
}

# wait_until LABEL TIMEOUT INTERVAL CMD [ARGS...] — poll CMD until it succeeds, with a
# progress bar. Replaces fixed sleeps: faster on fast machines, and it does not silently
# under-wait on slow ones. Records a failure and returns 1 on timeout.
wait_until() {
  local label=$1 timeout=$2 interval=$3; shift 3
  local elapsed=0 width=24 filled empty
  until "$@" >/dev/null 2>&1; do
    if [ "$elapsed" -ge "$timeout" ]; then
      printf '\n'; pfail "$label: condition not met after ${timeout}s"; return 1
    fi
    sleep "$interval"; elapsed=$((elapsed + interval))
    filled=$(( elapsed * width / timeout )); [ "$filled" -gt "$width" ] && filled=$width
    empty=$(( width - filled ))
    printf '\r  [%s%s] %ss/%ss %s' \
      "$(printf '%*s' "$filled" '' | tr ' ' '#')" \
      "$(printf '%*s' "$empty" '' | tr ' ' '.')" \
      "$elapsed" "$timeout" "$label"
  done
  printf '\r  [%s] %s (%ss)\n' "$(printf '%*s' "$width" '' | tr ' ' '#')" "$label" "$elapsed"
}

# create_api_key_via_session BASE_URL ROLES_JSON — the admin APIs reject HTTP basic auth on
# /api/v1, so authenticate the way the UI does: GET / for the XSRF-TOKEN cookie, POST /login,
# then create the key on that session. Prints the key, or nothing on failure (retry at the
# call site; a lost response at worst leaves an unused key in this dev sandbox).
create_api_key_via_session() {
  local base=$1 roles=$2 user="${XROAD_ADMIN_USER:-xrd}" pass="${XROAD_ADMIN_PASSWORD:-secret}"
  local jar xsrf
  jar="$(mktemp)"
  curl -ksS -m20 -c "$jar" -o /dev/null "${base}/" 2>/dev/null || true
  xsrf="$(awk '$6=="XSRF-TOKEN"{print $7}' "$jar" | tail -1)"
  curl -ksS -m20 -b "$jar" -c "$jar" -H "X-XSRF-TOKEN: ${xsrf}" -o /dev/null \
    --data-urlencode "username=${user}" --data-urlencode "password=${pass}" "${base}/login" 2>/dev/null || true
  xsrf="$(awk '$6=="XSRF-TOKEN"{print $7}' "$jar" | tail -1)"
  curl -ksS -m20 -b "$jar" -H "X-XSRF-TOKEN: ${xsrf}" -H "Content-Type: application/json" \
    -X POST "${base}/api/v1/api-keys" -d "$roles" 2>/dev/null | json_field key
  rm -f "$jar"
}

# api_key_valid BASE_URL KEY PROBE_PATH — 200 from a cheap authenticated endpoint proves the
# key still works (keys go stale whenever the volumes are wiped).
api_key_valid() {
  [ -n "${2:-}" ] || return 1
  [ "$(curl -sk -m10 -o /dev/null -w '%{http_code}' \
      -H "Authorization: X-Road-ApiKey token=$2" "$1/api/v1$3" 2>/dev/null)" = "200" ]
}

# ensure_cs_api_key — reuse CS_API_KEY from the environment/.env when it still works;
# otherwise create a fresh one (retrying while the UI boots) and persist it to .env.
ensure_cs_api_key() {
  local i tries="${KEY_TRIES:-30}"
  if api_key_valid "$CS_URL" "${CS_API_KEY:-}" /system/version; then
    printf '\033[1;34m[%s]\033[0m reusing the CS_API_KEY from .env (still valid)\n' "${LOG_TAG:-prov}"
    return 0
  fi
  for i in $(seq 1 "$tries"); do
    CS_API_KEY="$(create_api_key_via_session "$CS_URL" "$CS_API_ROLES")"
    [ -n "$CS_API_KEY" ] && break
    pwarn "central server API key: login not ready yet (attempt $i/$tries)"
    sleep 10
  done
  [ -n "${CS_API_KEY:-}" ] || { pfail "could not create CS_API_KEY; check Central Server login"; return 1; }
  export CS_API_KEY
  env_set CS_API_KEY "$CS_API_KEY"
}

# prov_summary — print the recorded failures (if any). Returns 1 when there were failures
# so the caller can exit non-zero AFTER the report has been shown.
prov_summary() {
  if [ "${#PROV_FAILURES[@]}" -eq 0 ]; then
    printf '\033[1;32m[%s]\033[0m all provisioning steps OK\n' "${LOG_TAG:-prov}"
    return 0
  fi
  printf '\033[1;31m[%s] %d step(s) FAILED:\033[0m\n' "${LOG_TAG:-prov}" "${#PROV_FAILURES[@]}" >&2
  local f; for f in "${PROV_FAILURES[@]}"; do printf '   - %s\n' "$f" >&2; done
  return 1
}

# report_status — read back and print the REAL state of every Security Server, so any step
# that failed silently is visible: each SIGN/AUTH certificate (on/OFF + OCSP) and whether the
# member's subsystem reached REGISTERED. Read-only; never aborts.
report_status() {
  printf '\033[1;34m[%s]\033[0m final state (cert on/OFF + ocsp | subsystem registration):\n' "${LOG_TAG:-prov}"
  local port keyvar name client key toks clis certline cliline
  while read -r port keyvar name client; do
    [ -n "${port:-}" ] || continue
    key="${!keyvar:-}"
    local _r
    toks=""; for _r in 1 2 3 4 5; do toks="$(curl -sk -m20 -H "Authorization: X-Road-ApiKey token=$key" "https://127.0.0.1:$port/api/v1/tokens/0" 2>/dev/null || true)"; [ -n "$toks" ] && break; sleep 3; done
    clis=""; for _r in 1 2 3 4 5; do clis="$(curl -sk -m20 -H "Authorization: X-Road-ApiKey token=$key" "https://127.0.0.1:$port/api/v1/clients?internal_search=true" 2>/dev/null || true)"; [ -n "$clis" ] && break; sleep 3; done
    certline="$(printf '%s' "$toks" | python3 -c 'import sys,json
raw=sys.stdin.read(); d=json.loads(raw) if raw.strip() else {}
o=[]
for k in d.get("keys",[]):
    for c in k.get("certificates",[]):
        o.append("%s:%s/%s" % (k.get("usage","?")[:4].lower(), "on" if c.get("active") else "OFF", c.get("ocsp_status","?")))
print(" ".join(o) or "NO-CERTS")' 2>/dev/null || true)"
    cliline="$(printf '%s' "$clis" | CID="$client" python3 -c 'import sys,json,os
raw=sys.stdin.read(); d=json.loads(raw) if raw.strip() else []
cid=os.environ["CID"]
print(next((c.get("status") for c in d if c.get("id")==cid), "MISSING"))' 2>/dev/null || true)"
    printf '  %-9s %-42s %s -> %s\n' "$name" "$certline" "$client" "${cliline:-UNREACHABLE}"
  done < <(ss_topology)
}
