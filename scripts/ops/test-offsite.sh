#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
#
# test-offsite.sh — runs offsite-backup.sh and offsite-restore.sh against a
# throwaway Postgres and stand-in S3 storage
#
# Usage (as root, on Linux; a WSL shell works, Git Bash does not):
#   bash scripts/ops/test-offsite.sh [part...]
#   Parts: restore changes storage killed tamper attack key settings (default: all)
#
# The parts run at the same time. Each has its own bucket, database and folders on
# one storage server and one Postgres.
#
# Needs Docker and curl. The storage is VersityGW (Apache-2.0), used for this test
# only: it has users with their own rights, versions and object lock, so it can
# refuse what a real provider would. All data and keys are made up, made here and
# thrown away. Containers, network and volumes get unique names and are removed.
#
# The failures are real ones: a killed storage server, a full disk, a terminated
# pg_dump, a killed script. Where only the moment matters (a photo deleted between
# two steps), a stand-in "docker" command acts at that moment and then runs the
# real one.
set -uo pipefail

[ "$(id -u)" = 0 ] || { echo "run this test as root" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
MIGRATIONS="$ROOT/backend/src/main/resources/db/migration"
STORAGE_IMAGE='versity/versitygw:v1.12.0@sha256:6c597c8e9f7aa4ea25ebc1c414349949d1b385a08eac84705e1ec2a876bb8158'
AGE_URL=https://github.com/FiloSottile/age/releases/download/v1.4.0/age-v1.4.0-linux
AGE_TGZ_AMD64=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
AGE_TGZ_ARM64=2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436

P="bv-test-offsite-$$"
PARTS="${*:-restore changes storage killed tamper attack key settings}"
# A name that no container has, so that a stack on this machine does not matter.
export DB_CONTAINER="$P-none"
export OFFSITE_DOCKER_NETWORK="$P" OFFSITE_TEST_HTTP=1 OFFSITE_TEST_RETRY_SLEEP=1s
TOP=$(mktemp -d) || exit 1
WORK="$TOP"
FULL="$TOP/parts/storage/full"
cleanup() {
  ! mountpoint -q "$FULL" || umount "$FULL"
  docker rm -fv "$P-db" "$P-s3" "$P-storage-slow" "$P-killed-slow" >/dev/null 2>&1
  docker volume rm "$P-s3" >/dev/null 2>&1
  docker network rm "$P" >/dev/null 2>&1
  rm -rf --one-file-system -- "${TOP:?}"
}
trap cleanup EXIT

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1${2:+ ($2)}"; }
same() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected '$2', got '$3'"; fi; }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
refuse() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$what"; else pass "$what"; fi; }
says() { if grep -qi -- "$2" <<<"$OUT"; then pass "$1"; else fail "$1" "it said: $OUT"; fi; }
wait_for() { local end=$((SECONDS + $1)); shift; until "$@" >/dev/null 2>&1; do [ "$SECONDS" -lt "$end" ] || return 1; sleep 0.2; done; }

# --- what the parts share -----------------------------------------------------
case "$(uname -m)" in x86_64) arch=amd64 sum=$AGE_TGZ_AMD64 ;; *) arch=arm64 sum=$AGE_TGZ_ARM64 ;; esac
curl -fsSLo "$TOP/age.tgz" "$AGE_URL-$arch.tar.gz" && echo "$sum  $TOP/age.tgz" | sha256sum -c --quiet \
  || { echo "cannot get age" >&2; exit 1; }
tar -xzf "$TOP/age.tgz" -C "$TOP" || exit 1
"$TOP/age/age-keygen" -o "$TOP/key" 2>/dev/null && "$TOP/age/age-keygen" -o "$TOP/other-key" 2>/dev/null || exit 1
RECIPIENT=$("$TOP/age/age-keygen" -y "$TOP/key")

docker network create "$P" >/dev/null || exit 1
docker run -d --name "$P-db" --network "$P" -e POSTGRES_USER=bottlevault -e POSTGRES_DB=bottlevault \
  -e POSTGRES_PASSWORD=throwaway-test-only postgres:16-alpine >/dev/null || exit 1

# storage NAME [option...] — the gateway on the shared volume.
storage() {
  local name="$1"; shift
  docker run -d --name "$name" --network "$P" -p 127.0.0.1::7070 -v "$P-s3:/data" --entrypoint sh "$STORAGE_IMAGE" \
    -c 'mkdir -p /data/objects /data/versions /data/users; exec versitygw --access test-root --secret test-root-secret "$@" --iam-dir /data/users posix --versioning-dir /data/versions /data/objects' _ "$@" >/dev/null
}
storage "$P-s3" || exit 1
# s3 USER METHOD PATH [curl option...] — one signed request; prints the status code.
s3() {
  local user="$1" method="$2" path="$3"; shift 3
  curl -s -o "$WORK/answer" -w '%{http_code}' --aws-sigv4 aws:amz:us-east-1:s3 --user "$user:$user-secret" \
    -X "$method" "$@" "http://$(docker port "$P-s3" 7070/tcp | head -n 1)$path"
}
wait_for 30 s3 test-root GET / || { docker logs "$P-s3"; exit 1; }
for user in adder reader strong peeker; do
  docker exec "$P-s3" versitygw admin --access test-root --secret test-root-secret --endpoint-url http://127.0.0.1:7070 \
    create-user --access "test-$user" --secret "test-$user-secret" --role user >/dev/null || exit 1
