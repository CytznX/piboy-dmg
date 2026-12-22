#!/bin/bash
# Instrument server control panel, launched from EmulationStation via runcommand.
export TERM=linux
BACKTITLE="PiBoy DMG - Instrument Servers"
DATA=$HOME/instruments/data
TMP=/tmp/inst.out                       # one screen is shown at a time

# Turns gamepad presses into keys. runcommand stops its own copy just before it
# launches us, so without this the menu ignores every button.
JOY2KEY=/opt/retropie/admin/joy2key/joy2key
trap '"$JOY2KEY" stop' EXIT
trap 'exit 1' INT TERM HUP
"$JOY2KEY" start 2>/dev/null

# Every instrument is described once, here. Adding a fourth means adding a row,
# not renumbering a menu and a case arm in lockstep. Discovery by unit-name
# convention would not work: soapyremote-server ships from the distro package
# and matches no naming scheme this repo controls.
UNITS=(
    "soapyremote-server.service|SDR streaming server (SoapyRemote)"
    "piboy-smartscope.service|Scope server (SmartScope)"
    "piboy-rtl433.service|Decoder logger (rtl_433 -> JSON)"
)

# Menus below draw on /dev/tty, not the usual 1>&2 swap: runcommand sends stderr
# to its log, which would leave the menu running but invisible.
dlg() { dialog --backtitle "$BACKTITLE" "$@"; }

# One systemctl call for every unit rather than two per unit. LoadState
# distinguishes "not installed" from "installed but stopped", which the marker
# below actually renders - on a fresh machine the units may genuinely be absent,
# and showing that as an ordinary stopped service sends you debugging the wrong
# thing.
declare -A LOAD ACTIVE
read_states() {
    local u n l a
    for u in "${UNITS[@]}"; do
        n=${u%%|*}
        # One call per unit, two lines read by position within that call. Asking
        # for several units at once returns them separated by a blank line, so a
        # flat index over the whole output silently shears the values across
        # unit boundaries - it reported one unit's ActiveState as another's
        # LoadState, and only looked right because the absent case happened to
        # fall through to the same marker.
        { read -r l; read -r a; } < <(systemctl show -p LoadState -p ActiveState --value "$n" 2>/dev/null)
        LOAD[$n]=$l; ACTIVE[$n]=$a
    done
}
marker() {
    case "${LOAD[$1]:-}" in
        not-found|"") printf '[ -- ]' ;;                      # unit file missing
        *) [ "${ACTIVE[$1]:-}" = active ] && printf '[ ON ]' || printf '[    ]' ;;
    esac
}

# Real IPv4 only. `grep '^[0-9]'` was meant to drop IPv6 but global v6 is
# 2000::/3, so 2001:db8::1 survived it while fd00:: and fe80:: were dropped -
# and a bare v6 address pasted into gqrx's driver=remote,remote=... will not
# parse. Matching four dotted quads is unambiguous.
addrs() { hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }

show_file() { dlg --title "$1" --textbox "$TMP" 22 74; }

info_screen() {
    local ip; ip=$(addrs | head -1)
    dlg --title "Connecting a client" --msgbox "\
This device: $(hostname)   $(addrs | tr '\n' ' ')

SDR streaming (SoapyRemote)
  Listens on tcp 55132, announced over mDNS as _soapy._tcp.
  Anything speaking SoapySDR uses it directly:

    SoapySDRUtil --find=\"driver=remote\"
    gqrx / SDR++ / GNU Radio: pick the Remote or Soapy source
    and enter    $ip    (or $(hostname).local)

Decoder logging (rtl_433)
  Newline-delimited JSON at
    $DATA/rtl433.jsonl
  Collect it from a client with:
    ssh $(whoami)@$ip tail -f $DATA/rtl433.jsonl

Scope server (SmartScope)
  LabNation's own server, announced as _sss._tcp. Start it here,
  then plug the scope in - it waits for the device. Their app
  finds it by itself; if not, point it at    $ip

  Scope missing? Check Attached hardware for usb 04d8:0052
  (or 04d8:f4b5 while it loads firmware). Ids come from
  99-labnation-smartscope.rules, which is authoritative.
" 24 74
}

