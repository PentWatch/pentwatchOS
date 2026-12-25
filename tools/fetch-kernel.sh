#!/usr/bin/env bash
# Download a custom kernel and put it where build.sh looks for it.
#
# Usage: fetch-kernel.sh <source> <device dir> <device>
#
# A complete boot image goes to <device dir>/boot/boot.img and is flashed as is.
# A bare kernel goes to <device dir>/kernel/ and is repacked by build.sh.
#
# <source> is either:
#   - owner/repo : the newest release (pre-releases included) of that GitHub
#                  repository; its *<device>*.img boot image is used, or its
#                  AnyKernel3 zip (or any .zip) when there is no boot image
#   - a direct http(s) URL to a boot image, an AnyKernel3 zip or a bare kernel
# Needs GH_TOKEN for owner/repo sources (the workflow token is enough for
# public repositories).

set -euo pipefail

SRC="${1:?source}"
DEVICE_DIR="${2:?device dir}"
DEVICE="${3:?device}"
DEST="$DEVICE_DIR/kernel"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

if [[ "$SRC" == http://* || "$SRC" == https://* ]]; then
  echo "Downloading kernel from URL"
  curl -fsSL --retry 3 -o "$TMP/kernel.dl" "$SRC"
else
  tag="$(gh api "repos/$SRC/releases?per_page=1" --jq '.[0].tag_name')"
  [ -n "$tag" ] && [ "$tag" != null ] || { echo "no releases in $SRC" >&2; exit 1; }
  asset="$(gh api "repos/$SRC/releases/tags/$tag" \
    --jq "[.assets[].name] | (map(select(contains(\"$DEVICE\") and endswith(\".img\")))
      + map(select(startswith(\"AnyKernel\") and endswith(\".zip\")))
      + map(select(endswith(\".zip\")))) | .[0]")"
  [ -n "$asset" ] && [ "$asset" != null ] || { echo "no $DEVICE .img or .zip asset in $SRC@$tag" >&2; exit 1; }
  echo "Downloading $asset from $SRC@$tag"
  gh release download "$tag" -R "$SRC" -p "$asset" -O "$TMP/kernel.dl"
fi

if head -c 8 "$TMP/kernel.dl" | grep -qa '^ANDROID!'; then
  mkdir -p "$DEVICE_DIR/boot"
  mv "$TMP/kernel.dl" "$DEVICE_DIR/boot/boot.img"
  echo "Kernel: complete boot.img ($(du -h "$DEVICE_DIR/boot/boot.img" | cut -f1))"
  exit 0
fi

mkdir -p "$DEST"
if unzip -l "$TMP/kernel.dl" >/dev/null 2>&1; then
  # AnyKernel3 zip: the kernel image sits at the top level.
  for name in zImage-dtb Image.gz-dtb Image.gz zImage Image; do
    if unzip -l "$TMP/kernel.dl" "$name" >/dev/null 2>&1; then
      unzip -p "$TMP/kernel.dl" "$name" > "$DEST/$name"
      echo "Kernel: $name ($(du -h "$DEST/$name" | cut -f1))"
      exit 0
    fi
  done
  echo "no kernel image found in the zip" >&2
  exit 1
fi

# Not a zip: treat the download as a bare zImage-dtb.
mv "$TMP/kernel.dl" "$DEST/zImage-dtb"
echo "Kernel: zImage-dtb ($(du -h "$DEST/zImage-dtb" | cut -f1))"
