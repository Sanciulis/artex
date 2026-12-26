#!/bin/bash
# Reads the database password and the new console password from stdin.
set -euo pipefail
IFS= read -r db_password
IFS= read -r new_password
export PGPASSWORD=$db_password
export ARTEX_PG_DSN="postgres://artex@/artex?host=/run/postgresql&sslmode=disable"
# The upstream script takes the password on argv or by prompt; use the prompt.
printf '%s\n%s\n' "$new_password" "$new_password" | /app/reset-password.sh -m local -y
