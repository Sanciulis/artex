#!/system/bin/sh
# Magisk late_start service: non-blocking, so waiting here does not delay boot.
MODDIR=${0%/*}
until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
if [ -f "$MODDIR/app.pending" ]; then
  cp "$MODDIR/payload/artex.apk" /data/local/tmp/artex.apk
  pm install -r /data/local/tmp/artex.apk >/dev/null 2>&1 && rm -f "$MODDIR/app.pending"
  rm -f /data/local/tmp/artex.apk
fi
sleep 20
sh "$MODDIR/artexctl.sh" boot
