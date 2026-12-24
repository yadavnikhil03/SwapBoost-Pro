#!/system/bin/sh
# Action button in the root manager: opens the WebUI, for managers that cannot show it themselves.

MODDIR="${0%/*}"
ID=swapboost

if pm path io.github.a13e300.ksuwebui >/dev/null 2>&1; then
    echo "Opening the WebUI in KSU WebUI Standalone"
    am start -n "io.github.a13e300.ksuwebui/.WebUIActivity" -e id "$ID" >/dev/null 2>&1 && exit 0
fi
if pm path com.dergoogler.mmrl.wx >/dev/null 2>&1; then
    echo "Opening the WebUI in WebUI X"
    am start -n "com.dergoogler.mmrl.wx/.ui.activity.webui.WebUIActivity" -e MOD_ID "$ID" >/dev/null 2>&1 && exit 0
fi

echo "SwapBoost Pro"
echo
sh "$MODDIR/bin/swapboost.sh" status | sed -n \
    -e 's/.*"preset":"\([^"]*\)".*/Profile     \1/p' \
    -e 's/.*"zram":.*"size_mb":\([0-9]*\).*"algo":"\([^"]*\)".*/zRAM        \1 MB \2/p' \
    -e 's/.*"swapfile":.*"size_mb":\([0-9]*\).*/Swapfile    \1 MB/p' \
    -e 's/.*"vm":{"swappiness":\([0-9]*\).*/Swappiness  \1/p'
echo
echo "KernelSU and APatch open the WebUI from the module card."
echo "On Magisk, install KSU WebUI Standalone or WebUI X, then press Action again."
