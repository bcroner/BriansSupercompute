#!/bin/sh
# /init for the unit: mount the pseudo filesystems, show the unit, start a shell.
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo
echo "*** BriansSupercompute unit: SMP Linux on $(nproc) controllers, 8 MB unit RAM + HBM ***"
echo "    lanerun NL LANE...   runs a job on lanes and checks it (see /proc/device-tree)"
echo
exec /bin/busybox setsid -c /bin/sh -l
