#!/bin/bash

set -euo pipefail

# SR-IOV CNI restores the PF-reported original VF MAC on DEL. Zero is not a
# usable virtio_net MAC, so assign each VF a stable baseline before CNI runs.
IFS=: read -r pf0 pf1 pf2 pf3 pf4 pf5 < /sys/class/net/sriov0/address
vf_count=$(cat /sys/class/net/sriov0/device/sriov_numvfs)
(( vf_count > 0 && vf_count < 255 ))

for ((vf = 0; vf < vf_count; vf++)); do
  printf -v baseline_mac '02:%s:%s:%s:%s:%02x' \
    "$pf2" "$pf3" "$pf4" "$pf5" "$((vf + 1))"
  ip link set dev sriov0 vf "$vf" mac "$baseline_mac"
done
