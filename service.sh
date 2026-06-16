#!/system/bin/sh
MODDIR=${0%/*}
CONFIG_FILE="/sdcard/swapboost.conf"
SWAPFILE="/data/swapfile"
LOG_FILE="/data/local/tmp/swapboost.log"

if [ -f "$LOG_FILE" ] && [ $(stat -c %s "$LOG_FILE") -gt 204800 ]; then
    tail -n 50 "$LOG_FILE" > "$LOG_FILE.tmp"
    mv "$LOG_FILE.tmp" "$LOG_FILE"
fi
exec 2>>$LOG_FILE
echo "--- SwapBoost-Pro started at $(date) ---" >> $LOG_FILE

DEFAULT_SWAP_MB=""
DEFAULT_SWAPPINESS=160
DEFAULT_CACHE_PRESSURE=50
DEFAULT_ZRAM=true
DEFAULT_ZRAM_SIZE_MB=""

[ -f "$CONFIG_FILE" ] && . "$CONFIG_FILE"

TOTAL_RAM_MB=$(free -m | grep Mem | awk '{print $2}')

if [ -z "$ZRAM_SIZE_MB" ] || [ "$ZRAM_SIZE_MB" = "" ]; then
    ZRAM_SIZE_MB=$((TOTAL_RAM_MB / 2))
    [ $ZRAM_SIZE_MB -gt 4096 ] && ZRAM_SIZE_MB=4096
fi

if [ -z "$SWAP_MB" ] || [ "$SWAP_MB" = "" ]; then
    SWAP_MB=$((TOTAL_RAM_MB * 3 / 4))
    [ $SWAP_MB -gt 6144 ] && SWAP_MB=6144
fi

SWAPPINESS=${SWAPPINESS:-$DEFAULT_SWAPPINESS}
CACHE_PRESSURE=${CACHE_PRESSURE:-$DEFAULT_CACHE_PRESSURE}
ZRAM_ENABLED=${ZRAM_ENABLED:-$DEFAULT_ZRAM}

magiskpolicy --live "allow kernel * * *"

AVAILABLE_SPACE_MB=$(df -m /data | tail -n 1 | awk '{print $4}')

if [ $AVAILABLE_SPACE_MB -lt $((SWAP_MB + 512)) ]; then
    SWAP_MB=$((AVAILABLE_SPACE_MB - 512))
    if [ $SWAP_MB -lt 256 ]; then
        SWAP_MB=0
    fi
fi

if [ $SWAP_MB -gt 0 ]; then
    if [ ! -f "$SWAPFILE" ]; then
        dd if=/dev/zero of=$SWAPFILE bs=1M count=$SWAP_MB
        chmod 600 $SWAPFILE
        mkswap $SWAPFILE
    fi
    swapon -p -2 $SWAPFILE 2>/dev/null
fi

if [ "$ZRAM_ENABLED" = true ] && [ -e /dev/block/zram0 ]; then
    swapoff /dev/block/zram0 2>/dev/null
    echo "${ZRAM_SIZE_MB}M" > /sys/block/zram0/disksize
    mkswap /dev/block/zram0
    swapon -p 100 /dev/block/zram0 2>/dev/null
fi

[ -e /proc/sys/vm/swappiness ] && echo $SWAPPINESS > /proc/sys/vm/swappiness
[ -e /proc/sys/vm/vfs_cache_pressure ] && echo $CACHE_PRESSURE > /proc/sys/vm/vfs_cache_pressure

STORAGE_DEV=$(mount | grep " /data " | awk '{print $1}')
if [ -e "$STORAGE_DEV" ]; then
    SCHED_PATH="/sys/block/$(basename $STORAGE_DEV)/queue/scheduler"
    if [ -w "$SCHED_PATH" ]; then
        if grep -q "mq-deadline" $SCHED_PATH; then
            echo "mq-deadline" > $SCHED_PATH
        elif grep -q "cfq" $SCHED_PATH; then
            echo "cfq" > $SCHED_PATH
        fi
    fi
fi
