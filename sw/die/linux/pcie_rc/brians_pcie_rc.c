// SPDX-License-Identifier: GPL-2.0
/*
 * The BriansSupercompute die's PCIe root complex (spec section 9,
 * rtl/die/pcie_link.sv): the link to the BriansArch package.
 *
 * The root complex is a register block in the host cluster's map, not a
 * configuration-space host bridge, so this is a platform driver rather than a
 * PCI one: the link carries one endpoint, the BriansArch package, and the
 * registers are the whole interface to it. The driver trains the link, checks
 * the endpoint answers, and gives user space what it needs through sysfs:
 *
 *   /sys/bus/platform/drivers/brians-pcie-rc/<dev>/
 *       link        "up gen 6 x16" or "down"
 *       mbox        write a word to send it to the endpoint; read the answer
 *       window      read: one doubleword of endpoint memory at window_addr,
 *                   write: that doubleword, then the address advances by 8
 *       window_addr the endpoint byte address the window is at
 *       dma         "ep_addr hbm_addr bytes direction" starts a transfer
 *                   (direction 1 endpoint to HBM, 2 HBM to endpoint);
 *                   reads back "busy", "done" or "idle"
 *
 * and, for programs, /dev/bscpcie (../driver/bsc_die.h): the same through ioctl,
 * pread and pwrite, with a DMA call that sleeps until the engine's interrupt.
 *
 * Writes are serialised on one mutex: the block does one transfer at a time.
 */
#include <linux/completion.h>
#include <linux/delay.h>
#include <linux/fs.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/uaccess.h>

#include "bsc_die.h"

#define RC_CTRL		0x00	/* bit 0 link enable, bit 1 endpoint reset */
#define RC_STATUS	0x08	/* 0 up, 1 dma busy, 2 dma done, 15:8 lanes, 23:16 gen */
#define RC_MBOX_OUT	0x10
#define RC_MBOX_IN	0x18
#define RC_WIN_ADDR	0x20
#define RC_WIN_DATA	0x28
#define RC_DMA_EP	0x30
#define RC_DMA_HBM	0x38
#define RC_DMA_LEN	0x40
#define RC_DMA_GO	0x48
#define RC_IRQ_EN	0x50	/* bit 0: interrupt while STATUS.dma done is set */

#define RC_LINK_UP	BIT(0)
#define RC_DMA_BUSY	BIT(1)
#define RC_DMA_DONE	BIT(2)

#define RC_TRAIN_US	50000	/* the model trains in 64 cycles; be generous */

struct brians_pcie {
	struct device *dev;
	void __iomem *regs;
	struct mutex lock;	/* one transfer at a time */
	struct completion done;	/* the DMA engine's interrupt */
	bool dma_done;		/* a transfer has finished since the last one started */
	u64 irqs;
	struct miscdevice misc;
};

static u64 rc_read(struct brians_pcie *rc, u32 off)
{
	return readq(rc->regs + off);
}

static void rc_write(struct brians_pcie *rc, u32 off, u64 v)
{
	writeq(v, rc->regs + off);
}

static int rc_link_up(struct brians_pcie *rc)
{
	return !!(rc_read(rc, RC_STATUS) & RC_LINK_UP);
}

static int rc_train(struct brians_pcie *rc)
{
	unsigned long timeout = jiffies + usecs_to_jiffies(RC_TRAIN_US) + 2;

	rc_write(rc, RC_CTRL, 1);
	while (!rc_link_up(rc)) {
		if (time_after(jiffies, timeout))
			return -ETIMEDOUT;
		usleep_range(100, 200);
	}
	return 0;
}

static ssize_t link_show(struct device *dev, struct device_attribute *a, char *buf)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 s = rc_read(rc, RC_STATUS);

	if (!(s & RC_LINK_UP))
		return sysfs_emit(buf, "down\n");
	return sysfs_emit(buf, "up gen %llu x%llu\n", (s >> 16) & 0xff, (s >> 8) & 0xff);
}
static DEVICE_ATTR_RO(link);

static ssize_t mbox_show(struct device *dev, struct device_attribute *a, char *buf)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%llx\n", rc_read(rc, RC_MBOX_IN));
}

static ssize_t mbox_store(struct device *dev, struct device_attribute *a, const char *buf,
			  size_t len)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 v;
	int err = kstrtou64(buf, 0, &v);

	if (err)
		return err;
	mutex_lock(&rc->lock);
	rc_write(rc, RC_MBOX_OUT, v);
	mutex_unlock(&rc->lock);
	return len;
}
static DEVICE_ATTR_RW(mbox);

static ssize_t window_addr_show(struct device *dev, struct device_attribute *a, char *buf)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%llx\n", rc_read(rc, RC_WIN_ADDR));
}

static ssize_t window_addr_store(struct device *dev, struct device_attribute *a, const char *buf,
				 size_t len)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 v;
	int err = kstrtou64(buf, 0, &v);

	if (err)
		return err;
	mutex_lock(&rc->lock);
	rc_write(rc, RC_WIN_ADDR, v);
	mutex_unlock(&rc->lock);
	return len;
}
static DEVICE_ATTR_RW(window_addr);

