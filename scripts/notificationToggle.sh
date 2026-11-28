#!/bin/bash

CONFIG_FILE="$HOME/.config/wf-panel-pi/wf-panel-pi.ini"

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "Config file not found: $CONFIG_FILE"
    exit 1
fi

if grep -q '^notify_enable=false$' "$CONFIG_FILE"; then
    sed -i '/^notify_enable=false$/d' "$CONFIG_FILE"
    echo "Notifications enabled."
else
    sed -i '/^notify_enable=true$/d' "$CONFIG_FILE"

    if grep -q '^\[panel\]' "$CONFIG_FILE"; then
        sed -i '/^\[panel\]/a notify_enable=false' "$CONFIG_FILE"
    else
        printf '\n[panel]\nnotify_enable=false\n' >> "$CONFIG_FILE"
    fi

    echo "Notifications disabled."
fi

pkill wf-panel-pi 2>/dev/null
echo "Restarted wf-panel-pi to apply the change."
