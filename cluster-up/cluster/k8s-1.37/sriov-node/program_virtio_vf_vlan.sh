#!/bin/bash

set -euo pipefail

sequence=${1:?request sequence is required}
vf=${2:?VF index is required}
vlan=${3:?VLAN ID is required}
printf '%s %s %s\n' "$sequence" "$vf" "$vlan" > /run/kubevirtci-virtio-vf-vlan.fifo