static ssize_t window_show(struct device *dev, struct device_attribute *a, char *buf)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 v;

	if (!rc_link_up(rc))
		return -ENODEV;
	mutex_lock(&rc->lock);
	v = rc_read(rc, RC_WIN_DATA);		/* waits for the link */
	mutex_unlock(&rc->lock);
	return sysfs_emit(buf, "0x%llx\n", v);
}

static ssize_t window_store(struct device *dev, struct device_attribute *a, const char *buf,
			    size_t len)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 v;
	int err = kstrtou64(buf, 0, &v);

	if (err)
		return err;
	if (!rc_link_up(rc))
		return -ENODEV;
	mutex_lock(&rc->lock);
	rc_write(rc, RC_WIN_DATA, v);
	mutex_unlock(&rc->lock);
	return len;
}
static DEVICE_ATTR_RW(window);

/* called with the lock held; direction 1 endpoint to HBM, 2 HBM to endpoint */
static int rc_dma_start(struct brians_pcie *rc, u64 ep, u64 hbm, u64 bytes, u64 dir)
{
	if (rc_read(rc, RC_STATUS) & RC_DMA_BUSY)
		return -EBUSY;
	WRITE_ONCE(rc->dma_done, false);
	reinit_completion(&rc->done);
	rc_write(rc, RC_DMA_EP, ep);
	rc_write(rc, RC_DMA_HBM, hbm);
	rc_write(rc, RC_DMA_LEN, bytes);
	rc_write(rc, RC_DMA_GO, dir);
	return 0;
}

static irqreturn_t rc_irq(int irq, void *p)
{
	struct brians_pcie *rc = p;

	if (!(rc_read(rc, RC_STATUS) & RC_DMA_DONE))
		return IRQ_NONE;
	rc_write(rc, RC_STATUS, RC_DMA_DONE);
	WRITE_ONCE(rc->irqs, rc->irqs + 1);
	WRITE_ONCE(rc->dma_done, true);
	complete(&rc->done);
	return IRQ_HANDLED;
}

static ssize_t dma_show(struct device *dev, struct device_attribute *a, char *buf)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 s = rc_read(rc, RC_STATUS);

	return sysfs_emit(buf, "%s\n", (s & RC_DMA_BUSY) ? "busy" :
					READ_ONCE(rc->dma_done) ? "done" : "idle");
}

static ssize_t dma_store(struct device *dev, struct device_attribute *a, const char *buf,
			 size_t len)
{
	struct brians_pcie *rc = dev_get_drvdata(dev);
	u64 ep, hbm, bytes, dir;
	int err;

	if (sscanf(buf, "%lli %lli %lli %lli", &ep, &hbm, &bytes, &dir) != 4)
		return -EINVAL;
	if (dir != 1 && dir != 2)
		return -EINVAL;
	if (!bytes || (bytes & 7))
		return -EINVAL;
	if (!rc_link_up(rc))
		return -ENODEV;

	mutex_lock(&rc->lock);
	err = rc_dma_start(rc, ep, hbm, bytes, dir);
	mutex_unlock(&rc->lock);
	return err ? err : len;
}
static DEVICE_ATTR_RW(dma);

static struct attribute *brians_pcie_attrs[] = {
	&dev_attr_link.attr,
	&dev_attr_mbox.attr,
	&dev_attr_window.attr,
	&dev_attr_window_addr.attr,
	&dev_attr_dma.attr,
	NULL,
};
ATTRIBUTE_GROUPS(brians_pcie);

/* ---------------- /dev/bscpcie ---------------- */

static struct brians_pcie *to_rc(struct file *f)
{
	return container_of(f->private_data, struct brians_pcie, misc);
}

/* the endpoint's memory, through the window */
static ssize_t rc_rw(struct brians_pcie *rc, char __user *buf, size_t len, loff_t *off, bool wr)
{
	ssize_t ret = 0;
	size_t n;
	u64 v;

	if ((*off & 7) || (len & 7))
		return -EINVAL;
	mutex_lock(&rc->lock);
	if (!rc_link_up(rc))
		ret = -ENODEV;
	else
		rc_write(rc, RC_WIN_ADDR, *off);
	for (n = 0; !ret && n < len; n += 8) {
		if (wr) {
			if (copy_from_user(&v, buf + n, 8))
				ret = -EFAULT;
			else
				rc_write(rc, RC_WIN_DATA, v);
		} else {
			v = rc_read(rc, RC_WIN_DATA);
			if (copy_to_user(buf + n, &v, 8))
				ret = -EFAULT;
		}
	}
	mutex_unlock(&rc->lock);
	if (ret)
		return ret;
	*off += len;
	return len;
}

static ssize_t rc_fread(struct file *f, char __user *buf, size_t len, loff_t *off)
{
	return rc_rw(to_rc(f), buf, len, off, false);
}

static ssize_t rc_fwrite(struct file *f, const char __user *buf, size_t len, loff_t *off)
{
	return rc_rw(to_rc(f), (char __user *)buf, len, off, true);
}

