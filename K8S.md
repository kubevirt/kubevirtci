# [kubevirtci](README.md): Getting Started with a multi-node Kubernetes Provider                              
                                                                                      
Download this repo                                                                    
```                                                                                   
git clone https://github.com/kubevirt/kubevirtci.git                                  
cd kubevirtci                                                                         
```                                                                                   
                                                                                      
Start a multi-node k8s cluster with one secondary NIC (eth0 + eth1).
`KUBEVIRT_NUM_SECONDARY_NICS` creates the NICs;
`KUBEVIRT_SECONDARY_IFACES_TO_BRIDGE` / `KUBEVIRT_SECONDARY_IFACES_TO_IP` only configure them.
Configuring ethN requires `KUBEVIRT_NUM_SECONDARY_NICS >= N`.

Secondary NICs advertise `VIRTIO_F_IOMMU_PLATFORM` (`iommu_platform=on`), so the
guest can bind them to `vfio-pci` and drive them from userspace, e.g. with DPDK.

`KUBEVIRT_SECONDARY_IFACES_TO_BRIDGE=eth1` creates bridge `br1` and enslaves `eth1` to it
(`br1` is the master, `eth1` is the slave):
```
export KUBEVIRT_NUM_NODES=2 KUBEVIRT_NUM_SECONDARY_NICS=1 KUBEVIRT_SECONDARY_IFACES_TO_BRIDGE=eth1
make cluster-up
```

A secondary interface may instead be given an address of its own. Each ethN sits one
subnet further than eth0's 192.168.66.0/24 lease, so on node01:
eth0 → 192.168.66.101, eth1 → 192.168.67.101, eth2 → 192.168.68.101
(and likewise fd00::101, fd00:1::101, fd00:2::101).
```
export KUBEVIRT_NUM_NODES=2 KUBEVIRT_NUM_SECONDARY_NICS=2 KUBEVIRT_SECONDARY_IFACES_TO_BRIDGE=eth1 KUBEVIRT_SECONDARY_IFACES_TO_IP=eth2
make cluster-up
```

Note:
Interfaces that are neither listed in KUBEVIRT_SECONDARY_IFACES_TO_BRIDGE nor in KUBEVIRT_SECONDARY_IFACES_TO_IP will remain
unconfigured.

Prepare the cluster for software SR-IOV, with device plugin:
(x86_64 only; use a provider rebuilt from this branch and matching kernel-devel)
```
export KUBEVIRT_PROVIDER=k8s-1.37
export KUBEVIRT_WITH_CNAO=true
export KUBEVIRT_WITH_SRIOV=true
make cluster-up
```
When enabled, cluster-up installs Multus CNI, builds the out-of-tree software
SR-IOV module against each worker's running kernel, and creates seven VFs by
default (`VFS_COUNT=1..7`). Stock QEMU assigns them through VFIO; the VMI uses
its existing e1000 driver. No kernel, QEMU or guest-driver patch is needed.
The module exposes `sriov0`, owns VF MAC/VLAN policy, and switches traffic
between same-node VFs. It does not provide inter-node SR-IOV connectivity.
Dedicated software-SR-IOV nodes are required: the module owns the `vfio-pci`
driver name and cannot share a node with the native driver. See the
[module documentation](cluster-up/cluster/sriov-e1000/README.md) for standalone
validation and provider-image preparation.

To build and install the fake vGPU mediated-device driver on worker nodes during cluster-up:
(This requires `KUBEVIRT_PROVIDER` `k8s-1.37` or newer)
```
export KUBEVIRT_WITH_VGPU_MDEV=true
make cluster-up
```

Optional: to use DRA path in SR-IOV setup, add this before cluster-up:
```
export KUBEVIRT_USE_DRA=true
```
                                                                                      
Stop k8s cluster                                                                      
```
make cluster-down                                                                     
```

Use provider's kubectl client with kubectl.sh wrapper script               
```
export KUBEVIRTCI_TAG=`curl -L -Ss https://storage.googleapis.com/kubevirt-prow/release/kubevirt/kubevirtci/latest`
cluster-up/kubectl.sh get nodes                                            
cluster-up/kubectl.sh get pods --all-namespaces                            
```                                                                        
                                                                           
Use your own kubectl client by defining the KUBECONFIG environment variable
```
export KUBECONFIG=$(cluster-up/kubeconfig.sh)

kubectl get nodes
kubectl apply -f <some file>
```

## Global kubeconfig location

If you want the kubeconfig to be automatically copied to a specific location after cluster startup,
you can set the `GLOBAL_KUBECONFIG` environment variable:

```bash
export GLOBAL_KUBECONFIG=/path/to/your/kubeconfig
make cluster-up
```

SSH into a node                                                            
```                                                                        
cluster-up/ssh.sh node01                                                   
```                                                                        

Start single stack IPv6 cluster
```
export KUBEVIRT_SINGLE_STACK=true KUBEVIRT_PROVIDER=k8s-1.33
make cluster-up
```

## Attach to node console with screen and pty
```                                                  
# Attach to node01 console                           
docker exec -it ${KUBEVIRT_PROVIDER}-node01 screen /dev/pts/0
```                                                 
Use `cloud-user:cloud-user` or `root:root` to login.
Note: it is sometimes `/dev/pts/1` or `/dev/pts/2`, try them in case you don't get a prompt.

Make sure you don't leave open screens, else the next screen will be messed up.  
`screen -ls` shows the open screens.  
`screen -XS <session-id> quit` closes an open session.
Close all zombies and shutdown screen gracefully if you plan to open a new one instead.
Ctrl+A and Ctrl+D will detach your screen session and `screen -r <session-id>` reattach to a detached screen session.

## Container image cache
In order to have a local cache of container images:
1. Run your proxy (see for example https://github.com/rpardini/docker-registry-proxy)
2. Get the IP:PORT of the proxy and run `export KUBEVIRTCI_PROXY=http://<IP>:<PORT>`
3. Run `cluster-up` flow as usual
