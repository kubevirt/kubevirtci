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

set -ex

NUM_NODES=${NUM_NODES-1}
NUM_SECONDARY_NICS=${NUM_SECONDARY_NICS:-0}

ip link add br0 type bridge
echo 0 > /proc/sys/net/ipv6/conf/br0/disable_ipv6
echo 1 > /proc/sys/net/ipv4/ip_forward
echo 1 > /proc/sys/net/ipv6/conf/all/forwarding
ip link set dev br0 up
ip addr add dev br0 192.168.66.02/24
ip -6 addr add fd00::1/64 dev br0

ip link add br-sriov type bridge
ip link set dev br-sriov up

# Create secondary networks
for snet in $(seq 1 ${NUM_SECONDARY_NICS}); do
  ip link add br${snet} type bridge
  ip link set dev br${snet} up
done

for i in $(seq 1 ${NUM_NODES}); do
  n="$(printf "%02d" ${i})"
  ip tuntap add dev tap${n} mode tap user $(whoami)
  ip link set tap${n} master br0
  ip link set dev tap${n} up
  DHCP_HOSTS="${DHCP_HOSTS} --dhcp-host=52:55:00:d1:55:${n},192.168.66.1${n},[fd00::1${n}],node${n},infinite"

  ip tuntap add dev tap-sriov${n} mode tap user $(whoami)
  ip link set tap-sriov${n} master br-sriov
  ip link set dev tap-sriov${n} up

  for s in $(seq 1 ${NUM_SECONDARY_NICS}); do
    tap_name=stap$(($i - 1))-$(($s - 1))
    ip tuntap add dev $tap_name mode tap user $(whoami)
    ip link set $tap_name master br${s}
    ip link set dev $tap_name up
  done
done

# Make sure that all VMs can reach the internet
iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
iptables -A FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
iptables -A FORWARD -i br0 -o eth0 -j ACCEPT
ip6tables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
ip6tables -A FORWARD -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
ip6tables -A FORWARD -i br0 -o eth0 -j ACCEPT

exec dnsmasq --interface=br0 --enable-ra --dhcp-option=option6:dns-server,[::] -d ${DHCP_HOSTS} --dhcp-range=192.168.66.10,192.168.66.200,infinite --dhcp-range=::10,::200,constructor:br0,static
