// SPDX-License-Identifier: GPL-2.0-only
/*
 * BriansSupercompute die: the units and the link to the BriansArch package
 * (spec 7.5), for Linux on the host and die-controller clusters.
 *
 *   bcroner,supercompute-units   /dev/bsc      load, clock, start, stop and watch
 *                                              units, their consoles, the die's
 *                                              memory windows
 *   bcroner,supercompute-pcie    /dev/bscpcie  link, mailbox, endpoint memory, DMA
 *
 * Registers: docs/die.md. Both are interrupt driven through the cluster's PLIC.
 * Built into the kernel by sw/die/linux/build-kernel.sh.
 */
#include <linux/bitops.h>
#include <linux/completion.h>
#include <linux/fs.h>
#include <linux/init.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/kfifo.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/mod_devicetable.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/poll.h>
#include <linux/uaccess.h>
#include <linux/wait.h>

#include "bsc_die.h"

#define MAX_UNITS	256

/* a unit's control window */
#define U_RUN		0x00
#define U_LOAD_ADDR	0x08
#define U_LOAD_DATA	0x10
#define U_MBOX_TO	0x18
#define U_MBOX_FROM	0x20
#define U_STATUS	0x28
#define U_EXIT_VAL	0x30
#define U_CLKDIV	0x38
#define U_CONSOLE	0x40
#define U_EVENT		0x48
#define U_EVENT_EN	0x50
#define UNIT_STRIDE	(1ULL << 32)
#define EV_CONSOLE	4

struct bsc {
	void __iomem *info, *bcast, *unit[MAX_UNITS];
	resource_size_t ctl;			/* unit 0's window */
	struct resource *win[3];		/* what mmap allows: HBM, unit windows, information */
	struct bsc_info inf;
	struct mutex load_lock;			/* LOAD_ADDR and the data that follows it */
	spinlock_t lock;			/* events, the console fifo */
	u8 events[MAX_UNITS];
	u64 irqs;
	bool con_off;				/* the fifo is full: console interrupts are off */
	DECLARE_KFIFO(con, struct bsc_char, 2048);
	wait_queue_head_t ev_wq, con_wq;
	struct miscdevice misc;
};

static void bsc_drain(struct bsc *b, unsigned int u)
{
	struct bsc_char rec = { .unit = u };

	while (!kfifo_is_full(&b->con)) {
		u64 v = readq(b->unit[u] + U_CONSOLE);

		if (!(v & 0x100))
			return;
		rec.c = v;
		kfifo_put(&b->con, rec);
	}
	/* no room: leave the rest in the unit's own fifo until somebody reads */
	b->con_off = true;
	writeq(BSC_EV_EXIT | BSC_EV_MBOX, b->bcast + U_EVENT_EN);
}

static irqreturn_t bsc_irq(int irq, void *p)
{
	struct bsc *b = p;
	bool any = false;
	unsigned int w, bit;

	spin_lock(&b->lock);
	b->irqs++;
	for (w = 0; w < DIV_ROUND_UP(b->inf.units, 64); w++) {
		unsigned long pend = readq(b->info + 0x40 + 8 * w);

		for_each_set_bit(bit, &pend, 64) {
			unsigned int u = 64 * w + bit;
			u64 ev = readq(b->unit[u] + U_EVENT);

			writeq(ev & (BSC_EV_EXIT | BSC_EV_MBOX), b->unit[u] + U_EVENT);
			b->events[u] |= ev & (BSC_EV_EXIT | BSC_EV_MBOX);
			if ((ev & EV_CONSOLE) && !b->con_off)
				bsc_drain(b, u);
			any = true;
		}
	}
	spin_unlock(&b->lock);
	if (!any)
		return IRQ_NONE;
	wake_up_all(&b->ev_wq);
	wake_up_all(&b->con_wq);
	return IRQ_HANDLED;
}

static struct bsc *to_bsc(struct file *f)
{
	return container_of(f->private_data, struct bsc, misc);
}

