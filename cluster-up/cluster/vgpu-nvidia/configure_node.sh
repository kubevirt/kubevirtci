#!/usr/bin/env bash
set -euo pipefail

source_dir=$(dirname "$(realpath "$0")")

build_module() {
    sudo make -C "$source_dir/fake-nvidia-provider" clean >/dev/null 2>&1 || true
    sudo make -C "$source_dir/fake-nvidia-provider"
    test -s "$source_dir/fake-nvidia-provider/fake-nvidia-provider.ko"
}

load_module() {
    sudo modprobe -a vfio mdev vfio-pci-core
    if ! test -d /sys/module/fake_nvidia_provider; then
        sudo insmod "$source_dir/fake-nvidia-provider/fake-nvidia-provider.ko"
    fi
}

unload_module() {
    # Either backend may still need the shared provider.
    if ! test -d /sys/module/fake_pci &&
       ! test -d /sys/module/fake_pci_sriov &&
       test -d /sys/module/fake_nvidia_provider; then
        sudo rmmod fake-nvidia-provider
    fi
}

case "${1:-}" in
    build) build_module ;;
    load) load_module ;;
    unload) unload_module ;;
    *) echo "Usage: $0 {build|load|unload}" >&2; exit 2 ;;
esac
