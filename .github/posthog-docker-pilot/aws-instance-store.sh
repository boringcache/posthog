#!/usr/bin/env bash
# Bootstrap only for a newly allocated AWS worker, never a borrowed SSH host.
set -euo pipefail
[[ $(id -u) == 0 ]]
log_time() {
  if [[ -w /dev/console ]]; then
    printf 'posthog-pilot %s %s\n' "$1" "$(date -u +%FT%TZ)" > /dev/console || true
  fi
}
log_time bootstrap-start
root=/mnt/boringcache
[[ ! -e "$root" ]] || { echo 'Working storage already exists' >&2; exit 1; }
disks=()
inventory=$(lsblk --nodeps --noheadings --output PATH,MODEL)
while read -r device model; do
  [[ "$model" == 'Amazon EC2 NVMe Instance Storage' ]] && disks+=("$device")
done <<< "$inventory"
[[ ${#disks[@]} == 1 ]] || { echo 'Expected exactly one AWS instance-store disk' >&2; exit 1; }
device=${disks[0]}
types=$(lsblk --noheadings --raw --output TYPE "$device")
[[ "$types" == disk ]] || { echo 'Instance-store disk has partitions' >&2; exit 1; }
mounts=$(lsblk --noheadings --output MOUNTPOINTS "$device")
if [[ -n "${mounts//[[:space:]]/}" ]]; then
  echo 'Instance-store disk is already mounted' >&2; exit 1
fi
signatures=$(wipefs --no-act --noheadings --output TYPE "$device")
[[ -z "$signatures" ]] || { echo 'Instance-store disk already has a signature' >&2; exit 1; }
mkfs.ext4 -q -m 0 "$device"
install -d -m 0700 "$root"
mount -o noatime "$device" "$root"
chmod 0700 "$root"
mountpoint -q "$root"
[[ $(readlink -f "$(findmnt -n -o SOURCE --target "$root")") == "$device" ]]
[[ $(findmnt -n -o FSTYPE --target "$root") == ext4 ]]
findmnt --json --target "$root" --output TARGET,SOURCE,FSTYPE
log_time bootstrap-end
