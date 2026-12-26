#!/bin/bash
# First process inside the chroot (artex-guest): PostgreSQL, then ARTEX.
set -uo pipefail

PGDATA=/var/lib/artex-postgres/data
SOCKET=/run/postgresql
PGBIN=$(echo /usr/lib/postgresql/*/bin)

log() { echo "[artex-guest] $*"; }

# KEY=value lines from artex.env, on a descriptor that is closed right after.
declare -A cfg=()
while IFS= read -r line || [ -n "$line" ]; do
  line=${line%$'\r'}
  [[ $line =~ ^([A-Z][A-Z0-9_]*)=(.*)$ ]] && cfg[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
done <&3
exec 3<&-

pg_pid=0
app_pid=0
stopping=0
trap 'stopping=1; [ "$app_pid" -ne 0 ] && kill -TERM "$app_pid" 2>/dev/null' TERM INT

# The capabilities Docker grants, minus the two that let root leave a chroot.
drop_caps=(setpriv --no-new-privs --inh-caps=-all
  --bounding-set=-all,+chown,+dac_override,+fowner,+fsetid,+kill,+setgid,+setuid,+setpcap,+net_bind_service,+net_raw,+audit_write,+setfcap)
as_postgres=(setpriv --reuid=postgres --regid=postgres --init-groups --no-new-privs)

start_postgres() {
  install -d -o postgres -g postgres -m 2775 "$SOCKET"
  chown postgres:postgres /var/lib/artex-postgres
  chmod 700 /var/lib/artex-postgres
  if [ ! -s "$PGDATA/PG_VERSION" ]; then
    log "creating the database cluster"
    # Build beside the final name, so an interrupted initdb is never used.
    rm -rf "$PGDATA.new"
    "${as_postgres[@]}" "$PGBIN/initdb" -D "$PGDATA.new" -E UTF8 --locale=C.UTF-8 \
      --auth-local=peer --auth-host=reject > /dev/null || return 1
    # The postgres account manages the cluster through peer authentication.
    printf 'local all postgres peer\nlocal all all scram-sha-256\n' > "$PGDATA.new/pg_hba.conf"
    mv "$PGDATA.new" "$PGDATA"
  fi
  # Unix socket only: other apps on the phone, and any PostgreSQL already using
  # port 5432, are left out of it.
  "${as_postgres[@]}" "$PGBIN/postgres" -D "$PGDATA" -c listen_addresses= -c "unix_socket_directories=$SOCKET" \
    -c shared_buffers=64MB -c max_connections=60 -c dynamic_shared_memory_type=posix &
  pg_pid=$!
  for _ in $(seq 60); do
    "${as_postgres[@]}" "$PGBIN/pg_isready" -q -h "$SOCKET" && break
    kill -0 "$pg_pid" 2>/dev/null || return 1
    sleep 1
  done
  "${as_postgres[@]}" psql -h "$SOCKET" -v ON_ERROR_STOP=1 -q -d postgres <<SQL || return 1
SELECT 'CREATE ROLE artex LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'artex') \gexec
ALTER ROLE artex PASSWORD '${cfg[POSTGRES_PASSWORD]}';
SELECT 'CREATE DATABASE artex OWNER artex' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'artex') \gexec
SQL
}

stop_postgres() {
  [ "$pg_pid" -ne 0 ] || return 0
  kill -INT "$pg_pid" 2>/dev/null  # fast shutdown
  while kill -0 "$pg_pid" 2>/dev/null; do wait "$pg_pid"; done
  log "PostgreSQL stopped"
}

# Claim the console before any other app on the phone can: until a password is
# set, whoever reaches 127.0.0.1:8787 first may choose it.
claim_console() {
  local code
  for _ in $(seq 600); do
    code=$(printf '%s' "${cfg[CONSOLE_PASSWORD]:-}" | jq -Rs '{password: .}' |
      curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Content-Type: application/json' \
        --data-binary @- http://127.0.0.1:8787/api/auth/init)
    case "$code" in
      200) log "console password set (artexctl password)"; return ;;
      403) return ;;  # already set
      400) log "WARNING: CONSOLE_PASSWORD was refused; open the console and choose one now"; return ;;
    esac
    sleep 0.2
  done
  log "WARNING: could not set the console password"
}

start_artex() {
  local key
  # A local model speaks the OpenAI protocol. It has its own key setting, so that
  # a real OpenAI key is never sent to it.
  if [ "${cfg[ARTEX_LLM_PROVIDER]:-}" = local ]; then
    cfg[ARTEX_LLM_PROVIDER]=openai
    cfg[OPENAI_API_KEY]=${cfg[ARTEX_LLM_LOCAL_KEY]:-local}
    if [ -z "${cfg[ARTEX_LLM_BASE_URL]:-}" ] || [ -z "${cfg[ARTEX_LLM_MODEL]:-}" ]; then
      log "WARNING: the local model needs an address and a model name; ignoring it"
      cfg[ARTEX_LLM_PROVIDER]=''
      cfg[OPENAI_API_KEY]=''
    fi
  else
    cfg[ARTEX_LLM_CONTEXT_K]=''
  fi
  unset 'cfg[ARTEX_LLM_LOCAL_KEY]'
  for key in "${!cfg[@]}"; do
    case "$key" in
      ARTEX_*|ANTHROPIC_API_KEY|OPENAI_API_KEY|GEMINI_API_KEY|GOOGLE_API_KEY)
        [ -n "${cfg[$key]}" ] && export "$key=${cfg[$key]}" ;;
    esac
  done
  export ARTEX_PG_DSN="postgres://artex:${cfg[POSTGRES_PASSWORD]}@/artex?host=$SOCKET&sslmode=disable"
  export PLAYWRIGHT_BROWSERS_PATH=/ms-playwright PLAYWRIGHT_MCP_EXECUTABLE_PATH=/usr/bin/chromium
  export NODE_PATH=/usr/local/lib/node_modules NORMA_RIPGREP_NO_INSTALL=1 TMPDIR=/tmp
  export ARTEX_PUPPETEER_PATH=/opt/api-recon-runtime/node_modules/puppeteer-core
  # exec, so that app_pid is start.sh itself and receives the stop signal.
  exec "${drop_caps[@]}" /app/start.sh -addr 127.0.0.1:8787 -proxy 127.0.0.1:8788
}

hostname artex 2>/dev/null
find /tmp -mindepth 1 -maxdepth 1 -exec rm -rf {} +
ln -sfn /app/keys/jwt.key /app/jwt.key

[[ ${cfg[POSTGRES_PASSWORD]:-} =~ ^[A-Za-z0-9]+$ ]] || { log "ERROR: POSTGRES_PASSWORD must be letters and digits"; exit 1; }
if ! start_postgres; then
  log "ERROR: PostgreSQL did not start"
  stop_postgres
  exit 1
fi

if [ "$stopping" -eq 0 ]; then
  claim_console &
  start_artex &
  app_pid=$!
  # A signal interrupts wait, so keep waiting until ARTEX has really exited.
  while kill -0 "$app_pid" 2>/dev/null; do wait "$app_pid"; done
fi
stop_postgres
log "stopped"
