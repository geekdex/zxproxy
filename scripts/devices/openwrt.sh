# Device profile: openwrt (Generic OpenWrt devices)
DIR="/etc/uniproxy"
INIT_SCRIPT="/etc/init.d/uniproxy"
WD_PID="/var/run/uniproxy-wd.pid"
STOP_FLAG="/var/run/uniproxy.stop"

device_autostart() {
    if [ -d /etc/init.d ] && [ -f /etc/rc.common ]; then
        cat > "$INIT_SCRIPT" <<EOF
#!/bin/sh /etc/rc.common

START=99
STOP=10

start() {
    $DIR/uniproxy.sh start
}

stop() {
    $DIR/uniproxy.sh stop
}

restart() {
    $DIR/uniproxy.sh restart
}
EOF
        chmod +x "$INIT_SCRIPT"
        "$INIT_SCRIPT" enable
        echo "uniproxy autostart configured via $INIT_SCRIPT"
    else
        default_autostart
    fi
}

device_uninstall() {
    if [ -x "$INIT_SCRIPT" ]; then
        "$INIT_SCRIPT" disable >/dev/null 2>&1 || true
        rm -f "$INIT_SCRIPT"
    fi
    default_uninstall
}
