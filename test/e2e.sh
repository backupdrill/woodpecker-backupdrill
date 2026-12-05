#!/bin/sh
# End-to-end check of the image, run by hand before a release:
#   1. for PostgreSQL 15 to 18: the plugin backs up a seeded table into a MinIO
#      bucket with the matching pg_dump, the manifest records the table's
#      grants to anon, authenticated and service_role, and the dump restores
#      onto a server of the same version (pg_restore runs from the image, as a
#      user would);
#   2. Auth users: a database with Supabase-shaped auth tables, backed up with
#      two schemas, gets an auth.dump with both tables and without the pending
#      reset token, and the manifest lists both schemas' tables; auth: off
#      leaves it out; auth: on fails the step with 3 when there are no Auth
#      tables but still writes the database snapshot; a BACKUPDRILL_AUTH set
#      outside the settings changes nothing;
#   3. a wrong password fails the step without printing the password, and the
#      ping_url gets its start and fail pings;
#   4. when the server version is unknown, the CLI dumps nothing even though
#      the database is reachable (the plugin never guesses a pg_dump);
#   5. a missing setting, schema names that aren't plain lower-case names
#      (upper case, a pattern, $, a no-break space), an auth value the CLI
#      doesn't know, and auth: on together with auth in schemas are refused
#      without printing the values;
#   6. a server older than PostgreSQL 11 gets nothing dumped and a message that
#      says why.
# Everything runs on a Docker network with no route out, so a run that tried to
# download something would fail. Needs Docker. Removes the containers and the
# network it creates; the image under test is left alone.
#
#   docker build -t woodpecker-backupdrill:test .
#   IMAGE=woodpecker-backupdrill:test test/e2e.sh
set -eu

image=${IMAGE:-woodpecker-backupdrill:test}
postgres_versions=${POSTGRES_VERSIONS:-15 16 17 18}
old_postgres_version=${OLD_POSTGRES_VERSION:-10}
# MinIO no longer publishes images on Docker Hub; Chainguard builds it from source.
minio_image=${MINIO_IMAGE:-cgr.dev/chainguard/minio:latest}
mc_image=${MC_IMAGE:-cgr.dev/chainguard/minio-client:latest}

run_id=wpbd-e2e-$$
network=$run_id
postgres=$run_id-postgres
minio=$run_id-minio
pings=$run_id-pings
log_dir=$(mktemp -d)

random() { od -An -N12 -tx1 /dev/urandom | tr -d ' \n'; }
postgres_password=$(random)
minio_user=e2e$(random)
minio_password=$(random)

cleanup() {
  docker rm -f "$postgres" "$minio" "$pings" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$log_dir"
}
trap cleanup EXIT INT TERM

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

mc() {
  docker run --rm --network "$network" \
    -e "MC_HOST_e2e=http://$minio_user:$minio_password@$minio:9000" "$mc_image" "$@"
}

retry() {
  tries=0
  until "$@" >/dev/null 2>&1; do
    tries=$((tries + 1))
    [ "$tries" -lt 30 ] || fail "timed out waiting for: $*"
    sleep 1
  done
}

psql_in() {
  docker exec "$postgres" psql -q -At -U postgres -v ON_ERROR_STOP=1 "$@"
}

start_postgres() {
  docker rm -f "$postgres" >/dev/null 2>&1 || true
  docker run -d --name "$postgres" --network "$network" \
    -e POSTGRES_PASSWORD="$postgres_password" "postgres:$1-alpine" >/dev/null
  retry psql_in -h 127.0.0.1 -c "select 1"
  # The Supabase API roles, each with different access to the table, so the
  # manifest has to tell them apart. There is no auth schema: a plain Postgres
  # has no Auth users to back up.
  psql_in -c "
    create table public.todos (id serial primary key, title text not null);
    insert into public.todos (title) select 'task ' || n from generate_series(1, 250) as n;
    analyze public.todos;
    create role anon nologin;
    create role authenticated nologin;
    create role service_role nologin;
    grant select on public.todos to anon;
    grant select, insert on public.todos to authenticated;"
}

# Fetches the manifest.json of the newest snapshot under a project name.
fetch_manifest() {
  key=$(mc ls --recursive "e2e/backups/backupdrill/$1/" | sed -n 's/.* \([^ ]*\/manifest\.json\)$/\1/p' | tail -n 1)
  [ -n "$key" ] || fail "no manifest.json for $1"
  mc cat "e2e/backups/backupdrill/$1/$key"
}

