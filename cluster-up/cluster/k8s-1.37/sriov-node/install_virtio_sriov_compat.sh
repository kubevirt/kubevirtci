#!/bin/bash

set -euo pipefail

COMPAT_DIR="$(dirname "$(realpath "$0")")/virtio-sriov-compat"
VF_MAC_HELPER="$(dirname "$(realpath "$0")")/program_virtio_vf_mac.sh"
VF_MAC_UDEV_RULE="$(dirname "$(realpath "$0")")/99-kubevirtci-virtio-vf-mac.rules"
VF_MAC_INIT="$(dirname "$(realpath "$0")")/initialize_virtio_vf_macs.sh"
VF_VLAN_HELPER="$(dirname "$(realpath "$0")")/program_virtio_vf_vlan.sh"
VF_VLAN_UDEV_RULE="$(dirname "$(realpath "$0")")/99-kubevirtci-virtio-vf-vlan.rules"
VF_VLAN_RELAY="$(dirname "$(realpath "$0")")/virtio_vf_vlan_relay.sh"
KERNEL_RELEASE="$(uname -r)"
MODULE_NAME="kubevirtci_virtio_sriov_compat"

if [ ! -f "/lib/modules/${KERNEL_RELEASE}/build/Makefile" ] || \
   ! command -v gcc >/dev/null || ! command -v make >/dev/null; then
  dnf install -y "kernel-devel-${KERNEL_RELEASE}" gcc make elfutils-libelf-devel
fi

make -C "$COMPAT_DIR" clean all

install -D -m 0755 \
  "$VF_MAC_HELPER" \
  /usr/lib/udev/kubevirtci-program-virtio-vf-mac
install -D -m 0644 \
  "$VF_MAC_UDEV_RULE" \
  /etc/udev/rules.d/99-kubevirtci-virtio-vf-mac.rules
install -D -m 0755 "$VF_MAC_INIT" /usr/libexec/kubevirtci-init-virtio-vf-macs
install -D -m 0755 "$VF_VLAN_HELPER" /usr/lib/udev/kubevirtci-program-virtio-vf-vlan
install -D -m 0644 "$VF_VLAN_UDEV_RULE" /etc/udev/rules.d/99-kubevirtci-virtio-vf-vlan.rules
install -D -m 0755 "$VF_VLAN_RELAY" /usr/libexec/kubevirtci-virtio-vf-vlan-relay
udevadm control --reload-rules

install -D -m 0644 \
  "${COMPAT_DIR}/${MODULE_NAME}.ko" \
  "/lib/modules/${KERNEL_RELEASE}/extra/${MODULE_NAME}.ko"
depmod -a "$KERNEL_RELEASE"
if grep -q "^${MODULE_NAME} " /proc/modules; then
  modprobe -r "$MODULE_NAME"
fi

cat > /etc/systemd/system/kubevirtci-virtio-sriov-compat.service <<EOF
[Unit]
Description=Expose emulated virtio SR-IOV PF to SR-IOV CNI
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/sbin/modprobe ${MODULE_NAME}
ExecStartPost=/usr/libexec/kubevirtci-init-virtio-vf-macs
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/kubevirtci-virtio-vf-vlan-relay.service <<EOF
[Unit]
Description=Relay emulated VF VLAN requests to the provider bridge
After=network-online.target kubevirtci-virtio-sriov-compat.service
Requires=kubevirtci-virtio-sriov-compat.service

[Service]
Type=simple
ExecStartPre=/usr/bin/bash -c 'test -p /run/kubevirtci-virtio-vf-vlan.fifo || mkfifo -m 0600 /run/kubevirtci-virtio-vf-vlan.fifo'
ExecStart=/usr/libexec/kubevirtci-virtio-vf-vlan-relay
Restart=always

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable kubevirtci-virtio-sriov-compat.service
systemctl restart kubevirtci-virtio-sriov-compat.service
systemctl enable kubevirtci-virtio-vf-vlan-relay.service
systemctl restart kubevirtci-virtio-vf-vlan-relay.service

pf_device="$(readlink -e /sys/class/net/sriov0/device)"
pf_bdf="$(basename "$pf_device")"
test -d "/sys/bus/pci/devices/${pf_bdf}/net/sriov0"
test -e "/sys/class/net/sriov0/device/sriov_numvfs"
test -e "/sys/class/net/sriov0/device/virtfn0"
ip -d link show sriov0 | grep -q 'vf 6'

echo "Virtio SR-IOV compatibility active for ${pf_bdf} (${pf_device})"
