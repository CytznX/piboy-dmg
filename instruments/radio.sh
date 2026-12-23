#!/bin/bash
# HackRF receive tools, launched from EmulationStation via runcommand.
#
# RECEIVE ONLY, deliberately: nothing here calls hackrf_transfer -t, and the
# antenna amp and bias tee stay off.
export TERM=${TERM:-linux}
BACKTITLE="PiBoy DMG - Radio Tools (receive only)"
CAP=$HOME/radio/captures
HERE=$(dirname "$(realpath "$0")")
. "$HERE/gui.sh"
RATE=2000000                            # lowest rate the HackRF is specified for
LNA=32 VGA=24
TMP=$(mktemp -d) || exit 1
RXPID=
# Turns gamepad presses into keys. runcommand stops its own copy just before it
# launches us, so without this the menu ignores every button.
JOY2KEY=/opt/retropie/admin/joy2key/joy2key
cleanup() {
    [ -n "$RXPID" ] && kill "$RXPID" 2>/dev/null
    pointer blank
    "$BAR" show
    "$JOY2KEY" stop
    rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
mkdir -p "$CAP"
"$JOY2KEY" start 2>/dev/null

dlg()  { dialog --backtitle "$BACKTITLE" "$@"; }
# Prints the chosen tag. Draws on /dev/tty, not the usual 1>&2 swap: runcommand
# sends stderr to its log, which would leave the menu running but invisible.
pick() { dlg "$@" 3>&1 1>/dev/tty 2>&3; }

# Only one program can hold the HackRF. Say which one has it rather than let
# each tool fail with its own USB error.
radio_ready() {
    local u
    for u in piboy-rtl433 soapyremote-server; do
        if systemctl is-active --quiet "$u"; then
            dlg --msgbox "$u is running and may be using the HackRF.\n\nStop it in Ports -> Tools -> Instrument Servers first." 9 60
            return 1
        fi
    done
    timeout 10 hackrf_info > "$TMP/info" 2>&1 && return 0
    dlg --title "HackRF not available" --textbox "$TMP/info" 12 66
    return 1
}

pick_freq() {   # -> MHz
    pick --title "$1" --cancel-label Back --menu "" 14 60 6 \
        315    "Car remotes, tire sensors, garage (US)" \
        345    "Home security sensors (US)" \
        390    "Garage door remotes (US)" \
        433.92 "Weather sensors, remotes" \
        868.3  "Sensors, smart home (EU)" \
        915    "Sensors, meters (US)"
}

# rtl_433 colours its output even into a pipe; dialog would show the raw codes.
plain() { sed -u 's/\x1b\[[0-9;]*m//g'; }

# Strongest signals in LO..HI MHz, one per line: "MHz dB-above-floor".
# Peak-hold for ten seconds, because remotes and sensors transmit in bursts.
# Bounded by time, not sweep count: a sweep takes milliseconds.
# hackrf_sweep widens the range to 20 MHz steps, hence the filter.
find_peaks() {
    timeout 10 hackrf_sweep -f "$1:$2" -w 100000 -a 0 -l $LNA -g $VGA 2>"$TMP/err" |
    awk -F', *' -v lo="$1" -v hi="$2" '
        { for (i = 7; i <= NF; i++) {
              f = sprintf("%.1f", ($3 + (i - 6.5) * $5) / 1e6)
              if (f+0 >= lo+0 && f+0 <= hi+0 && (!(f in m) || $i+0 > m[f])) m[f] = $i+0 } }
        END { for (f in m) print m[f], f }' | sort -rn > "$TMP/bins"
    awk '{ db[NR] = $1; f[NR] = $2 }
         END { floor = db[int((NR + 1) / 2)]
               for (i = 1; i <= NR && n < 10; i++) {
                   if (db[i] - floor < 8) break
                   near = 0
                   for (j = 1; j <= n; j++) { d = f[i] - p[j]; if (d < 0) d = -d; if (d < 0.5) near = 1 }
                   if (!near) { p[++n] = f[i]; printf "%s %.0f\n", f[i], db[i] - floor } } }' "$TMP/bins"
}

scan() {
    local band lo hi f db note items
    band=$(pick --title "Scan for signals" --cancel-label Back --menu "" 14 60 6 \
        300:350   "Remotes, tire sensors (US)" \
        420:450   "433 MHz remotes and sensors" \
        860:930   "868 / 915 MHz sensors" \
        88:108    "FM broadcast" \
        118:137   "Aircraft voice" \
        2400:2480 "Wi-Fi, Bluetooth") || return
    radio_ready || return
    lo=${band%:*} hi=${band#*:}
    f=again
    while true; do
        if [ "$f" = again ]; then
            dlg --infobox "Scanning $lo-$hi MHz for 10 seconds...\n\nPress your remote now." 5 50
            find_peaks "$lo" "$hi" > "$TMP/peaks"
            if [ ! -s "$TMP/bins" ]; then
                dlg --title "Scan failed" --textbox "$TMP/err" 14 66; return
            fi
            items=()
            while read -r f db; do
                # The HackRF's own clock leaks in at exact multiples of 10 MHz.
                case $f in *0.0) note="  (likely HackRF clock)" ;; *) note= ;; esac
                items+=("$f" "MHz  +$db dB$note")
            done < "$TMP/peaks"
        fi
        f=$(pick --title "Signals in $lo-$hi MHz" --cancel-label Back \
            --menu "Strongest first. Select one to record it." 19 60 11 \
            again "Scan again" "${items[@]}") || return
        [ "$f" = again ] || record "$f"
    done
}