# Runs a check on a manifest given on stdin, with the image's Node.js. The
# check is the body of a function of the parsed manifest that returns an error
# message, or nothing when the manifest is as expected.
check_manifest() {
  docker run -i --rm --network none --entrypoint node "$image" -e "
    const manifest = JSON.parse(require('fs').readFileSync(0, 'utf8'));
    const error = ((m) => { $1 })(manifest);
    if (error) { console.error(error); process.exit(1); }
  "
}

# Runs the plugin image the way the Woodpecker docker backend does: settings
# arrive as PLUGIN_* variables. Values are passed by name so they stay out of argv.
# Arguments are extra docker run options.
run_plugin() {
  docker run --rm --network "$network" "$@" \
    -e PLUGIN_DATABASE_URL -e PLUGIN_PROJECT_NAME -e PLUGIN_SCHEMAS -e PLUGIN_AUTH -e PLUGIN_S3_ENDPOINT -e PLUGIN_S3_REGION \
    -e PLUGIN_S3_BUCKET -e PLUGIN_S3_ACCESS_KEY_ID -e PLUGIN_S3_SECRET_ACCESS_KEY "$image"
}

# --internal: no route out of this network.
docker network create --internal "$network" >/dev/null
docker run -d --name "$minio" --network "$network" \
  -e MINIO_ROOT_USER="$minio_user" -e MINIO_ROOT_PASSWORD="$minio_password" \
  "$minio_image" server /data >/dev/null
retry mc mb e2e/backups

export PLUGIN_DATABASE_URL="postgresql://postgres:$postgres_password@$postgres:5432/postgres"
export PLUGIN_S3_ENDPOINT="http://$minio:9000"
export PLUGIN_S3_REGION=us-east-1
export PLUGIN_S3_BUCKET=backups
export PLUGIN_S3_ACCESS_KEY_ID="$minio_user"
export PLUGIN_S3_SECRET_ACCESS_KEY="$minio_password"

for version in $postgres_versions; do
  echo "== 1. backup and restore, PostgreSQL $version"
  start_postgres "$version"
  # The image has pg_dump 16 to 18; older servers get 16.
  expected_major=$((version < 16 ? 16 : version))
  export PLUGIN_PROJECT_NAME="pg$version"

  status=0
  run_plugin >"$log_dir/backup.log" 2>&1 || status=$?
  cat "$log_dir/backup.log"
  [ "$status" -eq 0 ] || fail "backup exited with $status"
  grep -q "pg_dump (PostgreSQL) $expected_major\." "$log_dir/backup.log" ||
    fail "expected pg_dump $expected_major for PostgreSQL $version"

  mc ls --recursive "e2e/backups/backupdrill/pg$version/" >"$log_dir/bucket.txt"
  cat "$log_dir/bucket.txt"
  for file in dump.pgcustom manifest.json RECOVERY.md; do
    grep -q "/$file\$" "$log_dir/bucket.txt" || fail "$file missing from the bucket"
  done
  dump_key=$(sed -n 's/.* \([^ ]*\/dump\.pgcustom\)$/\1/p' "$log_dir/bucket.txt")

  # With the grants in the manifest, a restore gives each role the access it
  # had here instead of Supabase's old defaults.
  fetch_manifest "pg$version" | check_manifest '
    const todos = (m.database.grants || []).find((g) => g.kind === "table" && g.schema === "public" && g.name === "todos");
    if (!todos) return "the manifest has no grants for public.todos";
    const got = JSON.stringify(["anon", "authenticated", "service_role"].map((role) => [...(todos.privileges[role] || [])].sort()));
    const want = JSON.stringify([["SELECT"], ["INSERT", "SELECT"], []]);
    if (got !== want) return "grants on public.todos: " + got + ", expected " + want;
    if (m.auth?.status !== "skipped" || m.auth?.reason !== "no_auth_schema") return "auth: " + JSON.stringify(m.auth);
  ' || fail "unexpected manifest for PostgreSQL $version"

  # Restore into a new database on the same server with the image's pg_restore
  # of the dump's major, in one transaction that stops at the first error, like
  # `backupdrill restore`. The dump creates schema public itself, so the target
  # starts without it.
  psql_in -c "create database restored"
  psql_in -d restored -c "drop schema public"
  mc cat "e2e/backups/backupdrill/pg$version/$dump_key" |
    docker run -i --rm --network "$network" -e PGPASSWORD="$postgres_password" \
      --entrypoint "/usr/libexec/postgresql$expected_major/pg_restore" "$image" \
      --no-owner --no-privileges --single-transaction --exit-on-error \
      -h "$postgres" -U postgres -d restored ||
    fail "the PostgreSQL $version dump did not restore onto PostgreSQL $version"
  rows=$(psql_in -d restored -c "select count(*) from public.todos")
  [ "$rows" = 250 ] || fail "restored $rows rows instead of 250"
  echo "ok: PostgreSQL $version backed up with pg_dump $expected_major, grants recorded, restored with all 250 rows"
