#!/usr/bin/env bash
# PentWatch ROM builder.
#
# Builds a flashable ROM from stock images with free Linux tools:
#   1. take the stock system/vendor/boot images of the watch
#   2. delete unwanted stock apps (config/deletefiles.txt)
#   3. copy devices/<device>/replace over system and vendor
#   4. apply strings.xml.part patches to APKs (e.g. ClockworkSettings)
#   5. copy the PentWatch overlay (your own branding and apps)
#   6. build boot.img with your custom kernel, if there is one
#   7. add Magisk root to boot.img (INCLUDE_ROOT)
#   8. pack everything into a TWRP-flashable zip
#
# Usage: build.sh <rover|rubyfish>
#
# Expected layout under $WORK (default /work, the Docker volume):
#   stock/<device>/system.img   raw or sparse dump of the system partition
#   stock/<device>/vendor.img   raw or sparse dump of the vendor partition
#   stock/<device>/boot.img     needed for a custom kernel, or with INCLUDE_BOOT=1
#   rom/                        the PentWatch-ROM repository (devices/, config/)
#     devices/<device>/kernel/    custom kernel (zImage-dtb, Image.gz-dtb, ...),
#                                 repacked into the stock boot.img ramdisk
#     devices/<device>/boot/boot.img  complete custom boot image, used as-is
#     branding/*bootanimation*.zip    boot animation for every device
#     branding/*.apk                  PentWatch watch face, set as the default one
#     devices/<device>/firmware/  dtbo.img and vbmeta.img for a full ROM; each one
#                                 wins over the file of the same name in stock/
#   overlay/<device>/system/... optional PentWatch files, applied last
#   overlay/<device>/vendor/... optional PentWatch files, applied last
#   out/                        build results
#
# Environment knobs:
#   ROM_NAME        zip name prefix                    (default PentWatch)
#   ROM_VERSION     value for ro.pentwatch.version     (default: date)
#   INCLUDE_BOOT    1 to flash the stock boot.img too  (default 0;
#                   a custom kernel or boot.img is always flashed)
#   INCLUDE_ROOT    1 to build in Magisk root, 0 to leave it out
#                   (default 1 for rubyfish, 0 for rover, where it is not tested)
#   FULL            1 to add dtbo.img and vbmeta.img (verification disabled) to the
#                   zip, for a watch that comes from stock   (default 0)
#   SKIP_DELETE     1 to keep the stock apps           (default 0)
#   SKIP_PATCHES    0 to try the APK resource patches  (default 1: a rebuilt APK loses
#                   its signature and Android 9 does not install it)
#   KEEP_WORKDIR    1 to keep the temp directory       (default 0)
#   APKTOOL         apktool command                    (default apktool, needs 2.9+)
#   STRICT_PATCHES  1 to stop when an APK patch fails  (default 0: warn, keep stock APK)
#   DEVICE_SDK      minSdk used to rebuild resources   (default 28, Android 9)

set -Eeuo pipefail

DEVICE="${1:-}"
WORK="${WORK:-/work}"
ROM_NAME="${ROM_NAME:-PentWatch}"
ROM_VERSION="${ROM_VERSION:-$(date +%Y%m%d)}"
INCLUDE_BOOT="${INCLUDE_BOOT:-0}"
INCLUDE_ROOT="${INCLUDE_ROOT:-}"
FULL="${FULL:-0}"
SKIP_DELETE="${SKIP_DELETE:-0}"
SKIP_PATCHES="${SKIP_PATCHES:-1}"
KEEP_WORKDIR="${KEEP_WORKDIR:-0}"
# apktool 2.9+ is required: older versions cannot rebuild apps that contain
# inline "$" resources (ClockworkSettings does). Distro packages are too old.
APKTOOL="${APKTOOL:-apktool}"
STRICT_PATCHES="${STRICT_PATCHES:-0}"
DEVICE_SDK="${DEVICE_SDK:-28}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FLASH_DIR="${FLASH_DIR:-$SCRIPT_DIR/../flash}"

log()  { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mWARN:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

case "$DEVICE" in
  rover|rubyfish) ;;
  *) die "usage: $0 <rover|rubyfish>" ;;