static ssize_t bsc_read(struct file *f, char __user *buf, size_t len, loff_t *off)
{
	struct bsc *b = to_bsc(f);
	struct bsc_char rec;
	size_t n = 0;
	int ret;

	if (len < sizeof(rec))
		return -EINVAL;
	while (n == 0) {
		while (n + sizeof(rec) <= len) {
			spin_lock_irq(&b->lock);
			ret = kfifo_get(&b->con, &rec);
			if (b->con_off && kfifo_is_empty(&b->con)) {
				b->con_off = false;
				writeq(BSC_EV_EXIT | BSC_EV_MBOX | EV_CONSOLE, b->bcast + U_EVENT_EN);
			}
			spin_unlock_irq(&b->lock);
			if (!ret)
				break;
			if (copy_to_user(buf + n, &rec, sizeof(rec)))
				return -EFAULT;
			n += sizeof(rec);
		}
		if (n || (f->f_flags & O_NONBLOCK))
			break;
		ret = wait_event_interruptible(b->con_wq, !kfifo_is_empty(&b->con));
		if (ret)
			return ret;
	}
	return n ? n : -EAGAIN;
}

static __poll_t bsc_poll(struct file *f, poll_table *pt)
{
	struct bsc *b = to_bsc(f);

	poll_wait(f, &b->con_wq, pt);
	return kfifo_is_empty(&b->con) ? 0 : EPOLLIN | EPOLLRDNORM;
}

static int bsc_mmap(struct file *f, struct vm_area_struct *vma)
{
	struct bsc *b = to_bsc(f);
	u64 pa = (u64)vma->vm_pgoff << PAGE_SHIFT, len = vma->vm_end - vma->vm_start;
	int i;

	for (i = 0; i < ARRAY_SIZE(b->win); i++)
		if (pa >= b->win[i]->start && pa <= b->win[i]->end && len <= b->win[i]->end + 1 - pa)
			break;
	if (i == ARRAY_SIZE(b->win))
		return -EINVAL;
	vma->vm_page_prot = pgprot_noncached(vma->vm_page_prot);
	return io_remap_pfn_range(vma, vma->vm_start, vma->vm_pgoff, len, vma->vm_page_prot);
}

/* a unit's window, or the broadcast one */
static void __iomem *bsc_win(struct bsc *b, u32 unit, bool all_ok)
{
	if (unit == BSC_ALL && all_ok)
		return b->bcast;
	return unit < b->inf.units ? b->unit[unit] : NULL;
}

static int bsc_load(struct bsc *b, const struct bsc_load *l)
{
	void __iomem *w = bsc_win(b, l->unit, true);
	const u64 __user *src = u64_to_user_ptr(l->src);
	u64 n = l->len, chunk[64];
	int ret = 0;

	if (!w || (l->dst & 7))
		return -EINVAL;
	if (l->unit != BSC_ALL && (readq(w + U_STATUS) & 1))
		return -EBUSY;
	mutex_lock(&b->load_lock);
	writeq(l->dst, w + U_LOAD_ADDR);
	while (n) {
		size_t c = min_t(u64, n, sizeof(chunk)), i;

		memset(chunk, 0, sizeof(chunk));
		if (copy_from_user(chunk, src, c)) {
			ret = -EFAULT;
			break;
		}
		for (i = 0; i < DIV_ROUND_UP(c, 8); i++)
			writeq(chunk[i], w + U_LOAD_DATA);
		src += ARRAY_SIZE(chunk);
		n -= c;
	}
	mutex_unlock(&b->load_lock);
	return ret;
}

static bool bsc_take_event(struct bsc *b, struct bsc_wait *w)
{
	unsigned int u;
	bool got = false;

	spin_lock_irq(&b->lock);
	for (u = 0; u < b->inf.units && !got; u++)
		if (b->events[u]) {
			w->unit = u;
			w->events = b->events[u];
			b->events[u] = 0;
			got = true;
		}
	spin_unlock_irq(&b->lock);
	return got;
}

