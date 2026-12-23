# Sourced by net.sh and radio.sh: run a mouse-driven program with the gamepad.
# Expects HERE, TMP and JOY2KEY; STOP is the caller's hook for its own cleanup.
BAR=/opt/retropie/configs/all/wayland/statusbar.sh

# The desktop hides its pointer with a blank theme (see autostart-wayland.sh).
# labwc rereads this file, and the theme named in it, when told to reconfigure.
pointer() {     # Adwaita|blank
    mkdir -p ~/.config/labwc
    echo "XCURSOR_THEME=$1" > ~/.config/labwc/environment
    pkill -HUP -x labwc
}

# Keep a graphical program up until B is pressed or it closes by itself.
hold() {        # pid
    "$BAR" hide
    pointer Adwaita
    "$JOY2KEY" stop
    "$HERE/padmouse.py" 2>"$TMP/pad" &
    wait -n "$1" $!
    kill $! 2>/dev/null
    pointer blank
}
release() {     # back to the menu
    STOP=:
    "$BAR" show
    "$JOY2KEY" start 2>/dev/null
}
