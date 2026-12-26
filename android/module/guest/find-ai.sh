#!/bin/bash
# Lists the AI servers that already run on this phone (artexctl find-ai).
# Reads the database password, then one "PORT NAME" line per open port. Sends a
# single GET /v1/models to each port and prints a JSON object.
set -uo pipefail
IFS= read -r PGPASSWORD
export PGPASSWORD
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT

probe() {
  local url=http://127.0.0.1:$1/v1 out code
  out=$(curl -s -m 5 --noproxy '*' --max-filesize 1000000 -w '\n%{http_code}' "$url/models" 2>/dev/null) || return
  code=${out##*$'\n'}; out=${out%$'\n'*}
  case "$code" in
    # The error must be JSON too: many other servers answer 401 to everything.
    401|403) jq -ce --arg n "$2" --arg u "$url" 'objects | {name: $n, url: $u, needs_key: true, models: []}' <<< "$out" ;;
    200) jq -ce --arg n "$2" --arg u "$url" 'select(.data | type == "array") |
           {name: $n, url: $u, needs_key: false,
            models: ([.data[] | objects | .id | strings | select(test("^[A-Za-z0-9._:/@+-]{1,100}$"))] | .[:30])}' <<< "$out" ;;
  esac > "$work/$1.json" 2>/dev/null
}
count=0
while read -r port name; do
  [[ $port =~ ^[0-9]+$ ]] && [ "$count" -lt 80 ] || continue
  count=$((count + 1))
  probe "$port" "${name:-?}" &
done
wait

tool=$(psql -h /run/postgresql -U artex -d artex -Atqc \
  "SELECT coalesce(exec->>'url','') FROM tools WHERE key='phone_ai' AND NOT system" 2>/dev/null)
cat "$work"/*.json 2>/dev/null | jq -sc --arg t "$tool" '{servers: sort_by(.name, .url), tool: $t}'
