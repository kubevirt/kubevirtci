#!/bin/bash

set -euo pipefail

SCRIPT_DIR="$(dirname "$(realpath "$0")")"
COMPAT_DIR="$SCRIPT_DIR/virtio-sriov-compat"
KERNEL_RELEASE="$(uname -r)"
MODULE_NAME="kubevirtci_virtio_sriov_compat"

if [ ! -f "/lib/modules/${KERNEL_RELEASE}/build/Makefile" ] || \
   ! command -v gcc >/dev/null || ! command -v make >/dev/null; then
  dnf install -y "kernel-devel-${KERNEL_RELEASE}" gcc make elfutils-libelf-devel
fi

make -C "$COMPAT_DIR" clean all
if systemctl is-active --quiet kubevirtci-virtio-vf-agent.service; then
  systemctl stop kubevirtci-virtio-vf-agent.service
fi
install -D -m 0755 "$SCRIPT_DIR/program_virtio_vf_mac.sh" /usr/libexec/kubevirtci-program-virtio-vf-mac
install -D -m 0755 "$SCRIPT_DIR/initialize_virtio_vf_macs.sh" /usr/libexec/kubevirtci-init-virtio-vf-macs
install -D -m 0755 "$SCRIPT_DIR/virtio_vf_agent.py" /usr/libexec/kubevirtci-virtio-vf-agent
install -D -m 0644 "${COMPAT_DIR}/${MODULE_NAME}.ko" \
  "/lib/modules/${KERNEL_RELEASE}/extra/${MODULE_NAME}.ko"
depmod -a "$KERNEL_RELEASE"
if grep -q "^${MODULE_NAME} " /proc/modules; then
  modprobe -r "$MODULE_NAME"
fi

cat > /etc/systemd/system/kubevirtci-virtio-vf-agent.service <<EOF
[Unit]
Description=Apply emulated virtio VF MAC and VLAN requests
After=network-online.target
Wants=network-online.target
Before=kubevirtci-virtio-sriov-compat.service

[Service]
Type=notify
ExecStart=/usr/bin/python3 /usr/libexec/kubevirtci-virtio-vf-agent
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/kubevirtci-virtio-sriov-compat.service <<EOF
[Unit]
Description=Expose emulated virtio SR-IOV PF to SR-IOV CNI
After=kubevirtci-virtio-vf-agent.service
Requires=kubevirtci-virtio-vf-agent.service

[Service]
Type=oneshot
ExecStart=/usr/sbin/modprobe ${MODULE_NAME}
ExecStartPost=/usr/libexec/kubevirtci-init-virtio-vf-macs
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable kubevirtci-virtio-vf-agent.service kubevirtci-virtio-sriov-compat.service
systemctl restart kubevirtci-virtio-vf-agent.service
systemctl restart kubevirtci-virtio-sriov-compat.service

pf_device="$(readlink -e /sys/class/net/sriov0/device)"
pf_bdf="$(basename "$pf_device")"
test -d "/sys/bus/pci/devices/${pf_bdf}/net/sriov0"
test -e "/sys/class/net/sriov0/device/sriov_numvfs"
test -e "/sys/class/net/sriov0/device/virtfn0"
vf_count=$(cat /sys/class/net/sriov0/device/sriov_numvfs)
ip -d link show sriov0 | grep -q "vf $((vf_count - 1)) "

echo "Virtio SR-IOV compatibility active for ${pf_bdf} (${pf_device})"
