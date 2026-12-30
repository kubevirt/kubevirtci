#!/usr/bin/env bash
set -euo pipefail

# Export real files: kernel boot containers cannot use links into the guest disk.
image=$1
container_root=$2
mkdir -p "${container_root}/boot"
virt-copy-out -a "${image}" /boot/kernel-boot/vmlinuz /boot/kernel-boot/initramfs "${container_root}/boot"
chmod 0644 "${container_root}/boot/vmlinuz" "${container_root}/boot/initramfs"
