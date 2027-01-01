// SPDX-License-Identifier: GPL-2.0-only
/*
 * BriansSupercompute: the host's driver for the board link to the BriansArch
 * package (spec section 9; rtl/die/pcie_link.sv, docs/die.md).
 *
 * The root complex's registers sit in the host cluster's map (device tree
 * "bcroner,supercompute-pcie-rc"). On probe the driver trains the link and
 * registers /dev/briansarch:
 *
 *   read/write    the endpoint's memory through the root complex's window, at
 *                 the file offset (8-byte aligned, multiples of 8 bytes)
 *   ioctl         BRIANSARCH_IOC_MBOX    a mailbox round trip with the endpoint
 *                 BRIANSARCH_IOC_DMA     a DMA between endpoint memory and die HBM
 *                 BRIANSARCH_IOC_STATUS  link state, generation, lanes
 *
 * The root complex in this die is a register model of vendor IP, so this is a
 * platform driver for that model rather than a driver on Linux's PCI core.
 */
#include <linux/delay.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mod_devicetable.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/uaccess.h>

#include "briansarch_pcie.h"

#define RC_CTRL		0x00
#define RC_STATUS	0x08
#define RC_MBOX_OUT	0x10
#define RC_MBOX_IN	0x18
#define RC_WIN_ADDR	0x20
#define RC_WIN_DATA	0x28
#define RC_DMA_EP	0x30
#define RC_DMA_HBM	0x38
#define RC_DMA_LEN	0x40
#define RC_DMA_GO	0x48

#define ST_LINK_UP	BIT(0)
#define ST_DMA_BUSY	BIT(1)
#define ST_DMA_DONE	BIT(2)

#define POLL_US		1
#define TIMEOUT_US	200000

struct briansarch {
	void __iomem *rc;
	struct device *dev;
	struct mutex lock;
	struct miscdevice misc;
};

static struct briansarch *the_link;	/* one board link per die */

static int link_wait_up(struct briansarch *b)
{
	u64 st;

	return readq_poll_timeout(b->rc + RC_STATUS, st, st & ST_LINK_UP, POLL_US, TIMEOUT_US);
}

static ssize_t ba_rw(struct file *f, char __user *ubuf, size_t len, loff_t *pos, bool wr)
{
	struct briansarch *b = the_link;
	size_t done = 0;
	u64 w;

	if ((*pos & 7) || (len & 7))
		return -EINVAL;
	if (mutex_lock_interruptible(&b->lock))
		return -ERESTARTSYS;
	if (!(readq(b->rc + RC_STATUS) & ST_LINK_UP)) {
		mutex_unlock(&b->lock);
		return -ENOLINK;
	}
	writeq(*pos, b->rc + RC_WIN_ADDR);	/* advances by 8 with every access */
	while (done < len) {
		if (wr) {
			if (copy_from_user(&w, ubuf + done, 8))
				break;
			writeq(w, b->rc + RC_WIN_DATA);
		} else {
			w = readq(b->rc + RC_WIN_DATA);
			if (copy_to_user(ubuf + done, &w, 8))
				break;
		}
		done += 8;
	}
	mutex_unlock(&b->lock);
	if (!done)
		return -EFAULT;
	*pos += done;
	return done;
}

static ssize_t ba_read(struct file *f, char __user *ubuf, size_t len, loff_t *pos)
{
	return ba_rw(f, ubuf, len, pos, false);
}

static ssize_t ba_write(struct file *f, const char __user *ubuf, size_t len, loff_t *pos)
{
	return ba_rw(f, (char __user *)ubuf, len, pos, true);
}

static long ba_mbox(struct briansarch *b, void __user *arg)
{
	struct briansarch_mbox m;
	int ret;

	if (copy_from_user(&m, arg, sizeof(m)))
		return -EFAULT;
	if (!m.out)
		return -EINVAL;
	writeq(m.out, b->rc + RC_MBOX_OUT);
	/* the endpoint answers when its word changes from the last one */
	ret = readq_poll_timeout(b->rc + RC_MBOX_IN, m.in, m.in != 0 && m.in != m.out, POLL_US, TIMEOUT_US);
	if (ret)
		return ret;
	return copy_to_user(arg, &m, sizeof(m)) ? -EFAULT : 0;
}

