#!/usr/bin/env bash
# Auto-renew check for Nebula Proxy certificates.
# Called by systemd timer daily. If the host certificate expires within 7 days,
# automatically runs the renew script.
set -euo pipefail

CONF_FILE="${1:-/etc/nebula_proxy/proxy_config.env}"
if [[ ! -f "${CONF_FILE}" ]]; then
  echo "[!] Config not found: ${CONF_FILE}"
  exit 1
fi

# Load config
set -a
# shellcheck disable=SC1090
source "${CONF_FILE}"
set +a

NEBULA_DIR="${NEBULA_DIR:-/etc/nebula_proxy}"
PKI_DIR="${PKI_DIR:-${NEBULA_DIR}/pki}"
HOST_CRT="${HOST_CRT:-${PKI_DIR}/host.crt}"
RENEW_THRESHOLD_DAYS="${RENEW_THRESHOLD_DAYS:-7}"

if [[ ! -f "${HOST_CRT}" ]]; then
  echo "[!] Host certificate not found at ${HOST_CRT}"
  exit 2
fi

# nebula-cert 1.9.x cannot read v2 certificates, and a node may carry binaries
# from more than one nebula install. Try each candidate until one parses.
CERT_JSON=""
CERT_BIN=""
for candidate in "${NEBULA_CERT_BIN:-}" /etc/nebula_proxy/nebula-cert /usr/local/bin/nebula-cert /etc/nebula/nebula-cert; do
  [[ -n "${candidate}" && -x "${candidate}" ]] || continue
  if out="$("${candidate}" print -json -path "${HOST_CRT}" 2>/dev/null)" && [[ -n "${out}" ]]; then
    CERT_JSON="${out}"
    CERT_BIN="${candidate}"
    break
  fi
done

if [[ -z "${CERT_JSON}" ]]; then
  echo "[!] Failed to parse ${HOST_CRT} with any known nebula-cert binary"
  exit 3
fi

# nebula-cert output shape varies by version:
#   1.9.x  -> {"details": {"ips": [...]}, ...}        flat object, v1 certs
#   1.10.x -> [{"details": {"networks": [...]}, ...}] list wrapper, v2 certs
# The expiry lives under details; accept a top-level copy as a fallback.
EXPIRY_INFO="$(printf '%s' "${CERT_JSON}" | python3 -c '
import datetime
import json
import sys

raw = json.load(sys.stdin)
if isinstance(raw, list):
    raw = raw[0] if raw else {}

details = raw.get("details")
if not isinstance(details, dict):
    details = raw

def pick(container, key):
    for name in (key, key.lower(), key.upper()):
        value = container.get(name)
        if value is not None:
            return value
    return None

not_after = pick(details, "notAfter") or pick(raw, "notAfter")
if not isinstance(not_after, str) or not not_after.strip():
    print("")
    sys.exit(0)

text = not_after.strip().replace("Z", "+00:00")
try:
    expiry = datetime.datetime.fromisoformat(text)
except ValueError:
    print("")
    sys.exit(0)

if expiry.tzinfo is None:
    expiry = expiry.replace(tzinfo=datetime.timezone.utc)

now = datetime.datetime.now(datetime.timezone.utc)
days = int((expiry - now).total_seconds() // 86400)
print("%s %d" % (not_after.strip(), days))
')"

if [[ -z "${EXPIRY_INFO}" ]]; then
  echo "[!] Could not determine certificate expiry (unrecognised nebula-cert output)"
  exit 3
fi

NOT_AFTER="${EXPIRY_INFO% *}"
DAYS_LEFT="${EXPIRY_INFO##* }"

echo "[*] Using ${CERT_BIN}"
echo "[*] Certificate expires: ${NOT_AFTER} (${DAYS_LEFT} days left)"

if [[ ${DAYS_LEFT} -le 0 ]]; then
  echo "[!] Certificate has already expired!"
  exit 4
fi

if [[ ${DAYS_LEFT} -ge ${RENEW_THRESHOLD_DAYS} ]]; then
  echo "[+] Certificate is still valid for ${DAYS_LEFT} days - no renewal needed."
  exit 0
fi

echo "[*] Certificate expires in ${DAYS_LEFT} days (< ${RENEW_THRESHOLD_DAYS}) - triggering auto-renewal..."

RENEW_SCRIPT="$(dirname "$(readlink -f "$0")")/renew_and_reload_nebula.sh"
if [[ ! -f "${RENEW_SCRIPT}" ]]; then
  RENEW_SCRIPT="${NEBULA_DIR}/renew_and_reload_nebula.sh"
fi

if [[ ! -f "${RENEW_SCRIPT}" ]]; then
  echo "[!] renew_and_reload_nebula.sh not found — cannot auto-renew"
  exit 5
fi

# Pass the env file directly — it has all vars the renew script needs (SECRET1/2, etc.)
bash "${RENEW_SCRIPT}" "${CONF_FILE}"
echo "[DONE] Auto-renewal completed."
