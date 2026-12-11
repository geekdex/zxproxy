# Device profile: sr6211 (ZTE AX5400 Pro+ / SR6211)
DIR="/status/uniproxy"
HOOK_FILE="${UNIPROXY_HOOK_FILE:-/owdptsplugin/bin/owdpts/start.sh}"
WD_PID="/var/uniproxy-wd.pid"
STOP_FLAG="/var/uniproxy.stop"

device_autostart() {
    [ -f "$HOOK_FILE" ] || { echo "hook file not found: $HOOK_FILE" >&2; return 1; }
    grep -q "uniproxy-autostart" "$HOOK_FILE" 2>/dev/null && { echo "uniproxy autostart already configured"; return 0; }
    grep -q "^exit 0" "$HOOK_FILE" 2>/dev/null || { echo "cannot find 'exit 0' in $HOOK_FILE; please add autostart manually" >&2; return 1; }
    LINE="[ -x $DIR/uniproxy.sh ] && $DIR/uniproxy.sh start & # uniproxy-autostart"
    awk -v line="$LINE" '!done && /^exit 0/ { print line; done=1 } { print }' "$HOOK_FILE" > "${HOOK_FILE}.tmp" \
        && grep -q "uniproxy-autostart" "${HOOK_FILE}.tmp" \
        && mv "${HOOK_FILE}.tmp" "$HOOK_FILE" && chmod +x "$HOOK_FILE" \
        || { rm -f "${HOOK_FILE}.tmp"; echo "failed to update $HOOK_FILE" >&2; return 1; }
    echo "uniproxy autostart configured in $HOOK_FILE"
}

device_uninstall() {
    if [ -f "$HOOK_FILE" ]; then
        grep -v "uniproxy-autostart" "$HOOK_FILE" > "${HOOK_FILE}.tmp" || true
        mv "${HOOK_FILE}.tmp" "$HOOK_FILE" && chmod +x "$HOOK_FILE" || rm -f "${HOOK_FILE}.tmp"
    fi
}
