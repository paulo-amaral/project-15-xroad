#!/usr/bin/env bash
# Complete the X-Road bootstrap that neither provision-cs.sh nor xrdsst covers: the management
# services Security Server, the routable addresses, the subsystem registrations + approvals, and
# the service ACLs. Idempotent — safe to re-run. Requires CS_API_KEY and SS_*_API_KEY in the env,
# the anchor downloaded, and xrdsst to have initialised the Security Servers (keys + auth certs).
# Full rationale: docs/PROVISIONING-RUNBOOK.md. Test/dev only.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_TAG=mgmt
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib.sh"   # topology / req_code / wait_until / ensure_cs_api_key / report_status
if [ -f "${ENV_FILE}" ]; then set -a; . "${ENV_FILE}"; set +a; fi

CS="$CS_URL"
MGMT_SS=ss-mtc            # operator (MTC / TIC Timor) hosts GOV/01/MANAGEMENT
MGMT_PORT=3000
TMP="$(mktemp -d)"
log(){ printf '\033[1;34m[mgmt]\033[0m %s\n' "$*"; }
# Clean up the temp dir and always show the real end state, even if the script aborts partway.
trap 'rm -rf "$TMP"; report_status' EXIT

for var in SS_MTC_API_KEY SS_MJ_API_KEY SS_SERVE_API_KEY SS_OSS_API_KEY; do
  [ -n "${!var:-}" ] || { echo "[mgmt] missing ${var}; run tools/scripts/generate-ss-api-keys.sh and keep CS_API_KEY in .env" >&2; exit 2; }
done

cs(){  curl -sk -m 20 -H "Authorization: X-Road-ApiKey token=${CS_API_KEY}" "$@"; }
ss(){ local p=$1; shift; curl -sk -m 30 -H "Authorization: X-Road-ApiKey token=$1" "https://127.0.0.1:${p}/api/v1$2" "${@:3}"; }
code(){ curl -sk -m 30 -o /dev/null -w '%{http_code}' "$@"; }

