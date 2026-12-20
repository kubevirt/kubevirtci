/* SPDX-License-Identifier: (Apache-2.0 OR GPL-2.0-only) */
#ifndef KUBEVIRTCI_TESTNIC_H
#define KUBEVIRTCI_TESTNIC_H

#include <linux/etherdevice.h>
#include <linux/mutex.h>
#include <linux/pci.h>
#include <linux/unaligned.h>

#if !defined(CONFIG_X86_64) || !defined(CONFIG_PCI_IOV)
#error "kubevirtci_e1000 requires x86_64 and CONFIG_PCI_IOV"
#endif

/* Host IDs are synthetic. The VFIO backend supplies the guest's Intel IDs. */
#define TN_VENDOR 0xe1a5
#define TN_PF_ID 0x1000
#define TN_VF_ID 0x100e
#define TN_DOMAIN 0xfacb
#define TN_MAX_VFS 7

struct tn_policy {
	u8 mac[ETH_ALEN];
	u16 vlan;
	u32 link_state;
};

extern struct mutex tn_lock;
extern struct tn_policy tn_policy[TN_MAX_VFS];
extern struct net_device *tn_pf;
extern unsigned int tn_num_vfs;

int tn_pf_register(void);
void tn_pf_unregister(void);
int tn_pf_attach(struct pci_dev *pdev);
void tn_pf_detach(struct pci_dev *pdev);

#endif