done
# --- the data -----------------------------------------------------------------
DB=bottlevault
sql() { docker exec -i "$P-db" psql -X -U bottlevault -d "$DB" -v ON_ERROR_STOP=1 -qtA "$@"; }
# Over TCP: the image's first-start server listens on the socket only.
wait_for 60 docker exec "$P-db" pg_isready -q -h 127.0.0.1 -U bottlevault -d bottlevault || { echo "Postgres did not start" >&2; exit 1; }
# The app's own SQL migrations, without V8 (Kotlin) and those that build on it.
for v in 1 2 3 4 5 6 7 10 11 12 13; do
  sql < <(cat "$MIGRATIONS"/V"${v}"__*.sql) >/dev/null || { echo "V$v does not apply" >&2; exit 1; }
done
sql <<'SQL' >/dev/null || exit 1
CREATE TABLE flyway_schema_history (installed_rank int PRIMARY KEY, version varchar(50), success boolean NOT NULL);
INSERT INTO flyway_schema_history VALUES (1,'1',true),(2,'9',true),(3,'13',true),(4,'14',false);
INSERT INTO users (id, email, password_hash, display_name) VALUES
  ('a0000000-0000-4000-8000-000000000001','findme.person@example.com','not-a-hash-findme','Findme'),
  ('a0000000-0000-4000-8000-000000000002','second@example.com','not-a-hash',E'Tab\there\nand a \\. line');
SQL
U1=bottles/a0000000-0000-4000-8000-000000000001 U2=bottles/a0000000-0000-4000-8000-000000000002
# photo PATH KB — a made-up photo file with a marker that must never be readable outside.
photo() { mkdir -p "$UPLOADS/$(dirname "$1")" && { printf 'FINDME-PHOTO %s\n' "$1"; head -c $(($2 * 1024)) /dev/urandom; } > "$UPLOADS/$1"; }
# bottle PATH — a bottle that names it, with its size as the app records it.
bottle() {
  sql -v p="$1" -v n="$(stat -c %s "$UPLOADS/$1")" <<<"INSERT INTO bottles (product_id, user_id, notes, image_path, image_bytes)
    SELECT (SELECT id FROM products ORDER BY id LIMIT 1), split_part(:'p', '/', 2)::uuid, E'findme note\\twith a tab\\nCOPY public.bottles (id) FROM stdin;\\n\\\\.', :'p', :'n';"
}

# --- helpers for the parts ----------------------------------------------------
# with FILE NAME=value... — a copy of a settings file with other values.
with() {
  local from="$1" to="$WORK/changed.conf" pair; shift
  cp "$from" "$to"
  for pair in "$@"; do sed -i "/^${pair%%=*}=/d" "$to"; echo "$pair" >> "$to"; done
  echo "$to"
}
backup() { OUT=$(bash "$OPS/offsite-backup.sh" "$@" 2>&1); STATUS=$?; }
# setsid: without a terminal, so that nothing waits for somebody to type.
restore() { OUT=$(setsid -w bash "$OPS/offsite-restore.sh" "$@" 2>&1 </dev/null); STATUS=$?; }
newest() { cat "$SPOOL/last-complete-set"; }
silent_success() { same "$1: exit status" 0 "$STATUS"; same "$1: no output" "" "$OUT"; }
no_new_set() { same "$1: exit status" 1 "$STATUS"; same "$1: one line" 1 "$(wc -l <<<"$OUT" | tr -d ' ')"; same "$1: no set was completed" "$BEFORE" "$(newest)"; }
spooled() { find "$SPOOL" -name '*.age'; }
tables() { sql -c "select format('%I', tablename) from pg_tables where schemaname = 'public' order by 1"; }
all_rows() { local t; for t in $(tables); do echo "== $t"; sql -c "COPY (SELECT x::text FROM $t x ORDER BY 1) TO STDOUT"; done; }
named_photos() { sql -c "select image_path from bottles where image_path is not null order by 1"; }
# A slow storage server on the same data, so that there is a middle to stop in.
slow_storage() {
  storage "$P-$PART-slow" --ingress-bandwidth-limit 200KiB || exit 1
  SLOW="$WORK/slow.conf"; cp -p "$(with "$WORK/backup.conf" S3_ENDPOINT="http://$P-$PART-slow:7070")" "$SLOW"
}
no_hook() { rm -f -- "${SHIM:?}/hook"; }

