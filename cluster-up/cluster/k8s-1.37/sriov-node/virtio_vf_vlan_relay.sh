#!/bin/bash

set -u

fifo=/run/kubevirtci-virtio-vf-vlan.fifo
result=/sys/class/net/sriov0/vf_vlan_result

while true; do
  if IFS=' ' read -r sequence vf vlan < "$fifo"; then
    status=1
    if /usr/bin/curl --fail --silent --show-error --max-time 5 \
      --data-urlencode "vf=${vf}" --data-urlencode "vlan=${vlan}" \
      http://192.168.66.2:17401/vlan; then
      status=0
    fi
    printf '%s %s\n' "$sequence" "$status" > "$result" || true
  fi
done