esac
if [ -z "$INCLUDE_ROOT" ]; then
  [ "$DEVICE" = rubyfish ] && INCLUDE_ROOT=1 || INCLUDE_ROOT=0
fi
command -v apksigner >/dev/null || die "apksigner not found"
[ "$(id -u)" -eq 0 ] || die "must run as root (loop mounts); in Docker use --privileged"

STOCK="$WORK/stock/$DEVICE"
ROM="$WORK/rom"
OVERLAY="$WORK/overlay/$DEVICE"
OUT="$WORK/out"
REPLACE="$ROM/devices/$DEVICE/replace"
PATCHES="$ROM/devices/$DEVICE/patches"
DELETE_LIST="$ROM/config/deletefiles.txt"
KERNEL_DIR="$ROM/devices/$DEVICE/kernel"
CUSTOM_BOOT="$ROM/devices/$DEVICE/boot/boot.img"
# The Magisk app of the ROM. Root is taken from this same file, because Magisk only
# obeys the app it was built for.
MAGISK_APK="$REPLACE/system/priv-app/Magisk/Magisk.apk"

[ -f "$STOCK/system.img" ] || die "missing $STOCK/system.img"
[ -f "$STOCK/vendor.img" ] || die "missing $STOCK/vendor.img"
[ -d "$REPLACE" ] || die "missing replace tree: $REPLACE"
[ "$INCLUDE_ROOT" != 1 ] || [ -f "$MAGISK_APK" ] || die "missing $MAGISK_APK, or set INCLUDE_ROOT=0"

# Find the extra images of a full ROM and check them before the long part of the build.
# Never add persist, modem or bootloader images here: persist is unique to each watch.
FULL_IMAGES=()
if [ "$FULL" = 1 ]; then
  for name in dtbo vbmeta; do
    src="$ROM/devices/$DEVICE/firmware/$name.img"
    [ -f "$src" ] || src="$STOCK/$name.img"
    [ -f "$src" ] || die "no $name.img for a full ROM, add it as devices/$DEVICE/firmware/$name.img"
    case "$name" in
      dtbo)   magic=d7b7ab1e ;;
      vbmeta) magic=41564230 ;;  # "AVB0"
    esac
    [ "$(od -An -tx1 -N4 "$src" | tr -d ' ')" = "$magic" ] || die "$src is not a $name image"
    FULL_IMAGES+=("$src")
  done
fi

# Files still stored as Git LFS pointers would be flashed as 130-byte text files.
lfs_pointers="$(grep -rl --include='*.apk' '^version https://git-lfs' "$ROM/devices" 2>/dev/null || true)"
[ -z "$lfs_pointers" ] || die "APKs are Git LFS pointers, run 'git lfs pull' in $ROM first"

TMP="$(mktemp -d /tmp/pentwatch.XXXXXX)"
MNT_SYS="$TMP/mnt/system"
MNT_VEN="$TMP/mnt/vendor"
mkdir -p "$MNT_SYS" "$MNT_VEN" "$OUT"

cleanup() {
  set +e
  mountpoint -q "$MNT_SYS" && umount "$MNT_SYS"
  mountpoint -q "$MNT_VEN" && umount "$MNT_VEN"
  [ "$KEEP_WORKDIR" = 1 ] || rm -rf "$TMP"
}
trap cleanup EXIT

# --- 1. Prepare images ----------------------------------------------------

# Copy an image into the work dir, unsparsing it when needed.
prepare_image() {
  local src="$1" dst="$2" magic
  magic="$(od -An -tx4 -N4 "$src" | tr -d ' ')"
  if [ "$magic" = "ed26ff3a" ]; then
    log "Unsparsing $(basename "$src")"
    simg2img "$src" "$dst"
  else
    cp --sparse=always "$src" "$dst"
  fi
  e2fsck -fy "$dst" >/dev/null 2>&1 || [ $? -le 2 ] || die "e2fsck failed on $dst"
}

log "Preparing images for $DEVICE"
prepare_image "$STOCK/system.img" "$TMP/system.img"
prepare_image "$STOCK/vendor.img" "$TMP/vendor.img"

