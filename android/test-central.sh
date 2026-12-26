#!/bin/bash
# Checks how artexctl drives Central, on a Linux PC and without a phone. The real
# Central scripts run against a temporary folder; only its chroot is replaced.
#
#   ARTEX_CENTRAL_ZIP=central.zip ARTEX_ANDROID_ARCH=amd64 android/build-module.sh
#   sudo unshare -n android/test-central.sh dist/android/stage-amd64
set -uo pipefail
work=$(mktemp -d)
cp -R "$1/." "$work/module"
export ARTEX_BB=/bin/busybox ASH_STANDALONE=1 ARTEX_MODDIR=$work/module ARTEX_BASE=$work/artex ARTEX_CENTRAL_OLD=$work/old
export CENTRAL_HERE=$work/module/central/guest CENTRAL_STATE=$work/state CENTRAL_LOGS=$work/logs CENTRAL_SRV=$work/srv
failures=0
check() { local what=$1; shift; if "$@" > /dev/null 2>&1; then echo "ok    $what"; else echo "FAIL  $what"; failures=$((failures + 1)); fi; }
not() { ! "$@"; }
ctl() { "$ARTEX_BB" sh "$ARTEX_MODDIR/artexctl.sh" "$@"; }
status() { ctl central-status | jq -e "$1"; }
ip link set lo up
mkdir -p "$work"/state/{installed,enabled,run,secrets} "$work"/{logs,srv,artex/rootfs,artex/run,artex/logs,artex/state} "$work/bin"
chmod 755 "$work"
check 'the bundled files match their list' sh -c "cd '$work/module/central' && sha256sum -c MANIFEST"

# The Android half of Central needs a phone, so stand in for it.
cat > "$work/module/central/central.sh" <<'STUB'
case "$1" in
  ready) [ -f "$CENTRAL_STATE/ready" ] ;;
  ligada) [ -f "$CENTRAL_STATE/on" ] ;;
  up) touch "$CENTRAL_STATE/on" ;;
  down) rm -f "$CENTRAL_STATE/on" ;;
  setup) touch "$CENTRAL_STATE/ready" "$CENTRAL_STATE/on" ;;
  open) echo opened >> "$CENTRAL_STATE/calls" ;;
  *) echo "$*" >> "$CENTRAL_STATE/calls"; exec /bin/sh "$CENTRAL_HERE/svc" "$@" ;;
esac
STUB
# Small stand-ins for the heavy tools and for FreeLLMAPI.
for tool in ollama hermes minecraft; do
  printf 'NAME=%s\ndo_start() { run app sleep 600; }\n' $tool > "$CENTRAL_HERE/services/$tool.sh"
done
port=3001
printf 'NAME=FreeLLMAPI\ndo_start() { run app python3 %s %s %s free-key; }\n' "$PWD/$(dirname "$0")/test-llm-server.py" $port "$work/llm.log" > "$CENTRAL_HERE/services/freellmapi.sh"
svc() { sh "$CENTRAL_HERE/svc" "$@"; }

check 'not installed is reported' status '.state == "not_installed" and .exposure == null'
check 'install through the app' ctl 'do' central-setup
sleep 1
check 'running after the install' status '.state == "running" and (.exposure.itens | length) > 0 and .version == "v0.14.0"'
check 'the end of the operation is reported' sh -c "'$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' ui-status | jq -e '.central_op == \"\" and .one_heavy and .error == \"\"'"
touch "$work"/state/installed/{nextcloud,ollama,hermes,freellmapi}
check 'a tool is opened to Tailscale' sh -c "echo '{\"id\":\"nextcloud\",\"meio\":\"tail\",\"valor\":true}' | '$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' central-expose | jq -e '.itens[] | select(.id == \"nextcloud\") | .tail'"
check 'an AI is never opened' not sh -c "echo '{\"id\":\"ollama\",\"meio\":\"tail\",\"valor\":true}' | '$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' central-expose"
check 'open the panel' ctl central-open

# One heavy program at a time. 8787 stands for ARTEX.
up() { [ -n "$(ls "$work/state/run/$1".*.pid 2>/dev/null)" ]; }
touch "$work/state/installed/minecraft"
svc start ollama; svc start hermes; svc start minecraft; svc stop minecraft
check 'Hermes is running' up hermes
eval "$(sed -n '/^setting()/,/^}/p; /^central_separate/,/^central_give_back/p' "$ARTEX_MODDIR/artexctl.sh" | sed 's/^central() .*/central() { "$ARTEX_BB" sh "$ARTEX_MODDIR\/central\/central.sh" "$@"; }/')"
MODDIR=$ARTEX_MODDIR ENV_FILE=$work/artex/artex.env CENTRAL_OLD=$ARTEX_CENTRAL_OLD
say() { echo "$*"; }
check 'starting ARTEX pauses Hermes' central_make_room
check 'Hermes is paused' not up hermes
check 'Ollama stays on for private and backup answers' up ollama
check 'it stays marked to start with the phone' test -f "$work/state/enabled/hermes"
check 'a heavy tool is refused meanwhile' not svc start hermes
check 'a tool the person had stopped stays stopped' not test -f "$work/state/pausadas/minecraft"
touch -d '10 minutes ago' "$work/state/um-por-vez"
python3 -m http.server 8787 --bind 127.0.0.1 -d "$work/srv" > /dev/null 2>&1 & artex=$!
sleep 1
check 'still refused while ARTEX is up' not svc start hermes
kill $artex; wait $artex 2>/dev/null
check 'stopping ARTEX brings Hermes back' central_give_back
check 'Hermes is running again' up hermes
check 'Minecraft was not started' not up minecraft
echo ONE_HEAVY=0 > "$work/artex/artex.env"
central_make_room > /dev/null
check 'the rule can be turned off' up hermes

