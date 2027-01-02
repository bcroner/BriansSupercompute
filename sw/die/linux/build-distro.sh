#!/bin/sh
# A distribution for the die's host cluster (spec 6.1, 7.5): a kernel with what
# a distribution expects of one, and a root file system of Ubuntu 24.04 for
# riscv64, in die HBM.
#
#   sw/die/linux/build-distro.sh [NH] [RAM_MB] [WORKDIR]   (default 1 hart, 256 MB, build/host-distro)
#   make cluster-distro                                    (build it and boot it)
#
# The kernel is Linux 6.12 with distro.config on top of the cluster's base
# configuration, and the die's drivers with their network. It has no initramfs:
# root is /dev/pmem0, which is Linux's own pmem driver over a pmem-region node
# that gen_dts.py puts on the part of the HBM window where the image is (the
# host's die port is one doubleword at a time, so this is a slow disk, but it
# needs no new driver and the 64 GB of HBM are the only storage the die has).
#
# The root file system is what debootstrap's first stage gives: Ubuntu's
# required packages unpacked, and the rest of the minimal base, with apt,
# iproute2 and the like, unpacked over them here. Nothing is configured: the
# second stage, which runs every package's own scripts, has to run on the
# machine itself (/debootstrap/debootstrap --second-stage, at first boot), and
# it is minutes of dpkg there and far out of reach of a simulation. Until then
# there is no systemd to start; the image carries /sbin/init-sim (init-distro.sh)
# for the kernel to run instead, and the files a shell needs that the second
# stage would have made (passwd, group). The image is squashfs, so it is
# read-only; the first boot on the machine starts by copying it somewhere it
# can write.
#
# Needs debootstrap, squashfs-tools, dpkg-deb, and what build.sh needs. Fetches
# from ports.ubuntu.com.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
NH=${1:-1}
RAM_MB=${2:-256}
W=$(mkdir -p "${3:-$ROOT/build/host-distro}" && cd "${3:-$ROOT/build/host-distro}" && pwd)
J=$(nproc)
X=riscv64-linux-gnu-
SUITE=noble
MIRROR=http://ports.ubuntu.com/ubuntu-ports
ROOT_OFF=0x1000000                      # where the image is in HBM: 16 MB up, clear of the job's area

