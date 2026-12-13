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
static DEFINE_MUTEX(vf_mac_lock);
static DEFINE_SPINLOCK(vf_mac_state_lock);
static DECLARE_COMPLETION(vf_mac_completion);
static u32 vf_mac_request_sequence;
static int vf_mac_request_result;
static DEFINE_MUTEX(vf_vlan_lock);
static DEFINE_SPINLOCK(vf_vlan_state_lock);
static DECLARE_COMPLETION(vf_vlan_completion);
static u32 vf_vlan_request_sequence;
static int vf_vlan_request_result;

static ssize_t vf_mac_result_store(struct device *dev,
				   struct device_attribute *attr,
				   const char *buf, size_t count)
{
	unsigned long flags;
	u32 sequence;
	int result;

	if (sscanf(buf, "%u %d", &sequence, &result) != 2)
		return -EINVAL;

	spin_lock_irqsave(&vf_mac_state_lock, flags);
	if (sequence != vf_mac_request_sequence) {
		spin_unlock_irqrestore(&vf_mac_state_lock, flags);
		return -ESTALE;
	}
	vf_mac_request_result = result;
	spin_unlock_irqrestore(&vf_mac_state_lock, flags);
	complete(&vf_mac_completion);
	return count;
}
static DEVICE_ATTR_WO(vf_mac_result);

static ssize_t vf_vlan_result_store(struct device *dev,
				    struct device_attribute *attr,
				    const char *buf, size_t count)
{
	unsigned long flags;
	u32 sequence;
	int result;

	if (sscanf(buf, "%u %d", &sequence, &result) != 2)
		return -EINVAL;
	spin_lock_irqsave(&vf_vlan_state_lock, flags);
	if (sequence != vf_vlan_request_sequence) {
		spin_unlock_irqrestore(&vf_vlan_state_lock, flags);
		return -ESTALE;
	}
	vf_vlan_request_result = result;
	spin_unlock_irqrestore(&vf_vlan_state_lock, flags);
	complete(&vf_vlan_completion);
	return count;
}
static DEVICE_ATTR_WO(vf_vlan_result);

static struct attribute *compat_attrs[] = {
	&dev_attr_vf_mac_result.attr,
	&dev_attr_vf_vlan_result.attr,
	NULL,
};

static const struct attribute_group compat_attr_group = {
	.attrs = compat_attrs,
};

/*
 * An emulated virtio VF has no PF firmware to apply ndo_set_vf_mac. Temporarily
 * bind its PCI function to virtio-pci so virtio_net can program the address
 * through the control queue, then return it to vfio-pci for passthrough.
 * Driver probe and removal may register a netdev, so drop RTNL while rebinding.
 */
