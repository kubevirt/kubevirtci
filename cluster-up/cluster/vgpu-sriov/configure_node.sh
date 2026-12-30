#!/usr/bin/env bash
set -euo pipefail

source_dir=/tmp/vgpu-sriov

build_modules() {
    local module
    for module in fake-iommu fake-pci; do
        sudo make -C "$source_dir/$module" clean >/dev/null 2>&1 || true
        sudo make -C "$source_dir/$module"
    done
}

unload_modules() {
    local module
    for module in fake-pci-sriov fake-iommu; do
        if test -d "/sys/module/${module//-/_}"; then
            sudo rmmod "$module"
        fi
    done
}

load_modules() {
    sudo insmod "$source_dir/fake-iommu/fake-iommu.ko"
    sudo insmod "$source_dir/fake-pci/fake-pci-sriov.ko"
}

verify_devices() {
    local fn vf
    test "$(cat /sys/bus/pci/devices/faca:00:00.0/sriov_numvfs)" = 4
    for fn in 1 2 3 4; do
        vf="/sys/bus/pci/devices/faca:00:00.$fn"
        test -d "$vf"
        test -L "$vf/physfn"
        test "$(cat "$vf/vendor")" = 0x10de
        test "$(cat "$vf/device")" = 0x26b9
        test "$(basename "$(readlink "$vf/driver")")" = nvidia
        echo 1155 | sudo tee "$vf/nvidia/current_vgpu_type" >/dev/null
        test "$(cat "$vf/nvidia/current_vgpu_type")" = 1155
        test -d "$vf/vfio-dev"
        test -L "$vf/iommu_group"
    done
}

case "${1:-setup}" in
    build) build_modules ;;
    load) load_modules ;;
    unload) unload_modules ;;
    verify) verify_devices ;;
    setup)
        build_modules
        unload_modules
        load_modules
        verify_devices
        ;;
    *) echo "Usage: $0 {build|load|unload|verify|setup}" >&2; exit 2 ;;
esac
