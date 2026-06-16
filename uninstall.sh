#!/system/bin/sh
swapoff /data/swapfile 2>/dev/null
rm -f /data/swapfile
swapoff /dev/block/zram0 2>/dev/null