# prepare PART — a server of its own: scripts, settings, bucket, database, photos.
prepare() {
  PART="$1" WORK="$TOP/parts/$1" BUCKET="copies-$1" DB="part_$1"
  OPS="$WORK/ops" UPLOADS="$WORK/uploads" SPOOL="$WORK/spool" SHIM="$WORK/shim"
  mkdir -p "$OPS" "$UPLOADS" "$SHIM" "$WORK/full" && mkdir -m 700 "$SPOOL" || exit 1
  cp "$HERE/offsite-lib.sh" "$HERE/offsite-backup.sh" "$HERE/offsite-restore.sh" "$TOP/age/age" "$OPS/" || exit 1
  docker exec "$P-db" createdb -U bottlevault -T part_template "$DB" || exit 1
  same "the bucket is made with object lock" 200 "$(s3 test-root PUT "/$BUCKET" -H 'x-amz-bucket-object-lock-enabled: true')"
  lock='<ObjectLockConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><ObjectLockEnabled>Enabled</ObjectLockEnabled><Rule><DefaultRetention><Mode>COMPLIANCE</Mode><Days>30</Days></DefaultRetention></Rule></ObjectLockConfiguration>'
  same "it keeps every object for 30 days" 200 \
    "$(s3 test-root PUT "/$BUCKET?object-lock" -H "Content-MD5: $(printf %s "$lock" | openssl md5 -binary | base64)" -d "$lock")"
  allow() { echo "{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":[\"$1\"]},\"Action\":[$2],\"Resource\":[\"arn:aws:s3:::$BUCKET$3\"]}"; }
  rights="$(allow test-adder '"s3:PutObject"' '/*')"
  rights+=",$(allow test-reader '"s3:GetObject","s3:GetObjectVersion"' '/*')"
  rights+=",$(allow test-reader '"s3:ListBucket","s3:ListBucketVersions"' '')"
  rights+=",$(allow test-strong '"s3:PutObject","s3:DeleteObject"' '/*')"
  rights+=",$(allow test-peeker '"s3:PutObject","s3:GetObject"' '/*')"
  same "each key gets its own rights" 204 "$(s3 test-root PUT "/$BUCKET?policy" -d "{\"Version\":\"2012-10-17\",\"Statement\":[$rights]}")"
  cat > "$WORK/backup.conf" <<E1
# comments and empty lines are fine

S3_ENDPOINT=http://$P-s3:7070
S3_REGION=us-east-1
S3_BUCKET=$BUCKET
S3_ACCESS_KEY_ID=test-adder
S3_SECRET_ACCESS_KEY=test-adder-secret
AGE_RECIPIENT=$RECIPIENT
UPLOADS_DIR=$UPLOADS
SPOOL_DIR=$SPOOL
VOLUME_MB=1
DB_CONTAINER=$P-db
DB_NAME=$DB
API_CONTAINER=$P-no-such-api
E1
  cat > "$WORK/restore.conf" <<E1
S3_ENDPOINT=http://$P-s3:7070
S3_REGION=us-east-1
S3_BUCKET=$BUCKET
S3_ACCESS_KEY_ID=test-reader
S3_SECRET_ACCESS_KEY=test-reader-secret
E1
  chmod 600 "$WORK"/*.conf
  for i in 1 2 3 4 5 6 7; do photo "$U1/photo-$i.jpg" 400; bottle "$U1/photo-$i.jpg"; done
  photo "$U2/early.png" 20; bottle "$U2/early.png"
  sql <<<"UPDATE bottles SET image_bytes = NULL WHERE image_path = '$U2/early.png'" # as before V13
  sql <<<"INSERT INTO bottles (product_id, user_id) SELECT id, 'a0000000-0000-4000-8000-000000000002' FROM products ORDER BY id LIMIT 3"
  photo "$U2/orphan-of-nobody.jpg" 5
  ln -s /etc/hostname "$UPLOADS/$U2/link.jpg"
  chown -R 568:568 "$UPLOADS"
  BEFORE=''
  : > "$SPOOL/last-complete-set"

  # A docker command that writes down its arguments, then runs whatever the hook
  # file says, then the real one.
  cat > "$SHIM/docker" <<E1
#!/bin/bash
printf '%s\n' "\$*" >> "$WORK/docker-arguments"
real=$(command -v docker)
[ ! -r "$SHIM/hook" ] || . "$SHIM/hook"
exec "\$real" "\$@"
E1
  chmod +x "$SHIM/docker"
}

part_restore() {
  echo "== the check before the first night"
  backup "$WORK/backup.conf" --check
  same "--check passes with an add-only key" 0 "$STATUS"
  says "it says what was refused" "listing, reading and deleting were refused"
  backup "$(with "$WORK/backup.conf" S3_ACCESS_KEY_ID=test-strong S3_SECRET_ACCESS_KEY=test-strong-secret)" --check
  same "--check passes with a key that can hide, as every one at Backblaze B2" 0 "$STATUS"
  says "it says what to look at" "a delete by name was accepted"
  refuse "it does not say that deleting was refused" grep -q 'deleting were refused' <<<"$OUT"
  hidden=$(sed -n 's/.* must show \([^ ]*\) as REMOVED OR EXPIRED.*/\1/p' <<<"$OUT")
  restore "$WORK/restore.conf" list
  says "the restore side shows that the bucket kept it" "${hidden:-none} .*REMOVED OR EXPIRED"
  backup "$(with "$WORK/backup.conf" S3_ACCESS_KEY_ID=test-root S3_SECRET_ACCESS_KEY=test-root-secret)" --check
  same "--check fails with a key that can list" 1 "$STATUS"
  says "it says it can list" "can also list"
  backup "$(with "$WORK/backup.conf" S3_ACCESS_KEY_ID=test-peeker S3_SECRET_ACCESS_KEY=test-peeker-secret)" --check
  same "--check fails with a key that can read" 1 "$STATUS"
  says "it says it can read" "can also read"
  # The network goes away right after the upload.
  echo 'case "$*" in *" lsf "*) echo "dial tcp: i/o timeout" >&2; exit 1 ;; esac' > "$SHIM/hook"
  PATH="$SHIM:$PATH" backup "$WORK/backup.conf" --check
  same "--check fails when it cannot tell" 1 "$STATUS"
  says "it says it cannot tell" "could not tell whether this key can list"
  no_hook
  restore "$WORK/restore.conf" check --key "$TOP/key"
  same "a check alone is not a copy" 1 "$STATUS"
  says "the restore side says there is none" "no complete set"

  echo "== backup and restore"
  : > "$WORK/docker-arguments"
  PATH="$SHIM:$PATH" backup "$WORK/backup.conf"
  silent_success "backup"
  FIRST=$(newest)
  [ -n "$FIRST" ] || { echo "no first set; the other checks mean nothing" >&2; exit 1; }
  same "nothing is left in the spool folder" "" "$(spooled)"
  check "the arguments were written down" grep -q pg_dump "$WORK/docker-arguments"
  refuse "no secret is in any docker argument" grep -qE 'test-adder|AGE-SECRET' "$WORK/docker-arguments"
  restore "$WORK/restore.conf" list
  says "the set is listed as complete" "$FIRST  complete"
  same "the photos went into several volumes" 4 "$(docker exec "$P-s3" sh -c "ls /data/objects/$BUCKET/$FIRST" | grep -c '^photos-')"
  restore "$WORK/restore.conf" fetch latest "$WORK/r1" --key "$TOP/key"
  same "restore: exit status" 0 "$STATUS"
  [ "$STATUS" = 0 ] || echo "$OUT"
  refuse "the restore prints no key" grep -qE 'AGE-SECRET|test-reader' <<<"$OUT"
  # The way DEPLOY.md loads a dump.
  docker exec "$P-db" createdb -U bottlevault -T template0 restored \
    && docker exec -i "$P-db" pg_restore -U bottlevault -d restored --no-owner --single-transaction < "$WORK/r1/bottlevault.dump"
  same "the dump loads" 0 $?
  same "every row of every table is equal" "$(all_rows | sha256sum)" "$(DB=restored all_rows | sha256sum)"
  check "rows were compared" test "$(all_rows | wc -l)" -gt 50
  same "every photo is there, and only photos that a bottle names" "$(named_photos)" "$(cd "$WORK/r1/uploads" && find . -type f | sed 's#^\./##' | sort)"
  bad=0; for f in $(named_photos); do cmp -s "$UPLOADS/$f" "$WORK/r1/uploads/$f" || bad=$((bad + 1)); done
  same "every byte of every photo is equal" 0 "$bad"
  same "nothing else is in the folder" "bottlevault.dump summary.txt uploads" "$(ls -A "$WORK/r1" | tr '\n' ' ' | sed 's/ $//')"
  check "the summary names the schema version" grep -qx 'schema 13' "$WORK/r1/summary.txt"
  check "the summary counts the rows" grep -qx 'table bottles 11' "$WORK/r1/summary.txt"
  docker exec "$P-db" dropdb -U bottlevault restored

  echo "== nothing readable is in the storage"
  docker exec "$P-s3" sh -c "cd /data && tar -cf - objects/$BUCKET \$(ls -d versions/$BUCKET 2>/dev/null)" > "$WORK/storage.tar"
  check "the storage was read" test "$(stat -c %s "$WORK/storage.tar")" -gt 2000000
  for text in findme FINDME-PHOTO example.com a0000000-0000 bottles/ PGDMP orphan 'COPY public' password_hash; do
    refuse "not in it: $text" grep -qa -- "$text" "$WORK/storage.tar"
  done
  same "object names say nothing but time, kind and number" "" \
    "$(docker exec "$P-s3" sh -c "cd /data/objects/$BUCKET && find . -type f" | grep -vE '^\./[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}/(start|db|manifest|photos-[0-9]{4})\.age$')"
  # An empty file is the mark of the one object the strong key deleted above.
  same "every object is encrypted" "" \
    "$(docker exec "$P-s3" sh -c 'cd "/data/objects/$1" && for f in */*; do [ ! -s "$f" ] || [ "$(head -c 21 "$f")" = age-encryption.org/v1 ] || echo "$f"; done' _ "$BUCKET")"

  echo "== the add-only key and the lock"
  O="/$BUCKET/$FIRST/db.age"
  same "it cannot read" 403 "$(s3 test-adder GET "$O")"
  same "it cannot list" 403 "$(s3 test-adder GET "/$BUCKET?list-type=2")"
  same "it cannot delete" 403 "$(s3 test-adder DELETE "$O")"
  s3 test-root GET "/$BUCKET?versions&prefix=$FIRST/db.age" >/dev/null
  version=$(grep -o '<VersionId>[^<]*' "$WORK/answer" | head -n 1 | cut -d'>' -f2)
  check "the object has a version" test -n "$version"
  same "it cannot delete a version" 403 "$(s3 test-adder DELETE "$O?versionId=$version")"
  same "not even the owner can, while it is locked" 403 "$(s3 test-root DELETE "$O?versionId=$version")"
  same "the restore key cannot add" 403 "$(s3 test-reader PUT "/$BUCKET/x" -d x)"
  same "nor delete" 403 "$(s3 test-reader DELETE "$O")"
}

part_changes() {
  echo "== photos that come and go during the backup"
  photo "$U1/added.jpg" 30; photo "$U1/short-lived.jpg" 30
  # Before the first dump, both get a bottle; right after it, one is deleted.
  cat > "$SHIM/hook" <<E1
case "\$*" in *' pg_dump '*)
  n=\$(cat "$WORK/dumps" 2>/dev/null || echo 0); echo \$((n + 1)) > "$WORK/dumps"
  if [ "\$n" = 0 ]; then
    "\$real" exec "$P-db" psql -X -q -U bottlevault -d $DB -c "INSERT INTO bottles (product_id, user_id, image_path) SELECT p.id, 'a0000000-0000-4000-8000-000000000001', '$U1/' || f || '.jpg' FROM (SELECT id FROM products LIMIT 1) p, unnest(ARRAY['added','short-lived']) f" >/dev/null
    "\$real" "\$@"; status=\$?
    rm -f -- "${UPLOADS:?}/${U1:?}/short-lived.jpg"
    "\$real" exec "$P-db" psql -X -q -U bottlevault -d $DB -c "DELETE FROM bottles WHERE image_path like '%short-lived%'" >/dev/null
    exit \$status
  fi ;;
esac
E1
  PATH="$SHIM:$PATH" backup "$WORK/backup.conf"
  silent_success "backup while photos change"
  same "the dump was taken again, once" 2 "$(cat "$WORK/dumps")"
  no_hook
  restore "$WORK/restore.conf" fetch latest "$WORK/r2" --key "$TOP/key"
  same "it restores" 0 "$STATUS"
  check "the photo added meanwhile is there" cmp "$UPLOADS/$U1/added.jpg" "$WORK/r2/uploads/$U1/added.jpg"
  refuse "the deleted one is not" test -e "$WORK/r2/uploads/$U1/short-lived.jpg"

  echo "== a missing and a damaged photo"
  mv "$UPLOADS/$U1/photo-3.jpg" "$WORK/photo-3"; cp -p "$UPLOADS/$U1/photo-4.jpg" "$WORK/photo-4"
  truncate -s 1000 "$UPLOADS/$U1/photo-4.jpg"
  BEFORE=$(newest)
  backup "$WORK/backup.conf"
  same "exit status 3" 3 "$STATUS"
  says "it counts them" "1 photo(s) that the database names are missing and 1 have the wrong size"
  says "it names the file" "photo-3.jpg photo-4.jpg"
  refuse "but not the user" grep -q a0000000 <<<"$OUT"
  refuse "the copy is made all the same" test "$BEFORE" = "$(newest)"
  restore "$WORK/restore.conf" fetch latest "$WORK/r3" --key "$TOP/key"
  same "it can be restored" 0 "$STATUS"
  says "and says what was lost before" "2 photo(s) were already missing or damaged"
  mv "$WORK/photo-3" "$UPLOADS/$U1/photo-3.jpg"; cp -p "$WORK/photo-4" "$UPLOADS/$U1/photo-4.jpg"

  echo "== a dump that fails or is cut short"
  BEFORE=$(newest)
  echo 'case "$*" in *" pg_dump "*) "$real" "$@" | head -c 20000; exit 0 ;; esac' > "$SHIM/hook"
  PATH="$SHIM:$PATH" backup "$WORK/backup.conf"
  no_new_set "a dump cut short without an error"
  says "a dump cut short without an error: it says so" "dump failed or is cut short"
  no_hook
  # A lock makes pg_dump wait, so that it can be terminated in the middle.
  sql <<<"BEGIN; LOCK TABLE users IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(8); COMMIT;" >/dev/null &
  locker=$!
  wait_for 20 sh -c "docker exec $P-db psql -X -U bottlevault -d postgres -qtA -c \"select pg_terminate_backend(pid) from pg_stat_activity where datname = '$DB' and application_name = 'pg_dump' and wait_event_type = 'Lock'\" | grep -q t" &
  killer=$!
  backup "$WORK/backup.conf"
  wait "$killer"; same "pg_dump was terminated" 0 $?
  no_new_set "a dump that is terminated"
  says "a dump that is terminated: it says so" "dump failed or is cut short"
  wait "$locker"
  backup "$(with "$WORK/backup.conf" DB_CONTAINER="$P-none")"
  no_new_set "no database container"
  # A database container that has been taken over must not get a command run here.
  echo "case \"\$*\" in *pg_database_size*) echo 'BASH_VERSINFO[\$(touch $WORK/executed)]'; exit 0 ;; esac" > "$SHIM/hook"
  PATH="$SHIM:$PATH" backup "$WORK/backup.conf"
  no_new_set "a database that answers with a command"
  says "a database that answers with a command: it says so" "gave no size"
  refuse "a database that answers with a command: it is not run" test -e "$WORK/executed"
  no_hook
  docker exec "$P-db" createdb -U bottlevault -T "$DB" empty_one && DB=empty_one sql <<<"DELETE FROM users"
  backup "$(with "$WORK/backup.conf" DB_NAME=empty_one)"
  no_new_set "a database without users"
  says "a database without users: it asks" "is it the right one"
}