done

echo "== 2. Auth users and the auth setting"
# The two Auth tables as a new Supabase project has them, trimmed to the
# columns the CLI reads, with two users. One has a pending password reset,
# which must not reach the bucket.
psql_in -c "create database withauth"
psql_in -d withauth -c "
  create schema auth;
  create table auth.users (
    instance_id uuid, id uuid primary key, email text, encrypted_password text,
    is_anonymous boolean not null default false, is_sso_user boolean not null default false,
    raw_user_meta_data jsonb, raw_app_meta_data jsonb, created_at timestamptz, updated_at timestamptz,
    confirmation_token varchar(255) default '', recovery_token varchar(255) default '',
    email_change_token_new varchar(255) default '', email_change_token_current varchar(255) default '',
    phone_change_token varchar(255) default '', reauthentication_token varchar(255) default '',
    email_change varchar(255) default '', phone_change text default '', email_change_confirm_status smallint default 0,
    confirmation_sent_at timestamptz, recovery_sent_at timestamptz, email_change_sent_at timestamptz,
    phone_change_sent_at timestamptz, reauthentication_sent_at timestamptz);
  create table auth.identities (
    id uuid primary key default gen_random_uuid(),
    user_id uuid not null references auth.users (id) on delete cascade,
    provider text not null, provider_id text not null, identity_data jsonb);
  alter table auth.users enable row level security;
  alter table auth.identities enable row level security;
  insert into auth.users (id, email, encrypted_password, recovery_token, recovery_sent_at) values
    ('11111111-1111-1111-1111-111111111111', 'reset@example.test', 'not-a-real-hash', 'pending-reset-token', now()),
    ('22222222-2222-2222-2222-222222222222', 'oauth@example.test', null, '', null);
  insert into auth.identities (user_id, provider, provider_id) values
    ('11111111-1111-1111-1111-111111111111', 'email', '11111111-1111-1111-1111-111111111111'),
    ('22222222-2222-2222-2222-222222222222', 'github', '2000002');
  create table public.notes (id int primary key);
  create schema app_data;
  create table app_data.events (id int primary key);"
withauth_url="postgresql://postgres:$postgres_password@$postgres:5432/withauth"

# Spaces around the names, as people write lists; the CLI gets them trimmed.
(export PLUGIN_DATABASE_URL="$withauth_url" PLUGIN_PROJECT_NAME=auth-default PLUGIN_SCHEMAS=' public , app_data '
  run_plugin) >"$log_dir/auth-default.log" 2>&1 || fail "backup with Auth users failed: $(cat "$log_dir/auth-default.log")"
fetch_manifest auth-default | check_manifest '
  const tables = m.database.tables.map((t) => t.schema + "." + t.name).sort().join(",");
  if (tables !== "app_data.events,public.notes") return "tables: " + tables;
  if (m.auth?.status !== "included") return "auth: " + JSON.stringify(m.auth);
  if (m.auth.rows?.users !== 2 || m.auth.rows?.identities !== 2) return "auth rows: " + JSON.stringify(m.auth.rows);
' || fail "the Auth users should be in the snapshot"
auth_key=$(mc ls --recursive e2e/backups/backupdrill/auth-default/ | sed -n 's/.* \([^ ]*\/auth\.dump\)$/\1/p')
[ -n "$auth_key" ] || fail "auth.dump missing from the bucket"
mc cat "e2e/backups/backupdrill/auth-default/$auth_key" |
  docker run -i --rm --network none --entrypoint "/usr/libexec/postgresql$expected_major/pg_restore" "$image" \
    --data-only --file=- >"$log_dir/auth.sql" || fail "auth.dump doesn't read back"
# Data rows between each COPY line and its closing \.
copy_rows() {
  awk -v table="$1" '$1 == "COPY" && $2 == table { on = 1; next } on && $0 == "\\." { exit } on { n++ } END { print n + 0 }' "$log_dir/auth.sql"
}
[ "$(copy_rows auth.users)" = 2 ] || fail "auth.dump has $(copy_rows auth.users) users instead of 2"
[ "$(copy_rows auth.identities)" = 2 ] || fail "auth.dump has $(copy_rows auth.identities) identities instead of 2"
if grep -q "pending-reset-token" "$log_dir/auth.sql"; then fail "a pending reset token was uploaded"; fi

