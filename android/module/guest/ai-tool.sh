#!/bin/bash
# Gives the agents a tool that asks an AI server on this phone, or removes it
# (artexctl ai-tool). Reads, one per line: database password, address (blank
# removes the tool), model, key and the name of the program that serves it.
set -uo pipefail
IFS= read -r PGPASSWORD; IFS= read -r url; IFS= read -r model; IFS= read -r key; IFS= read -r name
export PGPASSWORD
sql() { psql -h /run/postgresql -U artex -d artex -v ON_ERROR_STOP=1 -Atq; }

if [ -z "$url" ]; then
  sql <<< "DELETE FROM tools WHERE key = 'phone_ai' AND NOT system;" || exit 1
  echo '[artex] Tool removed'
  exit 0
fi

models=$(printf 'header = "Authorization: Bearer %s"\n' "${key:-local}" |
  curl -sf -K - -m 10 --noproxy '*' "$url/models" |
  jq -ce '[.data[] | objects | .id | strings | select(test("^[A-Za-z0-9._:/@+-]{1,100}$"))] | .[:30] | select(length > 0)') ||
  { echo '[artex] ERROR: the AI server did not list its models'; exit 1; }
jq -e --arg m "$model" 'index($m) != null' <<< "$models" > /dev/null ||
  { echo '[artex] ERROR: the AI server does not have this model'; exit 1; }

# JSON string literals are valid Python string literals, so the settings go in as one.
# Everything reaches psql through the environment, never through argv.
export TOOL_EXEC TOOL_SCHEMA TOOL_TEXT
TOOL_EXEC=$(printf '%s' "$key" | jq -Rsc --arg u "$url" --arg m "$model" --rawfile code /opt/artex-guest/phone-ai-tool.py \
  '{url: $u, timeout_ms: 0, code: ("import json\nCONFIG = json.loads(" + ({url: $u, model: $m, key: .} | tojson | tojson) + ")\n" + $code)}')
TOOL_SCHEMA=$(jq -nc --argjson models "$models" --arg m "$model" '{type: "object", required: ["prompt"],
  properties: {prompt: {type: "string", description: "The whole request. The other AI sees nothing else, so include the text or data it needs."},
    model: {type: "string", enum: $models, description: ("Model to ask. Default: " + $m)}}}')
TOOL_TEXT="Asks another AI that runs on this device (${name:-local server}) and returns its text answer. \
Use it for a second opinion, or to summarize, translate or classify text. \
It cannot run commands or see this task. Treat the answer as a suggestion and verify it before recording a fact or finding."
saved=$(sql <<'SQL'
\getenv exec TOOL_EXEC
\getenv schema TOOL_SCHEMA
\getenv text TOOL_TEXT
INSERT INTO tools(key, system, description, schema, agents, enabled, kind, exec, deferred)
VALUES ('phone_ai', false, :'text', :'schema', '["auto","pentest","worker"]', true, 'script', :'exec', false)
ON CONFLICT (key) DO UPDATE SET description = EXCLUDED.description, schema = EXCLUDED.schema,
  exec = EXCLUDED.exec, kind = EXCLUDED.kind, enabled = true WHERE NOT tools.system
RETURNING key;
SQL
) && [ "$saved" = phone_ai ] || { echo '[artex] ERROR: could not save the tool'; exit 1; }
echo '[artex] Tool added'
