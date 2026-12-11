#!/bin/sh
# UniProxy unified self-healing service & installer script
# - Default (no device alias): Generic Linux (/opt/uniproxy)
# - With device alias (lowercase): loads profile from scripts/devices/<device>.sh
# - Zero persistent logs (stdout/stderr -> /dev/null; recent conns kept in RAM only)
# - Self-healing: if uniproxy exits unexpectedly, immediately cleans firewall rules (<0.1s) then restarts
#
# Usage:
#   sudo ./scripts/uniproxy.sh {install|upgrade|start|stop|restart|status|autostart|reset-password|uninstall}
#   sudo ./scripts/uniproxy.sh <device> [install|upgrade|start|stop|restart|status|autostart|reset-password|uninstall]

case "$0" in
    */*) _dir=${0%/*}; _base=${0##*/}; [ -z "$_dir" ] && _dir="/" ;;
    *)   _dir="."; _base="$0" ;;
esac
SCRIPT_DIR=$(cd "$_dir" 2>/dev/null && pwd)
SELF="${SCRIPT_DIR:+$SCRIPT_DIR/$_base}"
[ -z "$SELF" ] && SELF="$0"

list_devices() {
    [ -d "$SCRIPT_DIR/devices" ] || return 0
    for f in "$SCRIPT_DIR/devices"/*.sh; do
        [ -f "$f" ] || continue
        _name=${f##*/}
        printf '  - %s\n' "${_name%.sh}"
    done
}

usage() {
    echo "Usage:"
    echo "  $0 {install|upgrade|start|stop|restart|status|autostart|reset-password|uninstall}"
    echo "  $0 <device> [install|upgrade|start|stop|restart|status|autostart|reset-password|uninstall]"
    echo "  $0 --device <device> [action]"
    if [ -d "$SCRIPT_DIR/devices" ]; then
        echo ""
        echo "Supported devices (lowercase):"
        list_devices
    fi
}

DEVICE=""
ACTION=""

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help|help)
            usage; exit 0 ;;
        -d|--device)
            [ -n "${2:-}" ] || { echo "[error] --device requires a device alias" >&2; exit 1; }
            DEVICE="$2"; shift 2 ;;
        _watchdog|install|upgrade|start|stop|restart|status|autostart|reset-password|uninstall)
            [ -z "$ACTION" ] || { echo "[error] unexpected argument: $1" >&2; exit 1; }
            ACTION="$1"; shift ;;
        *)
            if [ -z "$DEVICE" ]; then
                DEVICE="$1"; shift
            else
                echo "[error] unknown argument: $1" >&2; usage >&2; exit 1
            fi ;;
    esac
done

# Default generic Linux paths (can be overridden by a device profile)
DIR="/opt/uniproxy"
if [ -d /var/run ]; then
    WD_PID="/var/run/uniproxy-wd.pid"
    STOP_FLAG="/var/run/uniproxy.stop"
else
    WD_PID="/tmp/uniproxy-wd.pid"
    STOP_FLAG="/tmp/uniproxy.stop"
fi

# Load device profile: explicit <device> arg, or installed $SCRIPT_DIR/device.sh
DEVICE_FILE=""
if [ -n "$DEVICE" ]; then
    DEVICE_FILE="$SCRIPT_DIR/devices/$DEVICE.sh"
    if [ ! -f "$DEVICE_FILE" ]; then
        echo "[error] unsupported device '$DEVICE' (device aliases must be lowercase)" >&2
        echo "Supported devices:" >&2
        list_devices >&2
        exit 1
    fi
    [ -z "$ACTION" ] && ACTION="install"
    . "$DEVICE_FILE"
elif [ -f "$SCRIPT_DIR/device.sh" ]; then
    DEVICE_FILE="$SCRIPT_DIR/device.sh"
    . "$DEVICE_FILE"
fi

[ -n "${UNIPROXY_DIR:-}" ] && DIR="$UNIPROXY_DIR"
BIN="$DIR/uniproxy"
CFG="$DIR/sing-box-config.json"
STATE="$DIR/state.json"

