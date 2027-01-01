#!/bin/sh
# Build OpenSBI + Linux + a small BusyBox for one of the die's clusters
# (spec 6.1 and 6.2): a distro base on the host cluster, a StripperOS micro
# profile on the die-controller cluster.
#
#   sw/die/linux/build.sh host  [NH] [RAM_MB] [WORKDIR]   (default 4 harts, 32 MB)
#   sw/die/linux/build.sh dctrl [NH] [RAM_MB] [WORKDIR]   (default 3 harts, 16 MB)
#   make cluster-linux, make die-linux-shell              (build and boot the host cluster)
#
# These are the shells; build-job.sh makes the images that run the getfactors job
# from user space (make die-linux). Both kernels have the die's drivers
# (driver/bsc_die.c, pcie_rc/brians_pcie_rc.c).
#
# The two differ in how many harts they are built for, how much RAM they are
# given and how much user space they carry: the host profile has the BusyBox
# applets of a small distro, the micro profile only what a controller needs to
# start, report and run its own jobs. Both are the same kernel tree and the
# same device-tree generator (gen_dts.py), and both put the initramfs in the
# kernel image, so a cluster boots from one binary at 0x8000_0000 with nothing
# else attached.
#
# Needs riscv64-linux-gnu-gcc with static glibc, riscv64-unknown-elf-gcc, dtc,
# git, flex, bison and bc, the same as the unit's build. Fetches Linux 6.12,
# OpenSBI 1.6 and BusyBox 1.36.1 into WORKDIR unless they are already there.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
UNIT_LINUX="$ROOT/sw/unit/linux"
PROFILE=${1:-host}
case "$PROFILE" in
    host)  NH=${2:-4};  RAM_MB=${3:-32} ;;
    dctrl) NH=${2:-3};  RAM_MB=${3:-16} ;;
    *) echo "usage: build.sh host|dctrl [NH] [RAM_MB] [WORKDIR]"; exit 2 ;;
esac
W=$(mkdir -p "${4:-$ROOT/build/die-linux}" && cd "${4:-$ROOT/build/die-linux}" && pwd)
J=$(nproc)
X=riscv64-linux-gnu-

# BusyBox: allnoconfig plus the applets of this profile, static
[ -d "$W/busybox" ] || git clone --depth 1 --branch 1_36_1 https://github.com/mirror/busybox "$W/busybox"
if [ ! -f "$W/busybox-$PROFILE/busybox" ]; then
    make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X clean >/dev/null
    make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X allnoconfig >/dev/null
    for o in $(cat "$UNIT_LINUX/busybox.options" "$HERE/busybox-$PROFILE.options" 2>/dev/null); do
        sed -i "s/^# CONFIG_$o is not set/CONFIG_$o=y/" "$W/busybox/.config"
    done
    yes "" | make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X oldconfig >/dev/null
    make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X -j"$J"
    ${X}strip "$W/busybox/busybox"
    make -s -C "$W/busybox" ARCH=riscv CROSS_COMPILE=$X busybox.links
    mkdir -p "$W/busybox-$PROFILE"
    cp "$W/busybox/busybox" "$W/busybox/busybox.links" "$W/busybox-$PROFILE/"
fi
B="$W/busybox-$PROFILE"

# bsc, the units from the shell (bsc.c), and, for the host, a unit's Linux to
# give them: UNIT_FW, the fw_payload.bin of sw/unit/linux/build.sh, as /lib/unit.bin
(cd "$HERE" && ${X}gcc -O2 -static -Wall bsc.c -o "$W/bsc" && ${X}strip "$W/bsc")
UNITFW=""
[ "$PROFILE" = host ] && [ -n "$UNIT_FW" ] && UNITFW="file /lib/unit.bin $UNIT_FW 0644 0 0"

# initramfs: the shell, and an init that says which cluster this is
{
    printf '%s\n' "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" "dir /proc 0755 0 0" \
        "dir /sys 0755 0 0" "dir /tmp 1777 0 0" "dir /root 0700 0 0" "dir /bin 0755 0 0" \
        "dir /sbin 0755 0 0" "dir /usr 0755 0 0" "dir /usr/bin 0755 0 0" "dir /usr/sbin 0755 0 0" \
        "file /bin/busybox $B/busybox 0755 0 0" "file /init $HERE/init-$PROFILE.sh 0755 0 0" \
        "file /bin/bsc $W/bsc 0755 0 0" "dir /lib 0755 0 0"
    [ -n "$UNITFW" ] && echo "$UNITFW"
    sed 's|^\(.*\)$|slink \1 /bin/busybox 0777 0 0|' "$B/busybox.links" | grep -v "^slink /bin/busybox "
} > "$W/initramfs-$PROFILE.list"

# device tree
python3 "$HERE/gen_dts.py" "$PROFILE" "$NH" "$RAM_MB" > "$W/$PROFILE.dts"
dtc -q -I dts -O dtb -o "$W/$PROFILE.dtb" "$W/$PROFILE.dts"

