// SPDX-License-Identifier: GPL-2.0-only

#include <linux/device.h>
#include <linux/completion.h>
#include <linux/etherdevice.h>
#include <linux/if_arp.h>
#include <linux/if_ether.h>
#include <linux/if_link.h>
#include <linux/if_vlan.h>
#include <linux/jiffies.h>
#include <linux/kobject.h>
#include <linux/mutex.h>
#include <linux/module.h>
#include <linux/netdevice.h>
#include <linux/pci.h>
#include <linux/rtnetlink.h>
#include <linux/spinlock.h>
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
static u8 (*vf_macs)[ETH_ALEN];
static bool *vf_mac_set;
static u16 *vf_vlans;
/* One synchronous control request per PF; the agent runs outside udev. */
static DEFINE_MUTEX(vf_request_lock);
static DEFINE_SPINLOCK(vf_result_lock);
static DECLARE_COMPLETION(vf_completion);
static u32 vf_sequence;
static int vf_result;

static ssize_t vf_result_store(struct device *dev,
			       struct device_attribute *attr,
			       const char *buf, size_t count)
{
	unsigned long flags;
	u32 sequence;
	int result;

	if (sscanf(buf, "%u %d", &sequence, &result) != 2 ||
	    (result != 0 && result != 1))
		return -EINVAL;
	spin_lock_irqsave(&vf_result_lock, flags);
	if (sequence != vf_sequence || vf_result != -EINPROGRESS) {
		spin_unlock_irqrestore(&vf_result_lock, flags);
		return -ESTALE;
	}
	vf_result = result;
	/* Keep sequence validation and completion atomic with the next request. */
	complete(&vf_completion);
	spin_unlock_irqrestore(&vf_result_lock, flags);
	return count;
}
static DEVICE_ATTR_WO(vf_result);

static struct attribute *compat_attrs[] = {
	&dev_attr_vf_result.attr,
	NULL,
};

static const struct attribute_group compat_attr_group = {
	.attrs = compat_attrs,
};

static int request_vf_update(const char *action, const char *arg1,
			     const char *arg2, unsigned int timeout_ms)
{
	char seq_env[48], action_env[48], arg1_env[64], arg2_env[64];
	char *envp[] = { seq_env, action_env, arg1_env, arg2_env, NULL };
	unsigned long flags;
	u32 sequence;
	int err;

	ASSERT_RTNL();
	/* MAC programming probes/removes a netdev, so it must acquire RTNL. */
	rtnl_unlock();
	mutex_lock(&vf_request_lock);
	spin_lock_irqsave(&vf_result_lock, flags);
	sequence = ++vf_sequence;
	vf_result = -EINPROGRESS;
	reinit_completion(&vf_completion);
	spin_unlock_irqrestore(&vf_result_lock, flags);

	snprintf(seq_env, sizeof(seq_env), "KUBEVIRT_CI_VF_SEQ=%u", sequence);
	snprintf(action_env, sizeof(action_env), "KUBEVIRT_CI_VF_ACTION=%s", action);
	snprintf(arg1_env, sizeof(arg1_env), "KUBEVIRT_CI_VF_ARG1=%s", arg1);
	snprintf(arg2_env, sizeof(arg2_env), "KUBEVIRT_CI_VF_ARG2=%s", arg2);
	err = kobject_uevent_env(&pf_netdev->dev.kobj, KOBJ_CHANGE, envp);
	if (!err && !wait_for_completion_timeout(&vf_completion,
					       msecs_to_jiffies(timeout_ms)))
		err = -ETIMEDOUT;
	spin_lock_irqsave(&vf_result_lock, flags);
	if (!err)
		err = vf_result ? -EIO : 0;
	vf_result = err;
	spin_unlock_irqrestore(&vf_result_lock, flags);
	rtnl_lock();
	mutex_unlock(&vf_request_lock);
	if (err)
		netdev_err(pf_netdev, "VF %s request failed: %d\n", action, err);
	return err;
}

/*
 * An emulated virtio VF has no PF firmware to apply ndo_set_vf_mac. Temporarily
 * bind its PCI function to virtio-pci so virtio_net can program the address
 * through the control queue, then return it to vfio-pci for passthrough.
 * Driver probe and removal may register a netdev, so drop RTNL while rebinding.
 */
static int program_vf_mac(struct pci_dev *pf_pdev, int vf, const u8 *mac)
{
	struct pci_dev *vf_pdev;
	char address[18];
	int devfn = pci_iov_virtfn_devfn(pf_pdev, vf);
	int err = -ENODEV;

	vf_pdev = pci_get_domain_bus_and_slot(pci_domain_nr(pf_pdev->bus),
					      pf_pdev->bus->number, devfn);
	if (!vf_pdev)
		return -ENODEV;
	if (!vf_pdev->is_virtfn || vf_pdev->physfn != pf_pdev ||
	    pci_iov_vf_id(vf_pdev) != vf)
		goto out_put;
	if (!vf_pdev->dev.driver ||
	    strcmp(vf_pdev->dev.driver->name, "vfio-pci")) {
		err = -EBUSY;
		goto out_put;
	}
	snprintf(address, sizeof(address), "%pM", mac);
	err = request_vf_update("mac", pci_name(vf_pdev), address, 30000);
out_put:
	pci_dev_put(vf_pdev);
	return err;
}