static int program_vf_mac(struct pci_dev *pf_pdev, int vf, const u8 *mac)
{
	struct pci_dev *vf_pdev;
	char sequence_env[48], bdf_env[48], mac_env[64];
	char *envp[] = { sequence_env, bdf_env, mac_env, NULL };
	unsigned long flags;
	unsigned long waited;
	u32 sequence;
	int err;
	int devfn;

	ASSERT_RTNL();
	if (!mutex_trylock(&vf_mac_lock))
		return -EBUSY;

	devfn = pci_iov_virtfn_devfn(pf_pdev, vf);
	vf_pdev = pci_get_domain_bus_and_slot(pci_domain_nr(pf_pdev->bus),
					      pf_pdev->bus->number, devfn);
	if (!vf_pdev) {
		err = -ENODEV;
		goto out_unlock;
	}
	if (!vf_pdev->is_virtfn || vf_pdev->physfn != pf_pdev ||
	    pci_iov_vf_id(vf_pdev) != vf) {
		err = -ENODEV;
		goto out_put;
	}

	if (!vf_pdev->dev.driver ||
	    strcmp(vf_pdev->dev.driver->name, "vfio-pci")) {
		err = -EBUSY;
		goto out_put;
	}

	spin_lock_irqsave(&vf_mac_state_lock, flags);
	sequence = ++vf_mac_request_sequence;
	vf_mac_request_result = -EINPROGRESS;
	reinit_completion(&vf_mac_completion);
	spin_unlock_irqrestore(&vf_mac_state_lock, flags);
	snprintf(sequence_env, sizeof(sequence_env),
		 "KUBEVIRT_CI_VF_MAC_SEQ=%u", sequence);
	snprintf(bdf_env, sizeof(bdf_env), "KUBEVIRT_CI_VF_MAC_BDF=%s",
		 pci_name(vf_pdev));
	snprintf(mac_env, sizeof(mac_env), "KUBEVIRT_CI_VF_MAC=%pM", mac);

	rtnl_unlock();
	err = kobject_uevent_env(&pf_netdev->dev.kobj, KOBJ_CHANGE, envp);
	if (!err) {
		waited = wait_for_completion_timeout(&vf_mac_completion,
						     msecs_to_jiffies(30000));
		if (!waited)
			err = -ETIMEDOUT;
		else {
			spin_lock_irqsave(&vf_mac_state_lock, flags);
			err = vf_mac_request_result ? -EIO : 0;
			spin_unlock_irqrestore(&vf_mac_state_lock, flags);
		}
	}
	rtnl_lock();
	if (err)
		dev_err(&vf_pdev->dev, "VF MAC programming failed: %d\n", err);
out_put:
	pci_dev_put(vf_pdev);
out_unlock:
	mutex_unlock(&vf_mac_lock);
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
	struct pci_dev *pdev;
	char sequence_env[48], vf_env[48], vlan_env[48];
	char *envp[] = { sequence_env, vf_env, vlan_env, NULL };
	unsigned long flags, waited;
	u32 sequence;
	int err;

	if (!dev->dev.parent || !dev_is_pci(dev->dev.parent))
		return -EOPNOTSUPP;

	pdev = to_pci_dev(dev->dev.parent);
	if (vf < 0 || vf >= vf_count || vf >= pci_num_vf(pdev))
		return -EINVAL;

	if (vlan > 4094 || qos != 0 || vlan_proto != htons(ETH_P_8021Q))
		return -EOPNOTSUPP;

	rtnl_unlock();
	mutex_lock(&vf_vlan_lock);
	spin_lock_irqsave(&vf_vlan_state_lock, flags);
	sequence = ++vf_vlan_request_sequence;
	vf_vlan_request_result = -EINPROGRESS;
	reinit_completion(&vf_vlan_completion);
	spin_unlock_irqrestore(&vf_vlan_state_lock, flags);
	snprintf(sequence_env, sizeof(sequence_env),
		 "KUBEVIRT_CI_VF_VLAN_SEQ=%u", sequence);
	snprintf(vf_env, sizeof(vf_env), "KUBEVIRT_CI_VF_VLAN_VF=%d", vf);
	snprintf(vlan_env, sizeof(vlan_env), "KUBEVIRT_CI_VF_VLAN=%u", vlan);
	err = kobject_uevent_env(&pf_netdev->dev.kobj, KOBJ_CHANGE, envp);
	if (!err) {
		waited = wait_for_completion_timeout(&vf_vlan_completion,
						     msecs_to_jiffies(10000));
		if (!waited)
			err = -ETIMEDOUT;
		else {
			spin_lock_irqsave(&vf_vlan_state_lock, flags);
			err = vf_vlan_request_result ? -EIO : 0;
			spin_unlock_irqrestore(&vf_vlan_state_lock, flags);
		}
	}
	mutex_unlock(&vf_vlan_lock);
	rtnl_lock();
	if (err) {
		dev_err(&pdev->dev, "VF %d VLAN %u bridge update failed: %d\n",
			vf, vlan, err);
		return err < 0 ? err : -EIO;
	}
	vf_vlans[vf] = vlan;
	return 0;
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
