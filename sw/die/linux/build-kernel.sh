#!/bin/sh
# Linux 6.12 for the die's two clusters, the host and the die controllers
# (spec 6.1, 7.5). One kernel for both: what differs is the device tree
# (gen_dts.py, embedded in each cluster's OpenSBI) and the initramfs, which the
# testbench loads beside the kernel (linux,initrd-start in the device tree).
#
#   sw/die/linux/build-kernel.sh [WORKDIR]     (default build/die-linux)
#
# Starts from the unit's configuration (sw/unit/linux/brians_defconfig, the
# same slimming as sw/unit/linux/build.sh) with no built-in initramfs, and adds
# the die's drivers (driver/bsc_die.c: the units, the link to BriansArch). Needs riscv64-linux-gnu-gcc, git, flex, bison, bc.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
W=$(mkdir -p "${1:-$ROOT/build/die-linux}" && cd "${1:-$ROOT/build/die-linux}" && pwd)
J=$(nproc)
X=riscv64-linux-gnu-
[ -d "$W/linux" ] || git clone --depth 1 --branch v6.12 https://github.com/torvalds/linux "$W/linux"
cp "$HERE/driver/bsc_die.c" "$HERE/driver/bsc_die.h" "$HERE/pcie_rc/brians_pcie_rc.c" "$W/linux/drivers/misc/"
for o in bsc_die brians_pcie_rc; do
    grep -q "+= $o.o" "$W/linux/drivers/misc/Makefile" || echo "obj-y += $o.o" >> "$W/linux/drivers/misc/Makefile"
done
mkdir -p "$W/kbuild"
cp "$ROOT/sw/unit/linux/brians_defconfig" "$W/kbuild/.config"
C="$W/linux/scripts/config --file $W/kbuild/.config"
$C --set-str INITRAMFS_SOURCE "" -e BLK_DEV_INITRD -e RD_GZIP -d RD_BZIP2 -d RD_LZMA -d RD_XZ -d RD_LZO -d RD_LZ4 -d RD_ZSTD \
   -d EFI -d RISCV_ISA_V -d DEBUG_KERNEL -d DEBUG_BUGVERBOSE \
   --set-val NR_CPUS 17 -d DEVMEM -e SIFIVE_PLIC \
   -d LEGACY_PTYS -d UNIX98_PTYS -d INPUT -d HID -e BASE_SMALL \
   --set-val SERIAL_8250_NR_UARTS 1 --set-val SERIAL_8250_RUNTIME_UARTS 1
make -s -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=$X olddefconfig
make -s -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=$X -j"$J" Image
ls -l "$W/kbuild/arch/riscv/boot/Image"
