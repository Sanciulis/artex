#!/system/bin/sh
# Magisk runs this while removing the module, before anything of ours starts.
# The Debian system can be rebuilt, so it goes. The database, evidence and keys
# cannot, so /data/artex/state and /data/artex/artex.env stay until the owner
# deletes them by hand.
ROOTFS=/data/artex/rootfs
# Packages can only be removed once Android is up.
(
  until [ "$(getprop sys.boot_completed)" = 1 ]; do sleep 5; done
  pm uninstall io.github.sanciulis.artex
) >/dev/null 2>&1 &
if grep -q " $ROOTFS" /proc/mounts; then
  # Never delete through a live mount: it could reach the kept data.
  exit 0
fi
rm -rf "$ROOTFS" "$ROOTFS.new" /data/artex/run
