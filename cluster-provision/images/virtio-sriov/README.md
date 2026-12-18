# Provider QEMU for virtio SR-IOV

The node MAC helper programs a VF through `virtio_net`. QEMU 10.1 resets that
MAC to its command-line default during subsequent VF resets. The patch in
this directory adds `sriov-vf=on` to preserve the programmed MAC. It does not
replace the node MAC helper or the VF's `iommu_platform=on` setting.

Apply `preserve-vf-mac.patch` to QEMU v10.1.0 (commit
`f8b2f64e2336a28bf0d50b6ef8a7d8c013e9bcf3`) and build
`qemu-system-x86_64` for the provider's architecture and libraries. Then run
from this repository:

```bash
cluster-provision/images/virtio-sriov/build.sh \
  /path/to/qemu/build/qemu-system-x86_64 \
  quay.io/kubevirtci/k8s-1.37:sriov-fixed-slim \
  quay.io/kubevirtci/k8s-1.37:sriov-poc-slim
```

The build copies the supplied binary and the current CentOS 10 `vm.sh` into
the provider. It keeps the distribution binary for libguestfs and installs
the firmware links needed by the upstream binary. No binary is checked in,
and the script does not push the image. The base provider image must already
contain the virtio SR-IOV topology and its runtime dependencies.

Select the result with `KUBEVIRTCI_CONTAINER_SUFFIX=sriov-fixed` and
`KUBEVIRT_SLIM=true` when starting the `k8s-1.37` provider.