decode_live() {
    local f out
    f=$(pick_freq "Decode live") || return
    radio_ready || return
    out="$CAP/decoded_$(date +%Y%m%d-%H%M%S)_${f}M.jsonl"
    echo "Listening on $f MHz. Decoded devices appear below." > "$TMP/live"
    # The timeout is a backstop for a menu left open; A or B stops it sooner.
    timeout 3600 rtl_433 -d driver=hackrf -f "${f}M" -s $RATE \
        -g "LNA=$LNA,VGA=$VGA,AMP=0" -M time:iso -M level -F kv -F "json:$out" \
        > >(plain >> "$TMP/live") 2>&1 &
    RXPID=$!
    dlg --title "$f MHz - A to stop" --exit-label Stop --tailbox "$TMP/live" 22 74
    kill "$RXPID" 2>/dev/null; wait "$RXPID" 2>/dev/null; RXPID=
    if [ -s "$out" ]; then
        dlg --msgbox "Saved $(wc -l < "$out") decoded messages." 6 50
    else
        rm -f "$out"
    fi
}

record() {      # [MHz]
    local f=${1:-} secs hz out want
    [ -n "$f" ] || f=$(pick_freq "Record raw signal") || return
    secs=$(pick --title "Record $f MHz" --cancel-label Back --menu "How long?" 11 50 3 \
        5 "seconds  (20 MB)" 10 "seconds  (40 MB)" 30 "seconds  (120 MB)") || return
    radio_ready || return
    hz=$(awk -v f="$f" 'BEGIN { printf "%.0f", f * 1e6 }')
    # rtl_433 reads frequency, sample rate and format back out of this name.
    out="$CAP/raw_$(date +%Y%m%d-%H%M%S)_${f}M_$((RATE / 1000))k.cs8"
    dlg --infobox "Recording $f MHz for $secs seconds...\n\nPress your remote now." 5 50
    timeout $((secs + 10)) hackrf_transfer -r "$out" -f "$hz" -s $RATE -a 0 \
        -l $LNA -g $VGA -n $((RATE * secs)) > "$TMP/err" 2>&1
    want=$((RATE * secs * 2))
    if [ "$(stat -c %s "$out" 2>/dev/null || echo 0)" -ge "$want" ]; then
        dlg --msgbox "Saved $(basename "$out")\n\nFind it under Saved captures." 8 64
    else
        rm -f "$out"
        dlg --title "Recording failed" --textbox "$TMP/err" 16 70
    fi
}

captures() {
    local items file act path
    while true; do
        items=()
        while read -r file; do
            items+=("$file" "$(du -h "$CAP/$file" | cut -f1)")
        done < <(ls -t "$CAP")
        [ ${#items[@]} -gt 0 ] || { dlg --msgbox "No captures yet." 6 40; return; }
        file=$(pick --title "Saved captures" --cancel-label Back --menu "" 20 72 13 "${items[@]}") || return
        path=$CAP/$file
        case "$file" in
            *.cs8) act=$(pick --title "$file" --cancel-label Back --menu "" 12 64 4 \
                       decode "Identify known devices" \
                       pulses "Analyze pulse timing" \
                       inspect "Look closely (Inspectrum)" \
                       delete "Delete") || continue ;;
            *)     act=$(pick --title "$file" --cancel-label Back --menu "" 10 64 2 \
                       view "View messages" delete "Delete") || continue ;;
        esac
        case "$act" in
            decode|pulses)
                dlg --infobox "Working..." 3 20
                if [ "$act" = decode ]; then
                    timeout 120 rtl_433 -r "$path" -M level -F kv
                else
                    timeout 120 rtl_433 -r "$path" -A
                fi 2>&1 | plain > "$TMP/out"
                dlg --title "$file" --textbox "$TMP/out" 22 74 ;;
            inspect) QT_QPA_PLATFORM=wayland window inspectrum inspectrum -r $RATE "$path" ;;
            view)   dlg --title "$file" --textbox "$path" 22 74 ;;
            delete) dlg --defaultno --yesno "Delete $file?" 7 64 && rm -f "$path" ;;
        esac
    done
}

