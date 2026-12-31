#!/bin/sh
# Linux on the die's host and die-controller clusters (spec 6.1, 7.5): for each
# cluster an OpenSBI fw_payload (the kernel of build-kernel.sh, the cluster's
# device tree embedded) and an initramfs whose /init is the die program as a
# Linux user program (sw/die/host.c, sw/die/dctrl.c built with DIE_LINUX).
#
#   sw/die/linux/build.sh HOST_HARTS DCTRL_HARTS [WORKDIR]   (default 1 3 build/die-linux)
#   make die-linux
#
# Memory in each cluster's 32 MB: OpenSBI at 0x8000_0000 with the kernel at
# 0x8020_0000, the initramfs at 0x8180_0000, the device tree at 0x81F0_0000,
# the tohost page at 0x81FF_F000. Needs build-kernel.sh run first, make -C
# sw/die (the unit programs and the instance), riscv64-linux-gnu-gcc, dtc.
set -e
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
NHOST=${1:-1}
NDCTRL=${2:-3}
W=$(mkdir -p "${3:-$ROOT/build/die-linux}" && cd "${3:-$ROOT/build/die-linux}" && pwd)
D=$ROOT/build/die
J=$(nproc)
X=riscv64-linux-gnu-
RAM_MB=32
INITRD=0x81800000
FDT=0x81F00000
IMAGE=$W/kbuild/arch/riscv/boot/Image
[ -f "$IMAGE" ] || { echo "run sw/die/linux/build-kernel.sh first"; exit 1; }
[ -f "$D/instance.bin" ] || { echo "run make -C sw/die first"; exit 1; }
[ -d "$W/opensbi" ] || git clone --depth 1 --branch v1.6 https://github.com/riscv-software-src/opensbi "$W/opensbi"

F="-DDIE_LINUX -O2 -static -nostdlib -nostartfiles -ffreestanding -fno-builtin -march=rv64gc -mabi=lp64d -Wall -Wl,--no-warn-rwx-segments"
(cd "$ROOT/sw/die" && ${X}gcc $F -I"$D" -Wa,-I"$D" host.c blobs.S -o "$W/host-init" && \
                      ${X}gcc $F dctrl.c -o "$W/dctrl-init")
${X}strip "$W/host-init" "$W/dctrl-init"
cp "$D/instance.bin" "$W/instance.bin"     # the testbench checks the witness against this copy

for c in host dctrl; do
    if [ $c = host ]; then NH=$NHOST; else NH=$NDCTRL; fi
    printf '%s\n' "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" "nod /dev/mem 0600 0 0 c 1 1" "dir /proc 0755 0 0" \
        "file /init $W/$c-init 0755 0 0" > "$W/$c-initramfs.list"
    "$W/kbuild/usr/gen_init_cpio" "$W/$c-initramfs.list" | gzip -9 > "$W/$c-initramfs.cpio.gz"
    SZ=$(stat -c %s "$W/$c-initramfs.cpio.gz")
    END=$(printf "0x%x" $((INITRD + SZ)))
    python3 "$HERE/gen_dts.py" $c $NH $RAM_MB $INITRD $END > "$W/$c.dts"
    dtc -q -I dts -O dtb -o "$W/$c.dtb" "$W/$c.dts"
    rm -rf "$W/sbi-$c"
    make -s -C "$W/opensbi" -j"$J" PLATFORM=generic CROSS_COMPILE=$X \
        PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
        FW_FDT_PATH="$W/$c.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$IMAGE" \
        FW_PAYLOAD_FDT_ADDR=$FDT O="$W/sbi-$c"
    cp "$W/sbi-$c/platform/generic/firmware/fw_payload.bin" "$W/$c-fw_payload.bin"
    ls -l "$W/$c-fw_payload.bin" "$W/$c-initramfs.cpio.gz"
done
