#!/usr/bin/env bash
set -exuo pipefail

SCRIPT_PATH=$(dirname "$(realpath "$0")")
source ${SCRIPT_PATH}/common.sh
ARCH=${ARCHITECTURE:-"$(go_style_local_arch)"}
CONSOLE=${CONSOLE:-"true"}
DEBUG=${DEBUG:-"false"}

function print_debug_log() {
  local debuglog="/tmp/provision-vm-console.log /var/log/libvirtd.log /var/log/virtlogd.log /var/log/swtpm/libvirt/qemu/provision-vm-swtpm.log"
  for i in `ls /var/log/libvirt/qemu/`; do
    debuglog="/var/log/libvirt/qemu/${i} ${debuglog}"
  done
  for log in ${debuglog}; do
    printf "*%.0s" {1..15}
    echo "print ${log}"
    [[ -f ${log} ]] && cat ${log}
  done
}

function cleanup() {
  if [ $? -ne 0 ]; then
    rm -f "${CUSTOMIZE_IMAGE_PATH}"
  fi

  if [[ ${DEBUG} = "true" ]]; then
    print_debug_log
  fi

  virsh destroy "${DOMAIN_NAME}" || true
  undefine_vm "${DOMAIN_NAME}"
  rm -rf "${CLOUD_INIT_ISO}"
}

function undefine_vm() {
    local -r domain=$1
    virsh undefine --nvram "${domain}" || true
}

SOURCE_IMAGE_PATH=$1
OS_VARIANT=$2
CUSTOMIZE_IMAGE_PATH=$3
CLOUD_CONFIG_PATH=$4

readonly DOMAIN_NAME="provision-vm"
readonly CLOUD_INIT_ISO="cloudinit.iso"

trap 'cleanup' EXIT SIGINT

# Create cloud-init user data ISO
cloud-localds "${CLOUD_INIT_ISO}" "${CLOUD_CONFIG_PATH}"

echo "Customize image by booting a VM with
 the image and cloud-init disk
 press ctrl+] to exit"

# Check if it is native build, if true use kvm
# otherwise use emulation
if [[ ${ARCH} = $(go_style_local_arch) ]]; then
  buildconfig="--virt-type kvm"
else
  buildconfig="--arch $(linux_style_arch_name ${ARCH})"
  if [[ "${ARCH}" = "arm64" ]]; then
    # Under TCG emulation, cpu=max can trap in EDK2 very early (PC=0x6200).
    # Pin to a stable model for cross-arch arm64 customization boots.
    buildconfig="${buildconfig} --cpu model=cortex-a57"
  fi
fi

if [[ ${DEBUG} = "true" ]]; then
  buildconfig="${buildconfig} --debug --serial file,path=/tmp/provision-vm-console.log"
fi

if [[ ${CONSOLE} = "false" ]]; then
  consoleconfig="--noautoconsole --wait 120"
else
  consoleconfig=""
fi

virt-install \
  --memory 2048 \
  --vcpus 2 \
  --name $DOMAIN_NAME \
  --disk "${SOURCE_IMAGE_PATH}",device=disk,discard=unmap \
  --disk "${CLOUD_INIT_ISO}",device=cdrom \
  --os-variant "${OS_VARIANT}" \
  --graphics none \
  --network default \
  --import \
  ${buildconfig} \
  ${consoleconfig}

if [[ ${DEBUG} = "true" ]]; then
  print_debug_log
fi

# Stop VM
virsh destroy $DOMAIN_NAME || true

# Prepare VM image
virt-sysprep -d $DOMAIN_NAME --operations machine-id,bash-history,logfiles,tmp-files,net-hostname,net-hwaddr

# Remove VM
undefine_vm "${DOMAIN_NAME}"

# Convert, sparsify and compress. fstrim in the guest discards freed blocks
# (see cloud-config), so a plain convert keeps the image sparse. virt-sparsify
# is not usable since Fedora 45: its zero_free_space fails on btrfs roots.
qemu-img convert -c -O qcow2 -o compression_type=zstd "${SOURCE_IMAGE_PATH}" "${CUSTOMIZE_IMAGE_PATH}"