/*
 * The emulated PF and VFs are separate virtio-net functions. The virtio-net
 * driver does not expose VF management state, but SR-IOV CNI requires a VF
 * entry to exist when it reads the PF's netlink VF list. This reports the VF
 * index and applies requested MACs through the VF's virtio_net control queue.
 *
 * CNI sends a VLAN request for each NAD. Relay it to the provider's bridge
 * controller and report the applied VLAN through netlink. CNI sets a VF's MAC
 * when requested, and the value is retained for netlink reads. Other VF
 * controls remain unsupported until an E2E test demonstrates they are needed.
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
	info->vlan = vf_vlans[vf];
	info->qos = 0;
	info->vlan_proto = htons(ETH_P_8021Q);
	if (vf_mac_set[vf])
		ether_addr_copy(info->mac, vf_macs[vf]);
	else
		eth_zero_addr(info->mac);
	return 0;
}

static int compat_set_vf_mac(struct net_device *dev, int vf, u8 *mac)
{
	struct pci_dev *pdev;
	int err;

	if (!dev->dev.parent || !dev_is_pci(dev->dev.parent))
		return -EOPNOTSUPP;

	pdev = to_pci_dev(dev->dev.parent);
	if (vf < 0 || vf >= vf_count || vf >= pci_num_vf(pdev))
		return -EINVAL;
	if (!mac || !is_valid_ether_addr(mac))
		return -EINVAL;

	err = program_vf_mac(pdev, vf, mac);
	if (err)
		return err;

	ether_addr_copy(vf_macs[vf], mac);
	vf_mac_set[vf] = true;
	return 0;
}

static int compat_set_vf_vlan(struct net_device *dev, int vf, u16 vlan,
			      u8 qos, __be16 vlan_proto)
{
	char vf_arg[12], vlan_arg[6];
	int err;

	if (vf < 0 || vf >= vf_count || vf >= pci_num_vf(pf_pci_dev))
		return -EINVAL;
	if (vlan > 4094 || qos != 0 || vlan_proto != htons(ETH_P_8021Q))
		return -EOPNOTSUPP;
	snprintf(vf_arg, sizeof(vf_arg), "%d", vf);
	snprintf(vlan_arg, sizeof(vlan_arg), "%u", vlan);
	err = request_vf_update("vlan", vf_arg, vlan_arg, 10000);
	if (!err)
		vf_vlans[vf] = vlan;
	return err;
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
	vf_macs = kcalloc(vf_count, sizeof(*vf_macs), GFP_KERNEL);
	vf_mac_set = kcalloc(vf_count, sizeof(*vf_mac_set), GFP_KERNEL);
	vf_vlans = kcalloc(vf_count, sizeof(*vf_vlans), GFP_KERNEL);
	if (!vf_macs || !vf_mac_set || !vf_vlans) {
		kfree(vf_macs);
		kfree(vf_mac_set);
		kfree(vf_vlans);
		vf_macs = NULL;
		vf_mac_set = NULL;
		vf_count = 0;
		put_device(virtio_parent);
		pci_dev_put(pf_pci_dev);
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return -ENOMEM;
	}
	original_netdev_ops = pf_netdev->netdev_ops;
	compat_netdev_ops = kmemdup(original_netdev_ops,
					    sizeof(*compat_netdev_ops), GFP_KERNEL);
	if (!compat_netdev_ops) {
		kfree(vf_macs);
		kfree(vf_mac_set);
		kfree(vf_vlans);
		vf_macs = NULL;
		vf_mac_set = NULL;
		vf_count = 0;
		put_device(virtio_parent);
		pci_dev_put(pf_pci_dev);
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return -ENOMEM;
	}
	compat_netdev_ops->ndo_get_vf_config = compat_get_vf_config;
	compat_netdev_ops->ndo_set_vf_mac = compat_set_vf_mac;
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
		kfree(vf_macs);
		kfree(vf_mac_set);
		kfree(vf_vlans);
		vf_macs = NULL;
		vf_mac_set = NULL;
		vf_count = 0;
		put_device(virtio_parent);
		pci_dev_put(pf_pci_dev);
		dev_put(pf_netdev);
		pf_netdev = NULL;
		return err;
	}
	err = sysfs_create_group(&pf_netdev->dev.kobj, &compat_attr_group);
	if (err) {
		device_move(&pf_netdev->dev, virtio_parent, DPM_ORDER_NONE);
		kfree(compat_netdev_ops);
		compat_netdev_ops = NULL;
		kfree(vf_macs);
		kfree(vf_mac_set);
		kfree(vf_vlans);
		vf_macs = NULL;
		vf_mac_set = NULL;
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

	sysfs_remove_group(&pf_netdev->dev.kobj, &compat_attr_group);
	rtnl_lock();
	pf_netdev->netdev_ops = original_netdev_ops;
	device_move(&pf_netdev->dev, virtio_parent, DPM_ORDER_NONE);
	rtnl_unlock();

	synchronize_net();
	kfree(compat_netdev_ops);
	kfree(vf_macs);
	kfree(vf_mac_set);
	kfree(vf_vlans);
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
