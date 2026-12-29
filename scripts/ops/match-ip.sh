#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# match-ip.sh — was this address in the security log?
#
# Usage:
#   match-ip.sh <ip-address> [--logs DIR]   DIR = host directory mounted at /data/logs
#                                           in the API container (default: $API_LOG_HOST_PATH)
#   match-ip.sh --self-test                 check the hashing against the published vectors
#
# The security log never stores addresses, only keyed hashes of them. Given an
# address you already have — for example one Cloudflare's Security Events show
# for a blocked request — this computes the hash the API would and lists the
# matching events. The key is read from the running API container's
# environment through a pipe: it is never printed and never appears in a
# process argument list. Lines written under an earlier key do not match.
#
# Requirements: run on the Docker host as root; python3; docker exec access.
# Env: API_CONTAINER (default bottlevault-api), API_LOG_HOST_PATH.
set -euo pipefail

API_CONTAINER="${API_CONTAINER:-bottlevault-api}"

die() { echo "match-ip: $*" >&2; exit 2; }
usage() { sed -n '/^# Usage:/,/^#$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

# Reads the key on stdin and the address as argv[1]; prints "<canonical> <hash>".
# Must stay byte-for-byte equivalent to IpAddresses/IdentifierHasher in the API.
read -r -d '' HASHER <<'PY' || true
import hashlib, hmac, ipaddress, sys
# The API uses the key exactly as configured, spaces included, so remove only
# the one newline that printenv adds.
key = sys.stdin.buffer.read()
if key.endswith(b"\n"):
    key = key[:-1]
if not key.decode("utf-8", "replace").strip():
    sys.exit("match-ip: IP_HASH_KEY is blank, so the API uses a random key and hashes cannot be matched")
ip = ipaddress.ip_address(sys.argv[1])
if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
    ip = ip.ipv4_mapped
if ip.version == 4:
    canonical = str(ip)
else:
    b = ip.packed
    canonical = ":".join(format(int.from_bytes(b[2 * i:2 * i + 2], "big"), "x") for i in range(4)) + "::/64"
print(canonical, hmac.new(key, canonical.encode("utf-8"), hashlib.sha256).hexdigest()[:16])
PY

self_test() {
  local fails=0
  # KEY ADDRESS CANONICAL HASH. The key goes in the way printenv delivers it:
  # followed by one newline.
  check() {
    local got
    got=$(printf '%s\n' "$1" | python3 -I -c "$HASHER" "$2")
    got=${got%$'\r'}
    if [ "$got" = "$3 $4" ]; then
      echo "PASS  $2  key '$1'"
    else
      echo "FAIL  $2  key '$1' -> $got (want $3 $4)"
      fails=$((fails + 1))
    fi
  }
  # The published vectors (IdentifierHasherTest in the API).
  local k='test-ip-hash-key'
  check "$k" 203.0.113.7 203.0.113.7 1da31e563f8f6fb1
  check "$k" ::ffff:203.0.113.7 203.0.113.7 1da31e563f8f6fb1
  check "$k" 2001:db8:1:2:3:4:5:6 2001:db8:1:2::/64 28293a83c39f72d1
  check "$k" 2001:0DB8:0000:0002::1 2001:db8:0:2::/64 3a1c7a2a26e84cda
  check "$k" 2001:db8:1:2:ffff::9 2001:db8:1:2::/64 28293a83c39f72d1
  # Spaces belong to the key (HMAC values computed with openssl).
  check "$k " 203.0.113.7 203.0.113.7 a4d1485b97314b28
  check " $k" 203.0.113.7 203.0.113.7 fc5f2e90bfbdb2f0
  [ "$fails" -eq 0 ]
}

case "${1:-}" in
  --self-test) self_test; exit $? ;;
  ''|-*) usage ;;
esac

IP=$1
shift
LOGS="${API_LOG_HOST_PATH:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --logs) LOGS="${2:?--logs needs a directory}"; shift ;;
    *) die "unknown option: $1" ;;
  esac
  shift
done
[ -n "$LOGS" ] && [ -d "$LOGS" ] || die "give --logs DIR: the host directory mounted at /data/logs in the API container"
python3 -I -c 'import ipaddress,sys; ipaddress.ip_address(sys.argv[1])' "$IP" 2>/dev/null || die "not an IP address: $IP"

# Without these checks a wrong directory or a missing log reads as "0 events".
shopt -s nullglob
FILES=("$LOGS"/security*.log)
shopt -u nullglob
[ "${#FILES[@]}" -gt 0 ] || die "no security*.log in $LOGS"
for f in "${FILES[@]}"; do
  [ -r "$f" ] || die "cannot read $f (run as root)"
done

docker inspect -f '{{.State.Running}}' "$API_CONTAINER" 2>/dev/null | grep -q true \
  || die "container $API_CONTAINER is not running (set API_CONTAINER if it is named differently)"
docker exec "$API_CONTAINER" sh -c 'test -n "$IP_HASH_KEY"' \
  || die "IP_HASH_KEY is not set in $API_CONTAINER, so hashes change on every restart and cannot be matched"

RESULT=$(docker exec "$API_CONTAINER" printenv IP_HASH_KEY | python3 -I -c "$HASHER" "$IP")
read -r CANONICAL HASH <<<"${RESULT%$'\r'}"

# Dated files sort before security.log, so the lines come out oldest first.
MATCHES=$(grep -h -F "\"ipHash\":\"$HASH\"" "${FILES[@]}" || true)
COUNT=$(printf '%s' "$MATCHES" | grep -c . || true)
echo "Address $IP (counted as $CANONICAL) has hash $HASH: $COUNT event(s) in $LOGS"
if [ "$COUNT" -gt 50 ]; then echo "Showing the latest 50."; fi
if [ "$COUNT" -gt 0 ]; then printf '%s\n' "$MATCHES" | tail -n 50; fi
