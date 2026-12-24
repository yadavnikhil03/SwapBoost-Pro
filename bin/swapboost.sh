#!/system/bin/sh
# SwapBoost controller: used by service.sh, action.sh, the WebUI and the command line.
#
#   status                 JSON for the WebUI
#   preset <name>          light | balanced | max | stock
#   set KEY=VALUE ...      change settings (see valid_setting)
#   apply                  apply the saved settings in the background
#   logs | clear_logs
#   boot                   run by service.sh

# Android's own sh has 32-bit arithmetic and its tools differ between versions, so
# always run inside the BusyBox that ships with Magisk, KernelSU and APatch.
if [ -z "$SWAPBOOST_BB" ]; then
    for bb in /data/adb/magisk/busybox /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
        if [ -x "$bb" ]; then
            export SWAPBOOST_BB="$bb" ASH_STANDALONE=1
            exec "$bb" sh "$0" "$@"
        fi
    done
    echo "SwapBoost: no BusyBox found from Magisk, KernelSU or APatch" >&2
    exit 1
fi

SELF="$0"
MODDIR="${0%/*}/.."

# Filesystem prefix used only by tests/; always empty on a phone.
ROOT="${SWAPBOOST_TEST_ROOT:-}"
# shellcheck disable=SC1091
[ -n "$ROOT" ] && . "$ROOT/tools.sh"

CONF_DIR="$ROOT/data/adb/swapboost"
CONF_FILE="$CONF_DIR/config.prop"
STOCK_FILE="$CONF_DIR/stock.prop"
LOG_FILE="$CONF_DIR/swapboost.log"
LOCK_DIR="$CONF_DIR/lock"
QUEUED="$CONF_DIR/queued"
RESULT="$CONF_DIR/result"
STEP="$CONF_DIR/step"
GUARD="$CONF_DIR/boot_guard"
# Directly in /data on purpose: folders below it can carry file encryption, which swap bypasses.
SWAPFILE="$ROOT/data/swapboost.swap"
VM="$ROOT/proc/sys/vm"
SYSBLK="$ROOT/sys/block"
ZRAM_PRIORITY=100

umask 077
mkdir -p "$CONF_DIR" 2>/dev/null

# ---------------------------------------------------------------- helpers

log() {
    if [ -f "$LOG_FILE" ] && [ "$(wc -c < "$LOG_FILE")" -gt 131072 ]; then
        tail -n 300 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
    fi
    echo "$(date '+%Y-%m-%d %H:%M:%S')  $*" >> "$LOG_FILE"
}

prop() { getprop "$1" 2>/dev/null; }

read_file() { cat "$1" 2>/dev/null; }

boot_id() { read_file "$ROOT/proc/sys/kernel/random/boot_id"; }

# file_value FILE KEY
file_value() { sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1 | tr -d '\r'; }

meminfo_mb() {
    awk -v k="$1:" '$1 == k { printf "%d", $2 / 1024; f = 1 } END { if (!f) print 0 }' "$ROOT/proc/meminfo"
}

is_num() {
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    [ "${#1}" -le 6 ]
}

in_range() { is_num "$1" && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }

# The swap tools in /system know the device's page size (4K or 16K); BusyBox is the fallback.
swap_tool() {
    tool="$1"; shift
    if [ -z "$ROOT" ] && [ -x "/system/bin/$tool" ] && "/system/bin/$tool" "$@" >/dev/null 2>&1; then
        return 0
    fi
    "$tool" "$@" >/dev/null 2>&1
}

# ---------------------------------------------------------------- settings

load_preset() {
    case "$1" in
        light)    ZRAM_PCT=33; COMP=auto; SWAPPINESS=60;  CACHE_PRESSURE=100 ;;
        balanced) ZRAM_PCT=50; COMP=auto; SWAPPINESS=100; CACHE_PRESSURE=80 ;;
        max)      ZRAM_PCT=75; COMP=zstd; SWAPPINESS=160; CACHE_PRESSURE=60 ;;
        stock)    ;;
        *) return 1 ;;
    esac
    PRESET="$1"
}