mount -o loop,rw "$TMP/system.img" "$MNT_SYS"
mount -o loop,rw "$TMP/vendor.img" "$MNT_VEN"

# Android 9 on these watches is system-as-root: the image holds / with /system inside.
if [ -f "$MNT_SYS/system/build.prop" ]; then
  SYS_ROOT="$MNT_SYS/system"
elif [ -f "$MNT_SYS/build.prop" ]; then
  SYS_ROOT="$MNT_SYS"
else
  die "no build.prop found in system image, is it the right partition?"
fi
VEN_ROOT="$MNT_VEN"

# Map a "system/..." or "vendor/..." path to its location in the mounted images.
resolve_path() {
  case "$1" in
    system/*) printf '%s/%s' "$SYS_ROOT" "${1#system/}" ;;
    vendor/*) printf '%s/%s' "$VEN_ROOT" "${1#vendor/}" ;;
    *) return 1 ;;
  esac
}

# --- SELinux label helpers --------------------------------------------------

get_label() {
  getfattr -h --only-values -n security.selinux "$1" 2>/dev/null | tr -d '\0' || true
}

set_label() {
  [ -n "$2" ] && setfattr -h -n security.selinux -v "$2" "$1"
}

# New files inherit the label of their parent directory, which matches the
# stock file_contexts for app, priv-app, lib, etc and media on these builds.
label_like_parent() {
  local parent label
  parent="$(dirname "$1")"
  label="$(get_label "$parent")"
  [ -n "$label" ] || return 0
  set_label "$1" "$label"
}

# Create missing directories one level at a time, with Android defaults.
make_dirs() {
  local dir="$1"
  [ -d "$dir" ] && return 0
  make_dirs "$(dirname "$dir")"
  mkdir "$dir"
  chown 0:0 "$dir"
  chmod 0755 "$dir"
  label_like_parent "$dir"
}

# Print the SHA-256 of the certificates that sign an APK.
apk_signers() {
  local out cert
  if out="$(apksigner verify --print-certs --min-sdk-version "$DEVICE_SDK" "$1" 2>/dev/null)"; then
    sed -n 's/^Signer .*certificate SHA-256 digest: //p' <<< "$out" | sort
    return 0
  fi
  # Some prebuilt Google apps lost their v2/v3 block but keep every v1 file intact,
  # and the watch accepts them from system. Read the v1 certificate in that case.
  out="$(apksigner verify --min-sdk-version "$DEVICE_SDK" "$1" 2>&1 | grep '^ERROR' || true)"
  if [ -z "$out" ] || grep -qv 'Signature stripped?$' <<< "$out"; then
    return 1
  fi
  # Read the whole list: with pipefail, a reader that stops early makes unzip fail at random.
  cert="$(unzip -Z1 "$1" | awk '/^META-INF\/[^\/]+\.(RSA|EC|DSA)$/ && !n++')"
  [ -n "$cert" ] || return 1
  unzip -p "$1" "$cert" | openssl pkcs7 -inform DER -print_certs \
    | openssl x509 -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f'
}

# Decide whether an APK can take the place of the one at $2, if there is one.
apk_can_replace() {
  local new_signers stock_signers
  new_signers="$(apk_signers "$1")" || die "$(basename "$1") has no valid signature, Android would not install it"
  [ -f "$2" ] || return 0
  stock_signers="$(apk_signers "$2")" || { warn "cannot read the signature of stock $(basename "$2")"; return 0; }
  [ "$new_signers" = "$stock_signers" ]
}

# Install one file, keeping owner/mode/label when it replaces a stock file.
install_file() {
  local src="$1" dst="$2"
  # An app that shares a system user ID must be signed with this firmware's key.
  if [[ "$src" == *.apk ]] && ! apk_can_replace "$src" "$dst"; then
    warn "$(basename "$src") is signed with another key, keeping the stock one"
    return 0
  fi
  make_dirs "$(dirname "$dst")"
  if [ -f "$dst" ]; then
    # Writing in place keeps the inode, so ownership and xattrs survive.
    cat "$src" > "$dst"
  else
    cp "$src" "$dst"
    chown 0:0 "$dst"
    chmod 0644 "$dst"
    label_like_parent "$dst"
  fi
}

# Copy a whole <system|vendor> tree into the images.
apply_tree() {
  local base="$1" rel dst
  [ -d "$base" ] || return 0
  while IFS= read -r -d '' file; do
    rel="${file#"$base"/}"
    dst="$(resolve_path "$rel")" || { warn "skipping $rel (not under system/ or vendor/)"; continue; }
    install_file "$file" "$dst"
  done < <(find "$base" -type f -print0)
}

# --- 2. Delete stock apps ---------------------------------------------------

if [ "$SKIP_DELETE" != 1 ] && [ -f "$DELETE_LIST" ]; then
  log "Removing stock files listed in config/deletefiles.txt"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '\r' | sed 's/[[:space:]]*$//')"
    [ -n "$line" ] || continue
    target="$(resolve_path "$line")" || continue
    if [ -e "$target" ]; then
      rm -rf "$target"
      echo "   removed $line"
    fi
  done < "$DELETE_LIST"
fi

# Essential Mode comes from the stock image, whose copy has the right signature.
for app in TicMcuService TicSystem; do
  if [ -f "$SYS_ROOT/priv-app/$app/$app.apk" ]; then
    echo "   kept system/priv-app/$app"
  else
    warn "system/priv-app/$app is missing, Essential Mode will not work"
  fi
done

# --- 3. Apply replace/ tree -------------------------------------------------

log "Applying replace tree ($REPLACE)"
# Keep a copy of the stock privileged-permission whitelists: replacing one can
# drop entries that stock apps still need, and Android 9 then never boots.
mkdir -p "$TMP/privapp-stock"
find "$SYS_ROOT/etc/permissions" -maxdepth 1 -type f -name 'privapp-permissions*.xml' \
  -exec cp {} "$TMP/privapp-stock/" \; 2>/dev/null || true
apply_tree "$REPLACE"

# --- 4. Apply APK resource patches -----------------------------------------

# Rebuild the resources with apktool and put resources.arsc plus res/ back
# into the original APK, keeping its code, manifest and signature block.
# Android 9 does not fully verify APKs on the system partition at boot.
# res/ is swapped as a whole because the rebuilt table may use different
# file paths than the original (e.g. obfuscated or inline "$" resources).
patch_apk() {
  local patch_dir="$1" apk_name apk work decoded built
  apk_name="$(basename "$patch_dir")"
  apk="$(find "$SYS_ROOT" "$VEN_ROOT" -type f -name "$apk_name" -print -quit)"
  if [ -z "$apk" ]; then
    warn "patch target $apk_name not found, skipping"
    return 0
  fi
  log "Patching $apk_name"
  work="$TMP/patch/$apk_name"
  decoded="$work/decoded"
  built="$work/built.apk"
  mkdir -p "$work"

  # Rewriting the zip drops the v2/v3 signing block, so without a v1 signature
  # Android would find no certificate and ignore the app.
  if ! unzip -l "$apk" | grep -E 'META-INF/[^/]+\.(RSA|DSA|EC)$' >/dev/null; then
    warn "$apk_name has no v1 signature"
    return 1
  fi

  # Every step returns on failure: set -e is not active when the caller
  # checks this function's status, and the stock APK must stay untouched.
  $APKTOOL d -f -s -o "$decoded" -p "$TMP/apktool-fw" "$apk" >/dev/null || return 1

  # Stock apps often declare an old minSdk while using newer resources
  # (e.g. adaptive icons in mipmap-anydpi), which aapt2 rejects. The rebuilt
  # manifest is thrown away, so raise minSdk to the device level (Android 9).
  local min_sdk
  min_sdk="$(sed -nE "s/^[[:space:]]*minSdkVersion:[[:space:]]*'?([0-9]+)'?.*/\1/p" "$decoded/apktool.yml" | head -1)"
  if [ -z "$min_sdk" ] || [ "$min_sdk" -lt "$DEVICE_SDK" ]; then
    sed -i -E "s/^([[:space:]]*minSdkVersion:).*/\1 '$DEVICE_SDK'/" "$decoded/apktool.yml" || return 1
  fi

  while IFS= read -r -d '' part; do
    local rel="${part#"$patch_dir"/}"
    case "$rel" in
      *.xml.part)
        python3 "$SCRIPT_DIR/merge_strings.py" "$part" "$decoded/${rel%.part}" || return 1
        ;;
      *)
        # Any other file is a direct replacement (drawables, raw files...).
        mkdir -p "$(dirname "$decoded/$rel")" && cp "$part" "$decoded/$rel" || return 1
        ;;
    esac
  done < <(find "$patch_dir" -type f -print0)

  $APKTOOL b -o "$built" -p "$TMP/apktool-fw" "$decoded" >/dev/null || return 1

  # Swap resources.arsc (stored uncompressed) and res/ into a copy of the original APK.
  mkdir -p "$work/res-new"
  unzip -o -q "$built" 'resources.arsc' 'res/*' -d "$work/res-new" || return 1
  cp "$apk" "$work/patched.apk" || return 1
  zip -q -d "$work/patched.apk" 'res/*' >/dev/null 2>&1 || true
  (cd "$work/res-new" && zip -q -0 "$work/patched.apk" resources.arsc && zip -q -r -D "$work/patched.apk" res) || return 1
  zipalign -f -p 4 "$work/patched.apk" "$work/aligned.apk" || return 1
  [ -s "$work/aligned.apk" ] || return 1
  if ! apk_signers "$work/aligned.apk" >/dev/null; then
    warn "the rebuilt $apk_name has no valid signature, Android would not install it"
    return 1
  fi
  # Only now overwrite the stock APK (in place, to keep owner and label).
  cat "$work/aligned.apk" > "$apk"
}

