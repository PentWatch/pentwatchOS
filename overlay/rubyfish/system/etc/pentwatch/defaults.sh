#!/system/bin/sh
# PentWatch default settings, applied after every boot.
# Only writes values that were never set, so a choice made on the watch is kept.

# Show the time on the low-power screen when the main display turns off.
# TicMcuService only does this by itself on watches set up while it was installed.
if [ "$(settings get secure low_power_screen)" = null ]; then
  settings put secure low_power_screen 1
  log -t PentWatch "low_power_screen was not set, now $(settings get secure low_power_screen)"
fi