valid_setting() {
    case "$1" in
        PRESET) case "$2" in light|balanced|max|stock|custom) ;; *) return 1 ;; esac ;;
        ZRAM_PCT) in_range "$2" 10 100 ;;
        COMP) case "$2" in ''|*[!a-z0-9-]*) return 1 ;; esac ;;
        SWAPPINESS) in_range "$2" 0 200 ;;
        CACHE_PRESSURE) in_range "$2" 10 200 ;;
        SWAPFILE_MB) in_range "$2" 0 16384 ;;
        TAKEOVER) [ "$2" = 0 ] || [ "$2" = 1 ] ;;
        *) return 1 ;;
    esac
}

# The file is parsed, never sourced: a damaged or edited file cannot run code as root.
load_config() {
    load_preset balanced
    SWAPFILE_MB=0
    TAKEOVER=0
    [ -f "$CONF_FILE" ] || return 0
    for key in PRESET ZRAM_PCT COMP SWAPPINESS CACHE_PRESSURE SWAPFILE_MB TAKEOVER; do
        val="$(file_value "$CONF_FILE" "$key")"
        valid_setting "$key" "$val" && eval "$key=\$val"
    done
    [ "$PRESET" = custom ] || load_preset "$PRESET"
}

save_config() {
    cat > "$CONF_FILE.tmp" <<EOF
PRESET=$PRESET
ZRAM_PCT=$ZRAM_PCT
COMP=$COMP
SWAPPINESS=$SWAPPINESS
CACHE_PRESSURE=$CACHE_PRESSURE
SWAPFILE_MB=$SWAPFILE_MB
TAKEOVER=$TAKEOVER
EOF
    mv "$CONF_FILE.tmp" "$CONF_FILE"
}

cmd_set() {
    [ $# -gt 0 ] || { echo "Nothing to set" >&2; return 2; }
    for pair in "$@"; do
        valid_setting "${pair%%=*}" "${pair#*=}" || { echo "Invalid setting: $pair" >&2; return 2; }
    done
    load_config
    for pair in "$@"; do
        key="${pair%%=*}"
        val="${pair#*=}"
        case "$key" in
            PRESET) if [ "$val" = custom ]; then PRESET=custom; else load_preset "$val"; fi ;;
            ZRAM_PCT|COMP|SWAPPINESS|CACHE_PRESSURE) PRESET=custom; eval "$key=\$val" ;;
            *) eval "$key=\$val" ;;
        esac
    done
    save_config
}

# ---------------------------------------------------------------- reading the kernel

# Fields of one /proc/swaps row whose path ends in $1. $2: 3 = size KB, 4 = used KB, 5 = priority
swap_field() {
    awk -v n="$1" -v f="$2" 'NR > 1 { p = $1; sub(/.*\//, "", p); if (p == n) { print $f; exit } }' "$ROOT/proc/swaps" 2>/dev/null
}

swap_active() { [ -n "$(swap_field "$1" 3)" ]; }

active_zrams() {
    awk 'NR > 1 { p = $1; sub(/.*\//, "", p); if (p ~ /^zram[0-9]+$/) print p }' "$ROOT/proc/swaps" 2>/dev/null
}

find_zram() {
    ZRAM="$(active_zrams | head -n 1)"
    [ -n "$ZRAM" ] && return 0
    [ -d "$SYSBLK/zram0" ] && ZRAM=zram0 && return 0
    return 1
}

zram_node() {
    for node in "$ROOT/dev/block/$ZRAM" "$ROOT/dev/$ZRAM"; do
        [ -e "$node" ] && echo "$node" && return 0
    done
    return 1
}

# The usable size. An active device can be larger than the swap area on it: when apps are told
# another page size than the kernel uses, mkswap gets it wrong and only a quarter is used.
zram_mb() {
    kb="$(swap_field "$ZRAM" 3)"
    [ -n "$kb" ] && { echo $(( (kb + 1023) / 1024 )); return; }
    bytes="$(read_file "$SYSBLK/$ZRAM/disksize")"
    echo $(( ${bytes:-0} / 1048576 ))
}

# "lzo [lz4] zstd" -> lz4
zram_algo() { sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$SYSBLK/$ZRAM/comp_algorithm" 2>/dev/null; }

zram_algos() { tr -d '[]' < "$SYSBLK/$ZRAM/comp_algorithm" 2>/dev/null; }

has_algo() {
    case " $(zram_algos | tr '\n' ' ') " in *" $1 "*) return 0 ;; esac
    return 1
}