# the PCIe root-complex driver, built into the kernel (spec section 9)
cp "$HERE/pcie_rc/brians_pcie_rc.c" "$W/linux/drivers/misc/"
grep -q BRIANS_PCIE_RC "$W/linux/drivers/misc/Kconfig" || \
    sed -i '/^endmenu/i \
config BRIANS_PCIE_RC\
\tbool "BriansSupercompute die PCIe root complex"\
\tdepends on OF\
\thelp\
\t  The link to the BriansArch package on a BriansSupercompute board.' \
    "$W/linux/drivers/misc/Kconfig"
grep -q brians_pcie_rc "$W/linux/drivers/misc/Makefile" || \
    printf 'obj-$(CONFIG_BRIANS_PCIE_RC)\t+= brians_pcie_rc.o\n' >> "$W/linux/drivers/misc/Makefile"

# Kernel: the unit's defconfig, with this cluster's hart count and initramfs.
# FLATMEM, unlike the unit's build: a cluster's RAM is one contiguous region,
# so there is no 2 GB hole whose struct pages SPARSEMEM was there to avoid, and
# at 16 MB SPARSEMEM cannot even allocate its section map (the controller
# profile panicked in memblocks_present asking for 16 MB on a 16 MB cluster).
[ -d "$W/linux" ] || git clone --depth 1 --branch v6.12 https://github.com/torvalds/linux "$W/linux"
cp "$HERE/driver/bsc_die.c" "$HERE/driver/bsc_die.h" "$HERE/driver/bscnet.h" "$HERE/pcie_rc/brians_pcie_rc.c" "$W/linux/drivers/misc/"
for o in bsc_die brians_pcie_rc; do
    grep -q "+= $o.o" "$W/linux/drivers/misc/Makefile" || echo "obj-y += $o.o" >> "$W/linux/drivers/misc/Makefile"
done
# The host has a network: an Ethernet device per unit (bsc_die.c), and a bridge
# to join them (spec 7.5). The die controllers have none.
NETCFG=""
[ "$PROFILE" = host ] && NETCFG="-e NET -e INET -e PACKET -e NETDEVICES -e BRIDGE -d IPV6 -d WIRELESS -d WLAN -d ETHERNET \
   -d NETFILTER -d XFRM_USER -d INET_DIAG -d IP_PNP -d NET_SCHED -d ETHTOOL_NETLINK -d NET_CORE -d BRIDGE_IGMP_SNOOPING"
mkdir -p "$W/kbuild-$PROFILE"
cp "$UNIT_LINUX/brians_defconfig" "$W/kbuild-$PROFILE/.config"
C="$W/linux/scripts/config --file $W/kbuild-$PROFILE/.config"
$C --set-str INITRAMFS_SOURCE "$W/initramfs-$PROFILE.list" -d INITRAMFS_COMPRESSION_NONE \
   -e INITRAMFS_COMPRESSION_GZIP -e RD_GZIP -d EFI -d RISCV_ISA_V -d DEBUG_KERNEL -d DEBUG_BUGVERBOSE \
   --set-val NR_CPUS "$NH" -e DEVMEM -d STRICT_DEVMEM \
   -d LEGACY_PTYS -d UNIX98_PTYS -d INPUT -d HID -e BASE_SMALL \
   --set-val SERIAL_8250_NR_UARTS 1 --set-val SERIAL_8250_RUNTIME_UARTS 1 \
   -e BRIANS_PCIE_RC $NETCFG
make -s -C "$W/linux" O="$W/kbuild-$PROFILE" ARCH=riscv CROSS_COMPILE=$X olddefconfig
make -s -C "$W/linux" O="$W/kbuild-$PROFILE" ARCH=riscv CROSS_COMPILE=$X -j"$J" Image

# OpenSBI generic platform, the kernel as payload, the device tree embedded.
# Its copy of the tree goes near the top of this cluster's RAM.
FDT_ADDR=$(printf "0x%x" $((0x80000000 + (RAM_MB << 20) - 0x10000)))
[ -d "$W/opensbi" ] || git clone --depth 1 --branch v1.6 https://github.com/riscv-software-src/opensbi "$W/opensbi"
rm -rf "$W/sbi-$PROFILE"
make -s -C "$W/opensbi" -j"$J" PLATFORM=generic CROSS_COMPILE=$X \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
    FW_FDT_PATH="$W/$PROFILE.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$W/kbuild-$PROFILE/arch/riscv/boot/Image" \
    FW_PAYLOAD_FDT_ADDR="$FDT_ADDR" O="$W/sbi-$PROFILE"
cp "$W/sbi-$PROFILE/platform/generic/firmware/fw_payload.bin" "$W/fw_payload-$PROFILE.bin"
ls -l "$W/kbuild-$PROFILE/arch/riscv/boot/Image" "$W/fw_payload-$PROFILE.bin"
echo "built $W/fw_payload-$PROFILE.bin for the $PROFILE cluster: $NH harts, $RAM_MB MB"
