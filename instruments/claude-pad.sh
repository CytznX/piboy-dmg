#!/bin/bash
# Claude Code for the gamepad.
#
# Claude runs inside tmux, which adds the one thing the gamepad cannot do: type.
# joy2key turns the buttons into keys. D-pad, A (Enter) and B (Esc) go straight
# to Claude; Y (Tab) opens a menu whose first entry is RetroPie's on-screen
# keyboard. Claude keeps its normal permission prompts.

JOY2KEY=/opt/retropie/admin/joy2key/joy2key
OSK=/opt/retropie/admin/joy2key/osk.py
SELF=$(realpath "$0")
T=(tmux -L claude-pad)          # own server, so it never touches a normal tmux

if [ "$1" = type ]; then        # runs in the popup; osk.py answers on stderr
    TEXT=$("$OSK" --backtitle Claude --inputbox Message --minchars 1 2>&1 >/dev/tty) || exit 0
    [ -n "$TEXT" ] || exit 0
    "${T[@]}" send-keys -t claude -l -- "$TEXT"
    sleep 0.3                   # or Claude takes the Enter as part of a paste
    "${T[@]}" send-keys -t claude Enter
    exit
fi

trap '"${T[@]}" kill-server 2>/dev/null; "$JOY2KEY" stop' EXIT
trap 'exit 1' INT TERM HUP
"$JOY2KEY" start 2>/dev/null

cd "$HOME" || exit 1
"${T[@]}" -f /dev/null new-session -d -s claude "$HOME/.local/bin/claude" || exit 1
# The desktop's status bar covers the first two rows, so leave them blank.
"${T[@]}" set -g escape-time 50 \; \
    set -g default-terminal tmux-256color \; \
    set -g status-position top \; \
    set -g status 3 \; \
    set -g status-style default \; \
    set -g status-format[0] "" \; \
    set -g status-format[1] "" \; \
    set -g status-format[2] " Y menu/type   A select   B stop/back   Shoulders scroll" \; \
    bind -n PPage copy-mode -eu \; \
    bind -n Tab display-menu -T " Claude " -x C -y C \
        "Type a message" t "display-popup -E -w 100% -h 100% '$SELF type'" \
        "Past chats" p "send-keys -l /resume ; run-shell 'sleep 0.3' ; send-keys Enter" \
        "Quit" q kill-session
# runcommand hands us /dev/tty, which tmux refuses; give it the terminal by name.
# <> because tmux also draws through stdin.
TTY=/dev/$(ps -o tty= -p $$)
"${T[@]}" attach -t claude <>"$TTY"
