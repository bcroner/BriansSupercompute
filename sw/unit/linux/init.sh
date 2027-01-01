#!/bin/sh
# /init for the unit: mount the pseudo filesystems, show the unit, start a shell.
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo
echo "*** BriansSupercompute unit: SMP Linux on $(nproc) controllers, 8 MB unit RAM + HBM ***"
echo "    lanerun NL LANE...   runs a job on lanes and checks it (see /proc/device-tree)"
echo
# The unit's network (spec 7.2), when the unit is on a die: unit N is 10.0.0.(2 + N)
# and the host 10.0.0.1. The line the host waits for is printed only if it answers.
if [ -e /sys/class/net/eth0 ]; then
    a=$(cat /sys/class/net/eth0/address)
    n=$((0x${a##*:}))
    ifconfig eth0 10.0.0.$((2 + n)) netmask 255.255.255.0 up
    echo "    network: eth0 is 10.0.0.$((2 + n)), the host 10.0.0.1"
    (ping -c 3 -W 30 10.0.0.1 && echo "UNIT-NET-$((40 + 2)) unit $n reached the host") &
fi
exec /bin/busybox setsid -c /bin/sh -l