# Some phones move idle pages from zRAM to storage. Resetting such a device disconnects that
# feature until reboot, so it is left alone unless the user asks for it.
zram_managed() {
    backing="$(read_file "$SYSBLK/$ZRAM/backing_dev")"
    case "$backing" in ''|none) ;; *) return 0 ;; esac
    for node in "$SYSBLK/$ZRAM"/hybridswap*; do
        [ -e "$node" ] && return 0
    done
    [ "$(active_zrams | wc -l)" -gt 1 ]
}

# Values the ROM chose, remembered once per boot before anything is changed.
save_stock() {
    id="$(boot_id)"
    [ -n "$id" ] && [ "$(file_value "$STOCK_FILE" BOOT)" = "$id" ] && return 0
    mb=0; algo=; active=0; prio=
    if find_zram; then
        mb="$(zram_mb)"
        algo="$(zram_algo)"
        swap_active "$ZRAM" && active=1 && prio="$(swap_field "$ZRAM" 5)"
        [ "$active" = 1 ] || mb=0
    fi
    cat > "$STOCK_FILE.tmp" <<EOF
BOOT=$id
ZRAM_MB=$mb
ALGO=$algo
PRIORITY=$prio
SWAPPINESS=$(read_file "$VM/swappiness")
CACHE_PRESSURE=$(read_file "$VM/vfs_cache_pressure")
PAGE_CLUSTER=$(read_file "$VM/page-cluster")
EOF
    mv "$STOCK_FILE.tmp" "$STOCK_FILE"
    log "ROM defaults: zRAM ${mb} MB ${algo:-none}, swappiness $(read_file "$VM/swappiness")"
}

stock() { file_value "$STOCK_FILE" "$1"; }

# ---------------------------------------------------------------- applying

step() { echo "$*" > "$STEP"; }

note() {
    log "$*"
    NOTES="${NOTES:+$NOTES }$*"
}

problem() {
    FAILED=1
    note "$*"
}

# Turning swap off moves its pages back to RAM. Refuse when they would not comfortably fit.
# room_for_swapoff NAME MB_FREED_BY_REMOVING_IT
room_for_swapoff() {
    used=$(( $(swap_field "$1" 4) / 1024 ))
    reserve=$(( $(meminfo_mb MemTotal) / 10 ))
    [ "$reserve" -lt 256 ] && reserve=256
    [ "$used" -lt 16 ] && return 0
    [ $(( $(meminfo_mb MemAvailable) + $2 - used )) -gt "$reserve" ]
}

le32() {
    # shellcheck disable=SC2059
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $(($1 & 255)) $(($1 >> 8 & 255)) $(($1 >> 16 & 255)) $(($1 >> 24 & 255)))"
}

# write_swap_header TARGET MB PAGE_SIZE. What mkswap does, for a page size of our choosing.
write_swap_header() {
    { le32 1; le32 $(($2 * 1048576 / $3 - 1)); le32 0; } | dd of="$1" bs=1 seek=1024 conv=notrunc 2>/dev/null &&
        printf SWAPSPACE2 | dd of="$1" bs=1 seek=$(($3 - 10)) conv=notrunc 2>/dev/null
}

