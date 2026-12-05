#!/bin/sh
# Woodpecker hands the step's settings to the plugin as PLUGIN_* variables.
# This script maps them onto the BACKUPDRILL_* variables the CLI reads and runs
# `backupdrill backup`. The CLI and its dependencies were installed from
# package-lock.json when the image was built, so nothing is downloaded here.
# The script never prints a setting's value.
set -eu

cli=/opt/backupdrill/node_modules/.bin/backupdrill

die() {
  echo "woodpecker-backupdrill: $*" >&2
  exit 1
}

setting() {
  printenv "PLUGIN_$1" || true
}

# Checked here rather than left to the CLI, so the error names the setting the
# user wrote in the pipeline instead of the CLI's environment variable.
for name in DATABASE_URL S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY; do
  if [ -z "$(setting "$name")" ]; then
    die "the $(echo "$name" | tr '[:upper:]' '[:lower:]') setting is required"
  fi
done

trim() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# pg_dump reads each schema as a pattern (it folds A-Z to lower case, and
# * ? . quotes and regular-expression characters mean something else), the CLI
# looks the same strings up by exact name for the manifest's tables and grants,
# and it only backs up the Auth users when every name is plain letters, digits
# and underscores. Names made of lower-case letters, digits and underscores
# mean the same thing to all three, so only those are accepted, and the CLI
# gets exactly the list checked here. The message names the position, not the
# value: settings can come from secrets.
schemas=
auth_in_schemas=
position=0
old_ifs=$IFS
IFS=,
# No pathname expansion: a * in the setting must reach the check as it is.
set -f
for schema in $(setting SCHEMAS); do
  position=$((position + 1))
  schema=$(trim "$schema")
  case $schema in
    '') continue ;;
    [0-9]* | *[!a-z0-9_]*)
      die "name $position in the schemas setting isn't a plain schema name; use lower-case letters, digits and underscores, as the schema is stored"
      ;;
    auth) auth_in_schemas=1 ;;
  esac
  schemas=${schemas:+$schemas,}$schema
done
set +f
IFS=$old_ifs

# The spellings the CLI accepts, turned into the one value it gets. Anything
# else is refused here with a fixed message, so a mistyped value is never
# printed or sent to ping_url.
auth=
case $(trim "$(setting AUTH)" | tr '[:upper:]' '[:lower:]') in
  '') ;;
  on | true | 1 | yes) auth=on ;;
  off | false | 0 | no) auth=off ;;
  *) die "the auth setting must be on or off" ;;
esac

# auth: on fails the backup when auth.dump can't be written. With auth in
# schemas the CLI writes no auth.dump and doesn't check that the main dump has
# the Auth tables, so the combination would pass without any Auth users.
if [ "$auth" = on ] && [ -n "$auth_in_schemas" ]; then
  die "auth: on can't be checked when schemas includes auth; remove auth from schemas so the Auth users go into auth.dump"
fi

# Settings are the only configuration. Values the agent or the pipeline set for
# other steps (DATABASE_URL is a common one, and the CLI falls back to it) must
# not leak into the backup, and pg_dump has to be the one shipped in this image.
unset DATABASE_URL BACKUPDRILL_PG_DUMP NO_PG_DUMP_REASON
for name in DATABASE_URL PROJECT_NAME \
  S3_ENDPOINT S3_REGION S3_BUCKET S3_ACCESS_KEY_ID S3_SECRET_ACCESS_KEY S3_PREFIX S3_FORCE_PATH_STYLE \
  SUPABASE_STORAGE_ENDPOINT SUPABASE_STORAGE_REGION SUPABASE_STORAGE_ACCESS_KEY_ID \
  SUPABASE_STORAGE_SECRET_ACCESS_KEY SUPABASE_STORAGE_BUCKETS PING_URL; do
  value=$(setting "$name")
  if [ -n "$value" ]; then
    export "BACKUPDRILL_$name=$value"
  else
    unset "BACKUPDRILL_$name"
  fi
done
# The two settings the entrypoint checked go to the CLI as checked.
if [ -n "$schemas" ]; then
  export BACKUPDRILL_SCHEMAS="$schemas"
else
  unset BACKUPDRILL_SCHEMAS
fi
if [ -n "$auth" ]; then
  export BACKUPDRILL_AUTH="$auth"
else
  unset BACKUPDRILL_AUTH
fi

echo "▶  backupdrill $("$cli" --version) backup"

# Use the pg_dump of the server's major version, or the oldest one here for
# servers older than that. An archive needs a pg_restore at least as new as the
# pg_dump that wrote it, and pg_restore 17 and newer can't restore into
# PostgreSQL 16 or older, so a newer pg_dump would make the backup impossible to
# load back onto the version it came from. When the version can't be read, the
# CLI still runs, so the failure is reported the usual way (log and ping_url),
# but with a pg_dump that refuses to run: the plugin never guesses. For a server
# newer than every pg_dump here, the CLI gets the newest one and refuses with a
# version error. Servers older than PostgreSQL 11 get the refusing pg_dump too:
# the CLI reads the grants from pg_proc.prokind, which those servers don't have.
server_major=$(node /opt/backupdrill/server-major.mjs) || server_major=
case $server_major in
  '' | *[!0-9]*)
    export BACKUPDRILL_PG_DUMP=/opt/backupdrill/no-pg-dump
    ;;
  *)
    if [ "$server_major" -lt 11 ]; then
      export NO_PG_DUMP_REASON="PostgreSQL $server_major is older than 11, which this plugin needs since 2.0.0; use ghcr.io/backupdrill/woodpecker-backupdrill:1 for it"
      export BACKUPDRILL_PG_DUMP=/opt/backupdrill/no-pg-dump
    else
      for dir in /usr/libexec/postgresql[0-9]*; do
        if [ "${dir#/usr/libexec/postgresql}" -ge "$server_major" ]; then
          export BACKUPDRILL_PG_DUMP="$dir/pg_dump"
          echo "PostgreSQL $server_major server, using $("$BACKUPDRILL_PG_DUMP" --version)"
          break
        fi
      done
    fi
    ;;
esac

# Run outside the repository checkout, so the CLI doesn't read a
# backupdrill.config.json from it.
cd "$(mktemp -d)"

# Progress goes to stderr. stdout carries the whole manifest as one JSON line,
# which for a project with Storage files lists every file; the same manifest is
# already in the bucket next to the dump.
exec "$cli" backup >/dev/null
