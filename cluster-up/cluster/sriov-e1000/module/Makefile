# SPDX-License-Identifier: Apache-2.0
obj-m += kubevirtci_e1000.o
kubevirtci_e1000-y := pci.o pf.o

KDIR ?= /lib/modules/$(shell uname -r)/build

.PHONY: all clean
all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) W=1 modules
clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
