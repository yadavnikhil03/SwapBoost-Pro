# SwapBoost Pro

[![CI](https://github.com/yadavnikhil03/SwapBoost-Pro/actions/workflows/ci.yml/badge.svg)](https://github.com/yadavnikhil03/SwapBoost-Pro/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/yadavnikhil03/SwapBoost-Pro)](https://github.com/yadavnikhil03/SwapBoost-Pro/releases/latest)

Root module that gives Android more room for open apps: it resizes zRAM (compressed swap inside RAM), tunes how
eagerly Android uses it, and can add a swapfile on storage. Everything is controlled from a WebUI and applies
without a reboot.

It contains only shell scripts, so it does not depend on a CPU type, a brand or a ROM.

<p>
  <img src="docs/screenshots/main-dark.png" width="32%" alt="Main screen, dark theme">
  <img src="docs/screenshots/main-light.png" width="32%" alt="Main screen, light theme">
  <img src="docs/screenshots/apply.png" width="32%" alt="A changed profile, ready to apply">
</p>

<sub>Rendered in a desktop browser with sample readings.</sub>

## Requirements

- Android 8.0 to 17, stock or custom ROM
- Magisk 20.4 or newer, KernelSU or APatch
- A kernel with zRAM. Without it, only swappiness and the swapfile work.

## Install

1. Download the ZIP from [Releases](../../releases/latest).
2. Install it in your root manager and reboot.
3. Open the WebUI from the module card. On Magisk, install
   [KSU WebUI Standalone](https://github.com/5ec1cff/KsuWebUIStandalone/releases) and press **Action** on the module.

## Profiles

| Profile | zRAM | Compression | Swappiness | For |
|---|---|---|---|---|
| Light | 33% of RAM | ROM's choice | 60 | Fast phones with plenty of RAM |
| **Balanced** | 50% of RAM | ROM's choice | 100 | Everyday use |
| Multitask | 75% of RAM | zstd | 160 | Keeping many apps open |
| Stock | ROM default | ROM default | ROM default | Turning SwapBoost off without uninstalling |

Balanced and Multitask never go below the zRAM size your ROM already uses. Kernels older than 5.8 stop at
swappiness 100.

## Good to know

- **zRAM is not free RAM.** It trades some CPU time for space. On a phone with 12 GB or more you may notice nothing.
- **The swapfile is off by default.** It is much slower than zRAM and adds wear to your storage.
- **Phones that move zRAM to storage** (several Samsung, Xiaomi and OnePlus models) keep their own zRAM setup unless
  you turn on *Replace the ROM's zRAM*.
- **Full memory:** zRAM can only be resized when its contents fit back in RAM. If they do not, the change waits for
  the next reboot.

## If something goes wrong

- Select **Stock**, or disable the module and reboot.
- After two restarts right after applying settings, SwapBoost pauses itself and says so in the WebUI.
- The WebUI shows a log. Please attach it to bug reports.
- Uninstalling removes the swapfile and all settings on the next reboot.

From a root shell:

```sh
su -c 'sh /data/adb/modules/swapboost/bin/swapboost.sh preset stock'
su -c 'sh /data/adb/modules/swapboost/bin/swapboost.sh set ZRAM_PCT=60 COMP=lz4 SWAPPINESS=120'
```

## Development

| Path | What it is |
|---|---|
| `bin/swapboost.sh` | Everything the module does |
| `webroot/` | WebUI, no build step |
| `tests/` | Runs the script against a fake phone: `python3 -m unittest discover -s tests` (Linux, needs BusyBox) |
| `tools/preview.mjs` | WebUI with a simulated phone: `node tools/preview.mjs` |
| `tools/build.py` | Builds the ZIP into `dist/` |

To release, raise `version` and `versionCode` in `module.prop`, add a section to `CHANGELOG.md`, push to `main` and
run the **Release** workflow. It publishes the ZIP first and updates `update.json` last.