part_storage() {
  echo "== a full disk"
  mount -t tmpfs -o size=1500k,mode=0700 tmpfs "$FULL" || exit 1
  backup "$(with "$WORK/backup.conf" SPOOL_DIR="$FULL")"
  no_new_set "a disk with too little room"
  says "a disk with too little room: it says how much" "MB free"
  # One that fills up after it was asked.
  mkdir "$WORK/liar"; printf '#!/bin/sh\necho; echo "x 9 9 99999999 1%% /"\n' > "$WORK/liar/df"; chmod +x "$WORK/liar/df"
  dd if=/dev/zero of="$FULL/ballast" bs=1k count=900 2>/dev/null
  PATH="$WORK/liar:$PATH" backup "$(with "$WORK/backup.conf" SPOOL_DIR="$FULL")"
  no_new_set "a disk that fills up"
  says "a disk that fills up: it says so" "no space left"
  same "a disk that fills up: nothing is left" "ballast lock" "$(ls "$FULL" | tr '\n' ' ' | sed 's/ $//')"

  echo "== the storage"
  backup "$(with "$WORK/backup.conf" S3_SECRET_ACCESS_KEY=wrong-secret-value)"
  no_new_set "a wrong secret"
  says "a wrong secret: it says so" "refused the key"
  refuse "a wrong secret: it does not print it" grep -q wrong-secret-value <<<"$OUT"
  backup "$(with "$WORK/backup.conf" S3_BUCKET=no-such-bucket)"
  no_new_set "a wrong bucket"
  backup "$(with "$WORK/backup.conf" S3_ENDPOINT=http://no-such-host.invalid:7070)"
  no_new_set "no network"
  says "no network: it says so" "cannot be reached"

  slow_storage
  bash "$OPS/offsite-backup.sh" "$SLOW" > "$WORK/partial.out" 2>&1 &
  run=$!
  wait_for 60 test -s "$SPOOL/photos.age"; sleep 3
  docker rm -f "$P-$PART-slow" >/dev/null
  wait "$run"; STATUS=$?; OUT=$(cat "$WORK/partial.out")
  no_new_set "the storage dies during an upload"
  says "the storage dies during an upload: it says so" "cannot be reached"
  same "nothing is left in the spool folder" "" "$(spooled)"
  restore "$WORK/restore.conf" list
  says "the unfinished set is listed as incomplete" "INCOMPLETE"
}