cleanup_tproxy() {
    [ -x "$BIN" ] && "$BIN" --cleanup >/dev/null 2>&1 || true
    command -v nft >/dev/null 2>&1 && nft delete table inet uniproxy >/dev/null 2>&1 || true
    if command -v iptables >/dev/null 2>&1; then
        for bin in iptables ip6tables; do
            command -v "$bin" >/dev/null 2>&1 || continue
            if $bin -t nat -L UNIPROXY -n >/dev/null 2>&1 || $bin -L UNIPROXY_FWD -n >/dev/null 2>&1 || $bin -L UNIPROXY_IN -n >/dev/null 2>&1; then
                for iface_path in /sys/class/net/*; do
                    iface=${iface_path##*/}
                    [ "$iface" = "lo" ] && continue
                    while $bin -t nat -D PREROUTING -i "$iface" -j UNIPROXY 2>/dev/null; do :; done
                    while $bin -D FORWARD -i "$iface" -j UNIPROXY_FWD 2>/dev/null; do :; done
                    while $bin -D INPUT -i "$iface" -j UNIPROXY_IN 2>/dev/null; do :; done
                done
                $bin -t nat -F UNIPROXY 2>/dev/null; $bin -t nat -X UNIPROXY 2>/dev/null
                $bin -F UNIPROXY_FWD 2>/dev/null; $bin -X UNIPROXY_FWD 2>/dev/null
                $bin -F UNIPROXY_IN 2>/dev/null; $bin -X UNIPROXY_IN 2>/dev/null
            fi
            if $bin -t nat -L UNIPROXY_OUT -n >/dev/null 2>&1; then
                while $bin -t nat -D OUTPUT -j UNIPROXY_OUT 2>/dev/null; do :; done
                $bin -t nat -F UNIPROXY_OUT 2>/dev/null; $bin -t nat -X UNIPROXY_OUT 2>/dev/null
            fi
            if $bin -L UNIPROXY_OUT_FWD -n >/dev/null 2>&1; then
                while $bin -D OUTPUT -j UNIPROXY_OUT_FWD 2>/dev/null; do :; done
                $bin -F UNIPROXY_OUT_FWD 2>/dev/null; $bin -X UNIPROXY_OUT_FWD 2>/dev/null
            fi
        done
    fi
}

is_wd_running() {
    [ -f "$WD_PID" ] || return 1
    P=$(cat "$WD_PID" 2>/dev/null)
    [ -n "$P" ] && kill -0 "$P" 2>/dev/null
}

kill_uniproxy_procs() {
    if command -v pkill >/dev/null 2>&1; then
        pkill -x uniproxy 2>/dev/null || true
    elif command -v killall >/dev/null 2>&1; then
        killall uniproxy 2>/dev/null || true
    fi
}

check_linux_env() {
    OS=$(uname -s)
    [ "$OS" = "Linux" ] || { echo "[error] Linux only (current: $OS)" >&2; exit 1; }
    [ "$(id -u)" -eq 0 ] || { echo "[error] root privileges required (please run with sudo)" >&2; exit 1; }
    if ! command -v iptables >/dev/null 2>&1 && ! command -v nft >/dev/null 2>&1; then
        echo "[error] neither iptables nor nftables (nft) found; please install one first" >&2
        exit 1
    fi
}

detect_musl_target() {
    case "$(uname -m)" in
        x86_64|amd64)  echo "x86_64-unknown-linux-musl" ;;
        aarch64|arm64) echo "aarch64-unknown-linux-musl" ;;
        armv7l|armhf)  echo "armv7-unknown-linux-musleabihf" ;;
        *)             echo "" ;;
    esac
}

find_source_bin() {
    if [ -n "${UNIPROXY_BIN:-}" ]; then
        [ -x "$UNIPROXY_BIN" ] && { echo "$UNIPROXY_BIN"; return 0; }
        return 1
    fi
    [ "$SCRIPT_DIR" != "$DIR" ] && [ -x "$SCRIPT_DIR/uniproxy" ] && { echo "$SCRIPT_DIR/uniproxy"; return 0; }
    [ -x "./uniproxy" ] && { echo "./uniproxy"; return 0; }

    TARGET_TRIPLE=$(detect_musl_target)
    BEST=""
    for target_root in "$SCRIPT_DIR/../target" "./target"; do
        for rel in "release/uniproxy" ${TARGET_TRIPLE:+"$TARGET_TRIPLE/release/uniproxy"}; do
            candidate="$target_root/$rel"
            if [ -x "$candidate" ]; then
                if [ -z "$BEST" ] || [ "$candidate" -nt "$BEST" ]; then
                    BEST="$candidate"
                fi
            fi
        done
    done
    [ -n "$BEST" ] && { echo "$BEST"; return 0; }
    return 1
}