static long bsc_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	struct bsc *b = to_bsc(f);
	void __user *up = (void __user *)arg;
	void __iomem *w;
	union {
		struct bsc_load load;
		struct bsc_clock clock;
		struct bsc_start start;
		struct bsc_status status;
		struct bsc_wait wait;
		struct bsc_putc putc;
		u32 unit;
	} a;
	u64 v;
	long ret;

	if (_IOC_SIZE(cmd) > sizeof(a) && cmd != BSC_IOC_INFO)
		return -ENOTTY;
	if ((_IOC_DIR(cmd) & _IOC_WRITE) && copy_from_user(&a, up, _IOC_SIZE(cmd)))
		return -EFAULT;

	switch (cmd) {
	case BSC_IOC_INFO:
		return copy_to_user(up, &b->inf, sizeof(b->inf)) ? -EFAULT : 0;
	case BSC_IOC_LOAD:
		return bsc_load(b, &a.load);
	case BSC_IOC_CLOCK:
		w = bsc_win(b, a.clock.unit, true);
		if (!w || a.clock.div > 255)
			return -EINVAL;
		writeq(a.clock.div | (a.clock.gate ? 0x100 : 0), w + U_CLKDIV);
		return 0;
	case BSC_IOC_START:
		w = bsc_win(b, a.start.unit, false);
		if (!w)
			return -EINVAL;
		writeq(a.start.mbox, w + U_MBOX_TO);
		writeq(1, w + U_RUN);
		return 0;
	case BSC_IOC_STOP:
		w = bsc_win(b, a.unit, true);
		if (!w)
			return -EINVAL;
		writeq(0, w + U_RUN);
		return 0;
	case BSC_IOC_PUTC:
		w = bsc_win(b, a.putc.unit, true);
		if (!w)
			return -EINVAL;
		writeq(a.putc.c & 0xff, w + U_CONSOLE);
		return 0;
	case BSC_IOC_STATUS:
		w = bsc_win(b, a.status.unit, false);
		if (!w)
			return -EINVAL;
		v = readq(w + U_STATUS);
		a.status.running = v & 1;
		a.status.exited = (v >> 1) & 1;
		a.status.exit_val = readq(w + U_EXIT_VAL);
		a.status.mbox = readq(w + U_MBOX_FROM);
		return copy_to_user(up, &a.status, sizeof(a.status)) ? -EFAULT : 0;
	case BSC_IOC_WAIT:
		ret = wait_event_interruptible_timeout(b->ev_wq, bsc_take_event(b, &a.wait),
						       msecs_to_jiffies(a.wait.timeout_ms));
		if (ret < 0)
			return ret;
		if (!ret)
			return -ETIMEDOUT;
		return copy_to_user(up, &a.wait, sizeof(a.wait)) ? -EFAULT : 0;
	case BSC_IOC_IRQS:
		spin_lock_irq(&b->lock);
		v = b->irqs;
		spin_unlock_irq(&b->lock);
		return copy_to_user(up, &v, sizeof(v)) ? -EFAULT : 0;
	}
	return -ENOTTY;
}

static const struct file_operations bsc_fops = {
	.read = bsc_read,
	.poll = bsc_poll,
	.mmap = bsc_mmap,
	.unlocked_ioctl = bsc_ioctl,
};

static int bsc_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct resource *bc;
	struct bsc *b;
	unsigned int u;
	int irq, ret;

	b = devm_kzalloc(dev, sizeof(*b), GFP_KERNEL);
	if (!b)
		return -ENOMEM;
	b->win[0] = platform_get_resource_byname(pdev, IORESOURCE_MEM, "hbm");
	b->win[1] = platform_get_resource_byname(pdev, IORESOURCE_MEM, "units");
	b->win[2] = platform_get_resource_byname(pdev, IORESOURCE_MEM, "info");
	bc = platform_get_resource_byname(pdev, IORESOURCE_MEM, "broadcast");
	if (!b->win[0] || !b->win[1] || !b->win[2] || !bc)
		return -EINVAL;
	b->info = devm_ioremap(dev, b->win[2]->start, PAGE_SIZE);
	b->bcast = devm_ioremap(dev, bc->start, PAGE_SIZE);
	if (!b->info || !b->bcast)
		return -ENOMEM;
	b->inf.units = readq(b->info + 0x00);
	b->inf.row_units = readq(b->info + 0x08);
	b->inf.lanes = readq(b->info + 0x10);
	b->inf.host_harts = readq(b->info + 0x18);
	b->inf.dctrl_harts = readq(b->info + 0x20);
	b->inf.part_base = readq(b->info + 0x28);
	b->inf.part_bytes = readq(b->info + 0x30);
	if (!b->inf.units || b->inf.units > MAX_UNITS ||
	    b->inf.units * UNIT_STRIDE > resource_size(b->win[1]))
		return dev_err_probe(dev, -ENODEV, "%llu units do not fit the device tree\n", b->inf.units);
	for (u = 0; u < b->inf.units; u++) {
		b->unit[u] = devm_ioremap(dev, b->win[1]->start + u * UNIT_STRIDE, PAGE_SIZE);
		if (!b->unit[u])
			return -ENOMEM;
	}
	mutex_init(&b->load_lock);
	spin_lock_init(&b->lock);
	INIT_KFIFO(b->con);
	init_waitqueue_head(&b->ev_wq);
	init_waitqueue_head(&b->con_wq);

	/* the die controllers watch their units themselves and take no interrupts */
	irq = platform_get_irq_optional(pdev, 0);
	if (irq < 0 && irq != -ENXIO)
		return irq;
	if (irq > 0) {
		writeq(BSC_EV_EXIT | BSC_EV_MBOX, b->bcast + U_EVENT);
		ret = devm_request_irq(dev, irq, bsc_irq, 0, "bsc", b);
		if (ret)
			return ret;
		writeq(BSC_EV_EXIT | BSC_EV_MBOX | EV_CONSOLE, b->bcast + U_EVENT_EN);
	}

	b->misc.minor = MISC_DYNAMIC_MINOR;
	b->misc.name = "bsc";
	b->misc.fops = &bsc_fops;
	b->misc.parent = dev;
	ret = misc_register(&b->misc);
	if (ret) {
		writeq(0, b->bcast + U_EVENT_EN);
		return ret;
	}
	dev_info(dev, "%llu units of %llu lanes, mega-lanes of %llu\n",
		 b->inf.units, b->inf.lanes, b->inf.row_units);
	return 0;
}