part_killed() {
  echo "== a run that is still going, and one that is killed"
  slow_storage
  bash "$OPS/offsite-backup.sh" "$SLOW" > "$WORK/killed.out" 2>&1 &
  run=$!
  wait_for 60 test -s "$SPOOL/photos.age"; sleep 2
  backup "$WORK/backup.conf"
  no_new_set "a second run"
  says "a second run: it says why" "still going"
  kill -KILL "$run"; wait "$run" 2>/dev/null
  left=$(find /dev/shm -maxdepth 1 -name "bv-offsite.$run.*")
  check "it kept its notes in memory" test -n "$left"
  check "the killed run left something to look at" test -n "$(spooled)"
  same "all of it is encrypted" "" "$(for f in $(spooled); do [ ! -s "$f" ] || [ "$(head -c 21 "$f")" = age-encryption.org/v1 ] || echo "$f"; done)"
  refuse "nothing readable is on the disk or in memory files" grep -rqaE 'FINDME-PHOTO|findme|a0000000-0000|PGDMP|test-adder' "$SPOOL" $left
  docker rm -f "$P-$PART-slow" >/dev/null
  check "its last child ends" wait_for 120 flock -n "$SPOOL/lock" true
  for f in $left; do rm -f -- "${f:?}"; done
  backup "$WORK/backup.conf"
  silent_success "the next run"
  refuse "the next run: a new set is complete" test "$BEFORE" = "$(newest)"
  same "the next run: it leaves nothing behind" "" "$(spooled)"
}

