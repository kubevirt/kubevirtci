# Software SR-IOV test NIC

This directory implements an x86_64-only, out-of-tree node module. It requires
neither a patched kernel nor a patched QEMU. The private PCI domain is `facb`,
separate from the existing fake GPU domain. Host PCI IDs are synthetic
`e1a5:1000` (PF) and `e1a5:100e` (VF).

The foundation exposes a PF netdev named `sriov0`, a real PCI SR-IOV capability,
and MAC, VLAN and link-state netlink controls. VFs are created through the
standard `sriov_numvfs` attribute. At this stage the module does not implement
guest networking and is not installed by cluster-up.

Build against the node's exact kernel development tree:

```sh
make -C module KDIR=/lib/modules/$(uname -r)/build
```

The initial target is the k8s-1.37 CentOS Stream 10 node kernel (6.12 with
distribution backports). Available local kernel headers can provide an
additional compilation check, but cannot establish node interoperability.

## Licensing

Installation scripts and build files use Apache-2.0. Original PF control glue
and its shared header are available under Apache-2.0 OR GPL-2.0-only; the GPL
alternative permits their use in this kernel module with GPL-only VFIO exports.
PCI/VFIO code adapted from GPL kernel/module code retains GPL-2.0-only. The
EEPROM implementation adapted from QEMU retains LGPL-2.1-or-later and its
upstream notices. See the individual source headers and the
[Linux kernel licensing rules](https://docs.kernel.org/process/license-rules.html).
