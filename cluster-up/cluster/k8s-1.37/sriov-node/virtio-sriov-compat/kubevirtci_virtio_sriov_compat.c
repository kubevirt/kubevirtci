// SPDX-License-Identifier: GPL-2.0-only

#include <linux/device.h>
#include <linux/etherdevice.h>
#include <linux/if_arp.h>
#include <linux/if_ether.h>
#include <linux/if_link.h>
#include <linux/if_vlan.h>
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/pci.h>
#include <linux/rtnetlink.h>
#include <linux/string.h>

#define DRIVER_NAME "kubevirtci_virtio_sriov_compat"

static char *interface_name = "sriov0";
module_param(interface_name, charp, 0444);
MODULE_PARM_DESC(interface_name, "PF netdev name to expose through PCI sysfs");

static struct net_device *pf_netdev;
static struct device *virtio_parent;
static struct pci_dev *pf_pci_dev;
static const struct net_device_ops *original_netdev_ops;
static struct net_device_ops *compat_netdev_ops;
static unsigned int vf_count;
/*
 * The emulated PF and VFs are separate virtio-net functions. The virtio-net
 * driver does not expose VF management state, but SR-IOV CNI requires a VF
 * entry to exist when it reads the PF's netlink VF list. This reports the VF
 * index and an unset MAC until VF MAC programming is installed.
 *
 * Only untagged VLAN requests are supported until the relay is installed.
 */
static int compat_get_vf_config(struct net_device *dev, int vf,
				struct ifla_vf_info *info)
{
	struct pci_dev *pdev;

	if (!dev->dev.parent || !dev_is_pci(dev->dev.parent))
		return -EOPNOTSUPP;

	pdev = to_pci_dev(dev->dev.parent);
	if (vf < 0 || vf >= vf_count || vf >= pci_num_vf(pdev))
		return -EINVAL;

	info->vf = vf;
	info->vlan = 0;
	info->qos = 0;
	info->vlan_proto = htons(ETH_P_8021Q);
	eth_zero_addr(info->mac);
	return 0;
}

static int compat_set_vf_vlan(struct net_device *dev, int vf, u16 vlan,
			      u8 qos, __be16 vlan_proto)
{
	/* CNI also sends VLAN-zero requests for untagged networks. */
	if (vf < 0 || vf >= vf_count)
		return -EINVAL;
	return vlan || qos || vlan_proto != htons(ETH_P_8021Q) ? -EOPNOTSUPP : 0;
}

static int prepare_pf_netdev(void)
{
	struct device *virtio_dev;
	struct pci_dev *pdev;
	int err;

	pf_netdev = dev_get_by_name(&init_net, interface_name);
	if (!pf_netdev)
		return -ENODEV;

	virtio_dev = pf_netdev->dev.parent;
	if (!virtio_dev || !virtio_dev->parent || !virtio_dev->bus ||
	    strcmp(virtio_dev->bus->name, "virtio") ||
	    !dev_is_pci(virtio_dev->parent)) {
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return -ENODEV;
	}

	pdev = to_pci_dev(virtio_dev->parent);
	if (pci_num_vf(pdev) < 1) {
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return -ENODEV;
	}

	virtio_parent = get_device(virtio_dev);
	pf_pci_dev = pci_dev_get(pdev);
	vf_count = pci_num_vf(pdev);
	original_netdev_ops = pf_netdev->netdev_ops;
	compat_netdev_ops = kmemdup(original_netdev_ops,
					    sizeof(*compat_netdev_ops), GFP_KERNEL);
	if (!compat_netdev_ops) {
		vf_count = 0;
		put_device(virtio_parent);
		pci_dev_put(pf_pci_dev);
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return -ENOMEM;
	}
	compat_netdev_ops->ndo_get_vf_config = compat_get_vf_config;
	compat_netdev_ops->ndo_set_vf_vlan = compat_set_vf_vlan;

	/*
	 * Reparent the netdev to its PCI PF. This makes the kernel expose the
	 * conventional PF/net/<ifname> and PF/device/sriov_numvfs/virtfn* paths
	 * consumed by SR-IOV CNI, and lets rtnetlink discover the PCI VF count.
	 */
	err = device_move(&pf_netdev->dev, &pdev->dev, DPM_ORDER_NONE);
	if (err) {
		kfree(compat_netdev_ops);
		compat_netdev_ops = NULL;
		vf_count = 0;
		put_device(virtio_parent);
		pci_dev_put(pf_pci_dev);
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return err;
	}

	pf_netdev->netdev_ops = compat_netdev_ops;
	pr_info(DRIVER_NAME ": exposed %s under PF %s with %d VFs\n",
		pf_netdev->name, pci_name(pdev), pci_num_vf(pdev));
	return 0;
}

static int __init virtio_sriov_compat_init(void)
{
	int err;

	rtnl_lock();
	err = prepare_pf_netdev();
	rtnl_unlock();
	if (err)
		pr_err(DRIVER_NAME ": unable to prepare PF netdev %s: %d\n",
		       interface_name, err);

	return err;
}

static void __exit virtio_sriov_compat_exit(void)
{
	if (!pf_netdev)
		return;

	rtnl_lock();
	pf_netdev->netdev_ops = original_netdev_ops;
	device_move(&pf_netdev->dev, virtio_parent, DPM_ORDER_NONE);
	rtnl_unlock();

	synchronize_net();
	kfree(compat_netdev_ops);
	put_device(virtio_parent);
	pci_dev_put(pf_pci_dev);
	dev_put(pf_netdev);
	pr_info(DRIVER_NAME ": restored %s to its virtio parent\n",
		interface_name);
}

module_init(virtio_sriov_compat_init);
module_exit(virtio_sriov_compat_exit);

MODULE_AUTHOR("KubeVirtCI");
MODULE_DESCRIPTION("SR-IOV CNI compatibility for emulated virtio-net PFs");
MODULE_LICENSE("GPL");
