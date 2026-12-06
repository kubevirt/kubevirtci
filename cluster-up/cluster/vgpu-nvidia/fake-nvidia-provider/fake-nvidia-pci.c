// SPDX-License-Identifier: GPL-2.0
/* Shared PCI front-end for the fake NVIDIA mdev provider. */
#include <linux/init.h>
#include <linux/module.h>
#include <linux/pci.h>

#include "fake-nvidia-provider.h"

#define FAKE_NVIDIA_VENDOR_ID 0x10de
#define FAKE_NVIDIA_MDEV_DEVICE_ID 0x1eb8
static const struct pci_device_id fake_nvidia_pci_ids[] = {
	{ PCI_DEVICE(FAKE_NVIDIA_VENDOR_ID, FAKE_NVIDIA_MDEV_DEVICE_ID) },
	{ }
};
MODULE_DEVICE_TABLE(pci, fake_nvidia_pci_ids);

static int fake_nvidia_probe(struct pci_dev *pdev,
			     const struct pci_device_id *id)
{
	return fake_vgpu_mdev_pci_probe(pdev, id);
}

static void fake_nvidia_remove(struct pci_dev *pdev)
{
	fake_vgpu_mdev_pci_remove(pdev);
}

static struct pci_driver fake_nvidia_pci_driver = {
	.name = FAKE_NVIDIA_PCI_DRIVER_NAME,
	.id_table = fake_nvidia_pci_ids,
	.probe = fake_nvidia_probe,
	.remove = fake_nvidia_remove,
	.driver_managed_dma = true,
};

static int __init fake_nvidia_provider_init(void)
{
	int ret;

	ret = fake_vgpu_mdev_register();
	if (ret)
		return ret;

	ret = pci_register_driver(&fake_nvidia_pci_driver);
	if (ret)
		fake_vgpu_mdev_unregister();

	return ret;
}

static void __exit fake_nvidia_provider_exit(void)
{
	pci_unregister_driver(&fake_nvidia_pci_driver);
	fake_vgpu_mdev_unregister();
}

module_init(fake_nvidia_provider_init);
module_exit(fake_nvidia_provider_exit);

MODULE_DESCRIPTION("Synthetic NVIDIA mdev provider");
MODULE_LICENSE("GPL");
