#!/system/bin/sh
# Host side of ARTEX on Android: builds the Debian chroot, starts it in private
# namespaces and stops it. See docs/android-magisk.md.
# shellcheck disable=SC3043
set -u

MODDIR=${ARTEX_MODDIR:-$(cd "${0%/*}" && pwd)}
BASE=${ARTEX_BASE:-/data/artex}
ROOTFS=$BASE/rootfs
STATE=$BASE/state
RUN=$BASE/run
LOGS=$BASE/logs
ENV_FILE=$BASE/artex.env
PIDFILE=$RUN/init.pid
LOG=$LOGS/artex.log
MAX_LOG_KB=10240

# Magisk runs module scripts in its own BusyBox, but `su -c artexctl` arrives
# through the system shell. Re-exec so both behave the same.
if [ -z "${ARTEX_BB:-}" ]; then
  for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
    if [ -x "$bb" ]; then
      ARTEX_BB=$bb ASH_STANDALONE=1 exec "$bb" sh "$0" "$@"
    fi
  done
  echo "artexctl: the Magisk BusyBox was not found" >&2
  exit 1
fi
export ARTEX_BB
BB=$ARTEX_BB

say() { echo "[artex] $*"; }
die() { echo "[artex] ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run this as root: su -c artexctl ${1:-status}"

random_word() { tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "$1"; }

# Value of KEY in artex.env, or a default. The file is data, never executed.
setting() {
  local value
  value=$(grep "^$1=" "$ENV_FILE" 2>/dev/null | tail -n 1 | cut -d= -f2-)
  echo "${value:-$2}"
}

write_default_env() {
  [ -f "$ENV_FILE" ] && return 0
  (
    umask 077
    cat > "$ENV_FILE.tmp" <<EOF
# ARTEX settings. One KEY=value per line, without quotes.
# Apply changes with: su -c artexctl restart

# Start ARTEX when the phone boots (1) or only by hand (0).
AUTOSTART=1
# Keep the CPU awake while ARTEX runs. Tasks stall in deep sleep without it,
# but it drains the battery.
WAKELOCK=0
# With Central on this phone: pause its heavy tools (Ollama, Hermes, Minecraft)
# while ARTEX runs, because they do not fit in memory together.
ONE_HEAVY=1
# Cap for everything ARTEX runs together, in MiB (0 disables it).
MEMORY_LIMIT_MB=2560
# DNS servers used inside the chroot, separated by spaces.
DNS=1.1.1.1 8.8.8.8

# Per-command limits applied by ARTEX.
ARTEX_TOOL_MEMORY_LIMIT_MB=1024
ARTEX_TOOL_TIMEOUT_S=120
ARTEX_TOOL_PIDS_LIMIT=256

# LLM provider: anthropic, openai, openai-responses, gemini or local (a server of
# yours that speaks the OpenAI protocol; it needs the address and the model).
# You can leave this blank and use System > LLM in the console.
ARTEX_LLM_PROVIDER=
ANTHROPIC_API_KEY=
OPENAI_API_KEY=
GEMINI_API_KEY=
ARTEX_LLM_MODEL=
ARTEX_LLM_BASE_URL=
# Only for local: optional key, and the context the server really uses, in K tokens.
ARTEX_LLM_LOCAL_KEY=
ARTEX_LLM_CONTEXT_K=32
ARTEX_LLM_PROXY=
ARTEX_LLM_STREAM=1

# Generated on this phone. The console user is ARTEX.
CONSOLE_PASSWORD=$(random_word 20)
POSTGRES_PASSWORD=$(random_word 40)
EOF
  ) || die "could not write $ENV_FILE"
  mv "$ENV_FILE.tmp" "$ENV_FILE" || die "could not write $ENV_FILE"
}

# Rewrites KEY=value in place, keeping comments and order.
save_setting() {
  local line done_=0
  (
    umask 077
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$1="*) [ $done_ = 1 ] || printf '%s=%s\n' "$1" "$2"; done_=1 ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$ENV_FILE" > "$ENV_FILE.tmp"
    [ $done_ = 1 ] || printf '%s=%s\n' "$1" "$2" >> "$ENV_FILE.tmp"
  ) && mv "$ENV_FILE.tmp" "$ENV_FILE" || die "could not update $ENV_FILE"
}

# PID, seen from Android, of the first process inside the chroot.
init_pid() {
  local pid
  pid=$(cat "$PIDFILE" 2>/dev/null) || return 1
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  # The marker argument guards against a recycled PID after a crash or reboot.
  [ -r "/proc/$pid/cmdline" ] || return 1
  tr '\000' ' ' 2>/dev/null < "/proc/$pid/cmdline" | grep -q 'artex-guest' || return 1
  echo "$pid"
}

healthy() {
  "$BB" wget -q -T 3 -O /dev/null http://127.0.0.1:8787/api/health 2>/dev/null
}

port_busy() {
  cat /proc/net/tcp /proc/net/tcp6 2>/dev/null | tr -s ' ' |
    grep -q "^ *[0-9]*: [0-9A-F]*:$(printf '%04X' "$1") [0-9A-F]*:[0-9A-F]* 0A "
}

# ---- Entering the chroot ---------------------------------------------------

# Runs inside the new namespaces. All mounts live in a private mount namespace:
# Android never sees them and they vanish with the last process.
ns_main() {
  local mode=$1 pid rest limit cg f n
  # /proc is still Android's here, so this is our PID as Android sees it.
  read -r pid rest < /proc/self/stat
  if [ "$mode" = run ]; then echo "$pid" > "$PIDFILE"; fi

  "$BB" mount --make-rprivate / || die "could not make the mounts private"

  # Fresh /proc, read-only /sys, and a minimal /dev. Android's own /dev holds the
  # flash partitions and must not be reachable by an autonomous agent.
  "$BB" mount -t proc proc "$ROOTFS/proc" || die "could not mount /proc"
  for f in /proc/sys /proc/sysrq-trigger; do
    [ -e "$ROOTFS$f" ] || continue
    "$BB" mount -o bind "$ROOTFS$f" "$ROOTFS$f" &&
      "$BB" mount -o remount,bind,ro "$ROOTFS$f" || die "could not protect $f"
  done
  "$BB" mount -t sysfs -o ro sysfs "$ROOTFS/sys" || die "could not mount /sys"
  "$BB" mount -t tmpfs -o mode=755,nosuid tmpfs "$ROOTFS/dev" || die "could not mount /dev"
  while read -r f n; do
    # shellcheck disable=SC2086
    "$BB" mknod -m 666 "$ROOTFS/dev/$f" c $n || die "could not create /dev/$f"
  done <<EOF
null 1 3
zero 1 5
full 1 7
random 1 8
urandom 1 9
tty 5 0
EOF
  mkdir -p "$ROOTFS/dev/pts" "$ROOTFS/dev/shm"
  "$BB" mount -t devpts -o newinstance,ptmxmode=0666,mode=620,gid=5 devpts "$ROOTFS/dev/pts" ||
    die "could not mount /dev/pts"
  ln -s pts/ptmx "$ROOTFS/dev/ptmx"
  ln -s /proc/self/fd "$ROOTFS/dev/fd"
  ln -s /proc/self/fd/0 "$ROOTFS/dev/stdin"
  ln -s /proc/self/fd/1 "$ROOTFS/dev/stdout"
  ln -s /proc/self/fd/2 "$ROOTFS/dev/stderr"
  "$BB" mount -t tmpfs -o mode=1777,nosuid,nodev,size=512m tmpfs "$ROOTFS/dev/shm" ||
    die "could not mount /dev/shm"
  "$BB" mount -t tmpfs -o mode=755,nosuid,nodev,size=16m tmpfs "$ROOTFS/run" ||
    die "could not mount /run"

  if [ "$mode" = run ]; then
    for f in data keys skills postgres; do
      case $f in
        postgres) n=/var/lib/artex-postgres ;;
        *) n=/app/$f ;;
      esac
      mkdir -p "$ROOTFS$n"
      "$BB" mount -o bind "$STATE/$f" "$ROOTFS$n" || die "could not mount $n"
    done
  fi

  # Best effort: the kernel may not have the v1 memory controller.
  limit=$(setting MEMORY_LIMIT_MB 2560)
  cg=/dev/memcg/artex
  case "$limit" in ''|0|*[!0-9]*) limit= ;; esac
  if [ "$mode" = run ] && [ -n "$limit" ] && [ -f /dev/memcg/memory.limit_in_bytes ]; then
    mkdir -p "$cg" 2>/dev/null
    if echo $((limit * 1048576)) > "$cg/memory.limit_in_bytes" 2>/dev/null &&
      echo "$pid" > "$cg/cgroup.procs" 2>/dev/null; then
      say "memory limit: $limit MiB"
    else
      say "WARNING: could not apply the memory limit"
    fi
  fi
  # Give up ARTEX before Android itself when memory runs out.
  echo 200 > /proc/self/oom_score_adj 2>/dev/null

  cd / || exit 1
  # Settings travel on fd 3 so that secrets never sit in the chroot or in argv.
  exec 3< "$ENV_FILE"
  exec "$BB" env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root LANG=C.UTF-8 TERM="${TERM:-xterm}" \
    "$BB" chroot "$ROOTFS" /bin/bash "/opt/artex-guest/$mode.sh"
}

