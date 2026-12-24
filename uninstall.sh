#!/system/bin/sh
# zRAM and kernel settings live in memory, so the reboot that runs this already reset them.
swapoff /data/swapboost.swap 2>/dev/null
rm -f /data/swapboost.swap /data/swapboost.swap.tmp
rm -rf /data/adb/swapboost
