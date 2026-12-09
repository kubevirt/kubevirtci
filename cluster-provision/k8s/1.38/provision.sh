#!/bin/bash

# This file is part of the KubeVirt project
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Copyright the KubeVirt Authors.

set -eux -o pipefail

KUBEVIRTCI_SHARED_DIR='/var/lib/kubevirtci'
mkdir -p "${KUBEVIRTCI_SHARED_DIR}"

export ISTIO_VERSION=1.30.2

cat >"${KUBEVIRTCI_SHARED_DIR}"/shared_vars.sh <<EOF
#!/hint/bash
export ISTIO_VERSION=${ISTIO_VERSION}
export ISTIO_BIN_DIR="/opt/istio-${ISTIO_VERSION}/bin"
export KUBELET_CGROUP_ARGS="--cgroup-driver=systemd --runtime-cgroups=/systemd/system.slice --kubelet-cgroups=/systemd/system.slice"
EOF

source "${KUBEVIRTCI_SHARED_DIR}"/shared_vars.sh

# Resize root partition
dnf install -y cloud-utils-growpart

ROOT_PARTITION="$(sed -e 's|^.*\<root=\([^ \t]\+\)\>.*$|\1|' /proc/cmdline)"
ROOT_DISK="${ROOT_PARTITION%[0-9]}"
ROOT_PART_NUM="${ROOT_PARTITION#${ROOT_DISK}}"

if growpart "${ROOT_DISK}" "${ROOT_PART_NUM}"; then
  MOUNTPOINT=$(findmnt -n -o TARGET "${ROOT_PARTITION}")
  FSTYPE=$(lsblk -no FSTYPE "${ROOT_PARTITION}")
  case "${FSTYPE}" in
    ext[234])
      echo "[INFO] Resizing ext2/3/4 filesystem on ${ROOT_PARTITION}..."
      resize2fs "${ROOT_PARTITION}"
    ;;
    xfs)
      echo "[INFO] Resizing XFS filesystem on ${ROOT_PARTITION}..."
      xfs_growfs "${MOUNTPOINT}"
    ;;
    *)
      echo "[ERROR] Unsupported filesystem type: ${FSTYPE}" >&2
      exit 1
    ;;
  esac
fi

dnf install -y gettext patch pciutils

# Install modules of the initrd kernel.
KERNEL_RELEASE="$(uname -r)"
dnf install -y \
  kernel-devel-"${KERNEL_RELEASE}" \
  kernel-modules-"${KERNEL_RELEASE}" \
  kernel-modules-extra-"${KERNEL_RELEASE}"

systemctl disable --now firewalld || :
# Make sure the firewall is never enabled again
# Enabling the firewall destroys the iptable rules
dnf remove -y firewalld

# Required for iscsi demo to work.
dnf install -y iscsi-initiator-utils

# required for some sig-network tests
dnf install -y nftables

# for rook ceph
dnf install -y lvm2
# Convince ceph our storage is fast (not a rotational disk)
cat >/etc/udev/rules.d/60-force-ssd-rotational.rules <<EOF
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="vd[a-z]", ATTR{queue/rotational}="0"
EOF

# To prevent preflight issue related to tc not found
dnf install -y iproute-tc

# Install istioctl
mkdir -p "${ISTIO_BIN_DIR}"
curl --fail-with-body --retry 2 -L \
  https://github.com/istio/istio/releases/download/"${ISTIO_VERSION}"/istio-"${ISTIO_VERSION}"-linux-amd64.tar.gz \
  | tar -xzvf - -C "${ISTIO_BIN_DIR}" --strip-components='2' istio-"${ISTIO_VERSION}"/bin/istioctl
chmod +x "${ISTIO_BIN_DIR}"/istioctl

dnf install -y container-selinux libseccomp-devel

dnf install -y centos-release-nfv-openvswitch
dnf install -y openvswitch3.5

dnf install -y NetworkManager NetworkManager-ovs NetworkManager-config-server

# NetworkManager-config-server sets no-auto-default=* which prevents auto-DHCP
# on unconfigured interfaces.
cat >/etc/NetworkManager/system-connections/eth0.nmconnection <<ETHEOF
[connection]
id=eth0
type=ethernet
interface-name=eth0
autoconnect=true

[ipv4]
method=auto

[ipv6]
method=auto
ETHEOF
chmod 600 /etc/NetworkManager/system-connections/eth0.nmconnection