static const struct of_device_id bsc_of[] = { { .compatible = "bcroner,supercompute-units" }, { } };
static struct platform_driver bsc_driver = {
	.probe = bsc_probe,
	.driver = { .name = "bsc", .of_match_table = bsc_of, .suppress_bind_attrs = true },
};
builtin_platform_driver(bsc_driver);

/* ---------------- the link to the BriansArch package ---------------- */

#define P_CTRL		0x00
#define P_STATUS	0x08
#define P_MBOX_OUT	0x10
#define P_MBOX_IN	0x18
#define P_WIN_ADDR	0x20
#define P_WIN_DATA	0x28
#define P_DMA_EP	0x30
#define P_DMA_HBM	0x38
#define P_DMA_LEN	0x40
#define P_DMA_GO	0x48
#define P_IRQ_EN	0x50
#define ST_UP		1
#define ST_BUSY		2
#define ST_DONE		4

struct bscp {
	void __iomem *r;
	struct mutex lock;			/* the window, the DMA engine */
	struct completion done;
	u64 irqs;
	struct miscdevice misc;
};

static irqreturn_t bscp_irq(int irq, void *p)
{
	struct bscp *b = p;

	if (!(readq(b->r + P_STATUS) & ST_DONE))
		return IRQ_NONE;
	writeq(ST_DONE, b->r + P_STATUS);
	WRITE_ONCE(b->irqs, b->irqs + 1);
	complete(&b->done);
	return IRQ_HANDLED;
}

static struct bscp *to_bscp(struct file *f)
{
	return container_of(f->private_data, struct bscp, misc);
}

static int bscp_up(struct bscp *b)
{
	u64 st;

	writeq(1, b->r + P_CTRL);
	return readq_poll_timeout(b->r + P_STATUS, st, st & ST_UP, 10, 100000);
}

static ssize_t bscp_rw(struct bscp *b, char __user *buf, size_t len, loff_t *off, bool wr)
{
	size_t n;
	ssize_t ret = 0;
	u64 v;

	if ((*off & 7) || (len & 7))
		return -EINVAL;
	mutex_lock(&b->lock);
	if (!(readq(b->r + P_STATUS) & ST_UP))
		ret = -ENOLINK;
	else
		writeq(*off, b->r + P_WIN_ADDR);
	for (n = 0; !ret && n < len; n += 8) {
		if (wr) {
			if (copy_from_user(&v, buf + n, 8))
				ret = -EFAULT;
			else
				writeq(v, b->r + P_WIN_DATA);
		} else {
			v = readq(b->r + P_WIN_DATA);
			if (copy_to_user(buf + n, &v, 8))
				ret = -EFAULT;
		}
	}
	mutex_unlock(&b->lock);
	if (ret)
		return ret;
	*off += len;
	return len;
}

