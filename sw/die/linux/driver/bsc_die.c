// SPDX-License-Identifier: GPL-2.0-only
/*
 * BriansSupercompute die: the units (spec 7.5), for Linux on the host and die-controller clusters.
 *
 *   bcroner,supercompute-units   /dev/bsc      load, clock, start, stop and watch
 *                                              units, their consoles, the die's
 *                                              memory windows
 *
 * Registers: docs/die.md. Interrupt driven through the cluster's PLIC. The link
 * to the BriansArch package has its own driver, ../pcie_rc/brians_pcie_rc.c.
 * Built into the kernel by sw/die/linux/build-kernel.sh.
 */
#include <linux/bitops.h>
#include <linux/fs.h>
#include <linux/init.h>
#include <linux/interrupt.h>
#include <linux/io.h>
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

#ifdef CONFIG_NET
#include <linux/etherdevice.h>
#include <linux/netdevice.h>
#define BSCNET_RD(base, off)    readq((void __iomem *)(base) + (off))
#define BSCNET_WR(base, off, v) writeq((v), (void __iomem *)(base) + (off))
#include "bscnet.h"
#endif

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
#ifdef CONFIG_NET
	struct net_device *net[MAX_UNITS];	/* the units with a network device */
	struct mutex net_lock;			/* making one */
#endif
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

#ifdef CONFIG_NET
/*
 * The units' network (spec 7.5): bsc<unit>, the host's end of the link to a
 * unit. The rings of bscnet.h are in the unit's HBM partition; the unit kicks
 * through MBOX_OUT (the unit event this driver already takes), the host
 * through MBOX_TO. Bridge the devices to let units reach each other.
 */
struct bsc_net {
	struct bsc *b;
	u32 unit;
	void __iomem *ring;
	spinlock_t tx_lock;
	u8 buf[BSCNET_MAXLEN + 8];		/* the interrupt's */
};

static void bsc_net_kick(struct bsc_net *p)
{
	writeq(BSCNET_KICK, p->b->unit[p->unit] + U_MBOX_TO);
}

/* the unit kicked: its state, then every frame it has put. Called with b->lock held. */
static void bsc_net_rx(struct net_device *nd)
{
	struct bsc_net *p = netdev_priv(nd);
	bool up = readq(p->ring + BSCNET_R_USTATE) == 1, kick = false;

	if (up != netif_carrier_ok(nd)) {
		if (up)
			netif_carrier_on(nd);
		else
			netif_carrier_off(nd);
	}
	if (!netif_running(nd))
		return;
	for (;;) {
		int was_full = 0;
		long n = bscnet_take(p->ring, BSCNET_U2H, p->buf, &was_full);
		struct sk_buff *skb;

		if (!n)
			break;
		kick |= was_full;
		if (n < 0) {
			nd->stats.rx_errors++;
			continue;
		}
		skb = netdev_alloc_skb_ip_align(nd, n);
		if (!skb) {
			nd->stats.rx_dropped++;
			continue;
		}
		skb_put_data(skb, p->buf, n);
		skb->protocol = eth_type_trans(skb, nd);
		nd->stats.rx_packets++;
		nd->stats.rx_bytes += n;
		netif_rx(skb);
	}
	if (kick)
		bsc_net_kick(p);
	if (netif_queue_stopped(nd) && bscnet_used(p->ring, BSCNET_H2U) < BSCNET_SLOTS)
		netif_wake_queue(nd);
}

static netdev_tx_t bsc_net_xmit(struct sk_buff *skb, struct net_device *nd)
{
	struct bsc_net *p = netdev_priv(nd);
	unsigned long flags;
	int full;

	if (skb_put_padto(skb, ETH_ZLEN))
		return NETDEV_TX_OK;
	if (skb->len > BSCNET_MAXLEN || !netif_carrier_ok(nd)) {
		nd->stats.tx_dropped++;
		dev_kfree_skb_any(skb);
		return NETDEV_TX_OK;
	}
	spin_lock_irqsave(&p->tx_lock, flags);
	full = bscnet_put(p->ring, BSCNET_H2U, skb->data, skb->len);
	if (full) {
		/* the unit kicks when it has made room; look once more in case it just did */
		netif_stop_queue(nd);
		if (bscnet_used(p->ring, BSCNET_H2U) < BSCNET_SLOTS)
			netif_wake_queue(nd);
	}
	spin_unlock_irqrestore(&p->tx_lock, flags);
	if (full)
		return NETDEV_TX_BUSY;
	bsc_net_kick(p);
	nd->stats.tx_packets++;
	nd->stats.tx_bytes += skb->len;
	dev_consume_skb_any(skb);
	return NETDEV_TX_OK;
}

