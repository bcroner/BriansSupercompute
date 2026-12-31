#!/bin/sh
# /init for a die-controller cluster: the StripperOS micro profile (spec 6.2).
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo
echo "*** BriansSupercompute die, controller cluster: $(nproc) harts, one per mega-lane ***"
echo
exec /bin/busybox setsid -c /bin/sh -l
