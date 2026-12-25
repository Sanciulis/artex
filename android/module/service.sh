#!/system/bin/sh
# Magisk late_start service: non-blocking, so waiting here does not delay boot.
MODDIR=${0%/*}
until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
sleep 20
sh "$MODDIR/artexctl.sh" boot
