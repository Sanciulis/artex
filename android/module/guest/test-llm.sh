#!/bin/bash
# Tests an OpenAI-compatible server from where ARTEX will use it (artexctl test-llm).
# Reads the address, the model and the key, one per line. Prints one JSON object.
set -uo pipefail
IFS= read -r url; IFS= read -r model; IFS= read -r key

fail() { jq -nc --arg e "$1" --arg d "${2:-}" --argjson m "${models:-[]}" '{ok: false, error: $e, detail: $d, models: $m}'; exit 0; }
# The key goes through stdin, not argv.
call() { printf 'header = "Authorization: Bearer %s"\n' "${key:-local}" | curl -sS -K - --noproxy '*' "$@" 2>&1; }

out=$(call -m 15 -w '\n%{http_code}' "$url/models") || fail unreachable "$(sed -n 's/^curl: ([0-9]*) //p' <<< "$out" | head -n 1)"
code=${out##*$'\n'}
case "$code" in 401|403) fail key ;; esac
models=$(jq -c '[.data[]?.id | strings] | .[:30]' <<< "${out%$'\n'*}" 2>/dev/null)
[ "$code" = 200 ] && [ -n "$models" ] || { models='[]'; fail not_compatible "HTTP $code"; }
[ -n "$model" ] || fail choose_model

# ARTEX works only through tools, so ask for a tool call and not for a sentence.
started=$SECONDS
out=$(jq -nc --arg m "$model" '{model: $m, stream: false,
    messages: [{role: "user", content: "Call the report_status tool now, with status set to ok."}],
    tools: [{type: "function", function: {name: "report_status", description: "Reports the status.",
      parameters: {type: "object", properties: {status: {type: "string"}}, required: ["status"]}}}]}' > /tmp/test-llm.$$ &&
  call -m 180 -w '\n%{http_code}' -H 'Content-Type: application/json' --data-binary "@/tmp/test-llm.$$" "$url/chat/completions")
result=$?
rm -f "/tmp/test-llm.$$"
[ $result -ne 28 ] || fail slow
[ $result -eq 0 ] || fail unreachable
code=${out##*$'\n'}; body=${out%$'\n'*}
[ "$code" = 200 ] || fail refused "$(jq -r '.error | if type == "object" then .message else . end | strings' <<< "$body" 2>/dev/null | head -c 200)"
jq -e '.choices[0].message.tool_calls[0].function.name == "report_status"' <<< "$body" >/dev/null 2>&1 || fail no_tools

# Context really in use. Ollama, llama.cpp, LM Studio and vLLM each say it in their own way.
root=${url%/v1}
context=$(for path in api/ps props api/v0/models v1/models; do call -f -m 5 "$root/$path" | tr -d '\n'; echo; done |
  jq -Rr --arg m "$model" 'fromjson? | objects |
    (.models[]? | select(.name == $m or .model == $m or .name == $m + ":latest") | .context_length),
    .default_generation_settings.n_ctx?,
    (.data[]? | select(.id == $m) | .loaded_context_length, .max_model_len)
    | numbers' | head -n 1)
jq -nc --argjson m "$models" --argjson c "${context:-null}" --argjson s $((SECONDS - started)) '{ok: true, models: $m, context: $c, seconds: $s}'
