#!/bin/bash

set -xe

SCRIPT_PATH=$(dirname "$(realpath "$0")")
CONFIGURE_VFS_SCRIPT_PATH="$SCRIPT_PATH/sriov-node/configure_vfs.sh"
VIRTIO_SRIOV_COMPAT_DIR="$SCRIPT_PATH/sriov-node/virtio-sriov-compat"
INSTALL_VIRTIO_SRIOV_COMPAT_SCRIPT_PATH="$SCRIPT_PATH/sriov-node/install_virtio_sriov_compat.sh"
VIRTIO_VF_VLAN_SERVER="$SCRIPT_PATH/sriov-node/virtio_vf_vlan_server.py"

# These are expected to be exported by cluster-up/hack/common.sh.
: "${KUBEVIRTCI_CONFIG_PATH:?FATAL: missing KUBEVIRTCI_CONFIG_PATH}"
: "${KUBEVIRT_PROVIDER:?FATAL: missing KUBEVIRT_PROVIDER}"

KUBECONFIG="${KUBEVIRTCI_CONFIG_PATH}/${KUBEVIRT_PROVIDER}/.kubeconfig"
KUBECTL="${KUBEVIRTCI_CONFIG_PATH}/${KUBEVIRT_PROVIDER}/.kubectl --kubeconfig=${KUBECONFIG}"

# Configuration
SRIOV_NODE_LABEL_KEY="sriov_capable"
SRIOV_NODE_LABEL_VALUE="true"
SRIOV_NODE_LABEL="$SRIOV_NODE_LABEL_KEY=$SRIOV_NODE_LABEL_VALUE"
SRIOVDP_RESOURCE_PREFIX="kubevirt.io"
SRIOVDP_RESOURCE_NAME="sriov_net"
VFS_DRIVER="vfio-pci"
VFS_DRIVER_KMODULE="vfio_pci"
# QEMU's composable virtio-net SR-IOV VFs use vendor/device 1af4:1041.
SRIOVDP_VENDOR="1af4"
SRIOVDP_DEVICE="1041"
VFS_COUNT="${VFS_COUNT:-7}"
KUBEVIRT_USE_DRA=${KUBEVIRT_USE_DRA:-false}

# Source SR-IOV components deployment functions
source "${SCRIPT_PATH}/sriov-components/sriov_components.sh"

# SSH function to execute commands on nodes
function ssh_to_node() {
  local node_name=$1
  shift
  "${SCRIPT_PATH}/../../ssh.sh" "$node_name" "$@"
}

# Configure VFs on a single node
function configure_node_vfs() {
  local node_name=$1

  echo "===== Configuring SR-IOV on $node_name ====="

  # Copy configure script to node using base64 encoding
  echo "Copying configure_vfs.sh to $node_name..."
  local encoded_script=$(base64 -w 0 "$CONFIGURE_VFS_SCRIPT_PATH")
  ssh_to_node "$node_name" "echo '$encoded_script' | base64 -d > /tmp/configure_vfs.sh && chmod +x /tmp/configure_vfs.sh"

  # Run configure script on node
  echo "Running VF configuration on $node_name..."
  ssh_to_node "$node_name" "sudo DRIVER=$VFS_DRIVER DRIVER_KMODULE=$VFS_DRIVER_KMODULE VFS_COUNT=$VFS_COUNT bash /tmp/configure_vfs.sh"

  # Label the node
  _kubectl label node "$node_name" "$SRIOV_NODE_LABEL" --overwrite

  echo "===== SR-IOV configuration completed on $node_name ====="
}

# Make virtio-net's PF netdev and VF list visible through the PCI sysfs/netlink
# paths consumed by the unmodified SR-IOV CNI.
function configure_node_virtio_sriov_compat() {
  local node_name=$1
  local encoded_sources

  echo "===== Installing virtio SR-IOV compatibility module on $node_name ====="
  encoded_sources=$(tar -C "$SCRIPT_PATH/sriov-node" -czf - \
    install_virtio_sriov_compat.sh initialize_virtio_vf_macs.sh \
    program_virtio_vf_mac.sh program_virtio_vf_vlan.sh virtio_vf_vlan_relay.sh \
    99-kubevirtci-virtio-vf-mac.rules 99-kubevirtci-virtio-vf-vlan.rules \
    virtio-sriov-compat | base64 -w 0)
  ssh_to_node "$node_name" "mkdir -p /tmp/kubevirtci-virtio-sriov && printf '%s' '$encoded_sources' | base64 -d | tar xzf - -C /tmp/kubevirtci-virtio-sriov"
  ssh_to_node "$node_name" "sudo bash /tmp/kubevirtci-virtio-sriov/install_virtio_sriov_compat.sh"
}

