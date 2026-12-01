#!/bin/bash

set -ex

ARCH=$(uname -m)

KUBEVIRTCI_SHARED_DIR=/var/lib/kubevirtci
mkdir -p $KUBEVIRTCI_SHARED_DIR
export ISTIO_VERSION=1.30.2
cat << EOF > $KUBEVIRTCI_SHARED_DIR/shared_vars.sh
#!/bin/bash
set -ex
export KUBELET_CGROUP_ARGS="--cgroup-driver=systemd --runtime-cgroups=/systemd/system.slice --kubelet-cgroups=/systemd/system.slice"
export ISTIO_VERSION=${ISTIO_VERSION}
export ISTIO_BIN_DIR="/opt/istio-${ISTIO_VERSION}/bin"
EOF
source $KUBEVIRTCI_SHARED_DIR/shared_vars.sh

if grep -q "CentOS Stream 9" /etc/os-release; then
  release="centos9"
elif grep -q "CentOS Stream 10" /etc/os-release; then
  release="centos10"
else
  echo "[ERROR] Could not recognize guest OS" >&2
  exit 1
fi

# Resize root partition
dnf install -y cloud-utils-growpart

ROOT_PARTITION="$(sed -e 's|^.*\<root=\([^ \t]\+\)\>.*$|\1|' /proc/cmdline)"
ROOT_DISK="${ROOT_PARTITION%%[0-9]}"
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

# Install modules of the initrd kernel.
KERNEL_RELEASE="$(uname -r)"
dnf install -y kernel-modules-"${KERNEL_RELEASE}" kernel-devel-"${KERNEL_RELEASE}"
if [ "$release" == "centos10" ]; then
  dnf install -y kernel-modules-extra-"${KERNEL_RELEASE}"
fi

dnf install -y patch pciutils

systemctl stop firewalld || :
systemctl disable firewalld || :
# Make sure the firewall is never enabled again
# Enabling the firewall destroys the iptable rules
dnf -y remove firewalld

# Required for iscsi demo to work.
dnf -y install iscsi-initiator-utils

# required for some sig-network tests
dnf -y install nftables

# for rook ceph
dnf -y install lvm2
# Convince ceph our storage is fast (not a rotational disk)
echo 'ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="vd[a-z]", ATTR{queue/rotational}="0"' \
	> /etc/udev/rules.d/60-force-ssd-rotational.rules

# To prevent preflight issue related to tc not found
dnf install -y iproute-tc
# Install istioctl
export PATH="$ISTIO_BIN_DIR:$PATH"
(
  set -E
  mkdir -p "$ISTIO_BIN_DIR"
  curl -L  https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/istio-${ISTIO_VERSION}-linux-amd64.tar.gz -O
  tar -xvf ./istio-${ISTIO_VERSION}-linux-amd64.tar.gz --strip-components=2 -C ${ISTIO_BIN_DIR} istio-${ISTIO_VERSION}/bin/istioctl
  chmod +x "$ISTIO_BIN_DIR/istioctl"
)

dnf install -y container-selinux

dnf install -y libseccomp-devel

#openvswitch for s390x is not available from the centos default repos.
if [ "$ARCH" == "s390x" ]; then
  dnf install -y https://kojipkgs.fedoraproject.org//packages/openvswitch/2.16.0/2.fc36/s390x/openvswitch-2.16.0-2.fc36.s390x.rpm
  systemctl enable openvswitch
else
  dnf install -y centos-release-nfv-openvswitch
  if [ "$release" == "centos10" ]; then
    dnf install -y openvswitch3.5
  else
    dnf install -y openvswitch2.16
  fi
fi 

dnf install -y NetworkManager NetworkManager-ovs NetworkManager-config-server

# NetworkManager-config-server sets no-auto-default=* which prevents auto-DHCP
# on unconfigured interfaces.
cat > /etc/NetworkManager/system-connections/eth0.nmconnection << ETHEOF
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

# envsubst pkg is not available by default in s390x Architecture, so explicitly installing it as part of gettext
dnf install -y gettext
