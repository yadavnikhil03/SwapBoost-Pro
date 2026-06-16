#!/system/bin/sh
SKIPUNZIP=1
ASH_STANDALONE=1

ui_print "- Extracting module files"
unzip -o "$ZIPFILE" 'module.prop' 'service.sh' 'uninstall.sh' -d $MODPATH >&2
unzip -o "$ZIPFILE" 'swapboost.conf.example' -d $MODPATH >&2

set_perm_recursive $MODPATH 0 0 0755 0755