static long ba_dma(struct briansarch *b, void __user *arg)
{
	struct briansarch_dma d;
	u64 st;
	int ret;

	if (copy_from_user(&d, arg, sizeof(d)))
		return -EFAULT;
	if (!d.len || (d.len & 7) || (d.ep & 7) || (d.hbm & 7) ||
	    (d.dir != BRIANSARCH_DMA_TO_HBM && d.dir != BRIANSARCH_DMA_FROM_HBM))
		return -EINVAL;
	if (readq(b->rc + RC_STATUS) & ST_DMA_BUSY)
		return -EBUSY;
	writeq(ST_DMA_DONE, b->rc + RC_STATUS);			/* clear an old done */
	writeq(d.ep, b->rc + RC_DMA_EP);
	writeq(d.hbm, b->rc + RC_DMA_HBM);
	writeq(d.len, b->rc + RC_DMA_LEN);
	writeq(d.dir, b->rc + RC_DMA_GO);
	ret = readq_poll_timeout(b->rc + RC_STATUS, st, st & ST_DMA_DONE, POLL_US, TIMEOUT_US + d.len * 10);
	if (ret)
		return ret;
	writeq(ST_DMA_DONE, b->rc + RC_STATUS);
	return 0;
}

static long ba_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	struct briansarch *b = the_link;
	struct briansarch_status s;
	long ret;
	u64 st;

	if (mutex_lock_interruptible(&b->lock))
		return -ERESTARTSYS;
	switch (cmd) {
	case BRIANSARCH_IOC_MBOX:
		ret = ba_mbox(b, (void __user *)arg);
		break;
	case BRIANSARCH_IOC_DMA:
		ret = ba_dma(b, (void __user *)arg);
		break;
	case BRIANSARCH_IOC_STATUS:
		st = readq(b->rc + RC_STATUS);
		s.link_up = st & ST_LINK_UP;
		s.dma_busy = !!(st & ST_DMA_BUSY);
		s.lanes = (st >> 8) & 0xff;
		s.gen = (st >> 16) & 0xff;
		ret = copy_to_user((void __user *)arg, &s, sizeof(s)) ? -EFAULT : 0;
		break;
	default:
		ret = -ENOTTY;
	}
	mutex_unlock(&b->lock);
	return ret;
}

static const struct file_operations ba_fops = {
	.owner = THIS_MODULE,
	.llseek = default_llseek,
	.read = ba_read,
	.write = ba_write,
	.unlocked_ioctl = ba_ioctl,
};

static int ba_probe(struct platform_device *pdev)
{
	struct briansarch *b;
	u64 st;
	int ret;

	if (the_link)
		return -EBUSY;
	b = devm_kzalloc(&pdev->dev, sizeof(*b), GFP_KERNEL);
	if (!b)
		return -ENOMEM;
	b->dev = &pdev->dev;
	b->rc = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(b->rc))
		return PTR_ERR(b->rc);
	mutex_init(&b->lock);

	writeq(1, b->rc + RC_CTRL);				/* link enable, endpoint out of reset */
	ret = link_wait_up(b);
	if (ret) {
		dev_err(b->dev, "link did not come up\n");
		return ret;
	}
	st = readq(b->rc + RC_STATUS);
	dev_info(b->dev, "link up: gen %llu x%llu to the BriansArch package\n", (st >> 16) & 0xff, (st >> 8) & 0xff);

	b->misc.minor = MISC_DYNAMIC_MINOR;
	b->misc.name = "briansarch";
	b->misc.fops = &ba_fops;
	b->misc.parent = b->dev;
	ret = misc_register(&b->misc);
	if (ret)
		return ret;
	the_link = b;
	platform_set_drvdata(pdev, b);
	return 0;
}

static void ba_remove(struct platform_device *pdev)
{
	struct briansarch *b = platform_get_drvdata(pdev);

	misc_deregister(&b->misc);
	writeq(0, b->rc + RC_CTRL);
	the_link = NULL;
}

static const struct of_device_id ba_of_match[] = {
	{ .compatible = "bcroner,supercompute-pcie-rc" },
	{ }
};
MODULE_DEVICE_TABLE(of, ba_of_match);

static struct platform_driver ba_driver = {
	.probe = ba_probe,
	.remove = ba_remove,
	.driver = {
		.name = "briansarch-pcie",
		.of_match_table = ba_of_match,
	},
};
module_platform_driver(ba_driver);

MODULE_DESCRIPTION("BriansSupercompute board link to the BriansArch package");
MODULE_LICENSE("GPL");