# Runs ns_main in every namespace the kernel offers. Mount is mandatory.
enter_namespaces() {
  local flags="-m" unshare="$BB unshare"
  "$BB" --list | grep -qx unshare || unshare=/system/bin/unshare
  # shellcheck disable=SC2086
  $unshare -m true 2>/dev/null || die "this kernel cannot create mount namespaces"
  for ns in i u; do
    # shellcheck disable=SC2086
    $unshare -$ns true 2>/dev/null && flags="$flags -$ns"
  done
  # shellcheck disable=SC2086
  if $unshare -p -f true 2>/dev/null; then
    flags="$flags -p -f"
  else
    say "WARNING: no PID namespace; ARTEX agents will be able to see Android processes"
  fi
  # shellcheck disable=SC2086
  $unshare $flags "$BB" sh "$MODDIR/artexctl.sh" __ns "$1"
}

# ---- Central ---------------------------------------------------------------
# Central is a second, independent environment: its own Alpine chroot and its own
# data in /data/local/central. ARTEX only sends it the fixed commands below, from
# the Android side. Nothing inside the ARTEX chroot can reach them.

CENTRAL_OLD=${ARTEX_CENTRAL_OLD:-/data/adb/modules/central}

# A separate Central module that is still enabled wins, so two never run at once.
central_separate() { [ -f "$CENTRAL_OLD/central.sh" ] && [ ! -f "$CENTRAL_OLD/disable" ] && [ ! -f "$CENTRAL_OLD/remove" ]; }
central_bundled() { [ -f "$MODDIR/central/central.sh" ] && ! central_separate; }
central() { env -u ARTEX_BB sh "$MODDIR/central/central.sh" "$@"; }
central_on() { central_bundled && central ligada 2>/dev/null; }

