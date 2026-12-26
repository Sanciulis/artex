#!/system/bin/sh
# Magisk "Action" button: finish the setup, or start ARTEX and show its status.
MODDIR=${0%/*}
sh "$MODDIR/artexctl.sh" action
