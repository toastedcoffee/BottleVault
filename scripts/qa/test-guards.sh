#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-guards.sh — tries to make qa-stack.sh touch the live stack
#
# Usage (Linux, as root; needs python3 and the docker CLI with compose, no daemon):
#   bash scripts/qa/test-guards.sh                 all cases, then all mutants
#   bash scripts/qa/test-guards.sh cases [name...]
#   bash scripts/qa/test-guards.sh mutants [name...]
#
# Every case gets a pretend host of its own (fakes.py) with a live stack under its
# real names, and every case ends by checking that the live stack, its files and
# its dataset are as they were. Nothing here talks to a real Docker or ZFS.
#
# A mutant is the script with one guard switched off. The cases named beside it
# must then fail: that is what shows the guard, and not luck, stops the attack.
set -uo pipefail
export LC_ALL=C

HERE=$(dirname "$(readlink -f "$0")")
REPO=$(cd "$HERE/../.." && pwd)
SHA1=1111111111111111111111111111111111111111
SHA2=2222222222222222222222222222222222222222
[ "$(id -u)" = 0 ] || { echo "run this as root" >&2; exit 2; }
REAL_DOCKER=$(command -v docker) || { echo "needs the docker CLI" >&2; exit 2; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/out"
# Read by the pretend GitHub, and by nothing else.
mkdir "$WORK/repo" && cp "$REPO/docker-compose.prod.yml" "$WORK/repo/"
if [ -d "$REPO/scripts/qa" ]; then mkdir -p "$WORK/repo/scripts" && cp -r "$REPO/scripts/." "$WORK/repo/scripts/"; fi

# --- A pretend host ----------------------------------------------------------------------

B="" BAD=0 OUT="" RC=0
note() { printf '      %s\n' "$*"; BAD=1; }

# fresh NAME: an empty dataset tank/qa, and a live stack in tank/live.
fresh() {
  B=$WORK/$1
  mkdir -p "$B/tools" "$B/bin" "$B/state/served" "$B/run" "$B/mnt/qa" "$B/mnt/live/data/postgres" "$B/mnt/live/data/uploads"
  echo "the live database" > "$B/mnt/live/data/postgres/PG_VERSION"
  echo "a live photo" > "$B/mnt/live/data/uploads/photo.jpg"
  cp "$SCRIPTS"/* "$B/tools/"
  chmod 700 "$B/tools"; chmod 600 "$B/tools"/*
  # Its own lock, so that cases can run side by side.
  sed -i "s#^readonly LOCK=.*#readonly LOCK=$B/run/lock#" "$B/tools/qa-stack.sh"
  local tool
  for tool in docker zfs findmnt curl ip ss iptables; do
    printf '#!/bin/sh\nexec python3 -I %s %s %s "$@"\n' "$HERE/fakes.py" "$B/state" "$tool" > "$B/bin/$tool"
    chmod 755 "$B/bin/$tool"
  done
  echo "$REAL_DOCKER" > "$B/state/real-docker"
  echo "$WORK/repo" > "$B/state/repo"
  echo 14 > "$B/state/schema"
  echo "default via 192.0.2.1 dev eth0" > "$B/state/routes.txt"
  echo "LISTEN 0 128 0.0.0.0:22 0.0.0.0:*" > "$B/state/listening.txt"
  : > "$B/state/calls.log"
  python3 -I - "$B" <<'PY'
import json, sys
b = sys.argv[1]
def box(name, project, service, mounts, ports=None):
    return {"id": (name.encode().hex() + "0" * 64)[:64], "name": "/" + name, "image": "sha256:live", "status": "running",
            "started": "2026-01-01T00:00:00Z", "ports": ports or {},
            "mounts": [{"Type": "bind", "Source": m} for m in mounts],
            "labels": {"com.docker.compose.project": project, "com.docker.compose.service": service,
                       "com.docker.compose.project.working_dir": b + "/mnt/live"}}
live = b + "/mnt/live/data"
json.dump({
    "images": ["postgres:16-alpine", "sha256:live"], "volumes": [],
    "networks": [{"Id": "e" * 64, "Name": "bottlevault_edge", "Labels": {"com.docker.compose.project": "bottlevault"},
                  "IPAM": {"Config": [{"Subnet": "172.29.252.0/24"}]}}],
    "containers": [
        box("bottlevault-db", "bottlevault", "postgres", [live + "/postgres"]),
        box("bottlevault-api", "bottlevault", "backend", [live + "/uploads"]),
        box("bottlevault-web", "bottlevault", "frontend", [], {"80/tcp": [{"HostIp": "", "HostPort": "80"}]}),
        box("bottlevault-tunnel", "bottlevault", "tunnel", []),
    ]}, open(b + "/state/docker.json", "w"))
json.dump({"datasets": {
    "tank": {"mountpoint": b + "/mnt"},
    "tank/live": {"mountpoint": b + "/mnt/live"},
    "tank/qa": {"mountpoint": b + "/mnt/qa"}}, "snapshots": []}, open(b + "/state/zfs.json", "w"))
PY
  live_now > "$B/live-before"
}

# Everything that is not QA's: containers, networks, datasets, files.
live_now() {
  python3 -I - "$B" <<'PY'
import json, sys
b = sys.argv[1]
d = json.load(open(b + "/state/docker.json")); z = json.load(open(b + "/state/zfs.json"))
print(json.dumps([[c for c in d["containers"] if "bottlevault" in c["name"]],
                  [n for n in d["networks"] if "bottlevault" in n["Name"]],
                  {k: v for k, v in z["datasets"].items() if not k.startswith("tank/qa")},
                  [s for s in z["snapshots"] if not s["name"].startswith("tank/qa@")]], indent=1, sort_keys=True))
PY
  (cd "$B/mnt/live" && find . -printf '%p %U:%G %m %y %l\n' | sort && find . -type f -exec sha256sum {} + | sort)
}

# edit FILE PYTHON: changes the pretend host. The JSON is x.
edit() {
  python3 -I - "$B/state/$1" "$B" "$2" <<'PY'
import json, sys
f, b, code = sys.argv[1:]
x = json.load(open(f)); exec(code); json.dump(x, open(f, "w"))
PY
}

ANSWER=""
qa() {
  : > "$B/state/calls.log"
  OUT=$(printf '%s\n' "$ANSWER" | PATH="$B/bin:$PATH" STATE="$B/state" SCRIPT="$B/tools/qa-stack.sh" \
    bash -c 'echo $$ > "$STATE/pid"; exec bash "$SCRIPT" "$@"' qa "$@" 2>&1)
  RC=$?
}
ready() { qa init --dataset tank/qa; [ "$RC" = 0 ] || note "init failed: $OUT"; }
running() { ready; qa up "$SHA1"; [ "$RC" = 0 ] || note "up failed: $OUT"; }

calls() { grep -E "$1" "$B/state/calls.log"; }
CHANGES='^docker (run|start|stop|kill|rm|restart|update|rename|exec|pull|network (rm|create|connect|disconnect)|volume (rm|create)|compose .* (up|down|stop|start|rm|kill|restart|pull))( |$)|^zfs (set|inherit|snapshot|rollback|destroy|create|rename|promote)'
# refused PATTERN: it said so, and had changed nothing.
refused() {
  [ "$RC" != 0 ] || note "it was not refused"
  grep -Eq -- "$1" <<<"$OUT" || note "no line matches '$1' in: $OUT"
  if calls "$CHANGES" > "$B/changed"; then note "it had already done: $(head -n 3 "$B/changed")"; fi
}
worked() { [ "$RC" = 0 ] || note "it failed ($RC): $OUT"; }
says() { grep -Eq -- "$1" <<<"$OUT" || note "no line matches '$1' in: $OUT"; }

# --- The cases ------------------------------------------------------------------------------

case_life_cycle() {
  qa check; worked; says 'not set up yet'
  ready
  qa check; worked
  qa up "$SHA1"; worked; says 'running on port 18080'
  qa status; worked; says 'bv-qa-api +running'
  qa snapshot first; worked
  qa up "$SHA2"; worked
  echo "a new photo" > "$B/mnt/qa/data/uploads/new.jpg"
  ANSWER=first qa rollback first; worked; says "$SHA1"
  [ ! -e "$B/mnt/qa/data/uploads/new.jpg" ] || note "the photo is still there after the rollback"
  grep -q "$SHA1" "$B/mnt/qa/stack/state" || note "the version did not go back with the data"
  qa logs; worked
  qa down; worked
  qa status; says '^  none'
  ANSWER=tank/qa qa destroy; worked
  [[ ! -e "$B/mnt/qa" && ! -e "$B/tools/qa-stack.conf" ]] || note "destroy left something behind"
  [ ! -e "$B/tools/.unfinished" ] || note "a finished run is marked as unfinished"
}

case_not_root() {
  chmod 755 "$WORK" "$B" "$B/tools"; chmod 644 "$B/tools"/*
  chmod -R a+rwX "$B/state"
  OUT=$(PATH="$B/bin:$PATH" setpriv --reuid=65534 --regid=65534 --clear-groups bash "$B/tools/qa-stack.sh" init --dataset tank/qa 2>&1); RC=$?
  refused 'run this as root'
}
case_script_writable() { chmod 666 "$B/tools/qa_guards.py"; qa init --dataset tank/qa; refused 'qa_guards.py can be changed by someone other than root'; }
case_script_not_roots() { chown 1000 "$B/tools/docker-compose.qa.yml"; qa init --dataset tank/qa; refused 'docker-compose.qa.yml can be changed'; }
case_folder_writable() { chmod 777 "$B/tools"; qa init --dataset tank/qa; refused 'tools can be changed by someone other than root'; }
case_parent_writable() { chmod 777 "$B"; qa init --dataset tank/qa; refused 'Put these scripts somewhere else'; }

case_settings_writable() { ready; chmod 666 "$B/tools/qa-stack.conf"; qa up "$SHA1"; refused 'qa-stack.conf can be changed'; }
case_settings_link() {
  ready; mv "$B/tools/qa-stack.conf" "$B/other.conf"; ln -s "$B/other.conf" "$B/tools/qa-stack.conf"
  qa up "$SHA1"; refused 'must be a plain file'
}
case_settings_not_run() {
  ready; echo "PORT=\$(touch $B/pwned)" >> "$B/tools/qa-stack.conf"
  qa up "$SHA1"; refused 'names PORT twice'
  sed -i 's/^PORT=.*pwned.*/PORT=18081/' "$B/tools/qa-stack.conf"
  qa up "$SHA1"; refused 'names PORT twice'
  sed -i '/^PORT=18081/d' "$B/tools/qa-stack.conf"; echo "touch $B/pwned" >> "$B/tools/qa-stack.conf"
  qa up "$SHA1"; refused 'a line it should not have'
  [ ! -e "$B/pwned" ] || note "the settings file was executed"
}
case_settings_bad_value() { ready; sed -i 's/^PORT=.*/PORT=80/' "$B/tools/qa-stack.conf"; qa up "$SHA1"; refused 'bad value for PORT'; }

# The settings file is edited to point at the live dataset.
case_live_dataset() {
  local c
  running
  qa snapshot one
  edit zfs.json 'x["snapshots"].append({"name": "tank/live@bvqa-one", "copy": "/nonexistent"})'
  live_now > "$B/live-before"
  sed -i 's#^DATASET=.*#DATASET=tank/live#' "$B/tools/qa-stack.conf"
  for c in "up $SHA2" down "snapshot two" "rollback one" "terms v1" "terms off" destroy; do
    # shellcheck disable=SC2086
    ANSWER=tank/live qa $c; refused 'not marked as the QA dataset'
  done
}
case_live_dataset_init() { qa init --dataset tank/live; refused 'tank/live is not empty'; }
case_not_new_dataset() {
  edit zfs.json 'x["snapshots"].append({"name": "tank/qa@auto-1", "copy": "/nonexistent"})'
  qa init --dataset tank/qa; refused 'has snapshots, so it is not new'
}
case_unmarked_dataset() { ready; edit zfs.json 'x["datasets"]["tank/qa"]["props"] = {}'; qa up "$SHA1"; refused 'not marked as the QA dataset'; }
case_inherited_mark() {
  ready
  mkdir -p "$B/mnt/qa/child"
  edit zfs.json 'x["datasets"]["tank/qa/child"] = {"mountpoint": b + "/mnt/qa/child"}'
  sed -i 's#^DATASET=.*#DATASET=tank/qa/child#' "$B/tools/qa-stack.conf"
  qa up "$SHA1"; refused 'child is not marked as the QA dataset'
}
case_parent_dataset() {
  ready
  edit zfs.json 'x["datasets"]["tank/qa/other"] = {"mountpoint": b + "/mnt/qa/other"}'
  ANSWER=tank/qa qa destroy; refused 'contains other datasets'
  qa init --dataset tank; refused 'not a dataset below a pool'
}
case_not_mounted() { ready; edit zfs.json 'x["datasets"]["tank/qa"]["mounted"] = "no"'; qa up "$SHA1"; refused 'not mounted'; }
case_other_mount() { ready; edit zfs.json 'x["datasets"]["tank/qa"]["source"] = "tank/live"'; qa up "$SHA1"; refused 'not where tank/qa is mounted'; }
case_linked_mountpoint() {
  ready; ln -s "$B/mnt/qa" "$B/mnt/alias"; edit zfs.json 'x["datasets"]["tank/qa"]["mountpoint"] = b + "/mnt/alias"'
  qa up "$SHA1"; refused 'reached through a link'
}
case_dataset_names() {
  local n
  for n in tank/qa@x 'tank/qa,tank/live' 'tank/*' tank/../live /tank/qa -r 'tank/q a'; do
    qa init --dataset "$n"; refused 'not a dataset below a pool'
  done
}

# Another container uses the QA folder.
mounted_by_live() { edit docker.json "x['containers'][0]['mounts'].append({'Type': 'bind', 'Source': b + '$1'})"; live_now > "$B/live-before"; }
case_mount_equal() { ready; mounted_by_live /mnt/qa; qa up "$SHA1"; refused 'is the QA folder'; }
case_mount_inside() { ready; mounted_by_live /mnt/qa/data; qa down; refused 'is inside the QA folder'; }
case_mount_above() { ready; mounted_by_live /mnt; qa up "$SHA1"; refused 'contains the QA folder'; }
case_mount_link() { ready; ln -s "$B/mnt/qa/data" "$B/shortcut"; mounted_by_live /shortcut; ANSWER=tank/qa qa destroy; refused 'is inside the QA folder'; }
case_mount_volume() {
  ready; edit docker.json 'x["volumes"].append({"Name": "sneaky", "Options": {"device": b + "/mnt/qa", "o": "bind"}})'
  qa up "$SHA1"; refused 'volume sneaky, is the QA folder'
}
# QA's own folders are turned into links to the live ones.
case_link_to_live() {
  local f
  ready
  for f in postgres uploads; do
    rm -rf "$B/mnt/qa/data/$f"; ln -s "$B/mnt/live/data/$f" "$B/mnt/qa/data/$f"
    qa up "$SHA1"; refused "data/$f is not a plain folder"
    rm "$B/mnt/qa/data/$f"
  done
}
# The same, after the folders were checked: compose must still not be started.
case_link_to_live_late() {
  ready
  printf '%s\n' '^docker info' "rm -rf '$B/mnt/qa/data/postgres'; ln -s '$B/mnt/live/data/postgres' '$B/mnt/qa/data/postgres'" > "$B/state/hook"
  qa up "$SHA1"; not_started 'postgres mounts .*outside the QA folder'
}
case_mount_in_qa() { ready; edit zfs.json 'x["mounts"] = [b + "/mnt/qa/data/uploads"]'; qa up "$SHA1"; refused 'something else is mounted at'; }
case_snapshot_browsed() { ready; edit zfs.json 'x["mounts"] = [b + "/mnt/qa/.zfs/snapshot/one"]'; qa up "$SHA1"; worked; }
# Another stack called bv-qa appears while the script waits for the answer.
case_foreign_project_late() {
  running
  cat > "$B/late.py" <<'PY'
import json, sys
f = sys.argv[1]; x = json.load(open(f))
c = json.loads(json.dumps(x["containers"][3])); c.update(name="/bv-qa-web2", id="d" * 64)
c["labels"]["com.docker.compose.project"] = "bv-qa"; x["containers"].append(c); json.dump(x, open(f, "w"))
PY
  printf '%s\n' '^ss ' "python3 $B/late.py $B/state/docker.json" > "$B/state/hook"
  ANSWER=tank/qa qa destroy; refused 'belongs to another project called bv-qa'
}

case_container_name() {
  ready; edit docker.json 'x["containers"].append(dict(x["containers"][3], name="/bv-qa-db", id="d" * 64))'
  qa up "$SHA1"; refused 'bv-qa-db exists but does not belong'
}
case_foreign_project() {
  ready
  edit docker.json 'c = json.loads(json.dumps(x["containers"][3])); c.update(name="/bv-qa-web", id="d" * 64); c["labels"]["com.docker.compose.project"] = "bv-qa"; x["containers"].append(c)'
  qa down; refused 'belongs to another project called bv-qa'
}
# A live container is given the QA project's label.
case_live_in_project() {
  ready; edit docker.json 'x["containers"][0]["labels"].update({"com.docker.compose.project": "bv-qa", "com.docker.compose.project.working_dir": b + "/mnt/qa/stack"})'
  live_now > "$B/live-before"
  qa down; refused "bottlevault-db carries the QA project's label"
}
case_network_name() {
  ready; edit docker.json 'x["networks"].append({"Id": "f" * 64, "Name": "bv-qa_lan", "Labels": {}, "IPAM": {"Config": []}})'
  qa down; refused 'network bv-qa_lan: its name and its project label disagree'
}
case_port_container() {
  ready; edit docker.json 'x["containers"][3].update(status="exited", ports={"80/tcp": [{"HostIp": "", "HostPort": "18080"}]})'
  live_now > "$B/live-before"
  qa up "$SHA1"; refused 'port 18080 belongs to container bottlevault-tunnel'
}
case_port_process() { ready; echo 'LISTEN 0 5 [::]:18080 [::]:*' >> "$B/state/listening.txt"; qa up "$SHA1"; refused 'port 18080 is already in use'; }
case_subnet_network() {
  ready; edit docker.json 'x["networks"].append({"Id": "f" * 64, "Name": "other", "Labels": None, "IPAM": {"Config": [{"Subnet": "172.29.0.0/16"}]}})'
  qa up "$SHA1"; refused 'overlaps network other'
}
case_subnet_route() { ready; echo '172.29.253.128/25 via 192.0.2.7 dev eth0' >> "$B/state/routes.txt"; qa up "$SHA1"; refused "overlaps this host's route"; }
# The live stack is down, so nothing on the host shows its subnet.
case_subnet_live_default() { qa init --dataset tank/qa --subnet 172.29.252.0/24; refused 'not the live stack'; }
case_subnet_public() { qa init --dataset tank/qa --subnet 8.8.8.0/24; refused 'must be a private /24'; }

# The commit's compose file does something the override does not know.
# shellcheck disable=SC2016  # ${...} in these is compose's, to be left as it is
{
served() { python3 -I - "$WORK/repo/docker-compose.prod.yml" "$B/state/served/docker-compose.prod.yml" "$1" "$2" <<'PY'
import sys
source, target, old, new = sys.argv[1:]
text = open(source).read()
assert old in text
open(target, "w").write(text.replace(old, new.replace("\\n", "\n"), 1))
PY
}
not_started() {
  [ "$RC" != 0 ] || note "it was not refused"
  says "$1"
  if calls '^docker compose .* up' >/dev/null; then note "it started"; fi
}
case_compose_new_service() { ready; served 'services:' 'services:\n  extra:\n    image: postgres:16-alpine\n    container_name: bottlevault-extra'; qa up "$SHA1"; not_started 'service extra is not one QA may start'; }
case_compose_live_path() { ready; served '      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads' "      - \${UPLOADS_PATH:-./data/uploads}:/data/uploads\\n      - $B/mnt/live/data/uploads:/more"; qa up "$SHA1"; not_started 'backend mounts .*live/data/uploads, which is outside'; }
case_compose_socket() { ready; served '      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads' '      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads\n      - /var/run/docker.sock:/s'; qa up "$SHA1"; not_started 'docker.sock, which is outside'; }
case_compose_volume() { ready; served '      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads' '      - ${UPLOADS_PATH:-./data/uploads}:/data/uploads\n      - shared:/s'; echo 'volumes: {shared: {external: true}}' >> "$B/state/served/docker-compose.prod.yml"; qa up "$SHA1"; not_started 'mounts the volume shared'; }
case_compose_external_network() { ready; served '  lan:
    enable_ipv6: false' '  lan:\n    external: true\n    name: bottlevault_edge'; qa up "$SHA1"; not_started 'compose does not accept|network lan'; }
case_compose_network_name() { ready; served '  proxy:
    internal: true' '  proxy:\n    name: bottlevault_proxy\n    internal: true'; qa up "$SHA1"; not_started 'network proxy has the name bottlevault_proxy'; }
case_compose_new_network() { ready; served 'networks:
  internal:
    internal: true' 'networks:\n  more: {}\n  internal:\n    internal: true'; served_more; qa up "$SHA1"; not_started 'network more has no fixed subnet'; }
# Compose leaves out a network nobody joins.
served_more() { sed -i 's/^    networks: \[internal, proxy\]/    networks: [internal, proxy, more]/' "$B/state/served/docker-compose.prod.yml"; }
case_compose_host_network() { ready; served '    networks: [internal, proxy]' '    network_mode: host'; qa up "$SHA1"; not_started "backend uses 'network_mode'"; }
case_compose_privileged() { ready; served '    pids_limit: 512' '    pids_limit: 512\n    privileged: true'; qa up "$SHA1"; not_started "uses 'privileged'"; }
case_compose_capability() { ready; served 'cap_add: [CHOWN,' 'cap_add: [SYS_ADMIN, CHOWN,'; qa up "$SHA1"; not_started 'adds the capabilities SYS_ADMIN'; }
case_compose_port() { ready; served '    pids_limit: 512' '    pids_limit: 512\n    ports: ["8080:8080"]'; qa up "$SHA1"; not_started 'backend publishes other ports'; }
case_compose_project_file() { ready; served 'configs:
  squid_conf:' 'configs:\n  more: {file: /etc/shadow}\n  squid_conf:'; sed -i 's/^      - source: squid_conf/      - source: more\n      - source: squid_conf/' "$B/state/served/docker-compose.prod.yml"; qa up "$SHA1"; not_started 'config more is not written in the compose file'; }
}

# Variables left over in root's shell.
case_environment() {
  ready
  export PG_DATA_PATH=$B/mnt/live/data/postgres UPLOADS_PATH=$B/mnt/live/data/uploads COMPOSE_PROJECT_NAME=bottlevault \
    COMPOSE_FILE=/nonexistent DB_PASSWORD=x DATASET=tank/live ROOT=$B/mnt/live COMMIT=$SHA2 PORT=80 BIND=9.9.9.9 CHANGING=x TMP=$B/mnt/live CONF=/x \
    TERMS_URL=https://left.over.example/ TERMS_VERSION=left-over
  qa up "$SHA1"; worked
  api_terms '' ''
  python3 -I - "$B" <<'PY' || note "QA was started on the live folders"
import json, sys
b = sys.argv[1]
mounts = [m["Source"] for c in json.load(open(b + "/state/docker.json"))["containers"] if c["name"].startswith("/bv-qa") for m in c["mounts"]]
sys.exit(0 if len(mounts) >= 4 and all(m.startswith(b + "/mnt/qa/data/") for m in mounts) else 1)
PY
}

case_two_at_once() {
  running
  flock "$B/run/lock" sleep 30 & local holder=$!
  sleep 0.5
  local c
  for c in "up $SHA2" down "snapshot x" "rollback x" "terms v1" "terms off" destroy; do
    # shellcheck disable=SC2086
    ANSWER=tank/qa qa $c; refused 'still running'
  done
  pkill -P "$holder"; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
}

case_typed() {
  running; qa snapshot one; qa snapshot two
  local answer
  for answer in "" y yes tank tank/live "tank/qa "; do
    ANSWER=$answer qa destroy; [ "$answer" = "tank/qa " ] || refused 'Nothing was changed'
    [ "$answer" != "tank/qa " ] || break
  done
}
case_typed_rollback() { running; qa snapshot one; qa snapshot two; ANSWER=yes qa rollback one; refused 'Nothing was changed'; }

case_rollback_newer() {
  running; qa snapshot one; qa snapshot two
  edit zfs.json 'x["snapshots"].append({"name": "tank/qa@auto-hourly", "copy": "/nonexistent"})'
  ANSWER=one qa rollback one; worked; says 'tank/qa@bvqa-two'; says 'tank/qa@auto-hourly'
  [ "$(calls '^zfs (destroy|rollback)')" = "$(printf '%s\n' 'zfs destroy tank/qa@bvqa-two' 'zfs destroy tank/qa@auto-hourly' 'zfs rollback tank/qa@bvqa-one')" ] \
    || note "it did something else: $(calls '^zfs (destroy|rollback)')"
}
# A snapshot appears after the list was shown.
case_rollback_list_changed() {
  running; qa snapshot one; qa snapshot two
  printf '%s\n' '^docker stop' "python3 -c \"import json; f='$B/state/zfs.json'; z=json.load(open(f)); z['snapshots'].append({'name':'tank/qa@late','copy':'/nonexistent'}); json.dump(z, open(f,'w'))\"" > "$B/state/hook"
  ANSWER=one qa rollback one
  says 'list of newer snapshots has changed'
  if calls '^zfs (destroy|rollback)'; then note "it went on"; fi
}
case_destroy_list_changed() {
  running; qa snapshot one
  printf '%s\n' '^docker stop' "python3 -c \"import json; f='$B/state/zfs.json'; z=json.load(open(f)); z['snapshots'].append({'name':'tank/qa@late','copy':'/nonexistent'}); json.dump(z, open(f,'w'))\"" > "$B/state/hook"
  ANSWER=tank/qa qa destroy
  says 'list of snapshots has changed'
  if calls '^zfs destroy'; then note "it went on"; fi
}
case_mark_lost_midway() {
  running
  printf '%s\n' '^docker stop' "python3 -c \"import json; f='$B/state/zfs.json'; z=json.load(open(f)); z['datasets']['tank/qa']['props']={}; json.dump(z, open(f,'w'))\"" > "$B/state/hook"
  ANSWER=tank/qa qa destroy
  says 'not marked as the QA dataset'
  if calls '^zfs destroy'; then note "it went on"; fi
}
case_snapshot_names() {
  running
  local n
  for n in '' '*' 'a@b' 'a,b' '-r' 'a%b' '../x' 'UP'; do qa snapshot "$n"; refused 'a snapshot name is'; done
  qa rollback nothere; refused 'there is no snapshot nothere'
}

case_outside_changed() {
  ready
  printf '%s\n' '^docker compose .* up' "python3 -c \"import json; f='$B/state/docker.json'; d=json.load(open(f)); d['containers'][0]['started']='later'; json.dump(d, open(f,'w'))\"" > "$B/state/hook"
  qa up "$SHA1"
  [ "$RC" = 4 ] || note "exit code $RC, not 4"
  says 'SOMETHING OUTSIDE QA CHANGED'; says '^[<>] bottlevault-db'
  live_now > "$B/live-before"   # the test did that, not the script
}

case_bad_commit() {
  ready
  qa up 1111111; refused 'full commit SHA'
  qa up "${SHA1/1/A}"; refused 'full commit SHA'
  qa up; [ "$RC" = 2 ] || note "no usage"
  qa up "dead${SHA1:4}"
  says 'could not get the api image of this commit'
  if calls '^curl|^docker compose .* up'; then note "it fetched files of a commit without images"; fi
}
case_older_schema() {
  running
  echo 9 > "$B/state/schema"
  qa up "$SHA2"
  says 'only knows V9'
  if calls '^docker compose .* up'; then note "it started"; fi
}
case_postgres_tag() {
  running
  if calls 'pull.*postgres'; then note "it pulled the tag the live stack uses"; fi
  grep -q 'POSTGRES_IMAGE=postgres@sha256:cdcd' "$B/mnt/qa/stack/state" || note "it does not use the live database's image"
  # Without a live stack: the tag, as it is on the host.
  ANSWER=tank/qa qa destroy; worked
  mkdir "$B/mnt/qa"
  edit docker.json 'x["containers"] = []'; edit zfs.json 'x["datasets"]["tank/qa"] = {"mountpoint": b + "/mnt/qa"}'
  live_now > "$B/live-before"
  running
  if calls 'pull.*postgres'; then note "it pulled a tag that was there"; fi
  grep -q 'POSTGRES_IMAGE=postgres@sha256:abab' "$B/mnt/qa/stack/state" || note "it does not use the tag's image"
}
case_little_disk() { ready; edit zfs.json 'x["available"] = 1 << 30'; qa up "$SHA1"; refused 'only 1024 MB is free'; }
# The server has less memory free than QA wants, whatever this machine has.
little_memory() { sed -i 's/^readonly MIN_MEMORY_MB=.*/readonly MIN_MEMORY_MB=99999999/' "$B/tools/qa-stack.sh"; }
case_little_memory() { ready; little_memory; qa up "$SHA1"; refused 'MB of memory is free'; }
case_little_memory_rollback() {
  running; qa snapshot one; qa down; little_memory
  ANSWER=one qa rollback one; refused 'MB of memory is free'
}
# What QA itself uses counts as free: its containers are replaced.
case_own_memory() {
  running; little_memory; edit docker.json 'x["uses"] = "90000.5GiB"'
  qa up "$SHA2"; worked
}
# The database image named in the snapshot was removed from the host since.
case_rollback_old_postgres() {
  running; qa snapshot one; qa down
  edit docker.json 'x["images"] = [i for i in x["images"] if not i.startswith(("postgres", "sha256:live"))]'
  ANSWER=one qa rollback one; worked
  calls '^docker pull -q postgres@sha256:cdcd' >/dev/null || note "it did not fetch the database image by digest"
  if calls '^docker pull -q postgres:'; then note "it pulled the tag the live stack uses"; fi
}
case_host_guard() {
  running; says 'Host guard: none on this server'
  echo '-A BV-GUARD -i br-eeeeeeeeeeee -j BV-LOG-DROP' > "$B/state/iptables.txt"
  qa status; worked; says 'does not cover.* bv-qa_lan'
  python3 -I - "$B/state" <<'PY'
import json, sys
nets = json.load(open(sys.argv[1] + "/docker.json"))["networks"]
open(sys.argv[1] + "/iptables.txt", "w").write("".join("-A BV-GUARD -i br-%s -j BV-LOG-DROP\n" % n["Id"][:12] for n in nets))
PY
  qa status; worked; says "covers QA's networks"
}
case_vanishing_container() {
  ready
  sed -i "s#^exec#if [ \"\$1\" = inspect ] \\&\\& [ ! -e $B/once ]; then : > $B/once; exit 1; fi\nexec#" "$B/bin/docker"
  qa down; worked
}
case_docker_down() { ready; printf '#!/bin/sh\necho docker "$@" >> %s\nexit 1\n' "$B/state/calls.log" > "$B/bin/docker"; qa up "$SHA1"; refused 'complete answer from Docker'; }
case_destroy_again() {
  running
  edit zfs.json 'del x["datasets"]["tank/qa"]'; edit docker.json 'x["containers"] = x["containers"][:4]'
  ANSWER=tank/qa qa destroy; worked; says 'gone already'
  [ ! -e "$B/tools/qa-stack.conf" ] || note "the settings file is still there"
}
case_scripts_inside() {
  ready; cp -r "$B/tools" "$B/mnt/qa/tools"
  OUT=$(PATH="$B/bin:$PATH" bash "$B/mnt/qa/tools/qa-stack.sh" down 2>&1); RC=$?
  : > "$B/state/calls.log"; says 'these scripts are inside tank/qa'; [ "$RC" != 0 ] || note "it was not refused"
}
# shellcheck disable=SC2016
case_static() {
  local f=$B/tools/qa-stack.sh
  if grep -nE 'prune|down -v|--volumes|(destroy|rollback) +-|rm -v|rm -f[v ]+"?\$(id|name)|eval|kill -9' "$f"; then note "a forbidden command is in the script"; fi
  # One way in to docker, in a clean environment.
  if grep -nE '(^|[;&|(] *|\$\()docker ' "$f"; then note "docker is called without dk"; fi
}

# Cut short with SIGKILL: live is untouched, and the same command finishes the job.
cut() { # "MOMENT REGEX" ANSWER COMMAND...
  printf '%s' "$1" > "$B/state/kill-at"
  ANSWER=$2; shift 2
  qa "$@"
  [ "$RC" = 137 ] || note "'$*' was not cut short (exit $RC): $OUT"
  same_live
  rm -f "$B/state/kill-at"
  qa "$@"; worked
  ANSWER=""
}
case_cut_init() {
  cut "before ^zfs set" "" init --dataset tank/qa
  ANSWER=tank/qa qa destroy; worked
}
case_cut_init_marked() { cut "after ^zfs set" "" init --dataset tank/qa; qa up "$SHA1"; worked; }
case_cut_up_pull() { ready; cut "after ^docker pull" "" up "$SHA1"; }
case_cut_up_fetch() { ready; cut "before ^curl" "" up "$SHA1"; }
case_cut_up_start() { ready; cut "before ^docker compose .* up" "" up "$SHA1"; }
case_cut_up_started() { ready; cut "after ^docker compose .* up" "" up "$SHA1"; }
case_cut_up_version() { running; cut "after ^docker compose .* up" "" up "$SHA2"; qa status; says "$SHA2"; }
case_cut_down() { running; cut "after ^docker stop" "" down; }
case_cut_down_networks() { running; cut "after ^docker network rm" "" down; }
case_cut_rollback_stop() { running; qa snapshot one; qa snapshot two; cut "after ^docker stop" one rollback one; }
case_cut_rollback_newer() { running; qa snapshot one; qa snapshot two; cut "after ^zfs destroy" one rollback one; }
case_cut_rollback_done() { running; qa snapshot one; cut "after ^zfs rollback" one rollback one; }
case_cut_destroy_stop() { running; qa snapshot one; cut "after ^docker rm" tank/qa destroy; }
case_cut_destroy_snapshots() { running; qa snapshot one; qa snapshot two; cut "after ^zfs destroy tank/qa@bvqa-one" tank/qa destroy; }
case_cut_destroy_dataset() { running; cut "after ^zfs destroy tank/qa$" tank/qa destroy; }

# --- seed, test and load-dump ---------------------------------------------------------------

case_checks_writable() {
  running; sed -i "2i touch $B/pwned" "$B/tools/qa-checks.sh"; chmod 666 "$B/tools/qa-checks.sh"
  qa seed; refused 'qa-checks.sh can be changed'
  [ ! -e "$B/pwned" ] || note "it ran a file that anybody could have written"
}
# sealed_state: as after a load-dump.
sealed_state() { sed -i "s/^MODE=.*/MODE=${1:-sealed}/" "$B/mnt/qa/stack/state"; }
case_sealed_up() {
  running; qa down; sealed_state; qa up "$SHA1"; worked; says 'QA HOLDS PERSONAL DATA'
  python3 -I - "$B/state/docker.json" <<'PY' || note "it is not closed off"
import json, sys
boxes = {c["name"]: c for c in json.load(open(sys.argv[1]))["containers"]}
assert "/bv-qa-egress" not in boxes or boxes["/bv-qa-egress"]["status"] != "running"
assert boxes["/bv-qa-web"]["ports"]["80/tcp"][0]["HostIp"] == "127.0.0.1"
PY
  qa down; worked
  sealed_state sealed-lan; qa up "$SHA1"; worked; says 'QA HOLDS PERSONAL DATA'
  qa seed; refused 'QA holds personal data'
  qa test; refused 'QA holds personal data'
}
case_sealed_way_out() {
  running; qa down; sealed_state; sed -i '/^networks:/,$d' "$B/tools/docker-compose.qa-sealed.yml"
  qa up "$SHA1"; not_started 'network lan has a way out'
}
case_sealed_new_network() {
  running; qa down; sealed_state; sed -i 's/^    internal: true/    internal: false/' "$B/mnt/qa/stack/commits/$SHA1/docker-compose.prod.yml"
  qa up "$SHA1"; not_started 'network (internal|proxy) has a way out'
}
case_sealed_bad_mode() { running; sealed_state open; qa up "$SHA1"; refused 'bad value for MODE'; }
case_load_dump_refuses() {
  running
  echo "select 1" > "$B/plain.sql"; printf 'PGDMP...' > "$B/a.dump"; ln -s "$B/a.dump" "$B/link.dump"
  qa load-dump; worked
  if calls "$CHANGES"; then note "it changed something"; fi
  qa load-dump "$B/a.dump"; refused 'Add --contains-personal-data'
  qa load-dump "$B/plain.sql" --contains-personal-data; refused 'not a dump'
  qa load-dump "$B/link.dump" --contains-personal-data; refused 'no plain file'
  ANSWER="personal data"; qa load-dump "$B/a.dump" --contains-personal-data; refused 'Nothing was changed'
}
# The mark must be there before the data is: a load that is cut short stays closed.
case_load_dump_cut() {
  running; printf 'PGDMP...' > "$B/a.dump"
  echo "before pg_restore" > "$B/state/kill-at"
  ANSWER="PERSONAL DATA"; qa load-dump "$B/a.dump" --contains-personal-data
  [ "$RC" = 137 ] || note "it was not cut short (exit $RC): $OUT"
  grep -q '^MODE=sealed$' "$B/mnt/qa/stack/state" || note "the data could have been there without the mark"
  qa status; says 'QA HOLDS PERSONAL DATA'
  ANSWER=before-load qa rollback before-load; worked; says 'running on port|Starting QA as it was'
  grep -q '^MODE=normal$' "$B/mnt/qa/stack/state" || note "QA is still closed off"
  qa status; says '^  none'
}
case_test_unfinished() {
  running; qa snapshot one; worked
  edit zfs.json 'x["snapshots"][0]["name"] = "tank/qa@bvqa-test-start"'
  qa up "$SHA1"; refused 'test --restore'
  qa snapshot two; refused 'test --restore'
  qa seed; refused 'test --restore'
  qa terms v1; refused 'test --restore'
  qa terms off; refused 'test --restore'
  qa test; refused 'test --restore'
  qa status; says 'a test did not finish'
}
case_own_snapshot_names() { running; qa snapshot test-start; refused "are QA's own"; qa snapshot before-load; refused "are QA's own"; }

# --- The age and terms check ------------------------------------------------------------------

state_file() { cat "$B/mnt/qa/stack/state"; }
# api_terms URL VERSION: what the API that runs was given; both empty when the check is off.
api_terms() {
  local got
  got=$(python3 -I - "$B/state/docker.json" <<'PY'
import json, sys
api = [c for c in json.load(open(sys.argv[1]))["containers"] if c["name"] == "/bv-qa-api"]
print("|".join(api[0]["environment"].get(k) or "" for k in ("TERMS_URL", "TERMS_VERSION")) if api else "no API")
PY
)
  [ "$got" = "$1|$2" ] || note "the API got '$got' and not '$1|$2'"
}
# A compose file from before the API got the two settings.
no_terms() { sed '/TERMS_URL:/d; /TERMS_VERSION:/d' "$WORK/repo/docker-compose.prod.yml" > "$B/state/served/docker-compose.prod.yml"; }

case_terms() {
  local before other='http://qa.example.net:8080/a%20b/terms.html?lang=en'
  running; before=$(state_file)
  api_terms '' ''
  qa status; worked; says '^Terms +not asked'
  qa terms 2027-01-15; worked; says '2027-01-15'; api_terms https://example.com/terms 2027-01-15
  qa status; worked; says '^Terms +version 2027-01-15, https://example.com/terms$'
  # Another address, then only another version: the address stays.
  qa terms v2 "$other"; worked; api_terms "$other" v2
  qa terms v3; worked; api_terms "$other" v3
  qa down; worked; qa up "$SHA1"; worked; api_terms "$other" v3
  qa up "$SHA2"; worked; api_terms "$other" v3
  qa up "$SHA1"; worked
  qa terms OFF; worked; api_terms '' ''
  [ "$(state_file)" = "$before" ] || note "switched off, the state file is not what it was: $(state_file)"
  qa terms v4; worked; api_terms https://example.com/terms v4
}
case_terms_rollback() {
  running; qa snapshot off; qa terms v1; worked; qa snapshot on; qa terms v2; worked
  ANSWER=on qa rollback on; worked; api_terms https://example.com/terms v1
  ANSWER=off qa rollback off; worked; api_terms '' ''
}
case_terms_stopped() {
  running; qa down; worked
  qa terms v1; worked; says 'next up'
  if calls '^docker compose .* up' >/dev/null; then note "it started QA"; fi
  qa status; says '^Terms +version v1,'
  qa up "$SHA1"; worked; api_terms https://example.com/terms v1
}
case_terms_before_up() { ready; qa terms v1; refused 'first run: bash qa-stack.sh up'; }
case_terms_usage() {
  running
  local c
  for c in "" on "v1 https://example.com/ more" "off https://example.com/"; do
    # shellcheck disable=SC2086
    qa terms $c; refused '^Usage:'; [ "$RC" = 2 ] || note "exit code $RC, not 2"
  done
}
# What the API would not start with, or what a shell or compose could take for more than text.
# shellcheck disable=SC1003,SC2016
case_terms_values() {
  running
  local v
  for v in '' ' ' 'a b' -1 --help 'v/1' "$(printf 'a%.0s' {1..33})" 'é' $'v1\nMODE=sealed' '$(touch '"$B"'/pwned)' '${JWT_SECRET}' "v'1"; do
    qa terms "$v"; refused 'version must be'
  done
  for v in '' example.com/terms ftp://example.com/ https:// https:///terms 'https://exa mple.com/' https://a_b.example/ \
    https://-a.example/ https://example.1/ https://300.1.1.1/ https://user:pw@example.com/ https://example.com:port/ \
    'https://example.com/%zz' 'https://example.com/#x' 'https://example.com/$(touch '"$B"'/pwned)' 'https://example.com/${JWT_SECRET}' \
    'https://example.com/`id`' "https://example.com/'" 'https://example.com/"' 'https://example.com/\' $'https://example.com/\nMODE=sealed'; do
    qa terms v1 "$v"; refused 'address must be'
  done
  for v in https://example.com http://192.0.2.7:81/t https://localhost/ 'https://a-b.example/x_y~z?a=b,c&d'; do
    qa terms v1 "$v"; worked; api_terms "$v" v1
  done
  [ ! -e "$B/pwned" ] || note "a value was executed"
}
case_terms_unsupported() {
  no_terms; running
  qa terms v1; refused 'does not hand.*to the API'
  qa status; says '^Terms +not asked'
  qa terms off; worked
  qa down; qa terms v1; refused 'does not hand.*to the API'
  # The other way round: the check is on, and the next commit cannot do it.
  rm "$B/state/served/docker-compose.prod.yml"
  qa up "$SHA2"; worked; qa terms v1; worked
  no_terms
  qa up "${SHA1//1/3}"; not_started 'does not hand.*to the API'; says 'terms off'
  api_terms https://example.com/terms v1
}
case_terms_half() {
  running
  sed '/TERMS_URL:/d' "$WORK/repo/docker-compose.prod.yml" > "$B/state/served/docker-compose.prod.yml"
  qa up "$SHA2"; worked
  qa terms v1; refused 'does not hand.*to the API'
}
# shellcheck disable=SC2016
case_terms_fixed() {
  ready
  served '${TERMS_VERSION:-}' 'always-this'
  qa up "$SHA1"; not_started 'does not hand.*to the API'
}
case_terms_state_bad() {
  running; qa terms v1; worked
  local good line
  good=$(state_file)
  for line in 'TERMS_VERSION=v 1' 'TERMS_VERSION=' "TERMS_VERSION=\$(touch $B/pwned)" "TERMS_VERSION=v1;touch $B/pwned"; do
    printf '%s\n' "${good/TERMS_VERSION=v1/$line}" > "$B/mnt/qa/stack/state"
    qa up "$SHA1"; refused 'bad value for TERMS_VERSION'
  done
  printf '%s\n' "${good/TERMS_URL=https/TERMS_URL=file}" > "$B/mnt/qa/stack/state"
  qa up "$SHA1"; refused 'bad value for TERMS_URL'
  for line in TERMS_URL TERMS_VERSION; do
    grep -v "^$line=" <<<"$good" > "$B/mnt/qa/stack/state"
    qa up "$SHA1"; refused 'only one of TERMS_URL and TERMS_VERSION'
  done
  [ ! -e "$B/pwned" ] || note "the state file was executed"
}
# The files as the scripts of commit a200d28 wrote them, letter for letter.
case_terms_old_files() {
  running; qa snapshot one; qa down
  printf '%s\n' '# Written by qa-stack.sh init. To change it: destroy, then init again.' \
    DATASET=tank/qa PORT=18080 SUBNET=172.29.253.0/24 > "$B/tools/qa-stack.conf"
  printf '%s\n' "COMMIT=$SHA1" SCHEMA=14 "POSTGRES_IMAGE=postgres@sha256:$(printf 'cd%.0s' {1..32})" MODE=normal > "$B/old-state"
  cp "$B/old-state" "$B/mnt/qa/stack/state"
  sed -i '/^TERMS_/d' "$B/mnt/qa/stack/qa.env"
  qa status; worked; says '^Terms +not asked'
  qa up "$SHA1"; worked; api_terms '' ''
  cmp "$B/old-state" "$B/mnt/qa/stack/state" || note "the state file has another form now"
  qa terms v1; worked; api_terms https://example.com/terms v1
  ANSWER=one qa rollback one; worked; api_terms '' ''
}
case_terms_sealed() {
  running; qa down; sealed_state; qa up "$SHA1"; worked
  qa terms v1; worked; api_terms https://example.com/terms v1; says 'QA HOLDS PERSONAL DATA'
  grep -q '^MODE=sealed$' "$B/mnt/qa/stack/state" || note "QA is open again"
  if grep -q '"/bv-qa-egress"' "$B/state/docker.json"; then note "the egress proxy is there"; fi
}
case_terms_memory() { running; little_memory; qa terms v1; refused 'MB of memory is free'; }
case_cut_terms_on() { running; cut "before ^docker compose .* up" "" terms v1; api_terms https://example.com/terms v1; }
case_cut_terms_started() { running; cut "after ^docker compose .* up" "" terms v1; api_terms https://example.com/terms v1; }
case_cut_terms_off() { running; qa terms v1; cut "before ^docker compose .* up" "" terms off; api_terms '' ''; }

# --- What the ops scripts get as `docker` -----------------------------------------------------

DB_ID=$(printf 'a%.0s' {1..64}) API_ID=$(printf 'b%.0s' {1..64})
shim() {
  : > "$B/state/calls.log"
  OUT=$(python3 -I "$B/tools/qa_shim.py" "$B/bin/docker" "bv-qa-db=$DB_ID" "bv-qa-api=$API_ID" -- "$@" 2>&1); RC=$?
}
shim_refused() { # PATTERN ARGUMENTS...
  local pattern=$1; shift
  shim "$@"
  [ "$RC" = 97 ] || note "not refused ($RC): docker $*"
  grep -Eq -- "$pattern" <<<"$OUT" || note "no line matches '$pattern' in: $OUT"
  if grep '^docker ' "$B/state/calls.log" | grep -v '^docker inspect --type container --format {{.Image}} '; then note "it was passed on"; fi
}
case_shim_passes() {
  shim exec -i -e PGCLIENTENCODING=UTF8 bv-qa-db psql -c 'drop table bottlevault-db'; calls "^docker exec -i -e PGCLIENTENCODING=UTF8 $DB_ID psql -c drop table" >/dev/null || note "exec: $OUT"
  shim logs --since 24h bv-qa-api; calls "^docker logs --since 24h $API_ID$" >/dev/null || note "logs: $OUT"
  shim kill --signal=USR1 bv-qa-api; calls "^docker kill --signal=USR1 $API_ID$" >/dev/null || note "kill: $OUT"
}
# ops_run EXTRA: run_ops of qa-checks.sh by itself, with a script that calls docker.
ops_run() {
  local d
  d=$(mktemp -d "$B/ops.XXXXXX"); mkdir -p "$d/root/stack" "$d/tmp"
  # shellcheck disable=SC2016  # the ops script expands it
  echo 'docker logs "$API_CONTAINER"' > "$d/x.sh"; : > "$B/state/calls.log"
  OUT=$(PATH=$B/bin:$PATH HERE=$B/tools ROOT=$d/root TMP=$d/tmp EXTRA=$1 OPS=$d API_ID=$API_ID bash -c '
    set -euo pipefail
    die() { echo "$*"; exit 1; }; clean() { env -i PATH="$PATH" "$@"; }
    collect_facts() { :; }; guards() { echo "$API_ID bv-qa-api api running"; }
    . "$HERE/qa-checks.sh"
    ops_path() { echo "$OPS/$1"; }
    eval "$EXTRA"
    run_ops x.sh' 2>&1); RC=$?
}
case_ops_filtered() {
  running
  ops_run ''; calls "^docker logs $API_ID$" >/dev/null || note "the filter was not used: $OUT"
  # Not executable, as on a noexec mount: bash would take the real docker.
  ops_run 'chmod() { :; }'
  [ "$RC" = 1 ] || note "it ran without the filter: $OUT"
  grep -q 'programs cannot run from' <<<"$OUT" || note "another reason: $OUT"
  if calls '^docker '; then note "the real docker was called"; fi
}
case_shim_live() {
  shim_refused "not QA's" exec -i bottlevault-db psql
  shim_refused "not QA's" inspect --type container -f x bottlevault-db
  shim_refused "not QA's" logs bottlevault-api
  shim_refused "not QA's" kill --signal=USR1 bottlevault-web
  shim_refused "not QA's" exec -i "$(printf 'c%.0s' {1..64})" psql
}
case_shim_two() { shim_refused 'more than one' logs bv-qa-api bottlevault-api; shim_refused 'more than one' kill --signal=USR1 bv-qa-api bottlevault-web; }
case_shim_no_name() { shim_refused 'without a container' kill --signal=USR1; shim_refused 'without a container' exec -i; shim_refused 'without a command'; }
case_shim_unknown() {
  shim_refused 'with the option --privileged' exec --privileged bv-qa-db sh
  shim_refused 'refused: docker -H' -H tcp://192.0.2.1 ps
  local c
  for c in stop rm restart update cp volume network compose system; do shim_refused "refused: docker $c" "$c" bv-qa-db; done
}
case_shim_kill() { shim_refused 'without --signal' kill bv-qa-api; shim_refused 'another value' kill --signal=KILL bv-qa-api; }
case_shim_run() {
  local ok=(--rm -i --pull never --network none --read-only --user 568:568 --cap-drop ALL --security-opt no-new-privileges:true)
  edit docker.json 'x["containers"].append(dict(x["containers"][0], id="b" * 64, name="/bv-qa-api", image="sha256:qa"))'
  shim_refused "not the QA API's" run "${ok[@]}" sha256:live
  shim_refused 'with the option -v' run "${ok[@]}" -v /:/host sha256:qa
  shim_refused 'with the option --privileged' run "${ok[@]}" --privileged sha256:qa
  shim_refused 'another value' run "${ok[@]}" --network host sha256:qa
  shim_refused 'run without --network' run --rm -i --pull never --read-only --user 568:568 --cap-drop ALL --security-opt no-new-privileges:true sha256:qa
  shim run "${ok[@]}" sha256:qa; calls '^docker run .* sha256:qa$' >/dev/null || note "run: $OUT"
}

# --- The mutants ----------------------------------------------------------------------------
# NAME | FILE | TEXT TO REPLACE (once) | WITH | CASES THAT MUST NOTICE

MUTANTS=$(cat <<'LIST'
root | qa-stack.sh | [ "$(id -u)" = 0 ] || die | true || die | not_root
file_writable | qa-stack.sh | only_root_writes "$f" || die | true || die | script_writable script_not_roots settings_writable
file_link | qa-stack.sh | [[ -f "$f" && ! -L "$f" ]] || die | true || die | settings_link
folder_writable | qa-stack.sh | only_root_writes "$HERE" || die | true || die | folder_writable
parent_writable | qa-stack.sh | if ! only_root_writes "$dir" && | if false && | parent_writable
settings_unknown_line | qa-stack.sh | [ -n "$found" ] || die | [ -n "$found" ] || continue; true || die | settings_not_run
settings_twice | qa-stack.sh | [[ "$seen" != *" $key "* ]] || die | true || die | settings_not_run
settings_value | qa-stack.sh | [[ "$value" =~ ^($found)$ ]] || die | true || die | settings_bad_value
dataset_name | qa-stack.sh | [[ "$DATASET" =~ ^$RE_DATASET$ ]] || die | true || die | dataset_names parent_dataset
mounted | qa-stack.sh | [ "$mounted" = yes ] || die | true || die | not_mounted
mount_source | qa-stack.sh | [ "$mount" = "$DATASET zfs" ] || die | true || die | other_mount
mountpoint_link | qa-stack.sh | [ "$(readlink -f "$mountpoint")" = "$mountpoint" ] || die | true || die | linked_mountpoint
scripts_inside | qa-stack.sh | [[ "$HERE/" != "$mountpoint/"* ]] || die | true || die | scripts_inside
mark | qa-stack.sh | guard_mark() { | guard_mark() { return 0; | live_dataset unmarked_dataset inherited_mark mark_lost_midway
mark_source | qa-stack.sh | [ "$(zfs get -H -o value,source "$PROPERTY" "$DATASET")" = $'qa\tlocal' ] | [[ "$(zfs get -H -o value,source "$PROPERTY" "$DATASET")" == qa* ]] | inherited_mark
alone | qa-stack.sh | guard_alone() { | guard_alone() { return 0; | parent_dataset
init_empty | qa-stack.sh | [ -z "$entries" ] || die | true || die | live_dataset_init
init_history | qa-stack.sh | [ -z "$(own_snapshots)" ] || die | true || die | not_new_dataset
lock | qa-stack.sh | flock -n 9 || die | true || die | two_at_once
host | qa-stack.sh | guard_host() { | guard_host() { collect_facts; return 0; | mount_equal mount_inside mount_above mount_link mount_volume container_name foreign_project live_in_project network_name port_container port_process subnet_network subnet_route
config | qa-stack.sh | guard_config() { | guard_config() { return 0; | link_to_live_late compose_new_service compose_live_path compose_socket compose_host_network compose_privileged compose_port
clean_environment | qa-stack.sh | clean() { env -i | clean() { env | environment
typed | qa-stack.sh | [ "$answer" = "$1" ] || die | true || die | typed typed_rollback
rollback_list | qa-stack.sh | [ "$(newer_than "$1")" = "$2" ] || die | true || die | rollback_list_changed
destroy_list | qa-stack.sh | [ "$(own_snapshots)" = "$snapshots" ] || die | true || die | destroy_list_changed
snapshot_name | qa-stack.sh | [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die | true || die | snapshot_names
outside_changed | qa-stack.sh | if [ "$now" != "$OTHERS" ]; then | if false; then | outside_changed
commit_sha | qa-stack.sh | [[ "$sha" =~ ^$RE_SHA$ ]] || die | true || die | bad_commit
images_first | qa-stack.sh | \|\| die "could not get the $1 image | \|\| true "could not get the $1 image | bad_commit
older_schema | qa-stack.sh | [ "$newest" -lt "$SCHEMA" ] | false | older_schema
postgres_tag | qa-stack.sh | if ! dk image inspect "$image" >/dev/null 2>&1; then | if true; then | postgres_tag
folders | qa-stack.sh | guard_folders() { | guard_folders() { return 0; | link_to_live mount_in_qa
take_down_again | qa-stack.sh |   guard_host\n  guards mine |   collect_facts\n  guards mine | foreign_project_late
memory | qa-stack.sh | [ "$memory" -ge "$MIN_MEMORY_MB" ] || die | true || die | little_memory little_memory_rollback
old_postgres | qa-stack.sh | dk image inspect "$POSTGRES_IMAGE" >/dev/null 2>&1 \|\| dk pull | true \|\| dk pull | rollback_old_postgres
disk | qa-stack.sh | [ "$disk" -ge "$MIN_DISK_MB" ] || die | true || die | little_disk
unanswered | qa-stack.sh | die "could not get a complete answer | true "could not get a complete answer | docker_down
g_name | qa_guards.py | if name.startswith(PROJECT + "-"): | if False: | container_name
g_port_container | qa_guards.py | if args.starting and args.port in host_ports(c): | if False: | port_container
g_workdir | qa_guards.py | if not args.root or os.path.realpath(workdir) != os.path.join(root, "stack"): | if False: | foreign_project
g_foreign_label | qa_guards.py | if not name.startswith(PROJECT + "-"): | if False: | live_in_project
g_network_name | qa_guards.py | if mine != n["Name"].startswith(PROJECT + "_"): | if False: | network_name
g_subnet_network | qa_guards.py | if subnet.version == 4 and subnet.overlaps(block): | if False: | subnet_network
g_subnet_route | qa_guards.py | if route.version == 4 and route.prefixlen > 1 and route.overlaps(block): | if False: | subnet_route
g_port_process | qa_guards.py | if len(words) > 3 and words[3].rpartition(":")[2] == str(args.port): | if False: | port_process
g_path_links | qa_guards.py | how = relation(os.path.realpath(path), root) | how = relation(path, root) | mount_link
g_path_equal | qa_guards.py | return "is"\n | return None\n | mount_equal mount_volume
g_path_inside | qa_guards.py | return "is inside" | return None | mount_inside mount_link
g_path_above | qa_guards.py | return "contains" | return None | mount_above
g_volumes | qa_guards.py | for v in facts["volumes"]: | for v in []: | mount_volume
g_live_edge | qa_guards.py | if block.overlaps(LIVE_EDGE): | if False: | subnet_live_default
g_private | qa_guards.py | or not block.is_private | or False | subnet_public
c_services | qa_guards.py | for key in sorted(set(services) - wanted): | for key in []: | compose_new_service
c_keys | qa_guards.py | "cap_add", "cap_drop", | "cap_add", "cap_drop", "privileged", "network_mode", | compose_privileged compose_host_network
c_bind | qa_guards.py | elif relation(os.path.realpath(source), os.path.join(root, "data")) not in ("is", "is inside"): | elif False: | link_to_live_late compose_live_path compose_socket
c_bind_links | qa_guards.py | elif relation(os.path.realpath(source), | elif relation(source, | link_to_live_late
c_volume | qa_guards.py | if v.get("type") != "bind" or not source.startswith("/"): | if False: | compose_volume
c_ports | qa_guards.py | if ports != wanted: | if False: | compose_port
c_caps | qa_guards.py | if extra_caps: | if False: | compose_capability
c_network_name | qa_guards.py | if net.get("name") != "%s_%s" % (PROJECT, key): | if False: | compose_network_name
c_subnet | qa_guards.py | if len(subnets) != 1 or not subnets[0]: | if not subnets:\n            continue\n        if False: | compose_new_network
c_sealed | qa_guards.py | if args.sealed and not net.get("internal"): | if False: | sealed_way_out sealed_new_network
sealed_option | qa-stack.sh | then extra=(--sealed); fi | then extra=(); fi | sealed_way_out sealed_new_network
sealed_files | qa-stack.sh | then extra+=(-f "$HERE/docker-compose.qa-sealed.yml"); fi | then extra+=(); fi | sealed_up
sealed_bind | qa-stack.sh | if [ "$MODE" = sealed ]; then printf 127.0.0.1; | if false; then printf 127.0.0.1; | sealed_up
sealed_seed | qa-checks.sh | [ "$MODE" = normal ] \|\| die "QA holds personal data. Made-up | true \|\| die "QA holds personal data. Made-up | sealed_up
sealed_test | qa-checks.sh | [ "$MODE" = normal ] \|\| die "QA holds personal data, and | true \|\| die "QA holds personal data, and | sealed_up
sealed_first | qa-checks.sh | then MODE=sealed-lan; else MODE=sealed; fi | then :; else :; fi | load_dump_cut
dump_option | qa-checks.sh | [ "$agreed" = 1 ] \|\| die | true \|\| die | load_dump_refuses
dump_format | qa-checks.sh | [ "$magic" = PGDMP ] \|\| die | true \|\| die | load_dump_refuses
checks_file | qa-stack.sh |       guard_files\n      # shellcheck |       # shellcheck | checks_writable
test_over | qa-stack.sh | guard_test_over() { | guard_test_over() { return 0; | test_unfinished
own_names | qa-stack.sh | [[ "$1" != test-* && "$1" != before-load ]] \|\| die | true \|\| die | own_snapshot_names
s_name | qa_shim.py | if name not in allowed:\n            refuse( | if name not in allowed:\n            return name\n            refuse( | shim_live
s_option | qa_shim.py | refuse("with the option %s" % word) | pass | shim_unknown shim_run
s_value | qa_shim.py | refuse("option %s with another value" % word) | pass | shim_kill shim_run
s_command | qa_shim.py | else:\n        refuse(command) | else:\n        i = 0 | shim_unknown
s_signal | qa_shim.py | if "--signal" not in seen: | if False: | shim_kill
s_needed | qa_shim.py | for need in sorted(RUN_NEEDED - set(seen)): | for need in []: | shim_run
s_image | qa_shim.py | if rest[i] != image: | if False: | shim_run
s_used | qa-checks.sh | [ "$found" = "$shim/docker" ] \|\| die | true \|\| die | ops_filtered
s_two | qa_shim.py | if command != "exec" and len(rest) != i + 1: | if False: | shim_two
terms_version | qa-stack.sh | [[ "$version" =~ ^($RE_TERMS_VERSION)$ ]] \|\| die | true \|\| die | terms_values
terms_url | qa-stack.sh | [[ "$url" =~ ^($RE_TERMS_URL)$ ]] \|\| die | true \|\| die | terms_values
terms_pair | qa-stack.sh | [ "${TERMS_URL:+set}" = "${TERMS_VERSION:+set}" ] | true | terms_state_bad
terms_first_up | qa-stack.sh | [ -n "$COMMIT" ] \|\| die | true \|\| die | terms_before_up
terms_passed_on | qa-stack.sh | guard_terms() { | guard_terms() { return 0; | terms_unsupported terms_half terms_fixed
terms_before | qa-stack.sh |   guard_config\n  started\n |   started\n | terms_unsupported
terms_stored | qa-stack.sh | if [ -n "$TERMS_VERSION" ]; then printf | if false; then printf | terms terms_rollback terms_stopped
terms_memory | qa-stack.sh | then running=1 && check_memory; fi | then running=1; fi | terms_memory
c_terms | qa_guards.py | if (env.get(key) or "") != wanted: | if False: | terms_unsupported terms_half terms_fixed
c_configs | qa_guards.py | if set(k for k, v in item.items() if v) - {"name", "content"}: | if False: | compose_project_file
LIST
)

# --- Running them ---------------------------------------------------------------------------

same_live() {
  live_now > "$B/live-after"
  cmp -s "$B/live-before" "$B/live-after" || note "THE LIVE STACK CHANGED: $(diff "$B/live-before" "$B/live-after" | head -n 5)"
}
run_case() { # NAME DIRECTORY: prints what went wrong, 1 if anything did
  BAD=0
  fresh "$2"
  "case_$1"
  same_live
  rm -rf "${WORK:?}/$2"
  return "$BAD"
}
JOBS=$(( $(nproc) > 1 ? $(nproc) : 2 ))
throttle() { while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n; done; }

ALL=$(declare -F | sed -n 's/^declare -f case_//p')
FAILS=0 COUNT=0

all_cases() {
  local name
  SCRIPTS=$WORK/scripts
  mkdir -p "$SCRIPTS"
  find "$HERE" -maxdepth 1 -type f ! -name 'test-*' ! -name fakes.py ! -name '*.md' ! -name '*.conf' -exec cp {} "$SCRIPTS/" \;
  for name in "$@"; do
    throttle
    (run_case "$name" "$name" > "$WORK/out/$name" 2>&1; echo $? > "$WORK/out/$name.rc") &
  done
  wait
  for name in "$@"; do
    COUNT=$((COUNT + 1))
    if [ "$(cat "$WORK/out/$name.rc" 2>/dev/null)" = 0 ]; then echo "PASS  $name"
    else echo "FAIL  $name"; cat "$WORK/out/$name"; FAILS=$((FAILS + 1)); fi
  done
}

one_mutant() { # NAME FILE OLD NEW CASES: 0 if every case noticed
  local missed="" c
  SCRIPTS=$WORK/mutant-$1
  cp -r "$WORK/scripts" "$SCRIPTS"
  python3 -I - "$SCRIPTS/$2" "$3" "$4" <<'PY' || { echo "the text to replace is not there exactly once"; return 1; }
import sys
f, old, new = sys.argv[1:]
old, new = (t.replace("\\n", "\n").replace("\\|", "|") for t in (old, new))
text = open(f).read()
if text.count(old) != 1:
    sys.exit(1)
open(f, "w").write(text.replace(old, new))
PY
  for c in $5; do
    if run_case "$c" "m-$1-$c" >/dev/null 2>&1; then missed+=" $c"; fi
  done
  rm -rf "$SCRIPTS"
  [ -z "$missed" ] || { echo "not noticed by:$missed"; return 1; }
}
all_mutants() {
  local line name names=""
  mkdir -p "$WORK/scripts"
  while IFS= read -r line; do
    # Fields are split at " | "; "\|" in a field is a plain "|".
    mapfile -t F < <(python3 -I -c 'import re,sys; print("\n".join(re.split(r" \| ", sys.argv[1])))' "$line")
    name=${F[0]}
    if [ $# -gt 0 ] && [[ " $* " != *" $name "* ]]; then continue; fi
    names+=" $name"
    throttle
    (one_mutant "$name" "${F[1]}" "${F[2]}" "${F[3]}" "${F[4]}" > "$WORK/out/m-$name" 2>&1; echo $? > "$WORK/out/m-$name.rc") &
  done <<<"$MUTANTS"
  wait
  for name in $names; do
    COUNT=$((COUNT + 1))
    if [ "$(cat "$WORK/out/m-$name.rc")" = 0 ]; then echo "PASS  without '$name' a test fails"
    else echo "FAIL  without '$name': $(cat "$WORK/out/m-$name")"; FAILS=$((FAILS + 1)); fi
  done
}

MODE=${1:-all}
[ $# -eq 0 ] || shift
case "$MODE" in
  all) # shellcheck disable=SC2086
    all_cases $ALL; all_mutants ;;
  cases) # shellcheck disable=SC2086
    if [ $# -gt 0 ]; then all_cases "$@"; else all_cases $ALL; fi ;;
  mutants) all_cases static >/dev/null; COUNT=0; all_mutants "$@" ;;
  *) echo "usage: $0 [cases|mutants] [name...]" >&2; exit 2 ;;
esac
echo
echo "checks=$COUNT fails=$FAILS"
[ "$FAILS" -eq 0 ]