# swap_start TARGET MB [PRIORITY]. Formats and activates, then checks that the kernel uses all of it.
swap_start() {
    for page in tool 4096 16384 65536; do
        swap_active "${1##*/}" && swap_tool swapoff "$1"
        if [ "$page" = tool ]; then
            swap_tool mkswap "$1"
        else
            write_swap_header "$1" "$2" "$page"
        fi || continue
        if [ "${3:--1}" -ge 0 ] 2>/dev/null; then
            swap_tool swapon -p "$3" "$1" || swap_tool swapon "$1"
        else
            swap_tool swapon "$1"
        fi || continue
        kb="$(swap_field "${1##*/}" 3)"
        [ "${kb:-0}" -ge $((($2 - 4) * 1024)) ] && return 0
        log "Only ${kb:-0} KB of $2 MB usable with page size $page; trying the next one"
    done
    swap_active "${1##*/}" && swap_tool swapoff "$1"
    return 1
}

# zram_setup MB ALGO PRIORITY RECOMPRESSION. The device must be off and reset.
zram_setup() {
    sys="$SYSBLK/$ZRAM"
    [ -n "$2" ] && echo "$2" > "$sys/comp_algorithm" 2>/dev/null
    [ -n "$4" ] && echo "algo=$4 priority=1" > "$sys/recomp_algorithm" 2>/dev/null
    echo $(($1 * 1048576)) > "$sys/disksize" 2>/dev/null || return 1
    [ "$(zram_mb)" -gt 0 ] || return 1
    swap_start "$node" "$1" "$3"
}

zram_reset() {
    tries=0
    while [ "$tries" -lt 5 ]; do
        echo 1 > "$SYSBLK/$ZRAM/reset" 2>/dev/null && return 0
        tries=$((tries + 1))
        sleep 1
    done
    return 1
}

# change_zram MB ALGO PRIORITY. MB 0 turns zRAM off. Goes back to the old setup on failure.
change_zram() {
    old_mb="$(zram_mb)"
    old_algo="$(zram_algo)"
    old_prio="$(swap_field "$ZRAM" 5)"
    recomp="$(sed -n 's/.*\[\([^]]*\)\].*/\1/p' "$SYSBLK/$ZRAM/recomp_algorithm" 2>/dev/null | head -n 1)"
    node="$(zram_node)" || { problem "The zRAM device node is missing."; return 1; }

    if swap_active "$ZRAM"; then
        stored="$(awk '{ printf "%d", $3 / 1048576 }' "$SYSBLK/$ZRAM/mm_stat" 2>/dev/null)"
        if ! room_for_swapoff "$ZRAM" "${stored:-0}"; then
            note "Memory is too full to resize zRAM now. Reboot to finish."
            return 1
        fi
        if ! swap_tool swapoff "$node"; then
            problem "Android would not release zRAM. Reboot to finish."
            return 1
        fi
    fi
    if ! zram_reset; then
        [ "$old_mb" -gt 0 ] && swap_tool swapon -p "$ZRAM_PRIORITY" "$node"
        problem "zRAM is in use by another process. Reboot to finish."
        return 1
    fi
    [ "$1" -eq 0 ] && { log "zRAM off"; return 0; }
    if zram_setup "$1" "$2" "$3" "$recomp"; then
        log "zRAM ${1} MB, $(zram_algo)"
        return 0
    fi
    swap_tool swapoff "$node"
    zram_reset
    if [ "$old_mb" -gt 0 ] && zram_setup "$old_mb" "$old_algo" "$old_prio" "$recomp"; then
        problem "The kernel refused ${1} MB of zRAM, so the previous ${old_mb} MB is back."
    else
        problem "The kernel refused ${1} MB of zRAM. Reboot to restore it."
    fi
    return 1
}

# Sets WANT_MB and WANT_ALGO from the settings
plan_zram() {
    stock_mb="$(stock ZRAM_MB)"; stock_mb="${stock_mb:-0}"
    stock_algo="$(stock ALGO)"
    if [ "$PRESET" = stock ]; then
        WANT_MB="$stock_mb"
        WANT_ALGO="$stock_algo"
        return
    fi
    WANT_MB=$(( $(meminfo_mb MemTotal) * ZRAM_PCT / 100 ))
    # Balanced and Multitask never give a phone less zRAM than its ROM does
    case "$PRESET" in balanced|max) [ "$stock_mb" -gt "$WANT_MB" ] && WANT_MB="$stock_mb" ;; esac
    WANT_ALGO="$COMP"
    if [ "$COMP" = auto ] || ! has_algo "$COMP"; then
        WANT_ALGO="${stock_algo:-$(zram_algo)}"
    fi
}

apply_zram() {
    if ! find_zram; then
        if [ "$PRESET" != stock ] && [ -r "$ROOT/sys/class/zram-control/hot_add" ]; then
            read_file "$ROOT/sys/class/zram-control/hot_add" >/dev/null
            sleep 1
        fi
        if ! find_zram; then
            [ "$PRESET" = stock ] || note "This kernel has no zRAM."
            return
        fi
    fi
    if zram_managed && [ "$TAKEOVER" != 1 ]; then
        log "zRAM is managed by the ROM (writeback); left as it is"
        return
    fi
    plan_zram
    now_mb=0
    swap_active "$ZRAM" && now_mb="$(zram_mb)"
    diff=$((now_mb - WANT_MB))
    [ "${diff#-}" -le 4 ] && { [ "$WANT_MB" -eq 0 ] || [ "$(zram_algo)" = "$WANT_ALGO" ]; } && {
        log "zRAM already ${now_mb} MB"
        return
    }
    step "Resizing zRAM"
    prio="$ZRAM_PRIORITY"
    [ "$PRESET" = stock ] && prio="$(stock PRIORITY)"
    change_zram "$WANT_MB" "$WANT_ALGO" "$prio"
}