(export PLUGIN_DATABASE_URL="$withauth_url" PLUGIN_PROJECT_NAME=auth-off PLUGIN_AUTH=off; run_plugin) \
  >"$log_dir/auth-off.log" 2>&1 || fail "auth: off failed: $(cat "$log_dir/auth-off.log")"
fetch_manifest auth-off | check_manifest '
  if ("auth" in m) return "auth: off still wrote an auth section";
' || fail "auth: off should leave the Auth users out"
if mc ls --recursive e2e/backups/backupdrill/auth-off/ | grep -q "/auth\.dump\$"; then
  fail "auth: off still uploaded auth.dump"
fi

# The default database has no auth schema, so the Auth users can't be backed up.
status=0
(export PLUGIN_PROJECT_NAME=auth-on PLUGIN_AUTH=on; run_plugin) >"$log_dir/auth-on.log" 2>&1 || status=$?
cat "$log_dir/auth-on.log"
[ "$status" -eq 3 ] || fail "auth: on should exit with 3 when the Auth users can't be backed up, got $status"
# The database backup still completes.
fetch_manifest auth-on | check_manifest '
  if (m.auth?.status !== "failed") return "auth: " + JSON.stringify(m.auth);
' || fail "auth: on should leave a database snapshot that says why Auth is missing"

# Only the step's settings count: BACKUPDRILL_AUTH=on from the environment
# would fail this backup if it reached the CLI.
(export PLUGIN_PROJECT_NAME=auth-env; run_plugin -e BACKUPDRILL_AUTH=on) >"$log_dir/auth-env.log" 2>&1 ||
  fail "BACKUPDRILL_AUTH from outside the settings reached the CLI: $(cat "$log_dir/auth-env.log")"
echo "ok: Auth users backed up without the pending token, off leaves them out, on fails with 3 and keeps the database snapshot, outside variables ignored"

echo "== 3. wrong password, with ping_url"
# A stand-in for Healthchecks that logs each request it gets.
docker run -d --name "$pings" --network "$network" --entrypoint node "$image" -e "
  require('http').createServer((req, res) => { console.log(req.method, req.url); res.end('OK'); }).listen(8000);
" >/dev/null
retry docker exec "$pings" node -e "fetch('http://127.0.0.1:8000/ready').then(() => {}, () => process.exit(1))"
wrong_password=wrong$(random)
status=0
(
  export PLUGIN_DATABASE_URL="postgresql://postgres:$wrong_password@$postgres:5432/postgres"
  export PLUGIN_PING_URL="http://$pings:8000/ping"
  docker run --rm --network "$network" -e PLUGIN_DATABASE_URL -e PLUGIN_PING_URL \
    -e PLUGIN_S3_ENDPOINT -e PLUGIN_S3_REGION -e PLUGIN_S3_BUCKET \
    -e PLUGIN_S3_ACCESS_KEY_ID -e PLUGIN_S3_SECRET_ACCESS_KEY "$image"
) >"$log_dir/wrong.log" 2>&1 || status=$?
cat "$log_dir/wrong.log"
[ "$status" -ne 0 ] || fail "a wrong password should fail the step"
echo "exit code: $status"
for secret in "$wrong_password" "$postgres_password" "$minio_password"; do
  if grep -qF "$secret" "$log_dir/wrong.log"; then fail "a secret was printed"; fi
done
docker logs "$pings" >"$log_dir/pings.log" 2>&1
grep -q "^POST /ping/start" "$log_dir/pings.log" || fail "no start ping"
grep -q "^POST /ping/fail" "$log_dir/pings.log" || fail "no fail ping"
echo "ok: failed without printing a secret, and pinged start and fail"

echo "== 4. unknown server version"
# The entrypoint hands the CLI no-pg-dump when it can't read the version. Run
# the CLI that way against a database it can reach: it has to stop before
# writing anything to the bucket.
status=0
docker run --rm --network "$network" --entrypoint /opt/backupdrill/node_modules/.bin/backupdrill \
  -e BACKUPDRILL_DATABASE_URL="$PLUGIN_DATABASE_URL" -e BACKUPDRILL_PROJECT_NAME=unknown-version \
  -e BACKUPDRILL_S3_ENDPOINT="$PLUGIN_S3_ENDPOINT" -e BACKUPDRILL_S3_REGION="$PLUGIN_S3_REGION" \
  -e BACKUPDRILL_S3_BUCKET="$PLUGIN_S3_BUCKET" -e BACKUPDRILL_S3_ACCESS_KEY_ID="$minio_user" \
  -e BACKUPDRILL_S3_SECRET_ACCESS_KEY="$minio_password" \
  -e BACKUPDRILL_PG_DUMP=/opt/backupdrill/no-pg-dump "$image" backup >"$log_dir/unknown.log" 2>&1 || status=$?
