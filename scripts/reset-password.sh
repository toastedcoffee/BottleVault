#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
# reset-password.sh — Emergency password reset for BottleVault
#
# Usage:
#   ./reset-password.sh <email>
#
# Prompts for a new password (twice), generates a BCrypt hash using a throwaway
# httpd:alpine container, and updates the users table directly via docker exec.
#
# Requirements:
#   - Run on the Docker host (e.g. TrueNAS SCALE shell, not inside Dockge)
#   - The BottleVault stack must be running (containers: bottlevault-db, bottlevault-api)
#   - The invoking user needs docker exec access
#
# Use this when someone is locked out of their account. For everyday password
# changes, use the Settings page in the app.
#
# Emails are matched without regard to capitals or surrounding spaces, however the
# database stores them: versions before migration V11 kept them as they were typed.

set -euo pipefail

EMAIL="${1:-}"
if [[ -z "$EMAIL" ]]; then
  echo "Usage: $0 <email>" >&2
  exit 1
fi

DB_CONTAINER="${DB_CONTAINER:-bottlevault-db}"
DB_USER="${DB_USER:-bottlevault}"
DB_NAME="${DB_NAME:-bottlevault}"

# Verify the DB container is running
if ! docker inspect -f '{{.State.Running}}' "$DB_CONTAINER" 2>/dev/null | grep -q true; then
  echo "Database container '$DB_CONTAINER' is not running." >&2
  echo "Set DB_CONTAINER env var if your container is named differently." >&2
  exit 1
fi
# On standard error: other programs read standard output.
echo "Working on database container '$DB_CONTAINER'." >&2

# psql variable substitution (:'var') keeps every value out of the SQL text.
# NOTE: `:'var'` interpolation works when SQL is piped on stdin, not via -c.
psql_exec() { docker exec -i "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -qtA "$@"; }

# Find the one account before asking for a password
USER_ID=$(psql_exec -v "email=$EMAIL" <<'SQL'
SELECT id FROM users WHERE LOWER(TRIM(email)) = LOWER(TRIM(:'email'));
SQL
)
if [[ -z "$USER_ID" ]]; then
  echo "No user found with email: $EMAIL" >&2
  exit 1
fi
if [[ "$USER_ID" == *$'\n'* ]]; then
  echo "$(wc -l <<<"$USER_ID") accounts have the email $EMAIL, in different spellings. Nothing changed." >&2
  exit 1
fi

# Prompt for the new password (silent). It never leaves this shell except on
# standard input: a variable of the same name that was already exported would
# otherwise put it in the environment of every program started below.
set +a
unset PASSWORD PASSWORD_CONFIRM
# IFS= keeps spaces and tabs at the start and end: the app keeps them too.
IFS= read -rsp "New password for $EMAIL: " PASSWORD
echo
IFS= read -rsp "Confirm password: " PASSWORD_CONFIRM
echo

if [[ "$PASSWORD" != "$PASSWORD_CONFIRM" ]]; then
  echo "Passwords do not match." >&2
  exit 1
fi

if [[ ${#PASSWORD} -lt 8 ]]; then
  echo "Password must be at least 8 characters." >&2
  exit 1
fi

# The app refuses a blank password at sign-in, so one would lock the account out.
# Blank is what it means there: nothing but spaces and control characters.
if [[ -z $(printf '%s' "$PASSWORD" | LC_ALL=C tr -d '\001-\040') ]]; then
  echo "Password can't be only spaces or tabs." >&2
  exit 1
fi

# bcrypt silently ignores everything past 72 bytes, and the app refuses such a
# password (PasswordRules.kt). printf is built into the shell, so the password is
# in no argument list.
if [[ $(printf '%s' "$PASSWORD" | wc -c) -gt 72 ]]; then
  echo "Password must be at most 72 bytes (shorter if it uses accented letters or emoji)." >&2
  exit 1
fi

# Generate a BCrypt hash (cost 10, matching Spring's BCryptPasswordEncoder default)
# htpasswd writes $2y$ prefix; Spring verifies it fine but normalize to $2a$ for
# consistency with hashes the app generates itself.
# -i reads the password from standard input: arguments can be read by other
# programs on the server.
HASH=$(printf '%s' "$PASSWORD" \
  | docker run --rm -i httpd:alpine htpasswd -niBC 10 "" \
  | tr -d ':\n' \
  | sed 's/^\$2y/\$2a/')

if [[ -z "$HASH" || "$HASH" != \$2a\$10\$* ]]; then
  echo "Failed to generate BCrypt hash." >&2
  exit 1
fi

# By id, and in one statement: both changes land together or not at all.
# Revoking all refresh sessions logs out whoever held the old credentials as soon
# as their short-lived access token expires (15 minutes).
CHANGED=$(psql_exec -v "id=$USER_ID" -v "hash=$HASH" <<'SQL'
WITH target AS (
  UPDATE users SET password_hash = :'hash', updated_at = NOW() WHERE id = :'id'::uuid RETURNING id
), gone AS (
  DELETE FROM refresh_tokens WHERE user_id IN (SELECT id FROM target)
)
SELECT id FROM target;
SQL
)
if [[ "$CHANGED" != "$USER_ID" ]]; then
  echo "The account is no longer there. Nothing changed." >&2
  exit 1
fi

echo "Password reset successfully for $EMAIL."
echo "All refresh sessions revoked; access tokens expire within 15 minutes."