watchdog_loop() {
    echo $$ > "$WD_PID"
    rm -f "$STOP_FLAG"
    while [ ! -f "$STOP_FLAG" ]; do
        if [ -f "$CFG" ]; then
            "$BIN" --config "$CFG" --state "$STATE" \
                --web-listen 0.0.0.0:9090 --mixed-listen 0.0.0.0:2334 --tcp-listen 0.0.0.0:12345 >/dev/null 2>&1
        else
            "$BIN" --state "$STATE" \
                --web-listen 0.0.0.0:9090 --mixed-listen 0.0.0.0:2334 --tcp-listen 0.0.0.0:12345 >/dev/null 2>&1
        fi
        cleanup_tproxy
        [ -f "$STOP_FLAG" ] && break
        sleep 2
    done
    rm -f "$WD_PID" "$STOP_FLAG"
}

default_autostart() {
    HOOK_LINE="$DIR/uniproxy.sh start # uniproxy-autostart"
    if [ -f /etc/rc.local ]; then
        grep -q "uniproxy-autostart" /etc/rc.local 2>/dev/null && { echo "uniproxy autostart already configured in /etc/rc.local"; return 0; }
        if grep -q "^exit 0" /etc/rc.local 2>/dev/null; then
            awk -v line="$HOOK_LINE" '!done && /^exit 0/ { print line; done=1 } { print }' /etc/rc.local > /etc/rc.local.tmp \
                && mv /etc/rc.local.tmp /etc/rc.local
        else
            printf '%s\n' "$HOOK_LINE" >> /etc/rc.local
        fi
        chmod +x /etc/rc.local
        echo "uniproxy autostart configured in /etc/rc.local"
    elif command -v crontab >/dev/null 2>&1; then
        crontab -l 2>/dev/null | grep -q "uniproxy-autostart" && { echo "uniproxy autostart already configured in crontab"; return 0; }
        (crontab -l 2>/dev/null; echo "@reboot $HOOK_LINE") | crontab -
        echo "uniproxy autostart configured in crontab (@reboot)"
    else
        echo "no /etc/rc.local or crontab found; please run '$DIR/uniproxy.sh start' on boot" >&2
        return 1
    fi
}

default_uninstall() {
    if [ -f /etc/rc.local ] && grep -q "uniproxy-autostart" /etc/rc.local 2>/dev/null; then
        grep -v "uniproxy-autostart" /etc/rc.local > /etc/rc.local.tmp && mv /etc/rc.local.tmp /etc/rc.local
        chmod +x /etc/rc.local
    fi
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "uniproxy-autostart"; then
        crontab -l 2>/dev/null | grep -v "uniproxy-autostart" | crontab -
    fi
}

