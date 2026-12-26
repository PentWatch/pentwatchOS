#!/usr/bin/env bash
# Flash the ROM with fastboot. Run it on a PC from the extracted ROM zip,
# with the watch in the bootloader. vbmeta verification must be disabled already,
# unless this is a full ROM, which brings its own vbmeta.img.
#
# Usage: ./flash-fastboot.sh [--wipe]
#   --wipe   also erase user data (needed when coming from stock)

set -euo pipefail
cd "$(dirname "$0")"

WIPE=0
case "${1:-}" in
  "") ;;
  --wipe) WIPE=1 ;;
  *) echo "usage: $0 [--wipe]" >&2; exit 1 ;;
esac

# Catch a damaged download before writing anything.
while read -r sum size name; do
  [ "$(stat -c %s "$name")" = "$size" ] && [ "$(sha256sum < "$name" | cut -d' ' -f1)" = "$sum" ] \
    || { echo "$name is damaged, extract the zip again" >&2; exit 1; }
done < checksums.txt

for name in dtbo vbmeta; do
  [ ! -f "$name.img" ] || fastboot flash "$name" "$name.img"
done
fastboot flash system system.img
fastboot flash vendor vendor.img
[ ! -f boot.img ] || fastboot flash boot boot.img
if [ "$WIPE" = 1 ] && ! fastboot -w; then
  # Some PCs have a make_f2fs that cannot create the data partition.
  echo "The ROM is flashed, but user data could not be formatted from this PC."
  echo "In TWRP: Wipe > Format Data > type yes, then Reboot > System."
  fastboot reboot recovery
  exit 1
fi
fastboot reboot