static int rc_dma_wait(struct brians_pcie *rc, const struct bsc_dma *d)
{
	int ret;

	if (!d->len || ((d->ep | d->hbm | d->len) & 7))
		return -EINVAL;
	if (!rc_link_up(rc))
		return -ENODEV;
	mutex_lock(&rc->lock);
	ret = rc_dma_start(rc, d->ep, d->hbm, d->len, d->to_hbm ? 1 : 2);
	/* not interruptible: the engine cannot be stopped half way */
	if (!ret && !wait_for_completion_timeout(&rc->done, 10 * HZ))
		ret = -ETIMEDOUT;
	mutex_unlock(&rc->lock);
	return ret;
}

static long rc_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	struct brians_pcie *rc = to_rc(f);
	void __user *up = (void __user *)arg;
	struct bsc_link l = { };
	struct bsc_dma d;
	u64 v;
	int ret;

	switch (cmd) {
	case BSC_IOC_LINK:
		ret = rc_link_up(rc) ? 0 : rc_train(rc);
		if (ret)
			return ret;
		v = rc_read(rc, RC_STATUS);
		l.up = 1;
		l.lanes = (v >> 8) & 0xff;
		l.gen = (v >> 16) & 0xff;
		return copy_to_user(up, &l, sizeof(l)) ? -EFAULT : 0;
	case BSC_IOC_MBOX:
		if (copy_from_user(&v, up, sizeof(v)))
			return -EFAULT;
		rc_write(rc, RC_MBOX_OUT, v);
		return 0;
	case BSC_IOC_MBOXIN:
		v = rc_read(rc, RC_MBOX_IN);
		return copy_to_user(up, &v, sizeof(v)) ? -EFAULT : 0;
	case BSC_IOC_DMA:
		if (copy_from_user(&d, up, sizeof(d)))
			return -EFAULT;
		return rc_dma_wait(rc, &d);
	case BSC_IOC_PIRQS:
		v = READ_ONCE(rc->irqs);
		return copy_to_user(up, &v, sizeof(v)) ? -EFAULT : 0;
	}
	return -ENOTTY;
}

static const struct file_operations rc_fops = {
	.read = rc_fread,
	.write = rc_fwrite,
	.unlocked_ioctl = rc_ioctl,
};

/* On probe: train the link and check the endpoint answers its mailbox. */
static int brians_pcie_probe(struct platform_device *pdev)
{
	struct brians_pcie *rc;
	u64 s, mbox;
	int err, irq, tries;

	rc = devm_kzalloc(&pdev->dev, sizeof(*rc), GFP_KERNEL);
	if (!rc)
		return -ENOMEM;
	rc->dev = &pdev->dev;
	mutex_init(&rc->lock);
	rc->regs = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(rc->regs))
		return PTR_ERR(rc->regs);
	platform_set_drvdata(pdev, rc);
	init_completion(&rc->done);
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;
	rc_write(rc, RC_STATUS, RC_DMA_DONE);
	err = devm_request_irq(&pdev->dev, irq, rc_irq, 0, "pcie-rc", rc);
	if (err)
		return err;
	rc_write(rc, RC_IRQ_EN, 1);

	err = rc_train(rc);
	if (err) {
		dev_err(rc->dev, "the link did not come up\n");
		return err;
	}
	s = rc_read(rc, RC_STATUS);
	dev_info(rc->dev, "link up, gen %llu x%llu\n", (s >> 16) & 0xff, (s >> 8) & 0xff);

	/* the endpoint answers a mailbox word with that word plus one */
	rc_write(rc, RC_MBOX_OUT, 0x1234);
	for (tries = 0; tries < 100; tries++) {
		mbox = rc_read(rc, RC_MBOX_IN);
		if (mbox == 0x1235)
			break;
		usleep_range(100, 200);
	}
	if (mbox != 0x1235) {
		dev_err(rc->dev, "the endpoint answered 0x%llx, not 0x1235\n", mbox);
		return -EIO;
	}
	dev_info(rc->dev, "BriansArch endpoint answered its mailbox\n");

	rc->misc.minor = MISC_DYNAMIC_MINOR;
	rc->misc.name = "bscpcie";
	rc->misc.fops = &rc_fops;
	rc->misc.parent = &pdev->dev;
	return misc_register(&rc->misc);
}

static const struct of_device_id brians_pcie_of_match[] = {
	{ .compatible = "bcroner,supercompute-pcie-rc" },
	{ }
};
MODULE_DEVICE_TABLE(of, brians_pcie_of_match);

static struct platform_driver brians_pcie_driver = {
	.driver = {
		.name = "brians-pcie-rc",
		.of_match_table = brians_pcie_of_match,
		.dev_groups = brians_pcie_groups,
		.suppress_bind_attrs = true,
	},
	.probe = brians_pcie_probe,
};
builtin_platform_driver(brians_pcie_driver);

MODULE_DESCRIPTION("BriansSupercompute die PCIe root complex");
MODULE_LICENSE("GPL");
