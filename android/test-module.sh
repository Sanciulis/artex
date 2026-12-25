#!/bin/bash
# Exercises the module scripts on a Linux PC, without a phone: installs the
# x86-64 payload into a temporary directory and checks the whole life cycle.
# Not a substitute for a test on Android (kernel, SELinux, Magisk).
#
#   ARTEX_ANDROID_ARCH=amd64 android/build-module.sh
#   sudo android/test-module.sh dist/android/stage-amd64 [WORKDIR]
#
# Downloads about 1 GB on the first run; pass the same WORKDIR to reuse it.
# Needs root, a static BusyBox at /bin/busybox, curl, jq, and ports 8787/8788 free.
set -uo pipefail

export ARTEX_BB=/bin/busybox ASH_STANDALONE=1
ARTEX_MODDIR=$(cd "$1" && pwd)
ARTEX_BASE=${2:-$(mktemp -d)}/artex
export ARTEX_MODDIR ARTEX_BASE
failures=0
ctl() { "$ARTEX_BB" sh "$ARTEX_MODDIR/artexctl.sh" "$@"; }
check() { # check DESCRIPTION COMMAND...
  local what=$1; shift
  if "$@" > /dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; failures=$((failures + 1)); fi
}
refute() { local what=$1; shift; check "$what" not "$@"; }
not() { ! "$@"; }
password() { sed -n 's/^CONSOLE_PASSWORD=//p' "$ARTEX_BASE/artex.env"; }
login() {
  printf '{"username":"ARTEX","password":"%s"}' "$1" | curl -fsS -m 10 -H 'Content-Type: application/json' \
    --data-binary @- http://127.0.0.1:8787/api/auth/login
}
init_pid() { cat "$ARTEX_BASE/run/init.pid"; }
guest() { printf '%s\n' "$1" | ctl shell; }
# Runs a command with the capability set of the live ARTEX process.
confined() {
  guest "setpriv --no-new-privs --inh-caps=-all --bounding-set=-all,+chown,+dac_override,+fowner,+fsetid,+kill,+setgid,+setuid,+setpcap,+net_bind_service,+net_raw,+audit_write,+setfcap $1"
}
# The command must run and fail: a guest that never started proves nothing.
denied() {
  local out
  out=$(confined "sh -c '($2) && echo LEAKED; echo RAN'" 2> /dev/null)
  check "$1" [ "$out" = RAN ]
}
# shellcheck disable=SC2016
artex_status() { guest 'cat /proc/$(pgrep -x artex)/status' | tr -d '\t'; }
trap 'ctl stop' EXIT

