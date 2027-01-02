// SPDX-License-Identifier: GPL-2.0-only
/*
 * BriansSupercompute unit: its network (spec 7.2), the unit's end of the link
 * to the host. An Ethernet device over the rings of bscnet.h, which are in
 * this unit's HBM partition and reached through the die port's HBM window; the
 * host kicks through the die's interrupt (PLIC source 30), this end through
 * MBOX_OUT.
 *
 *   bcroner,supercompute-unit-net   reg "regs": the unit's die registers
 *                                   reg "hbm":  the die's HBM window
 *
 * The link comes up when both ends have said so: the host writes MAGIC when
 * its device is created, this end writes U_STATE when it is opened, and each
 * kicks the other. Either may be first.
 */
#include <linux/etherdevice.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/mod_devicetable.h>
#include <linux/netdevice.h>
#include <linux/platform_device.h>
#include <linux/spinlock.h>

#define BSCNET_RD(base, off)    readq((void __iomem *)(base) + (off))
#define BSCNET_WR(base, off, v) writeq((v), (void __iomem *)(base) + (off))
#include "bscnet.h"

#define R_MBOX_IN	0x00
#define R_MBOX_OUT	0x08
#define R_UNIT_ID	0x20
#define R_PART_OFF	0x38
#define R_PART_BYTES	0x48

struct bun {
	void __iomem *reg, *ring;
	spinlock_t tx_lock;
	u8 buf[BSCNET_MAXLEN + 8];		/* the interrupt's */
};

static void bun_kick(struct bun *p)
{
	writeq(BSCNET_KICK, p->reg + R_MBOX_OUT);
}

/* up when this end is open and the host has written MAGIC */
static void bun_link(struct net_device *nd)
{
	struct bun *p = netdev_priv(nd);
	bool up = netif_running(nd) && readq(p->ring + BSCNET_R_MAGIC) == BSCNET_MAGIC;

	if (up && !netif_carrier_ok(nd)) {
		writeq(1, p->ring + BSCNET_R_USTATE);
		netif_carrier_on(nd);
		bun_kick(p);
	} else if (!up && netif_carrier_ok(nd)) {
		netif_carrier_off(nd);
	}
}

static irqreturn_t bun_irq(int irq, void *dev)
{
	struct net_device *nd = dev;
	struct bun *p = netdev_priv(nd);
	bool kick = false;

	(void)readq(p->reg + R_MBOX_IN);	/* the die drops the interrupt */
	bun_link(nd);
	if (!netif_carrier_ok(nd))
		return IRQ_HANDLED;
	for (;;) {
		int was_full = 0;
		long n = bscnet_take(p->ring, BSCNET_H2U, p->buf, &was_full);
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
		bun_kick(p);
	if (netif_queue_stopped(nd) && bscnet_used(p->ring, BSCNET_U2H) < BSCNET_SLOTS)
		netif_wake_queue(nd);
	return IRQ_HANDLED;
}

static netdev_tx_t bun_xmit(struct sk_buff *skb, struct net_device *nd)
{
	struct bun *p = netdev_priv(nd);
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
	full = bscnet_put(p->ring, BSCNET_U2H, skb->data, skb->len);
	if (full) {
		/* the host kicks when it has made room; look once more in case it just did */
		netif_stop_queue(nd);
		if (bscnet_used(p->ring, BSCNET_U2H) < BSCNET_SLOTS)
			netif_wake_queue(nd);
	}
	spin_unlock_irqrestore(&p->tx_lock, flags);
	if (full)
		return NETDEV_TX_BUSY;
	bun_kick(p);
	nd->stats.tx_packets++;
	nd->stats.tx_bytes += skb->len;
	dev_consume_skb_any(skb);
	return NETDEV_TX_OK;
}

static int bun_open(struct net_device *nd)
{
	netif_start_queue(nd);
	bun_link(nd);
	return 0;
}

static int bun_stop(struct net_device *nd)
{
	struct bun *p = netdev_priv(nd);

	netif_stop_queue(nd);
	netif_carrier_off(nd);
	writeq(0, p->ring + BSCNET_R_USTATE);
	bun_kick(p);
	return 0;
}

static const struct net_device_ops bun_ops = {
	.ndo_open = bun_open,
	.ndo_stop = bun_stop,
	.ndo_start_xmit = bun_xmit,
	.ndo_validate_addr = eth_validate_addr,
	.ndo_set_mac_address = eth_mac_addr,
};

static int bun_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct resource *hbm;
	struct net_device *nd;
	struct bun *p;
	u8 mac[ETH_ALEN] = { 0x02, 0x42, 0x53, 0x43, 0x00, 0x00 };
	u64 off, bytes, id;
	int irq, ret;

	nd = devm_alloc_etherdev(dev, sizeof(*p));
	if (!nd)
		return -ENOMEM;
	p = netdev_priv(nd);
	p->reg = devm_platform_ioremap_resource_byname(pdev, "regs");
	if (IS_ERR(p->reg))
		return PTR_ERR(p->reg);
	hbm = platform_get_resource_byname(pdev, IORESOURCE_MEM, "hbm");
	irq = platform_get_irq(pdev, 0);
	if (!hbm || irq < 0)
		return -EINVAL;
	id = readq(p->reg + R_UNIT_ID);
	off = readq(p->reg + R_PART_OFF);
	bytes = readq(p->reg + R_PART_BYTES);
	/* a unit on its own (no die around it) reads zeros here */
	if (bytes < 0x10000 + BSCNET_BYTES || off + bytes > resource_size(hbm))
		return dev_err_probe(dev, -ENODEV, "no partition on a die (%llu bytes at %#llx)\n", bytes, off);
	p->ring = devm_ioremap(dev, hbm->start + off + BSCNET_OFF(bytes), BSCNET_BYTES);
	if (!p->ring)
		return -ENOMEM;
	spin_lock_init(&p->tx_lock);
	mac[4] = id >> 8;
	mac[5] = id;
	eth_hw_addr_set(nd, mac);
	nd->netdev_ops = &bun_ops;
	nd->min_mtu = ETH_MIN_MTU;
	nd->max_mtu = BSCNET_MAXLEN - ETH_HLEN;
	SET_NETDEV_DEV(nd, dev);
	netif_carrier_off(nd);
	ret = devm_request_irq(dev, irq, bun_irq, 0, "bscnet", nd);
	if (ret)
		return ret;
	ret = devm_register_netdev(dev, nd);
	if (ret)
		return ret;
	dev_info(dev, "unit %llu: %s, rings at HBM %#llx\n", id, nd->name, off + BSCNET_OFF(bytes));
	return 0;
}

static const struct of_device_id bun_of[] = { { .compatible = "bcroner,supercompute-unit-net" }, { } };
static struct platform_driver bun_driver = {
	.probe = bun_probe,
	.driver = { .name = "bscnet", .of_match_table = bun_of, .suppress_bind_attrs = true },
};
builtin_platform_driver(bun_driver);
