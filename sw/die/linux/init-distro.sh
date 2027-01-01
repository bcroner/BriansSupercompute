#!/bin/bash
# /sbin/init-sim in the host's distribution image (build-distro.sh): what the
# kernel runs in simulation in place of the distribution's own init. It mounts
# what a shell needs, says what has booted, and gives a shell on the console.
#
# On the machine itself the first boot runs /debootstrap/debootstrap
# --second-stage (which configures the packages; it is minutes of dpkg, far
# beyond a simulation) and from then on the kernel is given init=/sbin/init.
echo "init-sim: bash is running"
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root TERM=vt100
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t tmpfs tmpfs /run
mount -t tmpfs tmpfs /tmp
echo "init-sim: mounted"
. /etc/os-release
echo
echo "*** $PRETTY_NAME (riscv64) on the BriansSupercompute host cluster ***"
echo "    Linux $(uname -r), $(nproc) hart(s); root is $(findmnt -n -o SOURCE,FSTYPE /) in die HBM"
echo
exec setsid -c /bin/bash