part_tamper() {
  backup "$WORK/backup.conf"; FIRST=$(newest)
  photo "$U1/later.jpg" 40; bottle "$U1/later.jpg"
  backup "$WORK/backup.conf"
  echo "== changed, cut short and swapped objects"
  restore "$WORK/restore.conf" fetch "$(newest)" "$WORK/good" --key "$TOP/key"
  same "the set is good to begin with" 0 "$STATUS"
  SET=$(newest)
  in_storage() { docker exec "$P-s3" sh -c "cd /data/objects/$BUCKET && $1"; }
  # tampered DESCRIPTION OBJECT COMMAND WORDS — changes it, expects a refusal, puts it back.
  N=0
  tampered() {
    in_storage "cp -p $SET/$2 /data/kept-$BUCKET && $3" || fail "$1: could not be set up"
    N=$((N + 1))
    restore "$WORK/restore.conf" fetch "$SET" "$WORK/bad-$N" --key "$TOP/key"
    same "$1: refused" 1 "$STATUS"
    says "$1: it says so" "$4"
    same "$1: nothing is left behind" "" "$(ls -A "$WORK/bad-$N" 2>/dev/null)"
    in_storage "cat /data/kept-$BUCKET > $SET/$2"
  }
  changed="printf XXXX | dd bs=1 seek=5000 conv=notrunc 2>/dev/null of=$SET"
  near_end="\$((\$(wc -c < /data/kept-$BUCKET) - 30))"
  tampered "a changed dump" db.age "$changed/db.age" "changed, cut short or swapped"
  tampered "a changed photo volume" photos-0002.age "$changed/photos-0002.age" "changed, cut short or swapped"
  tampered "a changed manifest" manifest.age "printf XXXX | dd bs=1 seek=$near_end conv=notrunc 2>/dev/null of=$SET/manifest.age" "damaged or was changed"
  tampered "a dump cut short" db.age "head -c 9000 /data/kept-$BUCKET > $SET/db.age" "wrong size"
  tampered "a manifest cut short" manifest.age "head -c $near_end /data/kept-$BUCKET > $SET/manifest.age" "damaged or was changed"
  tampered "another night's dump" db.age "cat $FIRST/db.age > $SET/db.age" "of the wrong size\|swapped"
  tampered "two volumes swapped" photos-0001.age "cat $SET/photos-0002.age > $SET/photos-0001.age" "of the wrong size\|swapped"
  tampered "another night's manifest" manifest.age "cat $FIRST/manifest.age > $SET/manifest.age" "belongs to another set"
  in_storage "mv $SET/photos-0001.age /data/kept-$BUCKET"
  restore "$WORK/restore.conf" check --key "$TOP/key"
  same "a missing object fails the check" 1 "$STATUS"
  in_storage "mv /data/kept-$BUCKET $SET/photos-0001.age"

}