# All provider node containers share a network namespace and br-sriov. Run a
# small bridge controller there so PF VLAN requests affect the VF tap ports.
function start_virtio_vf_vlan_server() {
  local runtime=(podman)
  if [[ "${KUBEVIRTCI_RUNTIME:-}" == docker ]]; then
    runtime=(docker)
  elif [[ -n "${KUBEVIRTCI_PODMAN_SOCKET:-}" ]]; then
    runtime=(podman --remote --url="unix://${KUBEVIRTCI_PODMAN_SOCKET}")
  fi
  local container="${KUBEVIRT_PROVIDER}-node01"
  "${runtime[@]}" cp "$VIRTIO_VF_VLAN_SERVER" "$container:/usr/local/bin/kubevirtci-virtio-vf-vlan-server"
  if ! "${runtime[@]}" exec "$container" curl --fail --silent --max-time 1 \
    http://192.168.66.2:17401/health >/dev/null 2>&1; then
    "${runtime[@]}" exec -d "$container" python3 -u /usr/local/bin/kubevirtci-virtio-vf-vlan-server
  fi
  for _ in $(seq 1 20); do
    if "${runtime[@]}" exec "$container" curl --fail --silent --max-time 1 \
      http://192.168.66.2:17401/health >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.2
  done
  echo "FATAL: virtio VF VLAN bridge controller did not start" >&2
  return 1
}

# Get total VFs count on a node
function get_node_vfs_count() {
  local node_name=$1
  ssh_to_node "$node_name" "cat /sys/bus/pci/devices/*/sriov_numvfs 2>/dev/null | awk '{s+=\$1} END {print s}'" 2>/dev/null | tr -d '\r' || echo "0"
}

# Wait for allocatable resources to appear
function wait_allocatable_resource() {
  local node_name=$1
  local expected_value=$2

  sriov_components::wait_allocatable_resource "$node_name" "$SRIOVDP_RESOURCE_PREFIX/$SRIOVDP_RESOURCE_NAME" "$expected_value"
}

# Main execution
echo "===== Starting SR-IOV Cluster Configuration ====="

# Get worker nodes
worker_nodes=$(_kubectl get nodes -l node-role.kubernetes.io/worker -o custom-columns=:.metadata.name --no-headers)
worker_nodes_array=($worker_nodes)
worker_nodes_count=${#worker_nodes_array[@]}

if [ "$worker_nodes_count" -eq 0 ]; then
  echo "FATAL: no worker nodes found" >&2
  exit 1
fi

echo "Found $worker_nodes_count worker node(s): ${worker_nodes_array[*]}"

start_virtio_vf_vlan_server

# Configure VFs on each worker node
for node in "${worker_nodes_array[@]}"; do
  configure_node_vfs "$node"
  configure_node_virtio_sriov_compat "$node"
done

echo "===== SR-IOV VF Configuration Complete ====="
echo ""
echo "Node SR-IOV Status:"
for node in "${worker_nodes_array[@]}"; do
  vf_count=$(get_node_vfs_count "$node")
  echo "  $node: $vf_count VFs configured"
done

echo ""
if [[ "$KUBEVIRT_USE_DRA" != "true" ]]; then
  echo ""
  echo "===== Deploying SR-IOV Device Plugin ====="
  sriov_components::deploy \
    "$VFS_DRIVER" \
    "$SRIOVDP_VENDOR" \
    "$SRIOVDP_DEVICE" \
    "$SRIOVDP_RESOURCE_PREFIX" "$SRIOVDP_RESOURCE_NAME" \
    "$SRIOV_NODE_LABEL_KEY" "$SRIOV_NODE_LABEL_VALUE"

  echo ""
  echo "===== Waiting for Allocatable Resources ====="
  # Verify that each sriov capable node has sriov VFs allocatable resource
  for node in "${worker_nodes_array[@]}"; do
    wait_allocatable_resource "$node" "$VFS_COUNT" || exit 1
  done
else
  echo ""
  echo "===== Deploying SR-IOV DRA Driver ====="
  sriov_components::deploy_dra
fi

echo ""
echo "===== Waiting for All Pods to be Ready ====="
sriov_components::wait_pods_ready

echo ""
echo "===== SR-IOV Cluster Configuration Complete ====="
_kubectl get nodes -l "$SRIOV_NODE_LABEL"
_kubectl get pods -n sriov 2>/dev/null || echo "SR-IOV namespace not found (expected if using DRA)"