check 'the AI needs ARTEX running' not ctl central-ai
# ARTEX runs only with its chroot, so replace the two calls that enter it.
sed -i -e 's|^in_guest() {|in_guest() { shift 2; bash "$MODDIR/guest/test-llm.sh"; return; |' -e 's|^init_pid() {|init_pid() { echo 1; return; |' "$ARTEX_MODDIR/artexctl.sh"
printf 'OPENAI_API_KEY=sk-real\n' > "$work/artex/artex.env"
check 'FreeLLMAPI without an account is explained' sh -c "'$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' central-ai | jq -e '.error == \"no_account\"'"
mkdir -p "$work/srv/freellmapi/dados"
python3 - "$work/srv/freellmapi/dados/freeapi.db" <<'DB'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute('create table settings(key text, value text)')
c.execute("insert into settings values('unified_api_key', 'wrong-key')"); c.commit()
DB
check 'a refused key is explained' sh -c "'$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' central-ai | jq -e '.error == \"key\"'"
check 'nothing is saved after a failure' not grep -q ARTEX_LLM_PROVIDER "$work/artex/artex.env"
python3 -c "import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute(\"update settings set value='free-key'\"); c.commit()" "$work/srv/freellmapi/dados/freeapi.db"
check 'FreeLLMAPI becomes the main AI' sh -c "'$ARTEX_BB' sh '$ARTEX_MODDIR/artexctl.sh' central-ai | jq -e .ok"
check 'its settings are saved' sh -c "grep -qx ARTEX_LLM_PROVIDER=local '$work/artex/artex.env' && grep -qx ARTEX_LLM_LOCAL_KEY=free-key '$work/artex/artex.env' && grep -qx ARTEX_LLM_MODEL=auto '$work/artex/artex.env' && grep -qx ARTEX_LLM_CONTEXT_K=32 '$work/artex/artex.env'"
check 'the OpenAI key is kept and not sent' sh -c "grep -qx OPENAI_API_KEY=sk-real '$work/artex/artex.env' && ! grep -q sk-real '$work/llm.log'"

# The separate module wins while it is enabled; the installer and the remover swap them.
mkdir -p "$work/old" && touch "$work/old/central.sh"
check 'an enabled separate module wins' status '.state == "separate"'
check 'nothing is sent to it' not ctl central-stop
touch "$work/old/disable"
check 'the bundled one is used after that' status '.state == "running"'
check 'stop Central' ctl central-stop
check 'stopped is reported' status '.state == "stopped"'

adb=$work/adb data=$work/data
mkdir -p "$adb/modules/central" "$data/local/central/rootfs/var/lib/central/secrets" "$data/local/tmp"
touch "$adb/modules/central/central.sh"; echo secret > "$data/local/central/rootfs/var/lib/central/secrets/x"; echo PANEL_PORT=9 > "$data/local/central/central.conf"
install_module() {
  rm -rf "$work/new" && cp -R "$1" "$work/new"
  sed -e "s|/data/adb|$adb|g" -e "s|/data/local|$data/local|g" -e "s|/data/artex|$work/artex|g" -e 's|df -k /data |df -k / |' "$work/new/customize.sh" > "$work/customize"
  (abort() { echo "$1"; exit 1; }; ui_print() { echo "$1"; }; set_perm() { chmod "$4" "$1"; }; set_perm_recursive() { :; }; pm() { :; }
    BOOTMODE=true ARCH=arm64 MODPATH=$work/new; . "$work/customize")
}
check 'install over the separate Central' install_module "$1"
check 'the separate module is disabled, not removed' test -f "$adb/modules/central/disable" -a -f "$adb/modules/central/central.sh"
check 'its settings are kept' grep -qx PANEL_PORT=9 "$data/local/central/central.conf"
check 'a private copy of its settings is made' sh -c "tar -tzf '$data/local/central/before-artex.tgz' | grep -q secrets/x && [ \$(stat -c %a '$data/local/central/before-artex.tgz') = 600 ]"
(getprop() { echo 1; }; pm() { :; }; . <(sed -e "s|/data/adb|$adb|g" -e "s|/data/artex|$work/none|g" "$1/uninstall.sh"))
check 'removing the module gives Central back' test ! -e "$adb/modules/central/disable" -a -f "$adb/modules/central/central.sh"
check 'the data of Central is untouched' grep -q secret "$data/local/central/rootfs/var/lib/central/secrets/x"
check 'an intact one is accepted again' install_module "$1"
echo >> "$1/central/guest/svc"
check 'a damaged Central is refused' not install_module "$1"
sed -i '$ d' "$1/central/guest/svc"

sh "$CENTRAL_HERE/svc" halt > /dev/null 2>&1
rm -rf "$work"
echo "failures: $failures"
[ "$failures" -eq 0 ]