part_attack() {
  backup "$WORK/backup.conf"
  SET=$(newest)
  restore "$WORK/restore.conf" fetch "$SET" "$WORK/good" --key "$TOP/key"
  echo "== an attacker with the server's key"
  sleep 1.1; MOMENT=$(date -u '+%Y-%m-%d %H:%M:%S'); sleep 1.1
  echo "forged" | "$OPS/age" --encrypt --recipient "$RECIPIENT" > "$WORK/forged"
  same "can put a new version over an old name" 200 "$(s3 test-adder PUT "/$BUCKET/$SET/db.age" --data-binary "@$WORK/forged" -H "Content-MD5: $(openssl md5 -binary "$WORK/forged" | base64)")"
  restore "$WORK/restore.conf" fetch "$SET" "$WORK/forged-restore" --key "$TOP/key"
  same "which is refused" 1 "$STATUS"
  restore "$WORK/restore.conf" list
  says "and listed" "$SET .*WRITTEN MORE THAN ONCE"
  restore "$WORK/restore.conf" fetch "$SET" "$WORK/as-of" --key "$TOP/key" --as-of "$MOMENT"
  same "--as-of restores what was there before" 0 "$STATUS"
  check "to the byte" diff -r "$WORK/good" "$WORK/as-of"
  for object in manifest.age db.age photos-0001.age; do
    same "a key that can hide hides $object" 204 "$(s3 test-strong DELETE "/$BUCKET/$SET/$object")"
  done
  restore "$WORK/restore.conf" fetch "$SET" "$WORK/hidden" --key "$TOP/key"
  same "the set is no longer complete" 1 "$STATUS"
  restore "$WORK/restore.conf" fetch latest "$WORK/unhidden" --key "$TOP/key" --as-of "$MOMENT"
  same "--as-of restores it all the same" 0 "$STATUS"
  check "to the byte again" diff -r "$WORK/good" "$WORK/unhidden"
}

part_key() {
  backup "$WORK/backup.conf"; FIRST=$(newest)
  echo "== the private key"
  restore "$WORK/restore.conf" fetch "$FIRST" "$WORK/wrong" --key "$TOP/other-key"
  same "the wrong key is refused" 1 "$STATUS"
  says "it says it is the wrong key" "wrong key"
  restore "$WORK/restore.conf" fetch "$FIRST" "$WORK/wrong" --key "$WORK/restore.conf"
  same "a file without a key is refused" 2 "$STATUS"
  restore "$WORK/restore.conf" fetch "$FIRST" "$WORK/wrong"
  same "without a terminal there is no prompt" 2 "$STATUS"
  { sleep 4; tail -n 1 "$TOP/key"; sleep 1; } | script -qec "bash $OPS/offsite-restore.sh $WORK/restore.conf fetch $FIRST $WORK/prompted" /dev/null > "$WORK/prompt.out" 2>&1
  check "the key can be typed" test -s "$WORK/prompted/bottlevault.dump"
  check "the prompt warns" grep -q 'must not be stored on the server' "$WORK/prompt.out"
  refuse "what was typed is not shown" grep -q 'AGE-SECRET-KEY-PQ-1' "$WORK/prompt.out"
  DB_CONTAINER="$P-db" restore "$WORK/restore.conf" check --key "$TOP/key"
  same "a key file is refused where BottleVault runs" 2 "$STATUS"
  : > "$WORK/docker-arguments"
  PATH="$SHIM:$PATH" restore "$WORK/restore.conf" check --key "$TOP/key"
  check "the restore's arguments were written down" grep -q lsf "$WORK/docker-arguments"
  refuse "no secret is in any of them" grep -qE 'test-reader|AGE-SECRET' "$WORK/docker-arguments"

  echo "== is a fresh copy there?"
  backup "$WORK/backup.conf"
  restore "$WORK/restore.conf" check --key "$TOP/key"
  same "a fresh copy passes" 0 "$STATUS"
  says "it was opened" "This private key opens it"
  restore "$WORK/restore.conf" check --no-key
  same "so it does without the key" 0 "$STATUS"
  mkdir "$WORK/later"; date=$(command -v date)
  printf '#!/bin/sh\n[ "$*" = +%%s ] && exec %s -d "+40 hours" +%%s\nexec %s "$@"\n' "$date" "$date" > "$WORK/later/date"; chmod +x "$WORK/later/date"
  PATH="$WORK/later:$PATH" restore "$WORK/restore.conf" check --no-key
  same "40 hours later it fails" 1 "$STATUS"
  says "it says why" "No newer copy has arrived"
  PATH="$WORK/later:$PATH" restore "$WORK/restore.conf" check --no-key --max-age 48
  same "unless 48 hours are allowed" 0 "$STATUS"

  echo "== a set from the future"
  docker exec "$P-s3" sh -c "cd /data/objects/$BUCKET && cp -a $FIRST 20990101T000000Z-00000000"
  restore "$WORK/restore.conf" check --no-key
  same "it fails the check" 1 "$STATUS"
  restore "$WORK/restore.conf" fetch latest "$WORK/future" --key "$TOP/key"
  same "it is not taken for the latest" 1 "$STATUS"
  says "it says why" "dated in the future"
  restore "$WORK/restore.conf" fetch "$FIRST" "$WORK/named" --key "$TOP/key"
  same "a set that is named can still be fetched" 0 "$STATUS"
}

