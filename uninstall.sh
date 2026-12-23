#!/bin/bash
set -Eeuo pipefail

ROOT="/usr/local/toast/rootfs"

if [ "$EUID" -ne 0 ]; then
    echo "Run this script as root."
    exit 1
fi

echo "Uninstalling Toast..."

# Stop the auto-start job.
initctl stop toast 2>/dev/null || true

# Unmount Toast mounts, deepest paths first.
if [ -d "$ROOT" ]; then
    while IFS= read -r target; do
        [ -n "$target" ] || continue

        echo "Unmounting: $target"
        if ! umount "$target"; then
            echo "ERROR: Could not unmount $target."
            echo "Aborting; Toast files have been preserved."
            exit 1
        fi
    done < <(
        awk -v root="$ROOT" '
            $5 == root || index($5, root "/") == 1 {
                print length($5), $5
            }
        ' /proc/self/mountinfo | sort -rn | cut -d' ' -f2-
    )
fi

rm -rf /usr/local/toast
rm -f /usr/local/bin/toast
rm -f /etc/init/toast.conf

initctl reload-configuration 2>/dev/null || true

echo "Toast uninstalled."
