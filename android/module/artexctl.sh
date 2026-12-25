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
# Cap for everything ARTEX runs together, in MiB (0 disables it).
MEMORY_LIMIT_MB=2560
# DNS servers used inside the chroot, separated by spaces.
DNS=1.1.1.1 8.8.8.8

# Per-command limits applied by ARTEX.
ARTEX_TOOL_MEMORY_LIMIT_MB=1024
ARTEX_TOOL_TIMEOUT_S=120
ARTEX_TOOL_PIDS_LIMIT=256

# LLM provider. You can leave this blank and use System > LLM in the console.
ARTEX_LLM_PROVIDER=
ANTHROPIC_API_KEY=
OPENAI_API_KEY=
GEMINI_API_KEY=
ARTEX_LLM_MODEL=
ARTEX_LLM_BASE_URL=
ARTEX_LLM_PROXY=
ARTEX_LLM_STREAM=1

# Generated on this phone. The console user is ARTEX.
CONSOLE_PASSWORD=$(random_word 20)
POSTGRES_PASSWORD=$(random_word 40)
EOF
  ) || die "could not write $ENV_FILE"
  mv "$ENV_FILE.tmp" "$ENV_FILE" || die "could not write $ENV_FILE"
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
  cp "$MODDIR"/guest/*.sh "$ROOTFS/opt/artex-guest/" || die "could not copy the guest scripts"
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
  write_resolv_conf
  sync_app
  rotate_log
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

cmd_reset_password() {
  local new
  init_pid >/dev/null || die "start ARTEX first: su -c artexctl start"
  new=$(random_word 20)
  # Secrets go through stdin, not argv.
  { setting POSTGRES_PASSWORD ''; echo "$new"; } |
    in_guest /bin/bash /opt/artex-guest/reset-password.sh || die "the password was not changed"
  (umask 077; sed "s/^CONSOLE_PASSWORD=.*/CONSOLE_PASSWORD=$new/" "$ENV_FILE" > "$ENV_FILE.tmp") &&
    mv "$ENV_FILE.tmp" "$ENV_FILE" || die "password changed to $new, but $ENV_FILE was not updated"
  say "New console password: $new"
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
  shell              open a shell inside the chroot
Settings: /data/artex/artex.env
EOF
}

case "${1:-status}" in
  setup) cmd_setup "${2:-}" ;;
  start) cmd_start ;;
  stop) cmd_stop ;;
  restart) cmd_stop; cmd_start ;;
  status) cmd_status ;;
  logs) if [ "${2:-}" = -f ]; then tail -n 50 -f "$LOG"; else tail -n 200 "$LOG"; fi ;;
  password)
    say "user: ARTEX"
    say "password: $(setting CONSOLE_PASSWORD 'not created yet')"
    say "If you changed it in the console, this is the old one."
    ;;
  reset-password) cmd_reset_password ;;
  shell) in_guest /bin/bash -l ;;
  action) cmd_action ;;
  boot)
    # A lock left by a setup that the reboot interrupted is stale by definition.
    rm -rf "$RUN/setup.lock" "$PIDFILE"
    [ -f "$ROOTFS/.artex-runtime" ] && [ "$(setting AUTOSTART 1)" = 1 ] && cmd_start >> "$LOGS/boot.log" 2>&1
    ;;
  __ns) ns_main "$2" ;;
  __supervise) supervise ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
