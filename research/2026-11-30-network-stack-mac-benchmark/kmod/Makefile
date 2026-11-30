obj-m += shortframe.o
all:
	make -C /lib/modules/$(shell uname -r)/build M=$(CURDIR) modules
