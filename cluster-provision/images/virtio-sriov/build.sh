#!/bin/bash

set -euo pipefail

if [[ $# -lt 2 || $# -gt 3 ]]; then
  echo "Usage: $0 PATCHED_QEMU_BINARY OUTPUT_IMAGE [BASE_IMAGE]" >&2
  exit 1
fi

script_dir=$(dirname "$(realpath "$0")")
repo_dir=$(realpath "$script_dir/../../..")
qemu_binary=$(realpath "$1")
test -x "$qemu_binary"
context=$(mktemp -d)
trap 'rm -rf "$context"' EXIT
install -m 0755 "$qemu_binary" "$context/qemu-kvm"
install -m 0755 "$repo_dir/cluster-provision/centos10/scripts/vm.sh" "$context/vm.sh"
"${KUBEVIRTCI_RUNTIME:-podman}" build \
  --build-arg "BASE_IMAGE=${3:-quay.io/kubevirtci/k8s-1.37:sriov-poc-slim}" \
  -f "$script_dir/Containerfile" -t "$2" "$context"