# Mouse programs: stick moves, A clicks, B quits.
window() {      # app-id command...
    dlg --infobox "Opening..." 3 20
    "${@:2}" >"$TMP/err" 2>&1 &
    RXPID=$!
    local i
    for i in $(seq 40); do              # Inspectrum can take ten seconds
        wlrctl toplevel fullscreen "app_id:$1" 2>/dev/null && break
        kill -0 "$RXPID" 2>/dev/null || break
        sleep 0.5
    done
    hold "$RXPID"
    kill "$RXPID" 2>/dev/null; wait "$RXPID" 2>/dev/null; RXPID=
    release
}

waterfall() {
    radio_ready || return
    # First run: choose the HackRF, and settings that suit a small screen.
    if [ ! -f ~/.config/sdrpp/hackrf_config.json ]; then
        mkdir -p ~/.config/sdrpp
        python3 - "$(sed -n 's/^Serial number: //p' "$TMP/info" | head -1)" <<'P'
import json, os, sys
def save(name, value):
    with open(os.path.expanduser(f"~/.config/sdrpp/{name}.json"), "w") as f:
        json.dump(value, f, indent=4)
save("hackrf_config", {"device": sys.argv[1], "devices": {sys.argv[1]: {
    "sampleRate": 4000000, "lnaGain": 16, "vgaGain": 16, "amp": False, "biasT": False}}})
save("config", {"source": "HackRF", "frequency": 91500000.0, "showMenu": False,
                "fftSize": 8192, "fftRate": 15, "min": -90.0, "max": 0.0})
save("radio_config", {"Radio": {"selectedDemodId": 1, "WFM": {"deempMode": "75us"}}})
P
    fi
    window sdrpp sdrpp --autostart
}

# Text messages between aircraft and airlines: ACARS on 130-131 MHz, and its
# faster replacement VDL2 on 136 MHz. US channels.
messages() {
    local kind
    kind=$(pick --title "Aircraft messages" --cancel-label Back --menu "" 10 60 2 \
        acars "ACARS, 130-131 MHz" \
        vdl2  "VDL2, 136 MHz (newer, busier)") || return
    radio_ready || return
    echo "Listening. Messages appear below as aircraft send them." > "$TMP/live"
    if [ "$kind" = acars ]; then
        # 50 is shared out as LNA 32, VGA 16. Any higher turns the amp on.
        exec "$HERE/acarsdec" --soapysdr driver=hackrf -g 50 --output full:file \
            130.025 130.425 130.450 131.125 131.475 131.525 131.550 131.725 131.825 131.850
    else
        exec "$HERE/dumpvdl2" --soapysdr driver=hackrf --soapy-gain LNA=$LNA,VGA=$VGA,AMP=0 \
            --oversample 20 --output decoded:text:file:path=- \
            136650000 136700000 136725000 136775000 136800000 136875000 136925000 136975000
    fi > >(plain >> "$TMP/live") 2>"$TMP/err" &
    RXPID=$!
    sleep 3
    if kill -0 "$RXPID" 2>/dev/null; then
        dlg --title "Aircraft messages - A to stop" --exit-label Stop --tailbox "$TMP/live" 22 78
    else
        dlg --title "Decoder stopped" --textbox "$TMP/err" 16 70
    fi
    kill "$RXPID" 2>/dev/null; wait "$RXPID" 2>/dev/null; RXPID=
}

listen() {      # program [arg] - draws its own screen and takes the same keys
    radio_ready || return
    "$HOME/instruments/$1" "${@:2}" 2>"$TMP/err" ||
        dlg --title "Radio stopped" --textbox "$TMP/err" 10 60
}

while true; do
    CHOICE=$(pick --title "Radio Tools" --cancel-label Exit \
        --menu "\nD-pad to move, A to select, B to go back\n" 20 62 10 \
        fm     "FM radio" \
        wx     "NOAA weather radio" \
        air    "Aircraft radio" \
        planes "Plane tracker" \
        text   "Aircraft messages" \
        view   "Live view of the airwaves (SDR++)" \
        scan   "Scan for signals" \
        decode "Decode sensors and remotes live" \
        record "Record a raw signal" \
        saved  "Saved captures") || break
    case "$CHOICE" in
        fm|air|wx) listen tuner "$CHOICE" ;;
        planes) listen planes ;;
        text) messages ;;
        view) waterfall ;;
        scan) scan ;;
        decode) decode_live ;;
        record) record ;;
        saved) captures ;;
    esac
done
clear
