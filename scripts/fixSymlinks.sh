#!/usr/bin/env bash
set -euo pipefail

PROJECT="/home/analog/FieldStation42"
USB="/media/analog/ANALOGTV"

if ! mountpoint -q "$USB"; then
    echo "Error: ANALOGTV USB drive is not mounted at $USB"
    exit 1
fi

create_link() {
    local link="$1"
    local target="$2"

    if [ -L "$link" ]; then
        echo "Exists, skipping: $link"
        return
    fi

    if [ ! -e "$target" ]; then
        echo "Missing target, skipping: $target"
        return
    fi

    if [ -e "$link" ]; then
        # Keep existing files and directories instead of deleting them.
        local backup="${link}.backup-$(date +%Y%m%d-%H%M%S)-$$"
        if mountpoint -q "$link"; then
            echo "Mounted path, cannot replace: $link"
            return
        fi
        mv -- "$link" "$backup"
        echo "Saved existing path: $backup"
    fi

    mkdir -p -- "$(dirname "$link")"
    ln -s -- "$target" "$link"
    echo "Created: $link -> $target"
}

create_link /mnt/analogtv "$USB"
create_link "$PROJECT/confs" /mnt/analogtv/confs
create_link "$PROJECT/catalog" /mnt/analogtv/catalog
create_link "$PROJECT/scripts" /mnt/analogtv/scripts
create_link "$PROJECT/osd/osd.json" "$PROJECT/scripts/osd.json"
