#!/usr/bin/env bash
# Show the real state of every Security Server: each certificate (on/OFF + OCSP) and whether
# the member's subsystem reached REGISTERED. Read-only, safe to run anytime. Test/dev only.
#   tools/scripts/status.sh
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SANDBOX_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
[ -f "${SANDBOX_DIR}/.env" ] && { set -a; . "${SANDBOX_DIR}/.env"; set +a; }
LOG_TAG=status
# shellcheck disable=SC1091
. "${SCRIPT_DIR}/lib.sh"
report_status
