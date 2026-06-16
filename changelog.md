## SwapBoost-Pro v1.1

### New Features
- **Dynamic Memory Allocation**: Automatically adjusts zRAM and Swap sizes based on your device's total RAM (capped safely at 4GB/6GB).
- **Smart Storage Protection**: Prevents boot loops by checking available disk space before creating the swapfile.

### Performance Boosts
- **Optimized Swap Priorities**: zRAM now runs at the highest priority (100), while the swapfile runs low (-2) for maximum speed.
- **I/O Scheduler Tuning**: Automatically applies `mq-deadline` or `cfq` to reduce storage bottlenecks during heavy swapping.

### Stability & Hygiene
- **Automatic Log Rotation**: Keeps logs under 200KB to prevent storage bloat.
- **Official Magisk Template**: Fully migrated to the standard `customize.sh` for future compatibility.

### How to Update
Simply flash this zip via Magisk Manager or TWRP. Your existing `/sdcard/swapboost.conf` will be preserved.
