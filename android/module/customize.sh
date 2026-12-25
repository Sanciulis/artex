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

ui_print "- Files installed. Existing ARTEX data, if any, was kept."
ui_print "- Reboot, connect to Wi-Fi and open the ARTEX app."