swapfile_mb() {
    size="$(stat -c %s "$SWAPFILE" 2>/dev/null)"
    echo $(( ${size:-0} / 1048576 ))
}

apply_swapfile() {
    want="$SWAPFILE_MB"
    [ "$PRESET" = stock ] && want=0
    name="${SWAPFILE##*/}"
    rm -f "$SWAPFILE.tmp"

    if [ -e "$SWAPFILE" ] && [ "$(swapfile_mb)" != "$want" ]; then
        if swap_active "$name"; then
            if ! room_for_swapoff "$name" 0; then
                note "Memory is too full to change the swapfile now. Reboot to finish."
                return
            fi
            step "Releasing the swapfile"
            swap_tool swapoff "$SWAPFILE" || { problem "Android would not release the swapfile. Reboot to finish."; return; }
        fi
        rm -f "$SWAPFILE"
        log "Old swapfile removed"
    fi
    [ "$want" -gt 0 ] || return
    swap_active "$name" && return

    if [ ! -e "$SWAPFILE" ]; then
        free="$(df -m -P "$ROOT/data" | awk 'NR == 2 { print $4 }')"
        if [ "${free:-0}" -lt $((want + 2048)) ]; then
            problem "Not enough storage for a ${want} MB swapfile. 2 GB must stay free."
            return
        fi
        step "Writing the swapfile"
        # Written in full: the kernel rejects swapfiles with holes
        if ! nice -n 19 dd if=/dev/zero of="$SWAPFILE.tmp" bs=1048576 count="$want" 2>/dev/null; then
            rm -f "$SWAPFILE.tmp"
            problem "Writing the swapfile failed."
            return
        fi
        chmod 600 "$SWAPFILE.tmp"
        sync
        mv "$SWAPFILE.tmp" "$SWAPFILE"
    fi
    # No priority: the kernel then ranks it below zRAM. Negative values cannot be requested.
    if swap_start "$SWAPFILE" "$want"; then
        log "Swapfile ${want} MB"
    else
        rm -f "$SWAPFILE"
        problem "This kernel does not accept a swapfile on /data."
    fi
}

write_vm() {
    [ -n "$2" ] && [ -e "$VM/$1" ] || return 1
    [ "$(read_file "$VM/$1")" = "$2" ] && return 0
    echo "$2" > "$VM/$1" 2>/dev/null
    [ "$(read_file "$VM/$1")" = "$2" ]
}

apply_vm() {
    if [ "$PRESET" = stock ]; then
        want_sw="$(stock SWAPPINESS)"; want_cp="$(stock CACHE_PRESSURE)"; want_pc="$(stock PAGE_CLUSTER)"
    else
        want_sw="$SWAPPINESS"; want_cp="$CACHE_PRESSURE"; want_pc=0
    fi
    if ! write_vm swappiness "$want_sw" && [ "${want_sw:-0}" -gt 100 ]; then
        # Kernels before 5.8 stop at 100
        want_sw=100
        write_vm swappiness 100
    fi
    write_vm vfs_cache_pressure "$want_cp"
    write_vm page-cluster "$want_pc"
    # Older Android versions group apps in memory cgroups with a swappiness of their own
    for group in "$ROOT/dev/memcg" "$ROOT/dev/memcg/apps" "$ROOT/dev/memcg/system"; do
        [ -n "$want_sw" ] && [ -w "$group/memory.swappiness" ] &&
            echo "$want_sw" > "$group/memory.swappiness" 2>/dev/null
    done
    return 0
}