need_central() {
  central_bundled || die "Central is not part of this module, or its separate module is still active"
  central ligada 2>/dev/null || die "Central is not running"
}

central_make_room() {
  [ "$(setting ONE_HEAVY 1)" = 1 ] && central_on || return 0
  say "Pausing the heavy tools of Central: $(central poupar 2>/dev/null | tr '\n' ' ')"
}
central_give_back() { central_on && central retomar >/dev/null 2>&1 < /dev/null; return 0; }

cmd_central_status() {
  local mode=absent view=null
  if central_separate; then mode=separate
  elif central_bundled; then
    if ! central ready; then mode=not_installed
    elif ! central ligada; then mode=stopped
    else
      mode=running
      view=$(central exposicao ver 2>/dev/null)
      case "$view" in '{'*'}') ;; *) view=null ;; esac
    fi
  fi
  printf '{"state":%s,"version":%s,"exposure":%s}\n' "$(json "$mode")" \
    "$(json "$(cat "$MODDIR/central/VERSION" 2>/dev/null)")" "$view"
}

# Changes what other devices can reach. Takes one JSON object, checked by Central.
cmd_central_expose() { need_central; central exposicao mudar; }

cmd_central_open() { need_central; central open >/dev/null; say "opened"; }

cmd_central_setup() {
  central_bundled || die "Central is not part of this module, or its separate module is still active"
  central setup || die "Central was not installed. Check the Wi-Fi and try again"
}
cmd_central_start() {
  central_bundled || die "Central is not part of this module, or its separate module is still active"
  central up && central ligada || die "Central did not start"
  if init_pid >/dev/null; then central_make_room; fi
}
cmd_central_stop() { need_central; central down || die "Central did not stop"; }

# Makes FreeLLMAPI, the router of cloud models inside Central, the main AI of ARTEX.
# Saves only after a real answer with a tool call. Prints JSON like test-llm.
cmd_central_ai() {
  local key url=http://127.0.0.1:3001/v1 answer context i=0
  need_central
  init_pid >/dev/null || die "ARTEX is not running"
  if ! port_busy 3001; then
    central start freellmapi >/dev/null 2>&1 || { echo '{"ok":false,"error":"no_freellmapi","detail":"","models":[]}'; return 0; }
    while [ $i -lt 20 ] && ! port_busy 3001; do sleep 1; i=$((i + 1)); done
  fi
  key=$(central chave-ia 2>/dev/null | tail -n 1)
  case "$key" in ''|*[!A-Za-z0-9._:/+=~-]*) echo '{"ok":false,"error":"no_account","detail":"","models":[]}'; return 0 ;; esac
  answer=$(printf '%s\n' "$url" auto "$key" | in_guest /bin/bash /opt/artex-guest/test-llm.sh) || die "the test did not run"
  case "$answer" in
    *'"ok":true'*)
      # The router picks a model per request, so keep to the smallest useful context
      # unless it reports a larger one.
      context=$(printf '%s' "$answer" | sed -n 's/.*"context":\([0-9]*\).*/\1/p')
      context=$((${context:-0} / 1000))
      if [ $context -ge 128 ]; then context=128; elif [ $context -ge 64 ]; then context=64; else context=32; fi
      save_setting ARTEX_LLM_LOCAL_KEY "$key"
      save_setting ARTEX_LLM_BASE_URL "$url"
      save_setting ARTEX_LLM_MODEL auto
      save_setting ARTEX_LLM_CONTEXT_K "$context"
      save_setting ARTEX_LLM_PROVIDER local ;;
  esac
  printf '%s\n' "$answer"
}

# ---- Commands --------------------------------------------------------------

write_resolv_conf() {
  local ip
  rm -f "$ROOTFS/etc/resolv.conf"
  for ip in $(setting DNS "1.1.1.1 8.8.8.8"); do echo "nameserver $ip"; done > "$ROOTFS/etc/resolv.conf"
}

