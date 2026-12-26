# shellcheck shell=ash disable=SC2034,SC2154
# Sourced by the Magisk installer. Only checks the phone and sets permissions;
# the long download happens later, in `artexctl setup`.

ui_print "- FailSafe ARTEX"

[ "$BOOTMODE" = true ] || abort "! Install from the Magisk app, not from recovery."
[ "$ARCH" = arm64 ] || abort "! ARTEX for Android needs a 64-bit ARM phone (found: $ARCH)."

# PostgreSQL cannot start without System V shared memory, and many stock kernels
# leave it out. Fail here rather than after a long download.
[ -d /proc/sysvipc ] || abort "! This kernel has no System V IPC (CONFIG_SYSVIPC), which PostgreSQL needs."

if [ ! -f /data/artex/rootfs/.artex-runtime ]; then
  free_kb=$(df -k /data | tail -n 1 | tr -s ' ' | cut -d' ' -f4)
  case "$free_kb" in
    ''|*[!0-9]*) ui_print "! Could not read the free space on /data. ARTEX needs about 6 GB." ;;
    *) [ "$free_kb" -ge 6291456 ] || abort "! ARTEX needs 6 GB free on /data (found $((free_kb / 1048576)) GB)." ;;
  esac
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm_recursive "$MODPATH/system/bin" 0 2000 0755 0755
rm -rf "$MODPATH/META-INF"
set_perm "$MODPATH/artexctl.sh" 0 0 0755

# The companion app. A build signed with another key cannot replace the installed
# one, so remove that first; the app keeps no data of its own.
cp "$MODPATH/payload/artex.apk" /data/local/tmp/artex.apk
if pm install -r /data/local/tmp/artex.apk >/dev/null 2>&1 ||
  { pm uninstall io.github.sanciulis.artex; pm install /data/local/tmp/artex.apk; } >/dev/null 2>&1; then
  ui_print "- ARTEX app installed"
else
  ui_print "! The app could not be installed now; it will be tried again after the reboot."
  touch "$MODPATH/app.pending"
fi
rm -f /data/local/tmp/artex.apk

if [ -f "$MODPATH/central/central.sh" ]; then
  (cd "$MODPATH/central" && sha256sum -c MANIFEST >/dev/null 2>&1) || abort "! The Central files are damaged. Download the zip again."
  set_perm "$MODPATH/central/guest/svc" 0 0 0755
  data=/data/local/central
  mkdir -p "$data" && chmod 700 "$data"
  [ -f "$data/central.conf" ] || cp "$MODPATH/central/central.conf" "$data/central.conf"
  chmod 600 "$data/central.conf"
  # The data stays where it is. Keep one copy of the settings and passwords as they
  # were before the change; files and databases of the tools are not in it.
  state=$data/rootfs/var/lib/central
  if [ -d "$state" ] && [ ! -f "$data/before-artex.tgz" ]; then
    (umask 077; tar -czf "$data/before-artex.tgz.tmp" -C "$state" secrets token mcp.json guard.json tor.json ia.json installed enabled 2>/dev/null)
    mv "$data/before-artex.tgz.tmp" "$data/before-artex.tgz"
  fi
  old=/data/adb/modules/central
  if [ -f "$old/central.sh" ] && [ ! -f "$old/disable" ] && [ ! -f "$old/remove" ]; then
    touch "$old/disable" "$old/.disabled-by-artex"
    ui_print "- The separate Central module was disabled, not removed. Its data was kept."
  fi
  ui_print "- Central is now part of this module"
fi

ui_print "- Files installed. Existing ARTEX data, if any, was kept."
ui_print "- Reboot, connect to Wi-Fi and open the ARTEX app."
