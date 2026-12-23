#!/usr/bin/env bash
# Install the instrument-server control panel and its units.
#
# Twenty files go to ten different places and nothing else states where; without
# this, reproducing the setup means reverse-engineering paths out of menu.sh and
# a flattened config filename. Mirrors config/udev/install.sh.
set -euo pipefail
cd "$(dirname "$0")"

USER_NAME=${PI_USER:-cytzenx}
HOME_DIR=$(getent passwd "$USER_NAME" | cut -d: -f6)
[ -n "$HOME_DIR" ] || { echo "no such user: $USER_NAME" >&2; exit 1; }

say()  { printf '  %s\n' "$*"; }
warn() { printf '  !! %s\n' "$*" >&2; }

# Every shipped file names cytzenx, so a different PI_USER has to be substituted
# through ALL of them. Doing it only in the sudoers file - as an earlier version
# did - produced an install that reported success while the ES port pointed at
# /home/cytzenx/instruments/menu.sh and the services ran as a user whose data
# directory was never created.
sub() { sed "s|cytzenx|$USER_NAME|g; s|/home/$USER_NAME|$HOME_DIR|g" "$1"; }

say "installing for $USER_NAME ($HOME_DIR)"
[ "$USER_NAME" = cytzenx ] || say "substituting cytzenx -> $USER_NAME throughout"

# ---- directories first: every later step assumes these exist ----------------
install -d -o "$USER_NAME" -g "$USER_NAME" \
        "$HOME_DIR/instruments" "$HOME_DIR/instruments/data" \
        "$HOME_DIR/RetroPie/roms/ports/Tools"

install -m 755 -o "$USER_NAME" -g "$USER_NAME" menu.sh "$HOME_DIR/instruments/menu.sh"
install -m 755 -o "$USER_NAME" -g "$USER_NAME" radio.sh "$HOME_DIR/instruments/radio.sh"
say "menus      -> $HOME_DIR/instruments/{menu,radio}.sh"

install -m 755 -o "$USER_NAME" -g "$USER_NAME" claude-pad.sh "$HOME_DIR/instruments/claude-pad.sh"
say "claude     -> $HOME_DIR/instruments/claude-pad.sh"
command -v tmux >/dev/null || warn "Claude needs: sudo apt install tmux"
[ -x "$HOME_DIR/.local/bin/claude" ] || warn "Claude needs Claude Code in ~/.local/bin"

# readsb decodes for the plane tracker. Mask its service BEFORE installing it, or
# it would start at boot and hunt for an RTL-SDR.
install -m 755 -o "$USER_NAME" -g "$USER_NAME" planes "$HOME_DIR/instruments/planes"
say "planes     -> $HOME_DIR/instruments/planes"
command -v readsb >/dev/null ||
    warn "planes needs: sudo systemctl mask readsb; sudo apt install readsb"

# Network Tools. sniffnet, rustnet, kismet and ntopng come from their own sites.
install -m 755 -o "$USER_NAME" -g "$USER_NAME" net.sh gui.sh padmouse.py "$HOME_DIR/instruments/"
say "network    -> $HOME_DIR/instruments/{net.sh,gui.sh,padmouse.py}"
for c in etherape sniffnet rustnet ntopng redis-server kismet chromium wlrctl; do
    command -v "$c" >/dev/null || warn "Network Tools needs: $c"
done
python3 -c 'import evdev' 2>/dev/null || warn "Network Tools needs: sudo apt install python3-evdev"
if command -v rustnet >/dev/null; then sudo setcap cap_net_raw=ep "$(command -v rustnet)"; fi
# Kismet's web page is for this machine only, and the menu starts what it needs.
if [ -d /etc/kismet ] && [ ! -e /etc/kismet/kismet_site.conf ]; then
    printf '# Only this machine may open the web page.\nhttpd_bind_address=127.0.0.1\n' |
        sudo tee /etc/kismet/kismet_site.conf >/dev/null
fi

# The rest of Radio Tools. SDR++ comes from its own site; the two aircraft
# message decoders have to be built (github.com/f00b4r0/acarsdec v4.7 and
# szpajder/dumpvdl2 v2.7.0, both with szpajder/libacars and SoapySDR).
for c in sdrpp inspectrum "$HOME_DIR/instruments/acarsdec" "$HOME_DIR/instruments/dumpvdl2"; do
    command -v "$c" >/dev/null || warn "Radio Tools needs: $c"
done

# FM, weather and aircraft receiver behind Radio Tools. Optional: the rest works without.
if gcc -O3 -ffast-math -o "$HOME_DIR/instruments/tuner" tuner.c \
       -lhackrf -lasound -lm -lpthread; then
    say "tuner      -> $HOME_DIR/instruments/tuner"
else
    warn "tuner did not build; needs: sudo apt install gcc libhackrf-dev libasound2-dev"
fi

