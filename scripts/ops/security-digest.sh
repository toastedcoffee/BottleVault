#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# security-digest.sh — the last 24 hours at a glance, for a daily cron email
#
# Usage:
#   security-digest.sh --logs DIR [--datasets <pool>/<dataset>]
#
# DIR is the host directory mounted at /data/logs in the API container. Hashed
# sources can be matched to a known address with match-ip.sh.
#
# A section that could not be read says so, rather than showing zero.
#
# Requirements: run on the Docker host as root; GNU date.
# Env: EGRESS_CONTAINER (default bottlevault-egress).
set -uo pipefail

EGRESS_CONTAINER="${EGRESS_CONTAINER:-bottlevault-egress}"
LOGS="" DATASETS=""
usage() { sed -n '/^# Usage:/,/^#$/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --logs) LOGS="${2:?--logs needs a directory}"; shift ;;
    --datasets) DATASETS="${2:?--datasets needs a dataset}"; shift ;;
    *) usage ;;
  esac
  shift
done
[ -n "$LOGS" ] && [ -d "$LOGS" ] || usage

SINCE=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M) || exit 2

# Prints "count value" lines, most frequent first, or "(none)".
tally() {
  local out
  out=$(sed '/^$/d' | sort | uniq -c | sort -rn)
  printf '%s\n' "${out:-  (none)}"
}

echo "BottleVault security digest — last 24 h (since $SINCE UTC)"

shopt -s nullglob
FILES=("$LOGS"/security*.log)
shopt -u nullglob
EVENTS="" UNREAD=""
if [ "${#FILES[@]}" -eq 0 ]; then
  UNREAD="no security*.log in $LOGS"
else
  # Every event line starts {"ts":"<UTC time>", so the time is at a fixed place.
  EVENTS=$(awk -v since="$SINCE" 'index($0, "{\"ts\":\"") == 1 && substr($0, 8, 16) >= since' "${FILES[@]}") \
    || UNREAD="could not read every security*.log in $LOGS"
fi
if [ -n "$UNREAD" ]; then
  echo
  echo "WARNING: $UNREAD — the event counts below are not complete"
fi
echo
echo "== Events by type"
printf '%s\n' "$EVENTS" | grep -o '"type":"[^"]*"' | sed 's/"type":"//; s/"$//' | tally
echo
echo "== Top hashed sources of failed sign-ins"
printf '%s\n' "$EVENTS" | grep '"type":"auth.login.failure"' | grep -o '"ipHash":"[^"]*"' \
  | sed 's/"ipHash":"//; s/"$//' | tally | head -5

echo
echo "== Host guard drops (kernel log)"
if KERNEL=$(journalctl -k --since "24 hours ago" 2>/dev/null); then
  # The guard logs at most about 10 drops a minute, so there may have been more.
  echo "  at least $(grep -c 'bv-guard-drop' <<<"$KERNEL")"
else
  echo "  unavailable: could not read the kernel log"
fi

echo
echo "== Egress proxy refusals"
# Fields of the proxy's "bv" log format: $4 result/status, $6 method, $8 the
# proxy port, $9 the TLS check's decision. An allowed tunnel is "splice".
if PROXY=$(docker logs --since 24h "$EGRESS_CONTAINER" 2>&1); then
  awk '
    $4 ~ /^TCP_DENIED/ { denied++ }
    $6 == "CONNECT" && $8 == "3129" && $9 == "terminate" { terminated++ }
    END {
      printf "  %d TCP_DENIED (host not on the allowlist)\n", denied
      printf "  %d terminate (TLS server name refused)\n", terminated
    }' <<<"$PROXY"
else
  echo "  unavailable: could not read the logs of $EGRESS_CONTAINER"
fi

if [ -n "$DATASETS" ]; then
  echo
  echo "== Storage"
  zfs list -r -o name,used,avail,quota,refquota "$DATASETS" 2>&1 \
    || echo "  unavailable: zfs could not list $DATASETS"
fi