static int bsc_net_open(struct net_device *nd)
{
	struct bsc_net *p = netdev_priv(nd);

	if (readq(p->ring + BSCNET_R_USTATE) == 1)
		netif_carrier_on(nd);
	netif_start_queue(nd);
	bsc_net_kick(p);			/* a unit already up learns the host is */
	return 0;
}

static int bsc_net_stop(struct net_device *nd)
{
	netif_stop_queue(nd);
	return 0;
}

static const struct net_device_ops bsc_net_ops = {
	.ndo_open = bsc_net_open,
	.ndo_stop = bsc_net_stop,
	.ndo_start_xmit = bsc_net_xmit,
	.ndo_validate_addr = eth_validate_addr,
	.ndo_set_mac_address = eth_mac_addr,
};

static int bsc_net_make(struct bsc *b, u32 unit)
{
	u8 mac[ETH_ALEN] = { 0x02, 0x42, 0x53, 0x43, 0x01, unit };
	struct device *dev = b->misc.parent;
	struct net_device *nd;
	struct bsc_net *p;
	unsigned int o;
	int ret = 0;

	if (unit >= b->inf.units || b->inf.part_bytes < 0x10000 + BSCNET_BYTES)
		return -EINVAL;
	mutex_lock(&b->net_lock);
	if (b->net[unit])
		goto out;
	ret = -ENOMEM;
	nd = alloc_etherdev(sizeof(*p));
	if (!nd)
		goto out;
	p = netdev_priv(nd);
	p->b = b;
	p->unit = unit;
	p->ring = ioremap(b->win[0]->start + b->inf.part_base + unit * b->inf.part_bytes +
			  BSCNET_OFF(b->inf.part_bytes), BSCNET_BYTES);
	if (!p->ring) {
		free_netdev(nd);
		goto out;
	}
	spin_lock_init(&p->tx_lock);
	/* a link nobody has used yet: empty rings, then MAGIC, which is what the unit waits for */
	if (readq(p->ring + BSCNET_R_MAGIC) != BSCNET_MAGIC) {
		for (o = BSCNET_R_USTATE; o <= BSCNET_R_H2U_CONS; o += 8)
			writeq(0, p->ring + o);
		writeq(BSCNET_MAGIC, p->ring + BSCNET_R_MAGIC);
	}
	snprintf(nd->name, sizeof(nd->name), "bsc%u", unit);
	eth_hw_addr_set(nd, mac);
	nd->netdev_ops = &bsc_net_ops;
	nd->min_mtu = ETH_MIN_MTU;
	nd->max_mtu = BSCNET_MAXLEN - ETH_HLEN;
	SET_NETDEV_DEV(nd, dev);
	netif_carrier_off(nd);
	ret = register_netdev(nd);
	if (ret) {
		iounmap(p->ring);
		free_netdev(nd);
		goto out;
	}
	spin_lock_irq(&b->lock);
	b->net[unit] = nd;
	spin_unlock_irq(&b->lock);
	dev_info(dev, "%s: the network of unit %u, rings at HBM %#llx\n", nd->name, unit,
		 b->inf.part_base + unit * b->inf.part_bytes + BSCNET_OFF(b->inf.part_bytes));
out:
	mutex_unlock(&b->net_lock);
	return ret;
}
#endif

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
#ifdef CONFIG_NET
			/* a network kick is the kernel's; the event is cleared first, so a
			 * kick that comes while the rings are read interrupts again */
			if ((ev & BSC_EV_MBOX) && b->net[u] && readq(b->unit[u] + U_MBOX_FROM) == BSCNET_KICK) {
				bsc_net_rx(b->net[u]);
				ev &= ~(u64)BSC_EV_MBOX;
			}
#endif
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
#ifdef CONFIG_NET
	case BSC_IOC_NET:
		return bsc_net_make(b, a.unit);
#endif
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
#ifdef CONFIG_NET
	mutex_init(&b->net_lock);
#endif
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
