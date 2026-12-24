## v2.0.0

Rewritten from scratch. Works with Magisk, KernelSU and APatch.

### New
- WebUI with live memory use, four profiles and manual control of every setting. Changes apply without a reboot.
- Stock profile that gives your ROM's own values back.
- zRAM compression can be chosen from what your kernel offers.
- Settings pause themselves if the phone restarts twice right after applying them.
- Updates arrive in your root manager.

### Fixed
- The ZIP contained an empty installer script, so managers that rely on it installed nothing.
- zRAM was resized without a reset, which the kernel refuses once zRAM is in use.
- The swapfile asked for a negative priority, which `swapon` does not accept.
- Settings were read from `/sdcard` before it was available.
- Swappiness above 100 failed on kernels older than 5.8. It now falls back to 100.
- Android 17 sets up zRAM after boot and could undo the changes. SwapBoost now waits for it.
- Swap is checked after it is turned on, and formatted again if the kernel uses only part of it.

### Removed
- The SELinux rule that let the kernel access everything. It was not needed.
- `/sdcard/swapboost.conf`. Any app with storage access could use it to run commands as root.
- I/O scheduler changes.

### Changed
- The swapfile is now off unless you turn it on. The old `/data/swapfile` is deleted; a size you had set in `swapboost.conf` is kept.