# ── propagation probes: poll the real condition instead of sleeping a fixed time ──
ss_globalconf_ok(){ # PORT KEYVAR — this server downloaded the global configuration successfully
  [ "$(curl -sk -m10 -H "Authorization: X-Road-ApiKey token=${!2}" \
       "https://127.0.0.1:$1/api/v1/diagnostics/globalconf" 2>/dev/null | json_field status_class)" = "OK" ]
}
all_ss_globalconf_ok(){
  local p kn _h _c
  while read -r p kn _h _c; do ss_globalconf_ok "$p" "$kn" || return 1; done < <(ss_topology)
}
subsystem_registered(){ # PORT KEYVAR CLIENT
  [ "$(curl -sk -m10 -H "Authorization: X-Road-ApiKey token=${!2}" \
       "https://127.0.0.1:$1/api/v1/clients/$3" 2>/dev/null | json_field status)" = "REGISTERED" ]
}
all_subsystems_registered(){
  local p kn _h cid
  while read -r p kn _h cid; do subsystem_registered "$p" "$kn" "$cid" || return 1; done < <(ss_topology)
}

ensure_cs_api_key

approve_waiting(){
  for id in $(cs "${CS}/api/v1/management-requests?status=WAITING" | python3 -c "import sys,json;[print(r['id']) for r in (lambda r: json.loads(r) if r.strip() else {})(sys.stdin.read()).get('items',[])]" 2>/dev/null); do
    cs -o /dev/null -w "  approve #$id -> %{http_code}\n" -X POST "${CS}/api/v1/management-requests/${id}/approval"
  done
}

ensure_rest_service(){
  local port=$1 key=$2 client=$3 code=$4 url=$5
  if ss "$port" "$key" "/clients/${client}/service-descriptions" | grep -q "\"${code}\""; then
    echo "  ${code} service -> exists"
    return
  fi
  local sd
  sd=$(ss "$port" "$key" "/clients/${client}/service-descriptions" -H "Content-Type: application/json" -X POST \
    -d "{\"url\":\"${url}\",\"type\":\"REST\",\"rest_service_code\":\"${code}\",\"ignore_warnings\":true}" |
    python3 -c "import sys,json;print((lambda r: json.loads(r) if r.strip() else {})(sys.stdin.read()).get('id',''))" 2>/dev/null)
  [ -n "$sd" ] && ss "$port" "$key" "/service-descriptions/${sd}/enable" -o /dev/null -w "  ${code} enable -> %{http_code}\n" -X PUT
}

grant_access(){ # PORT KEYVAR CLIENT SERVICE_CODE — grant OSS/PORTAL access, retried + recorded
  local c
  c="$(REQ_TRIES=5 REQ_BACKOFF=6 req_code "grant $4 to OSS/PORTAL" POST \
       "https://127.0.0.1:$1/api/v1/clients/$3/service-clients/TL-TEST:GOV:OSS:PORTAL/access-rights" \
       -H "Authorization: X-Road-ApiKey token=${!2}" -H 'Content-Type: application/json' \
       -d "{\"items\":[{\"service_code\":\"$4\"}]}")" || :
  echo "  $4 -> $c"
}

# ── 1. approve the auth-cert registration requests xrdsst submitted ───────────
log "approving pending auth-cert / client registration requests"
approve_waiting

# ── 2. management services Security Server on ss-mtc ──────────────────────────
log "pre-registering the management provider on ${MGMT_SS}"
cs -o /dev/null -w "  service_provider -> %{http_code}\n" -H "Content-Type: application/json" -X PATCH \
  "${CS}/api/v1/management-services-configuration" -d '{"service_provider_id":"TL-TEST:GOV:01:MANAGEMENT"}'
cs -o /dev/null -w "  register-provider -> %{http_code}\n" -H "Content-Type: application/json" -X POST \
  "${CS}/api/v1/management-services-configuration/register-provider" -d "{\"security_server_id\":\"TL-TEST:GOV:MTC:${MGMT_SS}\"}"

# add the GOV/01/MANAGEMENT client on ss-mtc (idempotent)
ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/clients" -o /dev/null -w "  add mgmt client -> %{http_code}\n" -H "Content-Type: application/json" -X POST \
  -d '{"client":{"member_class":"GOV","member_code":"01","subsystem_code":"MANAGEMENT","connection_type":"HTTPS_NO_AUTH"},"ignore_warnings":true}'

# GOV/01 signing certificate on ss-mtc (cross-member hosting needs it)
if ! ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/tokens/0" | grep -q 'TL-TEST:GOV:01'; then
  log "issuing a GOV/01 signing certificate on ${MGMT_SS}"
  RESP=$(ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/tokens/0/keys-with-csrs" -H "Content-Type: application/json" -X POST -d '{
    "key_label":"ss-mtc-mgmt01-sign",
    "csr_generate_request":{"key_usage_type":"SIGNING","ca_name":"Test CA","csr_format":"DER","member_id":"TL-TEST:GOV:01",
      "subject_field_values":{"serialNumber":"TL-TEST/ss-mtc/GOV","CN":"01","C":"FI","O":"Government of Timor-Leste","subjectAltName":"ss-mtc"}}}')
  KID=$(echo "$RESP" | python3 -c "import sys,json;d=(lambda r: json.loads(r) if r.strip() else {})(sys.stdin.read());k=d.get('key',d);print(k.get('id',''))")
  CID=$(echo "$RESP" | python3 -c "import sys,json;d=(lambda r: json.loads(r) if r.strip() else {})(sys.stdin.read());k=d.get('key',d);print((k.get('certificate_signing_requests') or [{}])[0].get('id',''))")
  ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/keys/${KID}/csrs/${CID}?csr_format=DER" -o "$TMP/mgmt01.csr"
  curl -fsS -F "certreq=@$TMP/mgmt01.csr" -F "type=sign" "http://localhost:8888/testca/sign" -o "$TMP/mgmt01.crt"   # type=sign, not auto
  ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/token-certificates" -o /dev/null -w "  import sign cert -> %{http_code}\n" \
    -H "Content-Type: application/octet-stream" --data-binary @"$TMP/mgmt01.crt" -X POST
fi

# publish the management WSDL + point the services at the CS + enable + grant access
if ! ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/clients/TL-TEST:GOV:01:MANAGEMENT/service-descriptions" | grep -q managementservices.wsdl; then
  log "publishing the management services (WSDL) on ${MGMT_SS}"
  SD=$(ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/clients/TL-TEST:GOV:01:MANAGEMENT/service-descriptions" -H "Content-Type: application/json" -X POST \
        -d '{"url":"http://cs/managementservices.wsdl","type":"WSDL","ignore_warnings":true}' | python3 -c "import sys,json;print((lambda r: json.loads(r) if r.strip() else {})(sys.stdin.read()).get('id',''))" 2>/dev/null)
  ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/services/TL-TEST:GOV:01:MANAGEMENT:clientReg" -o /dev/null -w "  set service url -> %{http_code}\n" -H "Content-Type: application/json" -X PATCH \
    -d '{"url":"https://cs:4002/managementservice/manage/","url_all":true,"timeout":60,"timeout_all":true,"ssl_auth":false,"ssl_auth_all":true}'
  [ -n "$SD" ] && ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/service-descriptions/${SD}/enable" -o /dev/null -w "  enable WSDL -> %{http_code}\n" -X PUT
  ss "$MGMT_PORT" "$SS_MTC_API_KEY" "/clients/TL-TEST:GOV:01:MANAGEMENT/service-clients/TL-TEST:security-server-owners/access-rights" -o /dev/null -w "  grant mgmt ACL -> %{http_code}\n" \
    -H "Content-Type: application/json" -X POST -d '{"items":[{"service_code":"clientReg"},{"service_code":"clientDeletion"},{"service_code":"authCertDeletion"},{"service_code":"ownerChange"},{"service_code":"clientRename"},{"service_code":"addressChange"},{"service_code":"clientEnable"},{"service_code":"clientDisable"},{"service_code":"maintenanceModeEnable"},{"service_code":"maintenanceModeDisable"}]}'
fi
approve_waiting
log "waiting until every Security Server has a healthy global-conf download (was: fixed sleep 60)"
wait_until "global configuration downloaded on every Security Server" 300 10 all_ss_globalconf_ok || :

# ── 3. routable addresses (127.0.0.1 loops back to itself in containers) ───────
# No fixed propagation sleep afterwards: the registration loop below and activate-certs.sh
# both poll their own preconditions, which is what the address change actually feeds.
log "setting each Security Server's address to its hostname"
while read -r p kn addr _cid; do
  c="$(REQ_TRIES=5 REQ_BACKOFF=5 req_code "server-address ${addr}" PUT "https://127.0.0.1:${p}/api/v1/system/server-address" \
       -H "Authorization: X-Road-ApiKey token=${!kn}" -H "Content-Type: application/json" -d "{\"address\":\"${addr}\"}")" || :
  echo "  ${addr} -> $c"
done < <(ss_topology)

# Client registration is sent through the Security Server management path, so each SS needs its
# authentication certificate active before /clients/{id}/register can succeed.
log "activating registered certificates before subsystem registration"
"${SCRIPT_DIR}/activate-certs.sh" || pfail "certificate activation incomplete (see [ss-activate] output above)"

# ── 4. register the provider/consumer subsystems + approve ────────────────────
log "registering subsystems (retry until the global conf carries the management provider)"
while read -r p kn _host cid; do
  key="${!kn}"
  ok=""
  for i in $(seq 1 12); do
    c=$(code -H "Authorization: X-Road-ApiKey token=${key}" -X PUT "https://127.0.0.1:${p}/api/v1/clients/${cid}/register" || echo 000)
    case "$c" in
      204|409) echo "  ${cid} -> registered/already registered ($c)"; ok=1; break ;;
      *) echo "  ${cid} -> HTTP ${c} (attempt $i/12, approving + waiting for global-conf propagation)"; approve_waiting; sleep 15 ;;
    esac
  done
  [ -n "$ok" ] || pfail "subsystem ${cid} NOT registered (last HTTP ${c}) — check its AUTH cert is active and the management provider is in the global conf"
