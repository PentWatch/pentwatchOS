#!/system/bin/sh
# PentWatch default settings, applied after every boot.
# Only writes values that were never set, so a choice made on the watch is kept.

# Show the time on the low-power screen when the main display turns off.
# TicMcuService only does this by itself on watches set up while it was installed.
if [ "$(settings get secure low_power_screen)" = null ]; then
  settings put secure low_power_screen 1
  log -t PentWatch "low_power_screen was not set, now $(settings get secure low_power_screen)"
fi

# Select the PentWatch watch face once, after setup has finished. Wear OS may have picked
# its own face by then. Later changes made on the watch are kept.
FACE_PKG=com.pentwatch.watchface
face_active() {
  dumpsys wallpaper | grep -q "mWallpaperComponent=ComponentInfo{$FACE_PKG/"
}
if [ "$(settings get global pentwatch_face_set)" != 1 ] && [ -n "$(pm path $FACE_PKG)" ]; then
  # Give up after about an hour; the next boot tries again.
  n=0
  while [ "$(settings get system setup_wizard_has_run)" != 1 ] && [ $n -lt 240 ]; do
    sleep 15
    n=$((n + 1))
  done
  if [ $n -lt 240 ]; then
    n=0
    sleep 20
    while ! face_active && [ $n -lt 5 ]; do
      am broadcast -a com.google.android.wearable.app.DEBUG_SURFACE --es operation set-watchface \
        --ecn component $FACE_PKG/.PentWatchFace
      sleep 10
      n=$((n + 1))
    done
    if face_active; then
      settings put global pentwatch_face_set 1
      log -t PentWatch "watch face selected"
    else
      log -t PentWatch "could not select the watch face"
    fi
  fi
fi