static ssize_t bscp_read(struct file *f, char __user *buf, size_t len, loff_t *off)
{
	return bscp_rw(to_bscp(f), buf, len, off, false);
}

static ssize_t bscp_write(struct file *f, const char __user *buf, size_t len, loff_t *off)
{
	return bscp_rw(to_bscp(f), (char __user *)buf, len, off, true);
}

static int bscp_dma(struct bscp *b, const struct bsc_dma *d)
{
	int ret = 0;

	if (!d->len || ((d->ep | d->hbm | d->len) & 7))
		return -EINVAL;
	mutex_lock(&b->lock);
	if (!(readq(b->r + P_STATUS) & ST_UP)) {
		ret = -ENOLINK;
	} else if (readq(b->r + P_STATUS) & ST_BUSY) {
		ret = -EBUSY;				/* one that timed out is still going */
	} else {
		reinit_completion(&b->done);
		writeq(d->ep, b->r + P_DMA_EP);
		writeq(d->hbm, b->r + P_DMA_HBM);
		writeq(d->len, b->r + P_DMA_LEN);
		writeq(d->to_hbm ? 1 : 2, b->r + P_DMA_GO);
		/* not interruptible: the engine cannot be stopped half way */
		if (!wait_for_completion_timeout(&b->done, 10 * HZ))
			ret = -ETIMEDOUT;
	}
	mutex_unlock(&b->lock);
	return ret;
}

static long bscp_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	struct bscp *b = to_bscp(f);
	void __user *up = (void __user *)arg;
	struct bsc_link l = { };
	struct bsc_dma d;
	u64 v;
	int ret;

	switch (cmd) {
	case BSC_IOC_LINK:
		ret = bscp_up(b);
		if (ret)
			return ret;
		v = readq(b->r + P_STATUS);
		l.up = 1;
		l.lanes = (v >> 8) & 0xff;
		l.gen = (v >> 16) & 0xff;
		return copy_to_user(up, &l, sizeof(l)) ? -EFAULT : 0;
	case BSC_IOC_MBOX:
		if (copy_from_user(&v, up, sizeof(v)))
			return -EFAULT;
		writeq(v, b->r + P_MBOX_OUT);
		return 0;
	case BSC_IOC_MBOXIN:
		v = readq(b->r + P_MBOX_IN);
		return copy_to_user(up, &v, sizeof(v)) ? -EFAULT : 0;
	case BSC_IOC_DMA:
		if (copy_from_user(&d, up, sizeof(d)))
			return -EFAULT;
		return bscp_dma(b, &d);
	case BSC_IOC_PIRQS:
		v = READ_ONCE(b->irqs);
		return copy_to_user(up, &v, sizeof(v)) ? -EFAULT : 0;
	}
	return -ENOTTY;
}

static const struct file_operations bscp_fops = {
	.read = bscp_read,
	.write = bscp_write,
	.unlocked_ioctl = bscp_ioctl,
};

static int bscp_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct resource *res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	struct bscp *b;
	int irq, ret;

	b = devm_kzalloc(dev, sizeof(*b), GFP_KERNEL);
	if (!b || !res)
		return -ENOMEM;
	b->r = devm_ioremap_resource(dev, res);
	if (IS_ERR(b->r))
		return PTR_ERR(b->r);
	mutex_init(&b->lock);
	init_completion(&b->done);
	irq = platform_get_irq(pdev, 0);
	if (irq < 0)
		return irq;
	writeq(ST_DONE, b->r + P_STATUS);
	ret = devm_request_irq(dev, irq, bscp_irq, 0, "bscpcie", b);
	if (ret)
		return ret;
	writeq(1, b->r + P_IRQ_EN);
	b->misc.minor = MISC_DYNAMIC_MINOR;
	b->misc.name = "bscpcie";
	b->misc.fops = &bscp_fops;
	b->misc.parent = dev;
	return misc_register(&b->misc);
}

static const struct of_device_id bscp_of[] = { { .compatible = "bcroner,supercompute-pcie" }, { } };
static struct platform_driver bscp_driver = {
	.probe = bscp_probe,
	.driver = { .name = "bscpcie", .of_match_table = bscp_of, .suppress_bind_attrs = true },
};
builtin_platform_driver(bscp_driver);
