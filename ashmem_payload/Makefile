# Out-of-tree build for the ashmem kernel module (ashmem_linux.ko).
#
# Build (against a configured sm8550 mainline kernel tree):
#   make -C /root/sm8550 KBUILD_MODPOST_WARN=1 M=$PWD modules
#
# The .ko is named ashmem_linux (matches Android's historical module name).
# See README.md for why this module exists and how it is patched.
obj-m := ashmem_linux.o
ashmem_linux-y := ashmem.o
ccflags-y += -I$(src)