tmpd=$(mktemp -d); trap 'rm -rf "$tmpd"' EXIT
for u in piboy-smartscope.service piboy-rtl433.service; do sub "$u" > "$tmpd/$u"; done
sudo install -m 644 "$tmpd/piboy-smartscope.service" "$tmpd/piboy-rtl433.service" /etc/systemd/system/
say "units      -> /etc/systemd/system/"

sudo install -m 644 99-labnation-smartscope.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules
# Reloading rules does not re-apply them to a device already plugged in, so a
# scope attached right now would keep root:root ownership and the non-root
# service could not claim it - which looks like a broken server.
sudo udevadm trigger --subsystem-match=usb --attr-match=idVendor=04d8 2>/dev/null || true
say "udev rule  -> /etc/udev/rules.d/  (reloaded and re-triggered)"

# ---- sudoers: validate before installing, and never abort the run ----------
# A malformed sudoers file can lock the account out of sudo entirely. The
# reporting pipeline needs `|| true`: under `set -euo pipefail` a failing
# visudo in the error path killed the script, so the branch that existed to
# degrade gracefully instead left the machine half-configured.
sudoers_ok=1
sub 010-instruments-sudoers > "$tmpd/sudoers"
if sudo visudo -cf "$tmpd/sudoers" >/dev/null 2>&1; then
    sudo install -m 440 "$tmpd/sudoers" /etc/sudoers.d/010-instruments
    say "sudoers    -> /etc/sudoers.d/010-instruments  (validated)"
else
    sudoers_ok=0
    warn "sudoers REFUSED: visudo rejected the generated file. Nothing was written"
    warn "to /etc/sudoers.d, so sudo is untouched. The menu will not be able to"
    warn "start or stop services until this is resolved:"
    { sudo visudo -cf "$tmpd/sudoers" 2>&1 || true; } | sed 's/^/       /'
fi

sudo install -d /opt/retropie/configs/ports/instruments
sub ports-instruments-emulators.cfg > "$tmpd/emulators.cfg"
sudo install -m 644 -o "$USER_NAME" -g "$USER_NAME" \
     "$tmpd/emulators.cfg" /opt/retropie/configs/ports/instruments/emulators.cfg
sudo install -d /opt/retropie/configs/ports/radio
sub ports-radio-emulators.cfg > "$tmpd/radio.cfg"
sudo install -m 644 -o "$USER_NAME" -g "$USER_NAME" \
     "$tmpd/radio.cfg" /opt/retropie/configs/ports/radio/emulators.cfg
sudo install -d /opt/retropie/configs/ports/claude
sub ports-claude-emulators.cfg > "$tmpd/claude.cfg"
sudo install -m 644 -o "$USER_NAME" -g "$USER_NAME" \
     "$tmpd/claude.cfg" /opt/retropie/configs/ports/claude/emulators.cfg
sudo install -d /opt/retropie/configs/ports/nettools
sub ports-nettools-emulators.cfg > "$tmpd/nettools.cfg"
sudo install -m 644 -o "$USER_NAME" -g "$USER_NAME" \
     "$tmpd/nettools.cfg" /opt/retropie/configs/ports/nettools/emulators.cfg
say "runcommand -> /opt/retropie/configs/ports/{instruments,radio,claude,nettools}/emulators.cfg"

install -m 755 -o "$USER_NAME" -g "$USER_NAME" \
     "Instrument Servers.sh" "$HOME_DIR/RetroPie/roms/ports/Tools/Instrument Servers.sh"
install -m 755 -o "$USER_NAME" -g "$USER_NAME" \
     "Radio Tools.sh" "$HOME_DIR/RetroPie/roms/ports/Tools/Radio Tools.sh"
install -m 755 -o "$USER_NAME" -g "$USER_NAME" \
     "Claude.sh" "$HOME_DIR/RetroPie/roms/ports/Tools/Claude.sh"
install -m 755 -o "$USER_NAME" -g "$USER_NAME" \
     "Network Tools.sh" "$HOME_DIR/RetroPie/roms/ports/Tools/Network Tools.sh"
say "ES ports   -> $HOME_DIR/RetroPie/roms/ports/Tools/{Instrument Servers,Radio Tools,Claude,Network Tools}.sh"

# plugdev so the non-root scope server can claim the device; systemd-journal so
# the menu's Logs screen shows unit output instead of "-- No entries --".
for g in plugdev systemd-journal; do
    id -nG "$USER_NAME" | grep -qw "$g" || {
        sudo usermod -aG "$g" "$USER_NAME"
        say "added $USER_NAME to $g (takes effect on next login)"
    }
done

# An earlier unit documented this file as the way to pin an SDR. The current one
# does not read it, so anyone who followed that advice would silently lose the
# setting rather than be told.
if [ -e /etc/default/piboy-rtl433 ]; then
    warn "/etc/default/piboy-rtl433 exists but is no longer read."
    warn "To pin a device now:  sudo systemctl edit piboy-rtl433"
fi

sudo systemctl daemon-reload
say "done - units installed but NOT enabled; start them from"
say "EmulationStation: Ports -> Tools -> Instrument Servers"
[ "$sudoers_ok" = 1 ] || exit 1
