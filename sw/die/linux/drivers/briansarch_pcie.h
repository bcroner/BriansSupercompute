/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
/* User-space interface of the BriansSupercompute board-link driver (briansarch_pcie.c). */
#ifndef BRIANSARCH_PCIE_H
#define BRIANSARCH_PCIE_H
#ifdef __KERNEL__
#include <linux/ioctl.h>
#include <linux/types.h>
#else
#include <stdint.h>
typedef uint64_t __u64;
typedef uint32_t __u32;
#define _IOC(dir, type, nr, size) (((dir) << 30) | ((size) << 16) | ((type) << 8) | (nr))
#define _IOWR(type, nr, t) _IOC(3U, (type), (nr), sizeof(t))
#endif

struct briansarch_mbox {
	__u64 out;	/* the word for the endpoint */
	__u64 in;	/* the endpoint's answer */
};

#define BRIANSARCH_DMA_TO_HBM	1	/* endpoint -> die HBM */
#define BRIANSARCH_DMA_FROM_HBM	2	/* die HBM -> endpoint */

struct briansarch_dma {
	__u64 ep;	/* endpoint byte address */
	__u64 hbm;	/* die HBM byte offset */
	__u64 len;	/* bytes, a multiple of 8 */
	__u32 dir;	/* BRIANSARCH_DMA_* */
	__u32 pad;
};

struct briansarch_status {
	__u64 link_up, gen, lanes, dma_busy;
};

#define BRIANSARCH_IOC_MBOX	_IOWR('B', 1, struct briansarch_mbox)
#define BRIANSARCH_IOC_DMA	_IOWR('B', 2, struct briansarch_dma)
#define BRIANSARCH_IOC_STATUS	_IOWR('B', 3, struct briansarch_status)
#endif