part_settings() {
  backup "$WORK/backup.conf"
  echo "== the restore folder"
  mkdir "$WORK/r1"; echo mine > "$WORK/r1/mine"
  restore "$WORK/restore.conf" fetch latest "$WORK/r1" --key "$TOP/key"
  same "a folder with files is refused" 2 "$STATUS"
  check "and left alone" test -s "$WORK/r1/mine"
  mv "$OPS/age" "$WORK/age-aside"
  restore "$WORK/restore.conf" fetch latest "$WORK/r5" --key "$TOP/key"
  same "without age beside it, the script fetches it" 0 "$STATUS"
  mv "$WORK/age-aside" "$OPS/age"

  echo "== the settings file"
  bad_settings() { # DESCRIPTION FILE
    backup "$2"
    same "refused: $1" 2 "$STATUS"
  }
  f=$(with "$WORK/backup.conf"); chmod 640 "$f"; bad_settings "one that others can read" "$f"; chmod 600 "$f"
  chown 568 "$f"; bad_settings "one of another user" "$f"; chown 0 "$f"
  bad_settings "an unknown name" "$(with "$WORK/backup.conf" 'PATH=/tmp')"
  bad_settings "a command" "$(with "$WORK/backup.conf" "S3_REGION=\$(touch\${IFS}$WORK/executed)")"
  echo "touch $WORK/executed" > "$WORK/changed.conf"; bad_settings "a line that is a command" "$WORK/changed.conf"
  refuse "nothing in it was executed" test -e "$WORK/executed"
  bad_settings "a quoted value" "$(with "$WORK/backup.conf" 'S3_REGION="us-east-1"')"
  bad_settings "a private key as the public one" "$(with "$WORK/backup.conf" "AGE_RECIPIENT=$(tail -n 1 "$TOP/key")")"
  bad_settings "a missing value" "$(with "$WORK/backup.conf" 'S3_BUCKET=')"
  OFFSITE_TEST_HTTP='' bad_settings "storage without TLS" "$WORK/backup.conf"
  ln -s "$WORK/backup.conf" "$WORK/link.conf"; bad_settings "a link" "$WORK/link.conf"
  chmod 755 "$SPOOL"; bad_settings "a spool folder that is open to others" "$WORK/backup.conf"; chmod 700 "$SPOOL"
  printf '#!/bin/sh\ntouch %s\n' "$WORK/executed" > "$WORK/fake-age"; chmod +x "$WORK/fake-age"
  bad_settings "another program in place of age" "$(with "$WORK/backup.conf" "AGE_BIN=$WORK/fake-age")"
  refuse "it was not run" test -e "$WORK/executed"
}

# --- run them -----------------------------------------------------------------
for part in $PARTS; do
  declare -F "part_$part" >/dev/null || { echo "there is no part '$part'" >&2; exit 2; }
done
docker exec "$P-db" createdb -U bottlevault -T bottlevault part_template || exit 1
for part in $PARTS; do
  # The last line tells a part that ended early from one that is finished.
  (trap - EXIT; SECONDS=0; prepare "$part"; "part_$part"; echo "finished $part in $SECONDS s") > "$TOP/$part.log" 2>&1 &
done
wait
for part in $PARTS; do
  echo "=== $part"
  cat "$TOP/$part.log"
  tail -n 1 "$TOP/$part.log" | grep -q "^finished $part " || echo "FAIL  part $part did not finish" | tee -a "$TOP/$part.log"
done
cat "$TOP"/*.log > "$TOP/all"
checks=$(grep -cE '^(PASS|FAIL)  ' "$TOP/all") fails=$(grep -c '^FAIL  ' "$TOP/all")
echo
if [ "$fails" -gt 0 ]; then grep '^FAIL  ' "$TOP/all"; echo "$fails of $checks check(s) failed"; exit 1; fi
echo "all $checks checks passed"