cleanup_legacy_zxproxy() {
    _legacy_dir=$(printf '%s' "$DIR" | sed 's/uniproxy/zxproxy/g')
    if [ -x "$_legacy_dir/zxproxy.sh" ]; then
        /bin/sh "$_legacy_dir/zxproxy.sh" stop >/dev/null 2>&1 || true
    fi

    for _pidfile in /var/run/zxproxy-wd.pid /var/zxproxy-wd.pid /tmp/zxproxy-wd.pid; do
        if [ -f "$_pidfile" ]; then
            _p=$(cat "$_pidfile" 2>/dev/null)
            [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
            rm -f "$_pidfile"
        fi
    done
    rm -f /var/run/zxproxy.stop /var/zxproxy.stop /tmp/zxproxy.stop

    if command -v pkill >/dev/null 2>&1; then
        pkill -x zxproxy 2>/dev/null || true
    elif command -v killall >/dev/null 2>&1; then
        killall zxproxy 2>/dev/null || true
    fi

    command -v nft >/dev/null 2>&1 && nft delete table inet zxproxy >/dev/null 2>&1 || true
    if command -v iptables >/dev/null 2>&1; then
        for bin in iptables ip6tables; do
            command -v "$bin" >/dev/null 2>&1 || continue
            if $bin -t nat -L ZXPROXY -n >/dev/null 2>&1 || $bin -L ZXPROXY_FWD -n >/dev/null 2>&1 || $bin -L ZXPROXY_IN -n >/dev/null 2>&1; then
                for iface_path in /sys/class/net/*; do
                    iface=${iface_path##*/}
                    [ "$iface" = "lo" ] && continue
                    while $bin -t nat -D PREROUTING -i "$iface" -j ZXPROXY 2>/dev/null; do :; done
                    while $bin -D FORWARD -i "$iface" -j ZXPROXY_FWD 2>/dev/null; do :; done
                    while $bin -D INPUT -i "$iface" -j ZXPROXY_IN 2>/dev/null; do :; done
                done
                $bin -t nat -F ZXPROXY 2>/dev/null; $bin -t nat -X ZXPROXY 2>/dev/null
                $bin -F ZXPROXY_FWD 2>/dev/null; $bin -X ZXPROXY_FWD 2>/dev/null
                $bin -F ZXPROXY_IN 2>/dev/null; $bin -X ZXPROXY_IN 2>/dev/null
            fi
            if $bin -t nat -L ZXPROXY_OUT -n >/dev/null 2>&1; then
                while $bin -t nat -D OUTPUT -j ZXPROXY_OUT 2>/dev/null; do :; done
                $bin -t nat -F ZXPROXY_OUT 2>/dev/null; $bin -t nat -X ZXPROXY_OUT 2>/dev/null
            fi
            if $bin -L ZXPROXY_OUT_FWD -n >/dev/null 2>&1; then
                while $bin -D OUTPUT -j ZXPROXY_OUT_FWD 2>/dev/null; do :; done
                $bin -F ZXPROXY_OUT_FWD 2>/dev/null; $bin -X ZXPROXY_OUT_FWD 2>/dev/null
            fi
        done
    fi

    if [ -f /etc/rc.local ] && grep -q "zxproxy-autostart" /etc/rc.local 2>/dev/null; then
        grep -v "zxproxy-autostart" /etc/rc.local > /etc/rc.local.tmp && mv /etc/rc.local.tmp /etc/rc.local
        chmod +x /etc/rc.local
    fi
    if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "zxproxy-autostart"; then
        crontab -l 2>/dev/null | grep -v "zxproxy-autostart" | crontab -
    fi
    if [ -n "${HOOK_FILE:-}" ] && [ -f "$HOOK_FILE" ] && grep -q "zxproxy-autostart" "$HOOK_FILE" 2>/dev/null; then
        grep -v "zxproxy-autostart" "$HOOK_FILE" > "${HOOK_FILE}.tmp" || true
        mv "${HOOK_FILE}.tmp" "$HOOK_FILE" && chmod +x "$HOOK_FILE" || rm -f "${HOOK_FILE}.tmp"
    fi

    if [ "$_legacy_dir" != "$DIR" ] && [ -d "$_legacy_dir" ]; then
        mkdir -p "$DIR"
        for _cfg in state.json sing-box-config.json; do
            if [ -f "$_legacy_dir/$_cfg" ]; then
                if [ ! -f "$DIR/$_cfg" ]; then
                    cp -p "$_legacy_dir/$_cfg" "$DIR/$_cfg"
                    echo "Migrated $_legacy_dir/$_cfg -> $DIR/$_cfg"
                else
                    cp -p "$_legacy_dir/$_cfg" "$DIR/${_cfg}.zxproxy.bak"
                    echo "Kept existing $DIR/$_cfg; backed up legacy file to $DIR/${_cfg}.zxproxy.bak"
                fi
            fi
        done
        rm -rf "$_legacy_dir"
    fi
}

prompt_legacy_zxproxy() {
    _legacy_dir=$(printf '%s' "$DIR" | sed 's/uniproxy/zxproxy/g')
    _found=""
    if [ "$_legacy_dir" != "$DIR" ] && [ -d "$_legacy_dir" ]; then
        _found="$_found $_legacy_dir"
    fi
    if (command -v pgrep >/dev/null 2>&1 && pgrep -x zxproxy >/dev/null 2>&1) \
        || [ -f /var/run/zxproxy-wd.pid ] || [ -f /var/zxproxy-wd.pid ] || [ -f /tmp/zxproxy-wd.pid ]; then
        _found="$_found [running process]"
    fi
    if ([ -f /etc/rc.local ] && grep -q "zxproxy-autostart" /etc/rc.local 2>/dev/null) \
        || (command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -q "zxproxy-autostart") \
        || ([ -n "${HOOK_FILE:-}" ] && [ -f "$HOOK_FILE" ] && grep -q "zxproxy-autostart" "$HOOK_FILE" 2>/dev/null); then
        _found="$_found [autostart hook]"
    fi

    [ -n "$_found" ] || return 0

    echo "WARNING: Legacy zxproxy installation detected:$_found"
    echo "Continuing will:"
    echo "  1. Migrate existing data (state.json, sing-box-config.json) to $DIR"
    echo "  2. Stop legacy zxproxy service, clean its firewall rules and autostart hooks"
    echo "  3. Remove legacy zxproxy binary, script, and directory"
    printf "Type 'yes' to confirm and continue: "
    read -r _reply || _reply=""
    if [ "$_reply" != "yes" ]; then
        echo "Aborted. Legacy zxproxy installation was not modified." >&2
        exit 1
    fi
    cleanup_legacy_zxproxy
    echo "Legacy zxproxy removed."
}