if [ "$SKIP_PATCHES" != 1 ] && [ -d "$PATCHES" ]; then
  log "Applying APK patches"
  # apktool needs the device framework to decode system apps.
  mkdir -p "$TMP/apktool-fw"
  for fw in "$SYS_ROOT"/framework/*.apk; do
    [ -f "$fw" ] || continue
    $APKTOOL if -p "$TMP/apktool-fw" "$fw" >/dev/null 2>&1 || warn "could not install framework $(basename "$fw")"
  done
  while IFS= read -r -d '' patch_dir; do
    # A failed patch is cosmetic: keep the stock APK and continue, unless
    # STRICT_PATCHES=1 asks to stop the build.
    if ! patch_apk "$patch_dir"; then
      [ "$STRICT_PATCHES" = 1 ] && die "patch $(basename "$patch_dir") failed"
      warn "patch $(basename "$patch_dir") failed, keeping the stock APK"
      if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::warning::APK patch $(basename "$patch_dir") failed, stock APK kept"
      fi
    fi
  done < <(find "$PATCHES" -mindepth 1 -maxdepth 1 -type d -name '*.apk' -print0)
fi

# --- 5. PentWatch overlay and build.prop branding ---------------------------

if [ -d "$OVERLAY" ]; then
  log "Applying PentWatch overlay ($OVERLAY)"
  apply_tree "$OVERLAY"
fi

# init must be allowed to start the default settings script in the shell domain.
if [ -f "$SYS_ROOT/etc/init/pentwatch.rc" ]; then
  if grep -qE '^\(allow init shell \(process \([^)]*\btransition\b' "$SYS_ROOT/etc/selinux/plat_sepolicy.cil" 2>/dev/null; then
    echo "   SELinux allows the PentWatch default settings"
  else
    warn "SELinux does not allow the PentWatch default settings, they will not be applied"
  fi
fi

# Put back the stock whitelist entries lost in steps 3 and 5.
for stock_xml in "$TMP/privapp-stock"/*.xml; do
  [ -f "$stock_xml" ] || continue
  current="$SYS_ROOT/etc/permissions/$(basename "$stock_xml")"
  if [ -f "$current" ] && ! cmp -s "$stock_xml" "$current"; then
    log "Merging $(basename "$stock_xml") with the stock one"
    python3 "$SCRIPT_DIR/merge_privapp.py" "$stock_xml" "$current" "$TMP/privapp-merged.xml" \
      || die "could not merge $(basename "$stock_xml")"
    cat "$TMP/privapp-merged.xml" > "$current"
  fi
done

# Boot animation from branding/. It is repacked without compression because
# Android only plays bootanimation.zip files whose entries are stored.
BOOTANIM_SRC="$(find "$ROM/branding" -maxdepth 1 -type f -iname '*bootanimation*.zip' 2>/dev/null | sort | head -1)"
if [ -n "$BOOTANIM_SRC" ]; then
  log "Installing boot animation $(basename "$BOOTANIM_SRC")"
  anim="$TMP/bootanim"
  mkdir -p "$anim"
  unzip -q "$BOOTANIM_SRC" -d "$anim"
  desc="$(find "$anim" -name desc.txt -print -quit)"
  [ -n "$desc" ] || die "$(basename "$BOOTANIM_SRC") has no desc.txt"
  anim_root="$(dirname "$desc")"
  echo "   desc.txt: $(head -1 "$desc" | tr -d '\r')"
  rm -f "$TMP/bootanimation.zip"
  (cd "$anim_root" && zip -q -0 -X "$TMP/bootanimation.zip" desc.txt \
     && zip -q -0 -X -r "$TMP/bootanimation.zip" . -x desc.txt)
  install_file "$TMP/bootanimation.zip" "$SYS_ROOT/media/bootanimation.zip"
fi

# Watch face from branding/. It is found by package name, so the file name is free.
FACE_PKG=com.pentwatch.watchface
FACE_APK=""
while IFS= read -r -d '' apk; do
  if unzip -p "$apk" AndroidManifest.xml | tr -d '\0' | grep -aF "$FACE_PKG" >/dev/null; then
    [ -z "$FACE_APK" ] || die "branding/ has two copies of the PentWatch watch face, keep only one"
    FACE_APK="$apk"
  else
    warn "branding/$(basename "$apk") is not the PentWatch watch face, skipping it"
  fi
done < <(find "$ROM/branding" -maxdepth 1 -type f -iname '*.apk' -print0 2>/dev/null)
if [ -n "$FACE_APK" ]; then
  log "Installing watch face $(basename "$FACE_APK")"
  install_file "$FACE_APK" "$SYS_ROOT/app/PentWatchFace/PentWatchFace.apk"
  # Property files where another default face would win over ours.
  for prop in "$SYS_ROOT/build.prop" "$SYS_ROOT/etc/prop.default" "$VEN_ROOT/build.prop" "$VEN_ROOT/default.prop"; do
    [ ! -f "$prop" ] || sed -i '/^ro\.config\.wallpaper_component=/d' "$prop"
  done
else
  warn "no PentWatch watch face in branding/, the stock default face is kept"
fi

log "Branding build.prop"
BUILD_PROP="$SYS_ROOT/build.prop"
sed -i '/^# PentWatch$/,$d' "$BUILD_PROP"
cat >> "$BUILD_PROP" <<EOF
# PentWatch
ro.pentwatch.version=$ROM_VERSION
ro.pentwatch.device=$DEVICE
EOF
# On Wear OS the watch face is the live wallpaper; Android starts this one on a clean install.
[ -z "$FACE_APK" ] || echo "ro.config.wallpaper_component=$FACE_PKG/.PentWatchFace" >> "$BUILD_PROP"

DISPLAY_ID="$(grep -m1 '^ro.build.display.id=' "$BUILD_PROP" | cut -d= -f2- | tr ' /' '__')"
DISPLAY_ID="${DISPLAY_ID:-unknown}"

# --- Free space check -------------------------------------------------------

for m in "$MNT_SYS" "$MNT_VEN"; do
  avail="$(df -P "$m" | awk 'NR==2 {print $4}')"
  [ "$avail" -gt 0 ] || die "$(basename "$m") image is full, remove apps from replace/ or overlay/"
  echo "   $(basename "$m"): $((avail / 1024)) MB free"
done

sync
umount "$MNT_SYS"
umount "$MNT_VEN"
e2fsck -fy "$TMP/system.img" >/dev/null 2>&1 || [ $? -le 2 ] || die "system image is corrupted after patching"
e2fsck -fy "$TMP/vendor.img" >/dev/null 2>&1 || [ $? -le 2 ] || die "vendor image is corrupted after patching"

# --- 6. Boot image ------------------------------------------------------------

BOOT_IMG=""
KERNEL=""
for name in zImage-dtb Image.gz-dtb Image.gz zImage Image; do
  if [ -f "$KERNEL_DIR/$name" ]; then KERNEL="$KERNEL_DIR/$name"; break; fi
done

if [ -f "$CUSTOM_BOOT" ]; then
  log "Using custom boot image ($CUSTOM_BOOT)"
  BOOT_IMG="$CUSTOM_BOOT"
elif [ -n "$KERNEL" ]; then
  [ -f "$STOCK/boot.img" ] || die "custom kernel found but $STOCK/boot.img is missing"
  log "Repacking stock boot.img with custom kernel $(basename "$KERNEL")"
  # Read back the exact mkbootimg arguments of the stock image (header
  # version, offsets, cmdline, ramdisk) and swap only the kernel.
  mapfile -d '' stock_args < <(unpack_bootimg --boot_img "$STOCK/boot.img" \
    --out "$TMP/boot-unpacked" --format=mkbootimg -0)
  new_args=()
  for ((i = 0; i < ${#stock_args[@]}; i++)); do
    if [ "${stock_args[i]}" = "--kernel" ]; then
      new_args+=(--kernel "$KERNEL")
      i=$((i + 1))
    else
      new_args+=("${stock_args[i]}")
    fi
  done
  # pylib provides a stub "gki" module missing from some mkbootimg packages.
  PYTHONPATH="$SCRIPT_DIR/pylib${PYTHONPATH:+:$PYTHONPATH}" \
    mkbootimg "${new_args[@]}" --output "$TMP/boot.img"
  BOOT_IMG="$TMP/boot.img"
elif [ "$INCLUDE_BOOT" = 1 ]; then
  [ -f "$STOCK/boot.img" ] || die "INCLUDE_BOOT=1 but $STOCK/boot.img is missing"
  BOOT_IMG="$STOCK/boot.img"
fi

# --- 7. Root ------------------------------------------------------------------

# Patch a boot image with the Magisk script of the APK, as the Magisk app does on the watch.
# These watches have no ramdisk in boot.img: Magisk adds one and changes one word in the
# kernel (skip_initramfs) so that it is used.
root_boot_image() {
  local src="$1" dst="$2" work="$TMP/magisk" host_abi status
  case "$(uname -m)" in
    x86_64) host_abi=x86_64 ;;
    aarch64) host_abi=arm64-v8a ;;
    *) die "Magisk has no patch tool for $(uname -m), set INCLUDE_ROOT=0" ;;
  esac
  mkdir -p "$work/check"
  unzip -q -j "$MAGISK_APK" assets/boot_patch.sh assets/util_functions.sh \
    "lib/$host_abi/libmagiskboot.so" -d "$work" || die "$MAGISK_APK is not a Magisk APK"
  mv "$work/libmagiskboot.so" "$work/magiskboot"
  # The watch runs 32-bit Android.
  unzip -p "$MAGISK_APK" lib/armeabi-v7a/libmagiskinit.so > "$work/magiskinit"
  unzip -p "$MAGISK_APK" lib/armeabi-v7a/libmagisk32.so > "$work/magisk32"
  cp "$src" "$work/in.img"

  # Same flags Magisk picks on the watch: system-as-root, encrypted data, vbmeta partition.
  (
    cd "$work"
    env SOURCEDMODE=true KEEPVERITY=true KEEPFORCEENCRYPT=true PATCHVBMETAFLAG=false RECOVERYMODE=false \
      bash -c 'ui_print() { echo "   $1"; }; abort() { echo "$1" >&2; exit 1; }; . ./boot_patch.sh in.img'
  ) > "$work/patch.log" 2>&1 || { cat "$work/patch.log" >&2; die "Magisk could not patch the boot image"; }
  [ -s "$work/new-boot.img" ] || { cat "$work/patch.log" >&2; die "Magisk made no boot image"; }

  # Unpack the result: a missing patch would only show up as a watch without root.
  (cd "$work/check" && ../magiskboot unpack ../new-boot.img) >/dev/null 2>&1 \
    || die "the rooted boot image cannot be read back"
  status=0
  (cd "$work/check" && ../magiskboot cpio ramdisk.cpio test) >/dev/null 2>&1 || status=$?
  [ $((status & 3)) -eq 1 ] || die "the rooted boot image has no Magisk ramdisk"
  if grep -qa skip_initramfs "$work/check/kernel"; then
    die "the kernel would still skip the Magisk ramdisk"
  fi
  mv "$work/new-boot.img" "$dst"
}

NOROOT_BOOT_IMG=""
if [ "$INCLUDE_ROOT" = 1 ]; then
  if [ -z "$BOOT_IMG" ]; then
    [ -f "$STOCK/boot.img" ] || die "INCLUDE_ROOT=1 but there is no boot image to patch"
    BOOT_IMG="$STOCK/boot.img"
  fi
  log "Adding Magisk root to the boot image"
  root_boot_image "$BOOT_IMG" "$TMP/boot-root.img"
  # Kept in the zip as a way back. The installers do not flash it.
  NOROOT_BOOT_IMG="$BOOT_IMG"
  BOOT_IMG="$TMP/boot-root.img"
fi

# The stock dtbo refers to labels of the kernel device tree. A device tree built
# without them (dtc -@) cannot be combined with it and the watch does not boot.
if [ "$DEVICE" = rubyfish ] && [ -n "$BOOT_IMG" ] && ! grep -qa '__symbols__' "$BOOT_IMG"; then
  die "the kernel device tree has no __symbols__, it would not boot with the stock dtbo"
fi

# --- 8. Pack flashable zip --------------------------------------------------

ZIP_NAME="${ROM_NAME}-${DISPLAY_ID}_${DEVICE}_${ROM_VERSION}.zip"
log "Packing $ZIP_NAME"
PKG="$TMP/pkg"
mkdir -p "$PKG/META-INF/com/google/android"
sed -e "s/@DEVICE@/$DEVICE/g" -e "s/@ROM_NAME@/$ROM_NAME $ROM_VERSION/g" \
  "$FLASH_DIR/update-binary" > "$PKG/META-INF/com/google/android/update-binary"
cp "$FLASH_DIR/updater-script" "$PKG/META-INF/com/google/android/updater-script"
mv "$TMP/system.img" "$TMP/vendor.img" "$PKG/"
[ -z "$BOOT_IMG" ] || cp "$BOOT_IMG" "$PKG/boot.img"
[ -z "$NOROOT_BOOT_IMG" ] || cp "$NOROOT_BOOT_IMG" "$PKG/boot-noroot.img"
cp "$FLASH_DIR/flash-fastboot.sh" "$PKG/"
for src in "${FULL_IMAGES[@]}"; do
  log "Adding $(basename "$src") from ${src%/*}"
  cp "$src" "$PKG/"
done
if [ -f "$PKG/vbmeta.img" ]; then
  # Last byte of the AVB flags: 3 disables verity and verification, the same change as
  # "fastboot --disable-verity --disable-verification".
  printf '\003' | dd of="$PKG/vbmeta.img" bs=1 seek=123 conv=notrunc status=none
fi
# "<sha256> <size> <name>" per image, checked by update-binary after writing.
for img in "$PKG"/*.img; do
  echo "$(sha256sum < "$img" | cut -d' ' -f1) $(stat -c %s "$img") $(basename "$img")"
done > "$PKG/checksums.txt"

rm -f "$OUT/$ZIP_NAME"
(cd "$PKG" && zip -q -r -9 "$OUT/$ZIP_NAME" META-INF checksums.txt flash-fastboot.sh ./*.img)
(cd "$OUT" && sha256sum "$ZIP_NAME" > "$ZIP_NAME.sha256")

log "Done: $OUT/$ZIP_NAME ($(du -h "$OUT/$ZIP_NAME" | cut -f1))"
