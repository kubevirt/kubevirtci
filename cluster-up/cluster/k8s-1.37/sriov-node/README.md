# Virtio SR-IOV control

The compatibility module supplies the PCI sysfs layout and PF netlink operations
expected by SR-IOV CNI. MAC and VLAN operations use one node agent:

1. The module releases RTNL, emits a sequenced kernel uevent and waits for a result.
2. `virtio_vf_agent.py` receives kernel uevents directly. For MAC requests it runs
   the VF driver-rebinding helper; for VLAN requests it contacts the provider's
   bridge controller.
3. The agent acknowledges through `sriov0/vf_result`. The module checks the
   sequence and updates its reported VF state only after success.

The agent's systemd readiness notification ensures it has subscribed before the
module initializes the VF MACs. A separate service is needed: udev restricts
network access, and SELinux confines kernel-launched helpers. This arrangement
works with SELinux enforcing and requires no custom SELinux policy.

The provider bridge controller remains necessary because VF tap ports live in
the provider network namespace. The node no longer needs udev forwarding rules,
a FIFO or a separate VLAN relay service. Use a fresh cluster when switching from
the earlier implementation so its retired services and rules are not retained.
