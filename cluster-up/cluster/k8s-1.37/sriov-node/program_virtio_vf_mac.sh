#!/usr/bin/bash

set -euo pipefail
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

vf_bdf=${1:?VF PCI address is required}
vf_mac=${2:?VF MAC address is required}
vf_device="/sys/bus/pci/devices/${vf_bdf}"
vfio_driver=/sys/bus/pci/drivers/vfio-pci
virtio_driver=/sys/bus/pci/drivers/virtio-pci

restore_vfio() {
	local current_driver_path current_driver
	current_driver_path=$(readlink -e "${vf_device}/driver" 2>/dev/null || true)
	current_driver=${current_driver_path##*/}
	if [[ "${current_driver}" == vfio-pci ]]; then
		return 0
	fi
	if [[ "${current_driver}" == virtio-pci ]]; then
		echo "${vf_bdf}" > "${virtio_driver}/unbind" || return 1
	elif [[ -n "${current_driver}" ]]; then
		return 1
	fi
	echo vfio-pci > "${vf_device}/driver_override" || return 1
	echo "${vf_bdf}" > "${vfio_driver}/bind" || return 1
	echo > "${vf_device}/driver_override" || return 1
	[[ "$(readlink -e "${vf_device}/driver")" == "${vfio_driver}" ]]
}

finish() {
	local rc=$?
	trap - EXIT
	set +e
	if ! restore_vfio; then
		echo "Failed to restore ${vf_bdf} to vfio-pci" >&2
		rc=1
	fi
	exit "${rc}"
}
trap finish EXIT

[[ "$(basename "$(readlink -f "${vf_device}/driver")")" == vfio-pci ]]
[[ "${vf_mac}" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]]

echo "${vf_bdf}" > "${vfio_driver}/unbind"
echo virtio-pci > "${vf_device}/driver_override"
echo "${vf_bdf}" > "${virtio_driver}/bind"
echo > "${vf_device}/driver_override"

vf_netdev=
for _ in $(seq 1 50); do
	for netdev_path in "${vf_device}"/virtio*/net/*; do
		if [[ -e "${netdev_path}" ]]; then
			vf_netdev=${netdev_path##*/}
			break
		fi
	done
	[[ -n "${vf_netdev}" ]] && break
	sleep 0.1
done

[[ -n "${vf_netdev}" ]]
ip link set dev "${vf_netdev}" address "${vf_mac}"
