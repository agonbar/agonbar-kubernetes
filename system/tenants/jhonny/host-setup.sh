#!/usr/bin/env bash
# Run once as root on ovh02: ssh ovh02 'bash -s' < host-setup.sh
# Creates the 10 GiB filesystem behind the `jhonny` StorageClass. Safe to rerun.
set -euo pipefail

IMG=/var/lib/tenant-jhonny.img
DIR=/srv/tenant-jhonny
SIZE=10G

if [ ! -e "$IMG" ]; then
  fallocate -l "$SIZE" "$IMG"
  chmod 600 "$IMG"
  mkfs.ext4 -q -m 0 -L tenant-jhonny "$IMG"
fi

if ! mountpoint -q "$DIR"; then
  mkdir -p "$DIR"
  # Immutable while unmounted, so a failed mount cannot spill onto the root disk.
  chattr +i "$DIR"
  grep -qF "$IMG " /etc/fstab \
    || echo "$IMG $DIR ext4 loop,nofail,nosuid,nodev 0 2" >> /etc/fstab
  systemctl daemon-reload
  mount "$DIR"
fi

df -h "$DIR"