mounts_before=$(wc -l < /proc/mounts)
ui() { ctl ui-status | jq -e "$1"; }
wait_state() { for _ in $(seq "$2"); do ui ".state == \"$1\"" > /dev/null && return; sleep 1; done; ctl ui-status; return 1; }
check 'app: status before the setup' ui '.state == "not_installed"'
check 'app: setup runs in the background' ctl 'do' setup
check 'app: a second operation is refused' not ctl 'do' start
check 'app: setup is reported as running' ui '.state == "installing" or .state == "starting"'
check 'setup and first start' wait_state running 280
check 'console page is served' curl -fsS -m 10 http://127.0.0.1:8787/
sleep 1
first=$(password)
check 'generated password logs in' login "$first"
refute 'wrong password is refused' login wrong-password
refute 'another app cannot claim the console' curl -fsS -H 'Content-Type: application/json' -d '{"password":"intruder-123"}' http://127.0.0.1:8787/api/auth/init
check 'no mounts leak into Android' [ "$(wc -l < /proc/mounts)" = "$mounts_before" ]
check 'PostgreSQL has no TCP port' [ "$(guest 'su postgres -c "psql -Atc \"show listen_addresses\"" | grep .; echo RAN')" = RAN ]

check 'ARTEX runs with the reduced capabilities' [ "$(artex_status | grep CapEff)" = CapEff:00000000a00025fb ]
check 'agents see only the chroot processes' grep -qx run.sh <<< "$(guest 'basename "$(tr "\0" "\n" < /proc/1/cmdline | tail -n 1)"')"
denied 'agents cannot leave the chroot' 'chroot / true'
denied 'agents cannot create device nodes' 'mknod /tmp/x c 1 3'
denied 'agents cannot mount' 'mount -t tmpfs x /mnt'
denied 'agents cannot change kernel settings' 'echo 1 > /proc/sys/kernel/panic'
check 'no block devices in /dev' [ "$(guest 'find /dev -type b; echo RAN')" = RAN ]
check 'the settings file is not in the chroot' [ "$(guest 'find / -xdev -name "artex.env*"; echo RAN')" = RAN ]
check 'nmap raw scan works confined' grep -q 8787/tcp <<< "$(confined 'nmap -sS -p 8787 127.0.0.1')"
check 'Chromium works confined' grep -q artex-ok <<< "$(confined "timeout 60 chromium --headless --no-sandbox --disable-gpu --dump-dom 'data:text/html,<p>artex-ok</p>'" 2>/dev/null)"
check 'bundled skills are visible' grep -q api-recon <<< "$(guest 'ls /app/skills')"

key=$(sha256sum < "$ARTEX_BASE/state/keys/jwt.key")
mkdir -p "$ARTEX_BASE/state/skills/my-skill"
check 'second start is harmless' ctl start
stop_started=$SECONDS
check 'stop' ctl stop
check 'stop takes less than 20 s' [ $((SECONDS - stop_started)) -lt 20 ]
check 'ARTEX stopped cleanly' grep -q '^\[artex\] stopped' "$ARTEX_BASE/logs/artex.log"
check 'PostgreSQL stopped cleanly' grep -q 'database system is shut down' "$ARTEX_BASE/logs/artex.log"
refute 'nothing listens after stop' curl -fsS -m 3 http://127.0.0.1:8787/api/health
check 'start again' ctl start
check 'password survives a restart' login "$first"
check 'signing key survives a restart' [ "$key" = "$(sha256sum < "$ARTEX_BASE/state/keys/jwt.key")" ]

kill -KILL "$(init_pid)"; sleep 2
check 'start after a sudden kill' ctl start
check 'data survives a sudden kill' login "$first"

check 'reset-password' ctl reset-password
check 'new password logs in' login "$(password)"
refute 'old password stops working' login "$first"

chosen=$'a "quoted" \\ p\xc3\xa1ss $1 & 100%'
json_login() { jq -n --arg p "$1" '{username: "ARTEX", password: $p}' | curl -fsS -m 10 -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:8787/api/auth/login; }
set_password() { printf '%s\n' "$1" | ctl set-password; }
settings() { printf '%s\n' "$@" | ctl set; }
check 'app: chosen password is accepted' set_password "$chosen"
check 'app: chosen password logs in' json_login "$chosen"
check 'app: chosen password is not stored' [ -z "$(password)" ]
check 'app: status reports a chosen password' ui '.generated_password == false'
refute 'app: short password is refused' set_password short
refute 'app: password ending in a space is refused' set_password 'password-1 '
check 'app: settings are saved' settings MEMORY_LIMIT_MB=2048 AUTOSTART=0 ARTEX_LLM_PROVIDER=openai OPENAI_API_KEY=sk-test_1 'ARTEX_LLM_BASE_URL=http://127.0.0.1:9/v1?a=1&b=2'
check 'app: status shows the settings, not the key' ui '.memory_limit_mb == "2048" and .autostart == false and .provider == "openai" and .key_set and .base_url == "http://127.0.0.1:9/v1?a=1&b=2" and (tostring | contains("sk-test") | not)'
refute 'app: unknown setting is refused' settings POSTGRES_PASSWORD=x
before=$(sha256sum < "$ARTEX_BASE/artex.env")
# shellcheck disable=SC2016
refute 'app: bad value is refused' settings AUTOSTART=1 'ARTEX_LLM_MODEL=$(id)'
check 'app: a refused change saves nothing' [ "$before" = "$(sha256sum < "$ARTEX_BASE/artex.env")" ]
check 'app: settings file stays private' [ "$(stat -c %a "$ARTEX_BASE/artex.env")" = 600 ]
check 'app: restart' ctl 'do' restart
check 'app: running after restart' wait_state running 60
check 'app: ARTEX received the key' not grep -q 'no LLM provider' <<< "$(tail -n 12 "$ARTEX_BASE/logs/artex.log")"
check 'app: chosen password survives a restart' json_login "$chosen"

check 'stop before removal' ctl stop
sed "s|/data/artex|$ARTEX_BASE|g" "$ARTEX_MODDIR/uninstall.sh" | "$ARTEX_BB" sh
check 'uninstall removes the Debian system' [ ! -e "$ARTEX_BASE/rootfs" ]
check 'uninstall keeps the database' [ -s "$ARTEX_BASE/state/postgres/data/PG_VERSION" ]
check 'uninstall keeps added skills' [ -d "$ARTEX_BASE/state/skills/my-skill" ]

if [ "${ARTEX_TEST_REINSTALL:-0}" = 1 ]; then
  check 'reinstall over kept data' ctl setup
  check 'kept password logs in after reinstall' json_login "$chosen"
fi
echo "failures: $failures"
[ "$failures" -eq 0 ]
