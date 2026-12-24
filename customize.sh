# shellcheck shell=sh
# Sourced by the Magisk / KernelSU / APatch installer.
# shellcheck disable=SC2154

CONF_DIR=/data/adb/swapboost
OLD_CONF=/data/media/0/swapboost.conf

# APatch and KernelSU also export MAGISK_VER for compatibility, so test them first
if [ "$APATCH" = true ]; then
  ROOT_MGR="APatch $APATCH_VER"
elif [ "$KSU" = true ]; then
  ROOT_MGR="KernelSU $KSU_VER"
else
  ROOT_MGR="Magisk $MAGISK_VER"
fi

ui_print "- SwapBoost Pro $(sed -n 's/^version=//p' "$MODPATH/module.prop") by yadavnikhil03"
ui_print "- Device  : $(getprop ro.product.model)"
ui_print "- Android : $(getprop ro.build.version.release) (SDK $API)"
ui_print "- Kernel  : $(uname -r)"
ui_print "- Manager : $ROOT_MGR"

[ "$API" -ge 26 ] || abort "! Android 8.0 or newer is required."
[ -r /proc/swaps ] || abort "! This kernel is built without swap support."

if [ -d /sys/block/zram0 ]; then
  ui_print "- zRAM    : $(cat /sys/block/zram0/comp_algorithm 2>/dev/null)"
elif [ ! -e /sys/class/zram-control/hot_add ]; then
  ui_print "! This kernel has no zRAM. Only the swapfile and swappiness will work."
fi

mkdir -p "$CONF_DIR"
if [ -f "$CONF_DIR/config.prop" ]; then
  ui_print "- Keeping your settings"
else
  ui_print "- Starting with the Balanced profile"
  # v1.x read a file any app could write to. Take over its swapfile size as a number, nothing else.
  old_swap="$(sed -n 's/^SWAP_MB=\([0-9]\{1,5\}\)[[:space:]]*$/\1/p' "$OLD_CONF" 2>/dev/null | tail -n 1)"
  if [ -n "$old_swap" ] && [ "$old_swap" -gt 0 ] && [ "$old_swap" -le 16384 ]; then
    { echo "PRESET=balanced"; echo "SWAPFILE_MB=$old_swap"; } > "$CONF_DIR/config.prop"
    ui_print "- Kept the $old_swap MB swapfile from swapboost.conf"
  fi
fi
rm -f "$CONF_DIR/boot_guard"

# The v1.x swapfile could take up to 6 GB and is not used any more
old_ver="$(sed -n 's/^versionCode=//p' /data/adb/modules/swapboost/module.prop 2>/dev/null | tr -d '\r')"
if [ -n "$old_ver" ] && [ "$old_ver" -lt 20000 ] && [ -f /data/swapfile ]; then
  if ! grep -q '/data/swapfile' /proc/swaps || swapoff /data/swapfile 2>/dev/null; then
    rm -f /data/swapfile
    ui_print "- Removed the old /data/swapfile"
  else
    ui_print "! /data/swapfile is busy. Delete it after the reboot to free its space."
  fi
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
for file in service.sh action.sh uninstall.sh bin/swapboost.sh; do
  set_perm "$MODPATH/$file" 0 0 0755
done

ui_print "- Done. Reboot, then open the WebUI."