# Copies what belongs to this module version. Skills added by the user stay.
sync_app() {
  local want
  want=$(cat "$MODDIR/payload/VERSION")
  mkdir -p "$ROOTFS/opt/artex-guest" "$ROOTFS/app" "$STATE/skills"
  cp "$MODDIR"/guest/*.sh "$MODDIR"/guest/*.py "$ROOTFS/opt/artex-guest/" || die "could not copy the guest scripts"
  [ "$(cat "$ROOTFS/app/.version" 2>/dev/null)" = "$want" ] && [ -d "$STATE/skills/api-recon" ] && return 0
  cp "$MODDIR/payload/artex" "$ROOTFS/app/artex.tmp" &&
    chmod 755 "$ROOTFS/app/artex.tmp" &&
    mv "$ROOTFS/app/artex.tmp" "$ROOTFS/app/artex" &&
    cp "$MODDIR/payload/start.sh" "$MODDIR/payload/reset-password.sh" "$ROOTFS/app/" &&
    chmod 755 "$ROOTFS/app/start.sh" "$ROOTFS/app/reset-password.sh" &&
    cp -R "$MODDIR/payload/skills/." "$STATE/skills/" || die "could not copy ARTEX"
  echo "$want" > "$ROOTFS/app/.version"
}

cmd_setup() {
  local rebuild=0 want
  case "${1:-}" in
    '') ;;
    --rebuild) rebuild=1 ;;
    *) die "usage: artexctl setup [--rebuild]" ;;
  esac
  [ -d /proc/sysvipc ] || die "this kernel has no System V IPC, which PostgreSQL needs"
  mkdir -p "$BASE" "$STATE/data" "$STATE/keys" "$STATE/skills" "$STATE/postgres" "$RUN" "$LOGS"
  chmod 700 "$BASE" "$STATE" "$LOGS" "$RUN"
  # mkdir is atomic, so two taps on Action cannot build the same system twice.
  if ! mkdir "$RUN/setup.lock" 2>/dev/null; then
    if kill -0 "$(cat "$RUN/setup.lock/pid" 2>/dev/null)" 2>/dev/null; then
      die "a setup is already running"
    fi
  fi
  echo $$ > "$RUN/setup.lock/pid"
  trap 'rm -rf "$RUN/setup.lock"' EXIT
  trap 'exit 130' INT TERM HUP

  if [ "$rebuild" = 1 ] && [ -d "$ROOTFS" ]; then
    cmd_stop
    grep -q " $ROOTFS" /proc/mounts && die "something is still mounted under $ROOTFS; reboot and try again"
    say "Removing the old Debian system (your data is kept)"
    rm -rf "$ROOTFS"
  fi
  write_default_env

  want=$(cat "$MODDIR/payload/RUNTIME")
  if [ "$(cat "$ROOTFS/.artex-runtime" 2>/dev/null)" != "$want" ]; then
    init_pid >/dev/null && cmd_stop
    if [ ! -f "$ROOTFS/.artex-base" ]; then
      say "Extracting Debian"
      rm -rf "$ROOTFS" "$ROOTFS.new"
      mkdir -p "$ROOTFS.new"
      "$BB" tar -xzf "$MODDIR/payload/debian.tar.gz" -C "$ROOTFS.new" || die "could not extract Debian"
      touch "$ROOTFS.new/.artex-base"
      mv "$ROOTFS.new" "$ROOTFS" || die "could not move Debian into place"
    fi
    write_resolv_conf
    sync_app
    mkdir -p "$ROOTFS/opt/api-recon-runtime"
    cp "$MODDIR/payload/skills/api-recon/scripts/package.json" \
      "$MODDIR/payload/skills/api-recon/scripts/package-lock.json" \
      "$MODDIR/payload/skills/api-recon/scripts/.npmrc" "$ROOTFS/opt/api-recon-runtime/" ||
      die "could not copy the api-recon lockfile"
    say "Installing the tools. This downloads about 1 GB; keep the screen on and stay on Wi-Fi."
    enter_namespaces provision || die "setup stopped before the end. Run it again to continue."
    echo "$want" > "$ROOTFS/.artex-runtime"
  fi
  say "Setup complete"
  cmd_start
}

rotate_log() {
  local kb
  kb=$(du -k "$LOG" 2>/dev/null | cut -f1)
  if [ "${kb:-0}" -gt "$MAX_LOG_KB" ]; then
    # Copy and truncate: the writer keeps its append-mode descriptor.
    cp "$LOG" "$LOG.1" && : > "$LOG"
  fi
}

# Detached parent of the chroot. Keeps the log bounded and releases the wakelock.
supervise() {
  local child
  trap '' HUP
  enter_namespaces run >> "$LOG" 2>&1 < /dev/null &
  child=$!
  if [ "$(setting WAKELOCK 0)" = 1 ]; then echo artex > /sys/power/wake_lock 2>/dev/null; fi
  while kill -0 "$child" 2>/dev/null; do
    rotate_log
    sleep 30 &
    wait $!
  done
  # The PID file is left behind: init_pid ignores a stale one, and a new instance
  # may already have written its own while this one slept.
  init_pid >/dev/null || echo artex > /sys/power/wake_unlock 2>/dev/null
}

cmd_start() {
  local i
  [ -f "$ROOTFS/.artex-runtime" ] || die "the setup is not finished; run: su -c artexctl setup"
  if init_pid >/dev/null; then say "already running: http://127.0.0.1:8787"; return 0; fi
  for i in 8787 8788; do
    port_busy $i && die "port $i is already used by another program"
  done
  mkdir -p "$RUN" "$LOGS" "$STATE/data" "$STATE/keys" "$STATE/skills" "$STATE/postgres"
  rm -f "$PIDFILE"
  write_default_env
  # A new database must never start without a password to claim the console with.
  if [ ! -s "$STATE/postgres/data/PG_VERSION" ] && [ -z "$(setting CONSOLE_PASSWORD '')" ]; then
    save_setting CONSOLE_PASSWORD "$(random_word 20)"
  fi
  write_resolv_conf
  sync_app
  rotate_log
  central_make_room
  say "Starting"
  "$BB" setsid "$BB" sh "$MODDIR/artexctl.sh" __supervise > /dev/null 2>&1 < /dev/null &
  i=0
  while [ $i -lt 90 ]; do
    sleep 2
    i=$((i + 1))
    if healthy; then say "Running: http://127.0.0.1:8787 (user ARTEX)"; return 0; fi
    if [ $i -gt 5 ] && ! init_pid >/dev/null; then break; fi
  done
  tail -n 20 "$LOG" >&2
  init_pid >/dev/null || central_give_back
  die "ARTEX did not become ready. Full log: $LOG"
}

cmd_stop() {
  local pid i=0
  pid=$(init_pid) || { say "not running"; return 0; }
  say "Stopping"
  kill -TERM "$pid" 2>/dev/null
  while [ $i -lt 45 ] && init_pid >/dev/null; do sleep 1; i=$((i + 1)); done
  if init_pid >/dev/null; then
    say "WARNING: no clean stop after 45 s; killing it"
    kill -KILL "$pid" 2>/dev/null
    sleep 1
  fi
  init_pid >/dev/null && die "could not stop ARTEX (PID $pid)"
  say "Stopped"
  [ "${1:-}" = restarting ] || central_give_back
}

cmd_status() {
  local pid cg=/dev/memcg/artex/memory.usage_in_bytes
  say "module: $(cat "$MODDIR/payload/VERSION")"
  if [ ! -f "$ROOTFS/.artex-runtime" ]; then
    say "setup: not finished (su -c artexctl setup)"
    return 0
  fi
  if pid=$(init_pid); then
    if healthy; then say "running: http://127.0.0.1:8787 (user ARTEX, PID $pid)"
    else say "started, but the console is not answering (PID $pid)"; fi
    [ -r $cg ] && say "memory: $(($(cat $cg) / 1048576)) MiB of $(setting MEMORY_LIMIT_MB 2560) MiB"
  else
    say "stopped"
  fi
}

# Runs a guest command in the namespaces of the live instance.
in_guest() {
  local pid nsenter="$BB nsenter" flags="-m" ns
  pid=$(init_pid) || die "ARTEX is not running"
  "$BB" --list | grep -qx nsenter || nsenter=/system/bin/nsenter
  for ns in ipc:i uts:u pid:p; do
    [ "$(readlink "/proc/$pid/ns/${ns%:*}")" = "$(readlink "/proc/self/ns/${ns%:*}")" ] || flags="$flags -${ns#*:}"
  done
  # shellcheck disable=SC2086
  $nsenter -t "$pid" $flags "$BB" env -i \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    HOME=/root LANG=C.UTF-8 TERM="${TERM:-xterm}" "$BB" chroot "$ROOTFS" "$@"
}

# Changes the console password of the running ARTEX.
change_password() {
  init_pid >/dev/null || die "start ARTEX first: su -c artexctl start"
  # Secrets go through stdin, not argv.
  { setting POSTGRES_PASSWORD ''; printf '%s\n' "$1"; } |
    in_guest /bin/bash /opt/artex-guest/reset-password.sh || die "the password was not changed"
}

cmd_reset_password() {
  local new
  new=$(random_word 20)
  change_password "$new"
  save_setting CONSOLE_PASSWORD "$new"
  say "New console password: $new"
}

# Sets the password read from stdin. A chosen password is not stored on the phone.
cmd_set_password() {
  local new
  IFS= read -r new
  case "$new" in
    ' '*|*' ') die "the password cannot start or end with a space" ;;
  esac
  [ "$(printf '%s' "$new" | tr -d '\000-\037\177' | wc -c)" = "$(printf '%s' "$new" | wc -c)" ] ||
    die "the password has invalid characters"
  [ "${#new}" -ge 8 ] || die "the password needs at least 8 characters"
  [ "$(printf '%s' "$new" | wc -c)" -le 72 ] || die "the password is too long"
  change_password "$new"
  save_setting CONSOLE_PASSWORD ''
  say "Console password changed"
}

# Reads KEY=value lines from stdin. Everything is checked before anything is saved.
cmd_set() {
  local input line
  [ -f "$ENV_FILE" ] || { mkdir -p "$BASE" && chmod 700 "$BASE" && write_default_env; }
  input=$(cat)
  check_settings "$input"
  while IFS= read -r line; do
    [ -n "$line" ] && save_setting "${line%%=*}" "${line#*=}"
  done <<EOF
$input
EOF
  say "Settings saved"
}

# Stops at the first KEY=value line that is not acceptable.
check_settings() {
  local line key value
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      AUTOSTART|WAKELOCK|ONE_HEAVY) case "$value" in 0|1) ;; *) die "$key must be 0 or 1" ;; esac ;;
      MEMORY_LIMIT_MB)
        case "$value" in ''|*[!0-9]*) die "the memory limit must be a number" ;; esac
        [ "$value" = 0 ] || { [ "$value" -ge 1024 ] && [ "$value" -le 65536 ]; } || die "the memory limit must be 0 or at least 1024 MiB"
        ;;
      ARTEX_LLM_PROVIDER)
        case "$value" in ''|anthropic|openai|openai-responses|gemini|local) ;; *) die "unknown provider" ;; esac ;;
      ARTEX_LLM_MODEL) case "$value" in *[!A-Za-z0-9._:/@+-]*) die "the model name has invalid characters" ;; esac ;;
      ARTEX_LLM_BASE_URL)
        case "$value" in
          *[!A-Za-z0-9._:/@%?=\&~+-]*) die "the address has invalid characters" ;;
          ''|http://?*|https://?*) ;;
          *) die "the address must start with http:// or https://" ;;
        esac ;;
      ARTEX_LLM_CONTEXT_K)
        case "$value" in ''|*[!0-9]*|?????*) die "the context must be a number" ;; esac
        [ "$value" -ge 32 ] || die "ARTEX needs a context of at least 32K tokens" ;;
      ANTHROPIC_API_KEY|OPENAI_API_KEY|GEMINI_API_KEY|ARTEX_LLM_LOCAL_KEY)
        case "$value" in *[!A-Za-z0-9._:/+=~-]*) die "the API key has invalid characters" ;; esac ;;
      *) die "this setting cannot be changed here: $key" ;;
    esac
  done <<EOF
$1
EOF
}

# Value of KEY in the caller's $input, or an empty line.
given() { echo "$(printf '%s\n' "$input" | sed -n "s/^$1=//p" | tail -n 1)"; }

# Tests a local model with the ARTEX_LLM_* lines read from stdin, saving nothing.
cmd_test_llm() {
  local input key
  input=$(cat)
  check_settings "$input"
  [ -n "$(given ARTEX_LLM_BASE_URL)" ] || die "the address must start with http:// or https://"
  key=$(given ARTEX_LLM_LOCAL_KEY)
  # The saved key goes only to the address it was saved for.
  [ -n "$key" ] || [ "$(given ARTEX_LLM_BASE_URL)" != "$(setting ARTEX_LLM_BASE_URL '')" ] ||
    key=$(setting ARTEX_LLM_LOCAL_KEY '')
  printf '%s\n' "$(given ARTEX_LLM_BASE_URL)" "$(given ARTEX_LLM_MODEL)" "$key" |
    in_guest /bin/bash /opt/artex-guest/test-llm.sh
}

# "PORT NAME" of each open TCP port that 127.0.0.1 reaches. NAME is the folder of
# the Linux environment the program lives in, such as /data/local/NAME, or the program.
open_ports() {
  local port pid name path
  mkdir -p "$RUN"
  # shellcheck disable=SC2012
  ls -l /proc/[0-9]*/fd 2>/dev/null | awk '
    /^\/proc\// { split($0, p, "/"); pid = p[3]; next }
    sub(/.*socket:\[/, "") { sub(/\].*/, ""); print $0, pid }' > "$RUN/sockets"
  cat /proc/net/tcp /proc/net/tcp6 2>/dev/null |
    awk 'NR == FNR { pid[$1] = $2; next }
      $4 == "0A" { split($2, a, ":"); if (a[1] ~ /^(0+|0100007F|0+FFFF00000100007F)$/) print a[2], ($10 in pid ? pid[$10] : 0) }' "$RUN/sockets" - |
    sort -u | while read -r port pid; do
      port=$((0x$port))
      case "$port" in 8787|8788) continue ;; esac
      name=$(cat "/proc/$pid/comm" 2>/dev/null)
      case "$name" in postgres*|redis*|sshd*|adbd*|mysqld*|mariadbd*) continue ;; esac
      for path in "$(readlink "/proc/$pid/root")" "$(readlink "/proc/$pid/cwd")" "$(readlink "/proc/$pid/exe")"; do
        case "$path" in
          /data/local/tmp/*) path=${path#/data/local/tmp/} ;;
          /data/local/*) path=${path#/data/local/} ;;
          /data/adb/modules/*) path=${path#/data/adb/modules/} ;;
          /data/data/com.termux/*) path=Termux ;;
          *) continue ;;
        esac
        name=${path%%/*}
        break
      done
      echo "$port $(printf '%s' "$name" | tr -cd 'A-Za-z0-9._-')"
    done
  rm -f "$RUN/sockets"
}

# Looks for AI servers that already run on this phone. Prints JSON.
cmd_find_ai() {
  init_pid >/dev/null || die "ARTEX is not running"
  { setting POSTGRES_PASSWORD ''; open_ports; } | in_guest /bin/bash /opt/artex-guest/find-ai.sh
}

# Offers an AI server to the agents as a tool. Takes the lines of test-llm, plus
# AI_NAME; a blank address removes the tool.
cmd_ai_tool() {
  local input name
  input=$(cat)
  name=$(printf '%s\n' "$input" | sed -n 's/^AI_NAME=//p' | tail -n 1 | tr -cd 'A-Za-z0-9._-')
  input=$(printf '%s\n' "$input" | grep -v '^AI_NAME=')
  check_settings "$input"
  { setting POSTGRES_PASSWORD ''; given ARTEX_LLM_BASE_URL; given ARTEX_LLM_MODEL; given ARTEX_LLM_LOCAL_KEY; echo "$name"; } |
    in_guest /bin/bash /opt/artex-guest/ai-tool.sh
}

# ---- Interface for the companion app ---------------------------------------

op_running() {
  local pid
  pid=$(cat "$RUN/op.pid" 2>/dev/null) || return 1
  [ -r "/proc/$pid/cmdline" ] && tr '\000' ' ' 2>/dev/null < "/proc/$pid/cmdline" | grep -q ' __op '
}

# Starts a long operation that outlives the app, and returns at once.
cmd_do() {
  local i=0
  case "${1:-}" in setup|rebuild|start|stop|restart|central-setup|central-start|central-stop) ;; *) die "unknown operation" ;; esac
  op_running && die "another operation is still running"
  mkdir -p "$RUN" "$LOGS"
  chmod 700 "$BASE" "$RUN" "$LOGS"
  rm -f "$RUN/op.pid" "$RUN/op.error"
  "$BB" setsid "$BB" sh "$MODDIR/artexctl.sh" __op "$1" > /dev/null 2>&1 < /dev/null &
  while [ $i -lt 20 ] && [ ! -s "$RUN/op.pid" ]; do sleep 0.1; i=$((i + 1)); done
  say "started: $1"
}

run_op() {
  local op=$1 command=$1 log=$LOGS/operation.log
  [ "$op" = rebuild ] && command="setup --rebuild"
  echo "$op" > "$RUN/op.name"
  : > "$log"
  echo $$ > "$RUN/op.pid"
  # The download would stall if the phone went to sleep.
  case "$op" in setup|rebuild|central-setup) echo artex-setup > /sys/power/wake_lock 2>/dev/null ;; esac
  # shellcheck disable=SC2086
  if ! "$BB" sh "$MODDIR/artexctl.sh" $command > "$log" 2>&1; then
    { grep 'ERROR' "$log" || tail -n 1 "$log"; } | tail -n 1 | sed 's/^\[[a-z-]*\] ERROR: //' > "$RUN/op.error"
  fi
  case "$op" in setup|rebuild|central-setup) echo artex-setup > /sys/power/wake_unlock 2>/dev/null ;; esac
  rm -f "$RUN/op.pid"
}

json() { printf '"%s"' "$(printf '%s' "$1" | tr -d '"\\\000-\037')"; }
json_bool() { if "$@" >/dev/null 2>&1; then printf true; else printf false; fi; }

runtime_current() { [ "$(cat "$ROOTFS/.artex-runtime" 2>/dev/null)" = "$(cat "$MODDIR/payload/RUNTIME")" ]; }

cmd_ui_status() {
  local state op='' busy='' step=0 key provider usage='' setup_pid
  setup_pid=$(cat "$RUN/setup.lock/pid" 2>/dev/null)
  if op_running; then
    op=$(cat "$RUN/op.name" 2>/dev/null)
    case "$op" in central-*) busy=$op; op='' ;; esac
    step=$(sed -n -e 's/^== \([0-9]\)\/5 .*/\1/p' -e 's/^- \[\([0-9]\)\/5\].*/\1/p' "$LOGS/operation.log" 2>/dev/null | tail -n 1)
  fi
  if { [ "$op" = setup ] || [ "$op" = rebuild ]; } && ! grep -q 'Setup complete' "$LOGS/operation.log"; then state=installing
  elif [ -z "$op" ] && [ -n "$setup_pid" ] && kill -0 "$setup_pid" 2>/dev/null; then state=installing
  elif [ "$op" = stop ]; then state=stopping
  elif ! runtime_current; then state=not_installed
  elif [ -n "$op" ]; then state=starting
  elif init_pid >/dev/null; then if healthy; then state=running; else state=starting; fi
  else state=stopped; fi

  provider=$(setting ARTEX_LLM_PROVIDER '')
  case "$provider" in
    openai*) key=OPENAI_API_KEY ;; gemini) key=GEMINI_API_KEY ;;
    local) key=ARTEX_LLM_BASE_URL; [ -n "$(setting ARTEX_LLM_MODEL '')" ] || key=ARTEX_LLM_MODEL ;;
    *) key=ANTHROPIC_API_KEY ;;
  esac
  [ "$state" = running ] && [ -r /dev/memcg/artex/memory.usage_in_bytes ] &&
    usage=$(($(cat /dev/memcg/artex/memory.usage_in_bytes) / 1048576))
  printf '{"version":%s,"state":%s,"step":%s,"error":%s,' "$(json "$(cat "$MODDIR/payload/VERSION")")" \
    "$(json "$state")" "${step:-0}" "$(json "$(cat "$RUN/op.error" 2>/dev/null)")"
  printf '"memory_mb":%s,"available_mb":%s,"free_gb":%s,' "${usage:-null}" \
    "$(($(grep '^MemAvailable:' /proc/meminfo | tr -s ' ' | cut -d' ' -f2) / 1024))" \
    "$(($(df -k "${BASE%/*}" | tail -n 1 | tr -s ' ' | cut -d' ' -f4) / 1048576))"
  printf '"generated_password":%s,"key_set":%s,"provider":%s,"model":%s,"base_url":%s,"context_k":%s,' \
    "$(json_bool [ -n "$(setting CONSOLE_PASSWORD '')" ])" "$(json_bool [ -n "$(setting $key '')" ])" \
    "$(json "$provider")" "$(json "$(setting ARTEX_LLM_MODEL '')")" "$(json "$(setting ARTEX_LLM_BASE_URL '')")" \
    "$(json "$(setting ARTEX_LLM_CONTEXT_K 32)")"
  printf '"central_op":%s,"one_heavy":%s,' "$(json "$busy")" "$(json_bool [ "$(setting ONE_HEAVY 1)" = 1 ])"
  printf '"autostart":%s,"wakelock":%s,"memory_limit_mb":%s}\n' "$(json_bool [ "$(setting AUTOSTART 1)" = 1 ])" \
    "$(json_bool [ "$(setting WAKELOCK 0)" = 1 ])" "$(json "$(setting MEMORY_LIMIT_MB 2560)")"
}

cmd_ui_logs() {
  if op_running || [ -s "$RUN/op.error" ]; then tail -n 150 "$LOGS/operation.log" 2>/dev/null
  else tail -n 300 "$LOG" 2>/dev/null; fi
}

cmd_action() {
  if [ ! -f "$ROOTFS/.artex-runtime" ] || [ "$(cat "$ROOTFS/.artex-runtime")" != "$(cat "$MODDIR/payload/RUNTIME")" ]; then
    cmd_setup
  elif ! init_pid >/dev/null; then
    cmd_start
  fi
  cmd_status
  say "To see the first password: su -c artexctl password"
}

usage() {
  cat <<'EOF'
Usage: artexctl COMMAND
  setup [--rebuild]  install the Debian system (--rebuild starts it over; data is kept)
  start | stop | restart | status
  logs [-f]          show the log
  password           show the console password generated on this phone
  reset-password     set a new random console password
  set-password       set the console password read from stdin
  set                change settings, read from stdin as KEY=value lines
  test-llm           test a local model, read from stdin like set
  find-ai            list the AI servers that already run on this phone
  central-status     show Central and what it exposes, as JSON
  central-ai         use Central's FreeLLMAPI as the main AI
  shell              open a shell inside the chroot
Settings: /data/artex/artex.env
EOF
}

case "${1:-status}" in
  setup) cmd_setup "${2:-}" ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_stop restarting; cmd_start ;;
  status) cmd_status ;;
  logs) if [ "${2:-}" = -f ]; then tail -n 50 -f "$LOG"; else tail -n 200 "$LOG"; fi ;;
  password)
    say "user: ARTEX"
    say "password: $(setting CONSOLE_PASSWORD '(chosen by you, or not created yet)')"
    say "If you changed it in the console, this is the old one."
    ;;
  reset-password) cmd_reset_password ;;
  set-password) cmd_set_password ;;
  set) cmd_set ;;
  test-llm) cmd_test_llm ;;
  find-ai) cmd_find_ai ;;
  ai-tool) cmd_ai_tool ;;
  central-status) cmd_central_status ;;
  central-expose) cmd_central_expose ;;
  central-open) cmd_central_open ;;
  central-setup) cmd_central_setup ;;
  central-start) cmd_central_start ;;
  central-stop) cmd_central_stop ;;
  central-ai) cmd_central_ai ;;
  do) cmd_do "${2:-}" ;;
  ui-status) cmd_ui_status ;;
  ui-logs) cmd_ui_logs ;;
  ui-password) setting CONSOLE_PASSWORD '' ;;
  shell) in_guest /bin/bash -l ;;
  action) cmd_action ;;
  boot)
    # A lock left by a setup that the reboot interrupted is stale by definition.
    rm -rf "$RUN/setup.lock" "$PIDFILE" "$RUN/op.pid" "$RUN/op.error"
    [ -f "$ROOTFS/.artex-runtime" ] && [ "$(setting AUTOSTART 1)" = 1 ] && {
      cmd_start
      # Central boots on its own and may come up later.
      i=0
      while central_bundled && central ready && [ $i -lt 60 ] && ! central_on; do sleep 10; i=$((i + 1)); done
      if init_pid >/dev/null; then central_make_room; fi
    } >> "$LOGS/boot.log" 2>&1
    ;;
  __ns) ns_main "$2" ;;
  __supervise) supervise ;;
  __op) run_op "$2" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