done < <(ss_topology)
approve_waiting
log "waiting until every subsystem reads back as REGISTERED (was: fixed sleep 60)"
wait_until "all subsystems REGISTERED" 420 10 all_subsystems_registered || :

# ── 5. service access rights for the One-Stop-Shop consumer ───────────────────
log "publishing mock provider APIs"
ensure_rest_service 1000 "$SS_MJ_API_KEY"    "TL-TEST:GOV:MJ:JUSTICE"     "birth-certificate" "http://mj-mock:8080"
ensure_rest_service 3000 "$SS_MTC_API_KEY"   "TL-TEST:GOV:MTC:DNTT"       "driver-license"    "http://dntt-mock:8080"
ensure_rest_service 2000 "$SS_SERVE_API_KEY" "TL-TEST:GOV:SERVE:REGISTRY" "eKYB"              "http://serve-mock:8080"

log "granting OSS/PORTAL access to the published services"
grant_access 1000 SS_MJ_API_KEY    "TL-TEST:GOV:MJ:JUSTICE"     birth-certificate
grant_access 3000 SS_MTC_API_KEY   "TL-TEST:GOV:MTC:DNTT"       driver-license
grant_access 2000 SS_SERVE_API_KEY "TL-TEST:GOV:SERVE:REGISTRY" eKYB

if prov_summary; then
  log "done. Verify with: python3 tools/showcase.py"
else
  log "provisioning finished WITH FAILURES (see the list above and the state table below)"
  exit 1
fi
