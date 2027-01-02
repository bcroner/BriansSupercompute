#!/bin/sh
# Build OpenSBI + Linux + a small BusyBox for a BriansSupercompute unit in
# its 8 MB of RAM, plus lanerun (drives lanes from user space).
#
#   [HBM_MB=64] sw/unit/linux/build.sh NL [WORKDIR]   (default NL 2, WORKDIR build/unit-linux)
#   make unit-sim UNIT_LANES=NL
#   obj_unitNL/Vunit +bin=WORKDIR/fw_payload.bin@0x80000000 +maxcycles=2000000000 +verbose \
#       '+input_after=# ' '+input=lanerun NL 0 & lanerun NL 1 & wait\n'
#
# What makes it fit in 8 MB: a BusyBox of ~50 applets (1 MB static glibc), the
# initramfs gzip-compressed, no EFI, no vector extension, no kernel debugging,
# no ptys (the 256 legacy ptys alone exhaust memory at boot), no input layer,
# small kernel hash tables (BASE_SMALL), one 8250 port. SPARSEMEM: with FLATMEM
# the struct pages of the 2 GB hole between RAM and HBM took 32 MB.
# OpenSBI keeps its copy of the device tree at 0x807F0000 (its default lies
# beyond 8 MB). Linux also gets the HBM partition (HBM_MB, default 64) as
# memory; its top 64 KB is reserved for lane jobs.
#
# Needs riscv64-unknown-elf-gcc, riscv64-linux-gnu-gcc with static glibc, dtc,
# git, flex, bison, bc. Fetches Linux 6.12, OpenSBI 1.6 and BusyBox 1.36.1
# unless WORKDIR already has them (linux/, opensbi/, busybox/).
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
NL=${1:-2}
HBM_MB=${HBM_MB:-64}                    # the simulated unit (make UNIT_HBM_MB); 256 on the die
JOB_PA=$(printf "0x%x" $((0x100000000 + (HBM_MB << 20) - 0x10000)))
W=$(mkdir -p "${2:-$ROOT/build/unit-linux}" && cd "${2:-$ROOT/build/unit-linux}" && pwd)
J=$(nproc)
X=riscv64-linux-gnu-

# BusyBox: allnoconfig plus the applets below, static
[ -d "$W/busybox" ] || git clone --depth 1 --branch 1_36_1 https://github.com/mirror/busybox "$W/busybox"
make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X clean >/dev/null
make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X allnoconfig >/dev/null
for o in $(cat "$HERE/busybox.options"); do
    sed -i "s/^# CONFIG_$o is not set/CONFIG_$o=y/" "$W/busybox/.config"
done
yes "" | make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X oldconfig >/dev/null
make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X -j"$J"
${X}strip "$W/busybox/busybox"
make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X busybox.links

# lane job (worker code, linked at the reserved region) and lanerun
riscv64-unknown-elf-gcc -march=rv64imac_zicsr -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles \
    -Wl,-Ttext=$JOB_PA "$HERE/job.S" -o "$W/job.elf"
riscv64-unknown-elf-objcopy -O binary "$W/job.elf" "$W/job.bin"
(cd "$W" && ${X}gcc -DJOB_PA=${JOB_PA}UL -O2 -static -nostdlib -ffreestanding -fno-builtin -march=rv64gc -mabi=lp64d \
    "$HERE/lanerun.c" -o lanerun && ${X}strip lanerun)

# initramfs
{
    printf '%s\n' "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" "dir /proc 0755 0 0" \
        "dir /sys 0755 0 0" "dir /tmp 1777 0 0" "dir /root 0700 0 0" "dir /bin 0755 0 0" \
        "dir /sbin 0755 0 0" "dir /usr 0755 0 0" "dir /usr/bin 0755 0 0" "dir /usr/sbin 0755 0 0" \
        "file /bin/busybox $W/busybox/busybox 0755 0 0" "file /init $HERE/init.sh 0755 0 0" \
        "file /bin/lanerun $W/lanerun 0755 0 0"
    sed 's|^\(.*\)$|slink \1 /bin/busybox 0777 0 0|' "$W/busybox/busybox.links" | grep -v "^slink /bin/busybox "
} > "$W/initramfs.list"

# device tree
python3 "$HERE/gen_dts.py" "$NL" "$HBM_MB" > "$W/unit$NL.dts"
dtc -q -I dts -O dtb -o "$W/unit$NL.dtb" "$W/unit$NL.dts"

# kernel: BriansRISCV's defconfig, slimmed for 8 MB, with /dev/mem for lanerun
[ -d "$W/linux" ] || git clone --depth 1 --branch v6.12 https://github.com/torvalds/linux "$W/linux"
# the unit's network driver (spec 7.2), built into the kernel
cp "$HERE/bscnet_unit.c" "$ROOT/sw/die/linux/driver/bscnet.h" "$W/linux/drivers/misc/"
grep -q "bscnet_unit.o" "$W/linux/drivers/misc/Makefile" || \
    printf 'obj-$(CONFIG_NET)\t+= bscnet_unit.o\n' >> "$W/linux/drivers/misc/Makefile"
mkdir -p "$W/kbuild"
cp "$HERE/brians_defconfig" "$W/kbuild/.config"
C="$W/linux/scripts/config --file $W/kbuild/.config"
$C --set-str INITRAMFS_SOURCE "$W/initramfs.list" -d INITRAMFS_COMPRESSION_NONE \
   -e INITRAMFS_COMPRESSION_GZIP -e RD_GZIP -d EFI -d RISCV_ISA_V -d DEBUG_KERNEL -d DEBUG_BUGVERBOSE \
   --set-val NR_CPUS 17 -e DEVMEM -d STRICT_DEVMEM \
   -d FLATMEM_MANUAL -e SPARSEMEM_MANUAL -e SPARSEMEM_VMEMMAP \
   -d LEGACY_PTYS -d UNIX98_PTYS -d INPUT -d HID -e BASE_SMALL \
   --set-val SERIAL_8250_NR_UARTS 1 --set-val SERIAL_8250_RUNTIME_UARTS 1 \
   -e NET -e INET -e PACKET -d IPV6 -d WIRELESS -d WLAN -d ETHERNET -d NETFILTER -d XFRM_USER \
   -d INET_DIAG -d IP_PNP -d NET_SCHED -d ETHTOOL_NETLINK -e NETDEVICES -d NET_CORE
make -s -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=$X olddefconfig
make -s -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=$X -j"$J" Image

# OpenSBI generic platform, the kernel as payload, the DT embedded
[ -d "$W/opensbi" ] || git clone --depth 1 --branch v1.6 https://github.com/riscv-software-src/opensbi "$W/opensbi"
rm -rf "$W/sbi"
make -s -C "$W/opensbi" -j"$J" PLATFORM=generic CROSS_COMPILE=$X \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
    FW_FDT_PATH="$W/unit$NL.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$W/kbuild/arch/riscv/boot/Image" \
    FW_PAYLOAD_FDT_ADDR=0x807F0000 O="$W/sbi"
cp "$W/sbi/platform/generic/firmware/fw_payload.bin" "$W/fw_payload.bin"
ls -l "$W/kbuild/arch/riscv/boot/Image" "$W/fw_payload.bin"
echo "built $W/fw_payload.bin for $NL lanes"