# ---- the root file system ----
if [ ! -f "$W/rootfs.stamp" ]; then
    rm -rf "$W/rootfs"
    debootstrap --foreign --arch=riscv64 --variant=minbase \
        --include=iproute2,iputils-ping,procps,bridge-utils,kmod "$SUITE" "$W/rootfs" "$MIRROR" > "$W/debootstrap.log" 2>&1
    # the packages the first stage only downloaded: unpack them too (unconfigured)
    # into a directory of their own first: Ubuntu's /bin, /sbin and /lib are links
    # into /usr, and unpacking a package that still ships files under them straight
    # onto the root replaces the links with directories (the first image could not
    # find /bin/bash for that reason)
    for d in "$W"/rootfs/var/cache/apt/archives/*.deb; do
        rm -rf "$W/deb.tmp"; mkdir "$W/deb.tmp"
        dpkg-deb -x "$d" "$W/deb.tmp"
        for m in bin sbin lib; do
            if [ -d "$W/deb.tmp/$m" ] && [ ! -L "$W/deb.tmp/$m" ]; then
                mkdir -p "$W/deb.tmp/usr/$m"
                cp -a "$W/deb.tmp/$m/." "$W/deb.tmp/usr/$m/"
                rm -rf "$W/deb.tmp/$m"
            fi
        done
        cp -a "$W/deb.tmp/." "$W/rootfs/"
    done
    rm -rf "$W/deb.tmp"
    for m in bin sbin lib; do [ -L "$W/rootfs/$m" ] || { echo "/$m is not a link into /usr"; exit 1; }; done
    # what a shell needs and only the second stage would make
    printf '%s\n' 'root:x:0:0:root:/root:/bin/bash' 'nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin' > "$W/rootfs/etc/passwd"
    printf '%s\n' 'root:x:0:' 'tty:x:5:' 'nogroup:x:65534:' > "$W/rootfs/etc/group"
    echo brians-supercompute > "$W/rootfs/etc/hostname"
    touch "$W/rootfs.stamp"
fi
install -m 755 "$HERE/init-distro.sh" "$W/rootfs/sbin/init-sim"
rm -f "$W/rootfs.squashfs"
mksquashfs "$W/rootfs" "$W/rootfs.squashfs" -comp gzip -noappend -quiet -no-progress
SQ=$(stat -c %s "$W/rootfs.squashfs")
ROOT_BYTES=$(printf "0x%x" $(( (SQ + 0xFFFFF) & ~0xFFFFF )))
echo "root file system: $(du -sh "$W/rootfs" | cut -f1) unpacked, $((SQ >> 20)) MB as squashfs, at HBM $ROOT_OFF"

# ---- the kernel ----
[ -d "$W/linux" ] || git clone --depth 1 --branch v6.12 https://github.com/torvalds/linux "$W/linux"
cp "$HERE/driver/bsc_die.c" "$HERE/driver/bsc_die.h" "$HERE/driver/bscnet.h" "$HERE/pcie_rc/brians_pcie_rc.c" "$W/linux/drivers/misc/"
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
grep -q "+= bsc_die.o" "$W/linux/drivers/misc/Makefile" || echo "obj-y += bsc_die.o" >> "$W/linux/drivers/misc/Makefile"
mkdir -p "$W/kbuild-distro"
cp "$ROOT/sw/unit/linux/brians_defconfig" "$W/kbuild-distro/.config"
C="$W/linux/scripts/config --file $W/kbuild-distro/.config"
$C --set-str INITRAMFS_SOURCE "" --set-val NR_CPUS 4 -e BRIANS_PCIE_RC -e SIFIVE_PLIC \
   --set-val SERIAL_8250_NR_UARTS 1 --set-val SERIAL_8250_RUNTIME_UARTS 1
while read -r a b; do
    case "$a" in
        "") ;;
        "#") case "$b" in [A-Z]*[A-Z0-9_]) [ "$b" = "${b% *}" ] && $C -d "$b" ;; esac ;;
        *) $C -e "$a" ;;
    esac
done < "$HERE/distro.config"
make -s -C "$W/linux" O="$W/kbuild-distro" ARCH=riscv CROSS_COMPILE=$X olddefconfig
make -s -C "$W/linux" O="$W/kbuild-distro" ARCH=riscv CROSS_COMPILE=$X -j"$J" Image
# say which of the options asked for did not survive their dependencies
miss=""
while read -r a b; do
    case "$a" in ""|"#") ;; *) grep -q "^CONFIG_$a=y" "$W/kbuild-distro/.config" || miss="$miss $a" ;; esac
done < "$HERE/distro.config"
[ -z "$miss" ] || echo "not in this kernel (dependencies not met):$miss"

# ---- device tree and OpenSBI ----
BSC_ROOT="$ROOT_OFF,$ROOT_BYTES" BSC_INIT=/sbin/init-sim python3 "$HERE/gen_dts.py" host "$NH" "$RAM_MB" > "$W/distro.dts"
dtc -q -I dts -O dtb -o "$W/distro.dtb" "$W/distro.dts"
FDT_ADDR=$(printf "0x%x" $((0x80000000 + (RAM_MB << 20) - 0x10000)))
[ -d "$W/opensbi" ] || git clone --depth 1 --branch v1.6 https://github.com/riscv-software-src/opensbi "$W/opensbi"
rm -rf "$W/sbi-distro"
make -s -C "$W/opensbi" -j"$J" PLATFORM=generic CROSS_COMPILE=$X \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
    FW_FDT_PATH="$W/distro.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$W/kbuild-distro/arch/riscv/boot/Image" \
    FW_PAYLOAD_FDT_ADDR="$FDT_ADDR" O="$W/sbi-distro"
cp "$W/sbi-distro/platform/generic/firmware/fw_payload.bin" "$W/fw_payload-distro.bin"
echo "$ROOT_OFF" > "$W/root.off"
ls -l "$W/kbuild-distro/arch/riscv/boot/Image" "$W/fw_payload-distro.bin" "$W/rootfs.squashfs"
echo "built the host's distribution: $NH hart(s), $RAM_MB MB, root at HBM $ROOT_OFF"
