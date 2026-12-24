#!/system/bin/sh

MODDIR="${0%/*}"

[ -f "$MODDIR/disable" ] && exit 0
[ -f "$MODDIR/remove" ] && exit 0

# Waits for the end of boot by itself, so it must not hold up other modules
/system/bin/sh "$MODDIR/bin/swapboost.sh" boot </dev/null >/dev/null 2>&1 &
