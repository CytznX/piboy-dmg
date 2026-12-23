#!/bin/bash
# Network monitors, launched from EmulationStation via runcommand.
#
# Nothing here runs unless its entry is open, and the two that serve web pages
# listen on this machine only.
export TERM=${TERM:-linux}
BACKTITLE="PiBoy DMG - Network Tools"
HERE=$(dirname "$(realpath "$0")")
. "$HERE/gui.sh"
DATA=$HOME/.local/share/net-tools
# runcommand stops its own copy just before it launches us.
JOY2KEY=/opt/retropie/admin/joy2key/joy2key
TMP=$(mktemp -d) || exit 1
STOP=:
cleanup() { $STOP; pointer blank; "$JOY2KEY" stop; "$BAR" show; rm -rf "$TMP"; }
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
mkdir -p "$DATA"
"$JOY2KEY" start 2>/dev/null

dlg()  { dialog --backtitle "$BACKTITLE" "$@"; }
# Draws on /dev/tty because runcommand sends stderr to its log.
pick() { dlg "$@" 3>&1 1>/dev/tty 2>&3; }

# Run as this user, plus only the rights needed to capture packets.
as_me() {       # group capabilities command...
    sudo -E setpriv --reuid "$(id -u)" --regid "$1" --init-groups \
        --inh-caps="$2" --ambient-caps="$2" env HOME="$HOME" "${@:3}"
}
capture() { as_me "$(id -g)" +net_raw,+net_admin "$@"; }

# The interface that carries our traffic.
iface() { ip route show default | awk '{ print $5; exit }'; }

failed() { dlg --title "$1 did not start" --textbox "$TMP/err" 16 70; }

wait_for() {    # url - up to 40 s, until the server answers properly
    local i
    for i in $(seq 40); do
        curl -sf -o /dev/null "$1" && return 0
        sleep 1
    done
    return 1
}
browse() {      # url
    chromium --user-data-dir="$DATA/browser" --kiosk --ozone-platform=wayland \
        --force-device-scale-factor=0.6 --no-first-run --password-store=basic \
        --disable-session-crashed-bubble "$1" >/dev/null 2>&1 &
    local pid=$!
    hold $pid
    kill $pid 2>/dev/null
    wait $pid 2>/dev/null
}

stop_etherape() { sudo pkill -x etherape; }
etherape() {
    STOP=stop_etherape
    # Without IPv6 housekeeping, whose constant multicast hides everything else.
    capture etherape -i "$(iface)" -m ip -f "not icmp6 and not ip6 proto 0" >"$TMP/err" 2>&1 &
    local pid=$! i
    for i in $(seq 20); do
        wlrctl toplevel fullscreen app_id:etherape 2>/dev/null && break
        sleep 0.5
    done
    hold $pid
    stop_etherape
    release
}

stop_sniffnet() { pkill -x sniffnet; }
sniffnet() {
    STOP=stop_sniffnet
    command sniffnet --adapter "$(iface)" >"$TMP/err" 2>&1 &
    local pid=$!
    sleep 2
    wlrctl toplevel fullscreen app_id:sniffnet 2>/dev/null
    hold $pid
    stop_sniffnet
    release
}

rustnet() {
    # B sends q, its quit key.
    "$JOY2KEY" start kcub1 kcuf1 kcuu1 kcud1 0x0a 0x71 0x20 0x09 kpp knp 2>/dev/null
    "$BAR" hide
    command rustnet -i "$(iface)" 2>"$TMP/err" || failed RustNet
    release
}

stop_ntopng() {
    sudo pkill -x ntopng
    for _ in $(seq 20); do pgrep -x ntopng >/dev/null || break; sleep 0.5; done
    [ -f "$DATA/redis.pid" ] && kill "$(cat "$DATA/redis.pid")" 2>/dev/null
}
ntopng() {
    STOP=stop_ntopng
    dlg --infobox "Starting ntopng..." 3 30
    mkdir -p "$DATA/ntopng"
    # Its own private store, so no system-wide database has to run.
    redis-server --port 0 --unixsocket "$DATA/redis.sock" --dir "$DATA" \
        --pidfile "$DATA/redis.pid" --daemonize yes >/dev/null
    capture ntopng -r "$DATA/redis.sock" -w 127.0.0.1:3000 -W 0 -l 1 -i "$(iface)" \
        -d "$DATA/ntopng" --community >"$TMP/err" 2>&1 &
    if wait_for http://127.0.0.1:3000/; then browse http://127.0.0.1:3000/; else failed ntopng; fi
    stop_ntopng
    release
}

# Kismet listens to every channel, so it needs the USB adapter to itself. The
# built-in Wi-Fi cannot do this, and keeps us online meanwhile.
stop_kismet() {
    sudo pkill -x kismet
    for _ in $(seq 20); do pgrep -x kismet >/dev/null || break; sleep 0.5; done
    [ -d "/sys/class/net/${ALFA}mon" ] && sudo iw dev "${ALFA}mon" del
    sudo ip link set "$ALFA" up
    sudo nmcli device set "$ALFA" managed yes      # it rejoins within half a minute
}
kismet() {
    local d pw
    ALFA=
    for d in /sys/class/net/wl*; do
        [ "$(basename "$(readlink -f "$d/device/driver")")" = brcmfmac ] || ALFA=$(basename "$d")
    done
    [ -n "$ALFA" ] || { dlg --msgbox "Kismet needs the USB Wi-Fi adapter plugged in." 6 52; return; }
    STOP=stop_kismet
    dlg --infobox "Starting Kismet...\n\nThe USB Wi-Fi leaves your network while this is open." 6 60
    # Make up a login once, and a page that hands it to the browser.
    if [ ! -f ~/.kismet/kismet_httpd.conf ]; then
        pw=$(head -c 18 /dev/urandom | base64 | tr -d '/+=')
        mkdir -p ~/.kismet/plugins/piboy/httpd
        printf '%s\n' name=piboy "description=Logs the PiBoy's browser in" author=piboy \
            version=1.0.0 > ~/.kismet/plugins/piboy/manifest.conf
        (umask 077
         printf 'httpd_username=piboy\nhttpd_password=%s\n' "$pw" > ~/.kismet/kismet_httpd.conf
         cat > ~/.kismet/plugins/piboy/httpd/login.html <<J
<script src="/js/js.storage.min.js"></script><script>
Storages.localStorage.set('kismet.base.login.username', 'piboy');
Storages.localStorage.set('kismet.base.login.password', '$pw');
location = '/';
</script>
J
        )
    fi
    as_me kismet +net_raw,+net_admin kismet --no-ncurses-wrapper --no-ncurses -n \
        -c "$ALFA" >"$TMP/err" 2>&1 &
    if wait_for http://127.0.0.1:2501/; then browse http://127.0.0.1:2501/plugin/piboy/login.html; else failed Kismet; fi
    stop_kismet
    release
}

while true; do
    CHOICE=$(pick --title "Network Tools" --cancel-label Exit \
        --menu "\nIn the tools: stick moves, A clicks, B quits\n" 15 62 5 \
        etherape "EtherApe - who is talking to whom" \
        sniffnet "Sniffnet - traffic charts" \
        rustnet  "RustNet - connections by program" \
        ntopng   "ntopng - detailed analysis" \
        kismet   "Kismet - nearby Wi-Fi") || break
    "$CHOICE"
done
clear
