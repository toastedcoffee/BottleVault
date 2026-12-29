#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-security-digest.sh — runs security-digest.sh against made-up input
#
# Usage:
#   bash scripts/ops/test-security-digest.sh
#
# Needs no Docker: docker, journalctl and zfs are replaced by stubs, and the
# security log is written here with times relative to now. Needs GNU date.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/logs" "$WORK/empty" "$WORK/missing"

cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
[ "$*" = "logs --since 24h bottlevault-egress" ] || { echo "unexpected: docker $*" >&2; exit 1; }
[ -z "${STUB_DOCKER_FAIL:-}" ] || { echo "Error response from daemon: No such container" >&2; exit 1; }
# Lines in the shape of the proxy's "bv" log format: two refusals off the
# allowlist, three TLS names refused, and lines that must not be counted.
cat <<'LOG'
1798000000.001      0 172.20.0.5 TCP_DENIED/403 3812 CONNECT example.com:443 3128 - - HIER_NONE/-
1798000001.002      1 172.20.0.5 TCP_DENIED/403 3812 CONNECT 192.0.2.9:443 3128 - - HIER_NONE/-
1798000002.003     12 127.0.0.1 NONE_NONE/200 0 CONNECT challenges.cloudflare.com:443 3129 terminate www.example.org HIER_NONE/-
1798000003.004     11 127.0.0.1 NONE_NONE/200 0 CONNECT api.upcitemdb.com:443 3129 terminate - HIER_NONE/-
1798000004.005     10 127.0.0.1 NONE_NONE/200 0 CONNECT api.upcitemdb.com:443 3129 terminate terminate.example.org HIER_NONE/-
1798000005.006    840 127.0.0.1 TCP_TUNNEL/200 5120 CONNECT world.openfoodfacts.org:443 3129 splice world.openfoodfacts.org HIER_DIRECT/192.0.2.20
1798000005.007    841 172.20.0.5 TCP_TUNNEL/200 5120 CONNECT world.openfoodfacts.org:443 3128 - - FIRSTUP_PARENT/127.0.0.1
2026/01/01 00:00:00 kid1| a cache log message that mentions terminate and TCP_DENIED
LOG
STUB
cat > "$WORK/bin/journalctl" <<'STUB'
#!/usr/bin/env bash
[ -z "${STUB_JOURNAL_FAIL:-}" ] || exit 1
for i in 1 2 3; do echo "kernel: bv-guard-drop: IN=br-test OUT=eth0 DPT=80 n=$i"; done
echo "kernel: eth0: link up"
STUB
cat > "$WORK/bin/zfs" <<'STUB'
#!/usr/bin/env bash
echo "NAME  USED  AVAIL  QUOTA  REFQUOTA"
echo "${*: -1}  1G  9G  none  none"
STUB
chmod +x "$WORK/bin/"*
export PATH="$WORK/bin:$PATH"

# HOURS_AGO TYPE [EXTRA-JSON]
event() {
  printf '{"ts":"%s","type":"%s"%s}\n' "$(date -u -d "$1 hours ago" +%Y-%m-%dT%H:%M:%S.123456Z)" "$2" "${3:-}"
}
A=',"ipHash":"aaaaaaaaaaaaaaaa"'
B=',"ipHash":"bbbbbbbbbbbbbbbb"'
OLD=',"ipHash":"cccccccccccccccc"'
{
  event 48 auth.login.failure "$OLD"
  event 25 auth.login.failure "$OLD"
  event 25 auth.register.success
  event 2 auth.login.failure "$A"
  event 1 auth.login.failure "$B"
  event 1 auth.login.success "$B"
  event 0 ratelimit.tripped ',"attrs":{"bucket":"uploads"}'
} > "$WORK/logs/security.log"
# A rotated file still inside the window, and a file the digest must not read.
event 23 auth.login.failure "$A" > "$WORK/logs/security.$(date -u -d '23 hours ago' +%Y-%m-%d).log"
event 1 turnstile.unavailable > "$WORK/logs/app.log"
: > "$WORK/empty/security.log"

FAILS=0
OUT=""
# expect DESCRIPTION REGEX — a line of $OUT must match.
expect() {
  if grep -Eq -- "$2" <<<"$OUT"; then echo "PASS  $1"; else echo "FAIL  $1 (no line matches: $2)"; FAILS=$((FAILS + 1)); fi
}
refuse() {
  if grep -Eq -- "$2" <<<"$OUT"; then echo "FAIL  $1 (a line matches: $2)"; FAILS=$((FAILS + 1)); else echo "PASS  $1"; fi
}
digest() { OUT=$(bash "$HERE/security-digest.sh" "$@" 2>&1); }

digest --logs "$WORK/logs"
printf '%s\n' "$OUT"
echo
expect "counts failed sign-ins inside 24 h, rotated file included" '^ *3 auth\.login\.failure$'
expect "counts other types" '^ *1 auth\.login\.success$'
expect "counts limits" '^ *1 ratelimit\.tripped$'
refuse "leaves out events older than 24 h" 'auth\.register\.success'
expect "ranks the busiest source" '^ *2 aaaaaaaaaaaaaaaa$'
expect "lists the other source" '^ *1 bbbbbbbbbbbbbbbb$'
refuse "leaves out an old source" 'cccccccccccccccc'
refuse "reads only security*.log" 'turnstile\.unavailable'
refuse "no warning when the log is there" 'WARNING'
expect "labels guard drops as a minimum" '^  at least 3$'
expect "counts allowlist refusals" '^  2 TCP_DENIED '
expect "counts TLS name refusals, and no splice" '^  3 terminate '
refuse "no storage section without --datasets" '== Storage'

digest --logs "$WORK/logs" --datasets tank/example
expect "shows storage with --datasets" '^tank/example '

digest --logs "$WORK/empty"
expect "an empty log means no events" '^  \(none\)$'
refuse "an empty log is not a warning" 'WARNING'

digest --logs "$WORK/missing"
expect "a missing log is called out" '^WARNING: no security\*\.log in '
expect "the other sections still print" '^  3 terminate '

export STUB_DOCKER_FAIL=1 STUB_JOURNAL_FAIL=1
digest --logs "$WORK/logs"
unset STUB_DOCKER_FAIL STUB_JOURNAL_FAIL
expect "unreadable proxy logs are not reported as zero" '^  unavailable: could not read the logs of bottlevault-egress$'
expect "an unreadable kernel log is not reported as zero" '^  unavailable: could not read the kernel log$'
refuse "no refusal counts without proxy logs" 'TCP_DENIED'

digest --logs "$WORK/does-not-exist"
expect "a directory that does not exist prints the usage" 'security-digest\.sh --logs DIR'

echo
if [ "$FAILS" -gt 0 ]; then echo "$FAILS check(s) failed"; exit 1; fi
echo "all checks passed"
