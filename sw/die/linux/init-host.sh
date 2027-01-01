#!/bin/sh
# /init for the die's host cluster: the base a distro sits on (spec 6.1).
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo
echo "*** BriansSupercompute die, host cluster: SMP Linux on $(nproc) harts ***"
echo "    the units are /dev/bsc, the link to BriansArch /dev/bscpcie (sw/die/linux/driver/bsc_die.h)"
echo
exec /bin/busybox setsid -c /bin/sh -l