logs_menu() {
    local items=() u n l
    for u in "${UNITS[@]}"; do n=${u%%|*}; l=${u##*|}; items+=("$n" "$l"); done
    local pick
    pick=$(dlg --title "Logs" --cancel-label "Back" --menu "" 14 66 6 "${items[@]}" 3>&1 1>/dev/tty 2>&3) || return
    journalctl -u "$pick" -n 200 --no-pager > "$TMP" 2>&1
    show_file "$pick (last 200 lines)"
}

data_screen() {
    if [ -s "$DATA/rtl433.jsonl" ]; then
        # Size, not a line count: this file grows without bound while the logger
        # runs, and counting lines means reading all of it off the SD card just
        # to title a window.
        local sz; sz=$(du -h "$DATA/rtl433.jsonl" | cut -f1)
        tail -200 "$DATA/rtl433.jsonl" > "$TMP"
        show_file "rtl433.jsonl - $sz, last 200 records"
    else
        dlg --msgbox "No decoder data yet.\n\nStart the rtl_433 logger and leave it running with a receiver attached." 10 60
    fi
}

hw_screen() {
    dlg --infobox "Scanning hardware..." 3 40      # the Soapy probe takes seconds
    # Every probe is bounded. SoapySDRUtil loads every installed module and
    # hackrf_info blocks when another process holds the radio - and the infobox
    # has already returned, so a wedged probe leaves the handheld showing
    # "Scanning hardware..." with no dialog and no way to cancel from a gamepad.
    { echo "== USB =="; timeout 10 lsusb
      echo; echo "== SoapySDR sees =="; timeout 15 SoapySDRUtil --find 2>&1 | sed -n '1,25p;25q'
      echo; echo "== HackRF =="; timeout 10 hackrf_info 2>&1 | head -12
      echo; echo "== SmartScope =="
      timeout 10 lsusb -d 04d8: 2>/dev/null || echo "no LabNation device (04d8:0052 / 04d8:f4b5)"
    } > "$TMP" 2>&1
    show_file "Attached hardware"
}

toggle() {
    local unit=$1 name=$2
    if [ "${LOAD[$unit]:-}" = not-found ]; then
        dlg --msgbox "$name is not installed on this system.\n\nRun instruments/install.sh from the repo." 9 60
        return
    fi
    # -n on every sudo. Without it, a missing or mismatched sudoers rule makes
    # sudo prompt for a password on the tty AFTER dialog has torn down the
    # screen - on a device with no keyboard that is a power cycle. With -n it
    # fails immediately and the failure can be shown in a dialog.
    if systemctl is-active --quiet "$unit"; then
        if ! sudo -n systemctl stop "$unit" > "$TMP" 2>&1; then
            show_file "$name could not be stopped"; return
        fi
        sleep 1
        if systemctl is-active --quiet "$unit"; then
            # Reporting "stopped" while the marker still reads [ ON ] on the next
            # repaint is worse than reporting nothing.
            { echo "still running after stop"; journalctl -u "$unit" -n 15 --no-pager; } >> "$TMP" 2>&1
            show_file "$name did not stop"
        else
            dlg --msgbox "$name stopped." 7 44
        fi
        return
    fi
    # A unit that failed earlier stays failed and drags that into this attempt's
    # status; clear it so each start is judged on its own outcome.
    sudo -n systemctl reset-failed "$unit" 2>/dev/null
    if ! sudo -n systemctl start "$unit" > "$TMP" 2>&1; then
        show_file "$name could not be started"; return
    fi
    # Type=simple units are active the moment the fork succeeds, so a doomed
    # process still reports success here. The pause is what lets it fail.
    sleep 1
    if systemctl is-active --quiet "$unit"; then
        dlg --msgbox "$name started." 7 44
    else
        # Append rather than overwrite: systemctl's own stderr is often the only
        # place a permission problem is explained, and the journal alone would
        # not mention it.
        { echo "--- journal ---"; journalctl -u "$unit" -n 15 --no-pager; } >> "$TMP" 2>&1
        show_file "$name did not start"
    fi
}

while true; do
    read_states
    items=(); i=1
    for u in "${UNITS[@]}"; do
        items+=("$i" "$(marker "${u%%|*}") ${u##*|}"); i=$((i+1))
    done
    items+=(h "Attached hardware" c "How to connect a client" d "Collected data" l "Logs")
    CHOICE=$(dlg --title "Instrument Servers" --cancel-label "Exit" \
        --menu "\nD-pad to move, A to select, B to go back\n" 18 68 8 "${items[@]}" 3>&1 1>/dev/tty 2>&3) || break
    case "$CHOICE" in
        [0-9]*) sel=${UNITS[$((CHOICE-1))]}; toggle "${sel%%|*}" "${sel##*|}" ;;
        h) hw_screen ;;
        c) info_screen ;;
        d) data_screen ;;
        l) logs_menu ;;
        # Without this an unmatched tag silently repaints the menu, and an
        # operator with no keyboard cannot tell that from a toggle that did
        # nothing.
        *) dlg --msgbox "Unhandled menu tag: $CHOICE\n\nThis is a bug in menu.sh." 8 50 ;;
    esac
done
clear
