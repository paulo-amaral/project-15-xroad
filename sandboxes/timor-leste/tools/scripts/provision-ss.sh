#!/usr/bin/env bash
# Sign + import each Security Server's authentication and signing certificates with the Test CA,
# then register the auth cert WITH the routable hostname address (which also avoids the 127.0.0.1
# loopback problem — the address is set at registration, not by a separate addressChange).
#
# xrdsst generates the keys and CSRs; this completes the cert dance that xrdsst's static-file
# config cannot do in a clean run (fresh keys never match the pre-signed files). Idempotent: a key
# that already has a certificate is skipped. Requires SS_*_API_KEY in the env. Test/dev only.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_TAG=ss-certs
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib.sh"   # ss_topology / req_code / pfail / prov_summary
if [ -f "${ENV_FILE}" ]; then set -a; . "${ENV_FILE}"; set +a; fi

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
CA_SIGN="${CA_SIGN:-http://localhost:8888/testca/sign}"
log(){ printf '\033[1;34m[ss-certs]\033[0m %s\n' "$*"; }

# Print "<key_id> <csr_id>" for the first key of a usage that has a CSR and no certificate yet.
pending(){ python3 -c "
import sys,json
raw=sys.stdin.read()
d=json.loads(raw) if raw.strip() else {}
for k in d.get('keys',[]):
    if k.get('usage')=='$1' and not k.get('certificates') and k.get('certificate_signing_requests'):
        print(k['id'], k['certificate_signing_requests'][0]['id']); break"; }
# Print the hash of an AUTHENTICATION cert that is not yet REGISTERED.
auth_hash(){ python3 -c "
import sys,json
raw=sys.stdin.read()
d=json.loads(raw) if raw.strip() else {}
print(next((c['certificate_details']['hash'] for k in d.get('keys',[]) if k.get('usage')=='AUTHENTICATION'
            for c in k.get('certificates',[]) if c.get('status')!='REGISTERED'), ''))"; }
# Read /tokens/0, retrying while the admin API drops connections (empty reply). An empty read must
# never be mistaken for "certificate already present", which would skip the cert dance for this
# server — callers check tok's exit code and record a failure instead of guessing.
tok(){ local i out; for i in 1 2 3 4 5 6; do out="$(curl -sk -m20 -H "$H" "$B/tokens/0" 2>/dev/null)"; [ -n "$out" ] && { printf '%s' "$out"; return 0; }; sleep 5; done; return 1; }

while read -r p kn host _client; do
  key="${!kn:-}"
  H="Authorization: X-Road-ApiKey token=$key"; B="https://127.0.0.1:$p/api/v1"
  log "$host: signing auth + sign certificates"
  for usage in AUTHENTICATION SIGNING; do
    [ "$usage" = AUTHENTICATION ] && t=auth || t=sign
    if ! toks="$(tok)"; then pfail "$host $usage: /tokens/0 unreachable, skipping"; continue; fi
    # shellcheck disable=SC2046
    set -- $(printf '%s' "$toks" | pending "$usage")
    kid="${1:-}"; cid="${2:-}"
    [ -z "$kid" ] && { echo "  $usage: certificate present, skip"; continue; }
    curl -sk -m20 --retry 3 --retry-delay 2 -H "$H" "$B/keys/$kid/csrs/$cid?csr_format=DER" -o "$TMP/$host-$t.csr"
    curl -fsS -m20 --retry 3 --retry-delay 2 --retry-all-errors -F "certreq=@$TMP/$host-$t.csr" -F "type=$t" "$CA_SIGN" -o "$TMP/$host-$t.crt" \
      || { pfail "$host $usage: Test CA signing failed"; continue; }
    ic="$(REQ_TRIES=5 REQ_BACKOFF=5 req_code "$host $usage cert import" POST "$B/token-certificates" \
      -H "$H" -H 'Content-Type: application/octet-stream' --data-binary @"$TMP/$host-$t.crt")" || :
    echo "  $usage import -> $ic"
  done
  # Activate the signing cert before registering the auth cert: the registration request is signed
  # by the member's signing key, and the Central Server rejects it until that cert is active. Needs a
  # good OCSP response, so retry while the Test CA + responder propagate into this server's global conf.
  if toks="$(tok)"; then
    shash="$(printf '%s' "$toks" | python3 -c '
import sys,json
raw=sys.stdin.read()
d=json.loads(raw) if raw.strip() else {}
print(next((c["certificate_details"]["hash"] for k in d.get("keys",[]) if k.get("usage")=="SIGNING"
            for c in k.get("certificates",[]) if not c.get("active")), ""))')"
  else
    pfail "$host: /tokens/0 unreachable before sign-cert activation"; shash=""
  fi
  if [ -n "$shash" ]; then
    sc="$(REQ_TRIES=18 REQ_BACKOFF=5 REQ_TIMEOUT=12 req_code "$host sign cert activate" PUT "$B/token-certificates/$shash/activate" -H "$H")" || :
    echo "  sign cert activate -> $sc"
  fi
  if toks="$(tok)"; then
    hash="$(printf '%s' "$toks" | auth_hash)"
  else
    pfail "$host: /tokens/0 unreachable before auth-cert registration"; hash=""
  fi
  if [ -n "$hash" ]; then
    rc="$(REQ_TRIES=8 REQ_BACKOFF=5 req_code "$host auth cert register" PUT "$B/token-certificates/$hash/register" \
      -H "$H" -H 'Content-Type: application/json' -d "{\"address\":\"$host\"}")" || :
    echo "  register auth cert (address=$host) -> $rc"
  else
    echo "  auth cert already registered"
  fi
done < <(ss_topology)

log "done. Approve the auth-cert requests at the Central Server, then register the subsystems."
prov_summary || exit 1