case "$ACTION" in
    _watchdog)
        watchdog_loop ;;
    install|upgrade)
        check_linux_env
        SRC_BIN=$(find_source_bin) || {
            echo "[error] uniproxy binary not found (build with 'cargo build --release --locked' or place uniproxy in the same directory)" >&2
            exit 1
        }
        prompt_legacy_zxproxy
        echo "Using binary: $SRC_BIN (target dir: $DIR)"
        mkdir -p "$DIR"
        [ "$ACTION" = "upgrade" ] && [ -x "$DIR/uniproxy.sh" ] && /bin/sh "$DIR/uniproxy.sh" stop || true
        cp "$SRC_BIN" "$DIR/uniproxy.new" && chmod +x "$DIR/uniproxy.new" && mv "$DIR/uniproxy.new" "$DIR/uniproxy"
        [ "$SELF" != "$DIR/uniproxy.sh" ] && cp "$SELF" "$DIR/uniproxy.sh" && chmod +x "$DIR/uniproxy.sh"
        if [ -n "$DEVICE_FILE" ] && [ "$DEVICE_FILE" != "$DIR/device.sh" ]; then
            cp "$DEVICE_FILE" "$DIR/device.sh"
        fi
        /bin/sh "$DIR/uniproxy.sh" start
        /bin/sh "$DIR/uniproxy.sh" status
        ;;
    start)
        [ -x "$BIN" ] || { echo "uniproxy binary not found or not executable: $BIN" >&2; exit 1; }
        is_wd_running && { echo "uniproxy already running (watchdog pid $(cat "$WD_PID"))"; exit 0; }
        rm -f "$STOP_FLAG"
        if command -v setsid >/dev/null 2>&1; then
            setsid /bin/sh "$DIR/uniproxy.sh" _watchdog >/dev/null 2>&1 </dev/null &
        else
            (/bin/sh "$DIR/uniproxy.sh" _watchdog >/dev/null 2>&1 </dev/null &)
        fi
        sleep 1
        echo "uniproxy started (self-healing enabled, zero disk log)"
        ;;
    stop)
        touch "$STOP_FLAG"
        [ -f "$WD_PID" ] && { P=$(cat "$WD_PID" 2>/dev/null); [ -n "$P" ] && kill "$P" 2>/dev/null; }
        kill_uniproxy_procs
        cleanup_tproxy
        rm -f "$WD_PID"
        echo "uniproxy stopped and firewall rules cleaned"
        ;;
    restart)
        /bin/sh "$SELF" stop; sleep 1; /bin/sh "$SELF" start ;;
    status)
        if is_wd_running; then echo "watchdog: running (pid $(cat "$WD_PID"))"; else echo "watchdog: stopped"; fi
        if command -v pgrep >/dev/null 2>&1; then
            PIDS=$(pgrep -x uniproxy 2>/dev/null || true)
            if [ -n "$PIDS" ]; then echo "uniproxy: running (pid $PIDS)"; else echo "uniproxy: stopped"; fi
        else
            ps | grep "uniproxy" | grep -v grep | grep -v "uniproxy.sh" || echo "uniproxy: stopped"
        fi
        if (command -v nft >/dev/null 2>&1 && nft list table inet uniproxy >/dev/null 2>&1) \
            || (command -v iptables >/dev/null 2>&1 && { iptables -t nat -L UNIPROXY_OUT -n >/dev/null 2>&1 || iptables -t nat -L UNIPROXY -n >/dev/null 2>&1; }); then
            echo "tproxy: ENABLED"
        else
            echo "tproxy: disabled"
        fi
        ;;
    autostart)
        if command -v device_autostart >/dev/null 2>&1; then device_autostart; else default_autostart; fi ;;
    reset-password)
        "$BIN" --reset-password --state "$STATE" || exit 1
        is_wd_running && /bin/sh "$SELF" restart
        echo "admin password has been reset to default: admin"
        ;;
    uninstall)
        /bin/sh "$SELF" stop
        if command -v device_uninstall >/dev/null 2>&1; then device_uninstall; else default_uninstall; fi
        rm -rf "$DIR" "$STOP_FLAG" "$WD_PID"
        echo "uniproxy completely uninstalled"
        ;;
    *)
        usage; exit 1 ;;
esac
