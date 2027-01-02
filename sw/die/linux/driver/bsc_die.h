/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
/* The die's Linux drivers, as user space sees them (bsc_die.c, docs/die.md). */
#ifndef BSC_DIE_H
#define BSC_DIE_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/ioctl.h>
#else
typedef unsigned long long __u64;
typedef unsigned int __u32;
#define _IOC(d, t, n, s) (((d) << 30) | ((s) << 16) | ((t) << 8) | (n))
#define _IO(t, n)       _IOC(0U, t, n, 0)
#define _IOW(t, n, T)   _IOC(1U, t, n, sizeof(T))
#define _IOR(t, n, T)   _IOC(2U, t, n, sizeof(T))
#define _IOWR(t, n, T)  _IOC(3U, t, n, sizeof(T))
#endif

/*
 * /dev/bsc: the units.
 *   mmap   offset = the die address: HBM (0x40_0000_0000, 64 GB), a unit's
 *          control window or the die information; uncached
 *   read   what units print: struct bsc_char records, blocking unless O_NONBLOCK
 */
#define BSC_ALL (~0U)                   /* every unit at once: LOAD, CLOCK, STOP, PUTC */

struct bsc_info   { __u64 units, row_units, lanes, host_harts, dctrl_harts, part_base, part_bytes; };
struct bsc_load   { __u32 unit, pad; __u64 dst, src, len; };        /* into a unit's RAM; it must be stopped */
struct bsc_clock  { __u32 unit, div, gate; };                       /* reference / (div + 1) */
struct bsc_start  { __u32 unit, pad; __u64 mbox; };
struct bsc_status { __u32 unit, running, exited, pad; __u64 exit_val, mbox; };
struct bsc_wait   { __u32 timeout_ms, unit, events, pad; };         /* events: BSC_EV_*, of one unit */
struct bsc_putc   { __u32 unit, c; };                               /* a character for its UART */
struct bsc_char   { unsigned char unit, c; };

#define BSC_EV_EXIT 1
#define BSC_EV_MBOX 2

#define BSC_IOC_INFO   _IOR('B', 0, struct bsc_info)
#define BSC_IOC_LOAD   _IOW('B', 1, struct bsc_load)
#define BSC_IOC_CLOCK  _IOW('B', 2, struct bsc_clock)
#define BSC_IOC_START  _IOW('B', 3, struct bsc_start)
#define BSC_IOC_STOP   _IOW('B', 4, __u32)
#define BSC_IOC_STATUS _IOWR('B', 5, struct bsc_status)
#define BSC_IOC_WAIT   _IOWR('B', 6, struct bsc_wait)
#define BSC_IOC_PUTC   _IOW('B', 7, struct bsc_putc)
#define BSC_IOC_IRQS   _IOR('B', 8, __u64)                          /* interrupts taken so far */
/*
 * The unit's network (bscnet.h): makes the Ethernet device bsc<unit>, the
 * host's end of the link to that unit, if it is not there yet. From then on
 * the unit's network kicks are the kernel's and are not reported by WAIT.
 */
#define BSC_IOC_NET    _IOW('B', 9, __u32)

/*
 * /dev/bscpcie: the link to the BriansArch package.
 *   pread, pwrite   the endpoint's memory through the window, multiples of 8 bytes
 */
struct bsc_link { __u32 up, gen, lanes, pad; };
struct bsc_dma  { __u64 ep, hbm, len; __u32 to_hbm, pad; };         /* returns when it is done */

#define BSC_IOC_LINK   _IOR('P', 0, struct bsc_link)                /* trains it if it is down */
#define BSC_IOC_MBOX   _IOW('P', 1, __u64)
#define BSC_IOC_MBOXIN _IOR('P', 2, __u64)
#define BSC_IOC_DMA    _IOW('P', 3, struct bsc_dma)
#define BSC_IOC_PIRQS  _IOR('P', 4, __u64)

#endif