do_apply() {
    NOTES=
    FAILED=0
    load_config
    log "Applying $PRESET"
    save_stock
    step "Applying"
    apply_vm
    apply_zram
    apply_swapfile
    if [ -n "$NOTES" ]; then
        if [ "$FAILED" = 1 ]; then echo "error $NOTES"; else echo "note $NOTES"; fi > "$RESULT"
    else
        echo "ok" > "$RESULT"
    fi
    rm -f "$STEP"
}

# ---------------------------------------------------------------- one worker at a time

worker_running() {
    [ -d "$LOCK_DIR" ] || return 1
    lock_pid="$(read_file "$LOCK_DIR/pid")"
    # The owner writes its pid right after creating the lock
    [ -n "$lock_pid" ] || { sleep 1; lock_pid="$(read_file "$LOCK_DIR/pid")"; }
    [ "$(read_file "$LOCK_DIR/boot")" = "$(boot_id)" ] && [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null
}

# Settings saved while a change is running are picked up by the same worker.
worker() {
    while [ -e "$QUEUED" ]; do
        if ! mkdir "$LOCK_DIR" 2>/dev/null; then
            worker_running && return 0
            rm -rf "$LOCK_DIR"
            continue
        fi
        boot_id > "$LOCK_DIR/boot"
        echo $$ > "$LOCK_DIR/pid"
        while [ -e "$QUEUED" ]; do
            rm -f "$QUEUED"
            do_apply
        done
        rm -rf "$LOCK_DIR"
    done
}

start_worker() {
    : > "$QUEUED"
    setsid "$SWAPBOOST_BB" sh "$SELF" worker </dev/null >/dev/null 2>&1 &
}

# ---------------------------------------------------------------- boot

boot() {
    waited=0
    until [ "$(prop sys.boot_completed)" = 1 ]; do
        sleep 2
        waited=$((waited + 2))
        [ "$waited" -ge 600 ] && { log "Boot never completed; nothing applied"; return 1; }
    done
    # From Android 17 mmd builds zRAM after boot_completed; applying first would be overwritten
    if [ "$(prop mmd.zram.enabled)" = true ]; then
        waited=0
        until [ "$(prop init.svc.mmd)" = running ] || [ "$waited" -ge 60 ]; do
            sleep 2
            waited=$((waited + 2))
        done
    fi
    sleep "${SWAPBOOST_SETTLE:-20}"
    [ -f "$MODDIR/disable" ] || [ -f "$MODDIR/remove" ] && return 0

    rm -f "$QUEUED" "$STEP"
    unfinished="$(read_file "$GUARD")"
    is_num "$unfinished" || unfinished=0
    if [ "$unfinished" -ge 2 ]; then
        log "Paused: the phone restarted twice right after SwapBoost applied its settings"
        return 0
    fi
    echo $((unfinished + 1)) > "$GUARD"
    sync
    : > "$QUEUED"
    worker

    sleep "${SWAPBOOST_WATCH:-60}"
    # Settings applied by hand meanwhile have already cleared the guard
    rm -f "$GUARD"
    # Some ROMs write their own values once more after boot
    for pause in 0 "${SWAPBOOST_WATCH:-180}"; do
        sleep "$pause"
        worker_running && continue
        load_config
        before="$(read_file "$VM/swappiness")"
        [ "$PRESET" = stock ] || apply_vm
        after="$(read_file "$VM/swappiness")"
        [ "$before" = "$after" ] || log "ROM had set swappiness to $before; back to $after"
    done
}

# ---------------------------------------------------------------- status

json_text() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g'; }

num() { case "$1" in ''|*[!0-9-]*) echo null ;; *) echo "$1" ;; esac; }