cat "$log_dir/unknown.log"
[ "$status" -ne 0 ] || fail "the backup should fail without a picked pg_dump"
grep -q "picked no pg_dump" "$log_dir/unknown.log" || fail "unclear message"
if [ -n "$(mc ls --recursive e2e/backups/backupdrill/unknown-version/ 2>/dev/null)" ]; then
  fail "something was written to the bucket"
fi
echo "ok: nothing dumped without a picked pg_dump"

echo "== 5. settings refused"
# Subshells, so the changed settings don't outlive the checks.
(export PLUGIN_DATABASE_URL=; run_plugin) >"$log_dir/missing.log" 2>&1 &&
  fail "a missing database_url should fail"
grep -q "database_url setting is required" "$log_dir/missing.log" ||
  fail "unclear message: $(cat "$log_dir/missing.log")"

# pg_dump would dump public for PUBLIC, while the manifest would list no tables.
(export PLUGIN_PROJECT_NAME=upper PLUGIN_SCHEMAS=PUBLIC; run_plugin) >"$log_dir/upper.log" 2>&1 &&
  fail "an upper-case schema name should be refused"
grep -q "name 1 in the schemas setting isn't a plain schema name" "$log_dir/upper.log" ||
  fail "unclear message: $(cat "$log_dir/upper.log")"
if grep -q PUBLIC "$log_dir/upper.log"; then fail "the rejected schema name was printed"; fi
# A pattern; a $, which pg_dump takes literally but the CLI's Auth backup
# doesn't count as a plain name; and auth followed by a no-break space, which
# the CLI's own trimming would turn into auth.
for value in 'public, app*' 'public, sales$eu' "public, auth$(printf '\302\240')"; do
  (export PLUGIN_PROJECT_NAME=not-plain PLUGIN_SCHEMAS="$value" PLUGIN_AUTH=on; run_plugin) \
    >"$log_dir/not-plain.log" 2>&1 && fail "schema name 2 of '$value' should be refused"
  grep -q "name 2 in the schemas setting isn't a plain schema name" "$log_dir/not-plain.log" ||
    fail "unclear message: $(cat "$log_dir/not-plain.log")"
done

(export PLUGIN_PROJECT_NAME=auth-in-schemas PLUGIN_SCHEMAS='public, auth' PLUGIN_AUTH=on; run_plugin) \
  >"$log_dir/auth-schemas.log" 2>&1 && fail "auth: on with auth in schemas should be refused"
grep -q "remove auth from schemas" "$log_dir/auth-schemas.log" ||
  fail "unclear message: $(cat "$log_dir/auth-schemas.log")"

# An unknown value, and on wrapped in no-break spaces (which a JavaScript trim
# would strip, but not the shell's), are both refused without being printed.
for value in maybe-a-secret "$(printf '\302\240on\302\240')"; do
  (export PLUGIN_PROJECT_NAME=auth-value PLUGIN_SCHEMAS='public, auth' PLUGIN_AUTH="$value"; run_plugin) \
    >"$log_dir/auth-value.log" 2>&1 && fail "an unknown auth value should be refused"
  grep -q "the auth setting must be on or off" "$log_dir/auth-value.log" ||
    fail "unclear message: $(cat "$log_dir/auth-value.log")"
  if grep -qF "$value" "$log_dir/auth-value.log"; then fail "the auth value was printed"; fi
done
for project in upper not-plain auth-in-schemas auth-value; do
  if [ -n "$(mc ls --recursive "e2e/backups/backupdrill/$project/" 2>/dev/null)" ]; then
    fail "something was written to the bucket for $project"
  fi
done
echo "ok: missing database_url, PUBLIC, app*, sales\$eu, auth with a no-break space, unknown auth values and auth: on with auth in schemas refused"

echo "== 6. PostgreSQL $old_postgres_version"
start_postgres "$old_postgres_version"
status=0
(export PLUGIN_PROJECT_NAME=old-server; run_plugin) >"$log_dir/old.log" 2>&1 || status=$?
cat "$log_dir/old.log"
[ "$status" -ne 0 ] || fail "PostgreSQL $old_postgres_version should be refused"
grep -q "is older than 11, which this plugin needs" "$log_dir/old.log" || fail "unclear message"
if [ -n "$(mc ls --recursive e2e/backups/backupdrill/old-server/ 2>/dev/null)" ]; then
  fail "something was written to the bucket"
fi
echo "ok: PostgreSQL $old_postgres_version refused before anything was dumped"

echo "PASS"
