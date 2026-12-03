#!/usr/bin/env bash
set -euo pipefail

if (( EUID != 0 )) || [[ $(hostname -s) != vpn-lab-services ]]; then
    printf 'Run this script with sudo on vpn-lab-services.\n' >&2
    exit 1
fi

action=${1:-}
if [[ $action == setup ]]; then
    directory=$(mktemp -d /var/tmp/checkout-disk.XXXXXXXX)
    trap 'rm -f -- "$directory/fs.img"; rmdir -- "$directory/data" "$directory"' EXIT
    chmod 0755 "$directory"
    mkdir "$directory/data"
    fallocate -l 128M "$directory/fs.img"
    mkfs.ext4 -q -m 0 -F "$directory/fs.img"
    mount -o loop,nodev,nosuid,noexec "$directory/fs.img" "$directory/data"
    trap - EXIT
    printf '%s\n' "$directory"
    exit 0
fi

directory=${2:-}
if [[ ! $directory =~ ^/var/tmp/checkout-disk\.[a-zA-Z0-9]{8}$ ]] || [[ ! -d $directory || -L $directory ]]; then
    printf 'Expected a directory created by the disk drill setup.\n' >&2
    exit 1
fi

mount_path="$directory/data"
if [[ $action == cleanup ]] && ! mountpoint -q "$mount_path"; then
    rm -f -- "$directory/fs.img"
    rmdir -- "$mount_path" "$directory"
    exit 0
fi

device=$(findmnt -rn --mountpoint "$mount_path" --output SOURCE)
if [[ $device != /dev/loop* ]] || [[ $(losetup -n -O BACK-FILE "$device") != "$directory/fs.img" ]]; then
    printf 'The test mount does not use its expected loopback image.\n' >&2
    exit 1
fi

case "$action" in
    fill)
        available=$(df -B1 --output=avail "$mount_path" | tail -n 1)
        fallocate -l "$((available * 90 / 100))" "$mount_path/drill-fill"
        ;;
    clear) rm -f -- "$mount_path/drill-fill" ;;
    cleanup)
        umount -- "$mount_path"
        rm -f -- "$directory/fs.img"
        rmdir -- "$mount_path" "$directory"
        ;;
    *) printf 'Expected setup, fill, clear, or cleanup.\n' >&2; exit 1 ;;
esac