manager() {
    # KernelSU and APatch can leave a Magisk folder behind, so name the running BusyBox's owner
    case "$SWAPBOOST_BB" in
        */ksu/*) echo KernelSU ;;
        */ap/*) echo APatch ;;
        *) echo Magisk ;;
    esac
}

status() {
    load_config
    supported=false; managed=false; active=false
    ZRAM=; algo=; algos=; size=0; orig=0; compr=0; held=0; WANT_MB=0; WANT_ALGO=
    if find_zram; then
        supported=true
        zram_managed && managed=true
        swap_active "$ZRAM" && active=true
        [ $active = true ] && size="$(zram_mb)"
        algo="$(zram_algo)"
        algos="$(zram_algos)"
        # shellcheck disable=SC2046
        set -- $(awk '{ printf "%d %d %d", $1 / 1024, $2 / 1024, $3 / 1024 }' "$SYSBLK/$ZRAM/mm_stat" 2>/dev/null)
        orig="${1:-0}"; compr="${2:-0}"; held="${3:-0}"
        plan_zram
    elif [ -r "$ROOT/sys/class/zram-control/hot_add" ]; then
        supported=true
    fi
    busy=false
    if worker_running || [ -e "$QUEUED" ]; then busy=true; fi
    paused=false
    guard="$(read_file "$GUARD")"
    is_num "$guard" && [ "$guard" -ge 2 ] && [ $busy = false ] && [ "$(prop sys.boot_completed)" = 1 ] &&
        tail -n 1 "$LOG_FILE" 2>/dev/null | grep -q 'Paused:' && paused=true
    result="$(read_file "$RESULT")"
    file="${SWAPFILE##*/}"
    pressure="$(sed -n 's/^some avg10=\([0-9.]*\).*/\1/p' "$ROOT/proc/pressure/memory" 2>/dev/null)"
    file_active=false; swap_active "$file" && file_active=true
    file_used="$(swap_field "$file" 4)"
    free="$(df -m -P "$ROOT/data" 2>/dev/null | awk 'NR == 2 { print $4 }')"

    cat <<EOF
{"version":"$(json_text "$(file_value "$MODDIR/module.prop" version)")",
"system":{"android":"$(json_text "$(prop ro.build.version.release)")","sdk":$(num "$(prop ro.build.version.sdk)"),"model":"$(json_text "$(prop ro.product.model)")","kernel":"$(json_text "$(uname -r)")","manager":"$(manager)","mmd":$([ "$(prop mmd.zram.enabled)" = true ] && echo true || echo false)},
"ram":{"total_mb":$(meminfo_mb MemTotal),"available_mb":$(meminfo_mb MemAvailable),"pressure":${pressure:-null}},
"zram":{"supported":$supported,"active":$active,"managed":$managed,"name":"$ZRAM","size_mb":${size:-0},"target_mb":${WANT_MB:-0},"algo":"$(json_text "$algo")","algos":"$(json_text "$algos")","orig_kb":$orig,"compressed_kb":$compr,"held_kb":$held},
"swapfile":{"active":$file_active,"size_mb":$(swapfile_mb),"used_kb":$(num "${file_used:-0}"),"storage_free_mb":$(num "$free")},
"vm":{"swappiness":$(num "$(read_file "$VM/swappiness")"),"cache_pressure":$(num "$(read_file "$VM/vfs_cache_pressure")")},
"stock":{"zram_mb":$(num "$(stock ZRAM_MB)"),"algo":"$(json_text "$(stock ALGO)")","swappiness":$(num "$(stock SWAPPINESS)")},
"config":{"preset":"$PRESET","zram_pct":$ZRAM_PCT,"comp":"$COMP","swappiness":$SWAPPINESS,"cache_pressure":$CACHE_PRESSURE,"swapfile_mb":$SWAPFILE_MB,"takeover":$TAKEOVER},
"job":{"busy":$busy,"paused":$paused,"step":"$(json_text "$(read_file "$STEP")")","result":"$(json_text "${result%% *}")","message":"$(json_text "$(case "$result" in *' '*) echo "${result#* }" ;; esac)")"}}
EOF
}

# ---------------------------------------------------------------- commands

command="$1"
[ $# -gt 0 ] && shift
case "$command" in
    status) status ;;
    preset)
        case "$1" in light|balanced|max|stock) ;; *) echo "Unknown profile: $1" >&2; exit 2 ;; esac
        cmd_set "PRESET=$1" && rm -f "$GUARD" && start_worker
        ;;
    set) cmd_set "$@" && rm -f "$GUARD" && start_worker ;;
    apply) rm -f "$GUARD"; start_worker ;;
    worker) worker ;;
    boot) boot ;;
    logs) tail -n 200 "$LOG_FILE" 2>/dev/null ;;
    clear_logs) : > "$LOG_FILE" ;;
    *) echo "Usage: swapboost.sh status | preset <light|balanced|max|stock> | set KEY=VALUE ... | apply | logs | clear_logs" >&2; exit 2 ;;
esac
