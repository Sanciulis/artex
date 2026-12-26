#!/system/bin/sh
# Magisk late_start service: non-blocking, so waiting here does not delay boot.
MODDIR=${0%/*}
# Central starts by itself, exactly as its own module did, unless that module is
# still installed and enabled.
OLD=/data/adb/modules/central
if [ -f "$MODDIR/central/service.sh" ] && { [ ! -f "$OLD/central.sh" ] || [ -f "$OLD/disable" ] || [ -f "$OLD/remove" ]; }; then
  sh "$MODDIR/central/service.sh"
fi
until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
if [ -f "$MODDIR/app.pending" ]; then
  cp "$MODDIR/payload/artex.apk" /data/local/tmp/artex.apk
  pm install -r /data/local/tmp/artex.apk >/dev/null 2>&1 && rm -f "$MODDIR/app.pending"
  rm -f /data/local/tmp/artex.apk
fi
sleep 20
sh "$MODDIR/artexctl.sh" boot
