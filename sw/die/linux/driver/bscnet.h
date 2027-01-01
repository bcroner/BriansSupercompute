/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
/*
 * The units' network (spec 7.2, 7.5): one point-to-point Ethernet link between
 * each unit and the host, carried by two rings in the unit's own HBM partition
 * and kicked through its mailbox.
 *
 * Where: the 128 KB below the lane-job area at the top of the partition,
 * BSCNET_OFF(partition bytes) from its start. The unit reaches it through the
 * die's HBM window (0x40_0000_0000 + its partition's offset, which the die
 * tells it at 0x7F_0000_0038) and the host at the same place in its own HBM
 * window; both go through the unit's mega-lane cache, so they see the same
 * bytes. Every access is one doubleword.
 *
 *   0x0000  MAGIC      written by the host when it brings the link up
 *   0x0008  U_STATE    written by the unit: 1 = its end is up
 *   0x0010  U2H_PROD   frames the unit has put     (unit writes)
 *   0x0018  U2H_CONS   frames the host has taken   (host writes)
 *   0x0020  H2U_PROD   frames the host has put     (host writes)
 *   0x0028  H2U_CONS   frames the unit has taken   (unit writes)
 *   0x1000  the unit-to-host slots: BSCNET_SLOTS of BSCNET_SLOT bytes,
 *           each a doubleword of length and then the frame
 *   0x9000  the host-to-unit slots
 *
 * Counters run free; a ring holds PROD - CONS frames and is full at
 * BSCNET_SLOTS. Each end writes only its own counters, and a producer writes
 * the slot before the counter.
 *
 * Kicks: after putting a frame, or after taking one from a ring that was
 * full, an end tells the other to look. The unit writes BSCNET_KICK to its
 * MBOX_OUT (the host's unit event, PLIC source 2); the host writes it to the
 * unit's MBOX_TO (the unit's PLIC source 30, until the unit reads MBOX_IN).
 * A kick carries nothing: whoever is kicked looks at both rings.
 *
 * This file is the whole protocol, and is used as it stands by the unit's and
 * the host's Linux drivers (bscnet_unit.c, bsc_die.c) and by the bare-metal
 * test that runs it on the die (sw/die/net, make die-net). The includer says
 * how to reach memory:
 *
 *   BSCNET_RD(base, off)       read the doubleword at base + off
 *   BSCNET_WR(base, off, v)    write it
 */
#ifndef BSCNET_H
#define BSCNET_H

#define BSCNET_MAGIC   0x4253434E45543031ULL     /* "BSCNET01" */
#define BSCNET_KICK    0x4E45544B49434B00ULL     /* "NETKICK", in a mailbox */
#define BSCNET_BYTES   0x20000ULL                /* the region */
#define BSCNET_OFF(part_bytes) ((part_bytes) - 0x10000ULL - BSCNET_BYTES)
#define BSCNET_SLOTS   16
#define BSCNET_SLOT    2048
#define BSCNET_MAXLEN  1514                      /* an Ethernet frame without its FCS */

#define BSCNET_R_MAGIC    0x00
#define BSCNET_R_USTATE   0x08
#define BSCNET_R_U2H_PROD 0x10
#define BSCNET_R_U2H_CONS 0x18
#define BSCNET_R_H2U_PROD 0x20
#define BSCNET_R_H2U_CONS 0x28
#define BSCNET_U2H_SLOTS  0x1000
#define BSCNET_H2U_SLOTS  0x9000

/* one direction, as one end sees it */
struct bscnet_ring { unsigned long prod, cons, slots; };
#define BSCNET_U2H ((struct bscnet_ring){BSCNET_R_U2H_PROD, BSCNET_R_U2H_CONS, BSCNET_U2H_SLOTS})
#define BSCNET_H2U ((struct bscnet_ring){BSCNET_R_H2U_PROD, BSCNET_R_H2U_CONS, BSCNET_H2U_SLOTS})

static inline unsigned long bscnet_used(void *base, struct bscnet_ring r)
{
	return (unsigned long)(BSCNET_RD(base, r.prod) - BSCNET_RD(base, r.cons));
}

/* Put one frame. Returns 0, or -1 if the ring is full (or len is no frame). */
static inline int bscnet_put(void *base, struct bscnet_ring r, const unsigned char *frame, unsigned long len)
{
	unsigned long long prod = BSCNET_RD(base, r.prod);
	unsigned long slot, i;

	if (len == 0 || len > BSCNET_MAXLEN || prod - BSCNET_RD(base, r.cons) >= BSCNET_SLOTS)
		return -1;
	slot = r.slots + (unsigned long)(prod % BSCNET_SLOTS) * BSCNET_SLOT;
	BSCNET_WR(base, slot, len);
	for (i = 0; i < len; i += 8) {
		unsigned long long w = 0;
		unsigned long k;

		for (k = 0; k < 8 && i + k < len; k++)
			w |= (unsigned long long)frame[i + k] << (8 * k);
		BSCNET_WR(base, slot + 8 + i, w);
	}
	BSCNET_WR(base, r.prod, prod + 1);
	return 0;
}

/*
 * Take one frame into buf (BSCNET_MAXLEN bytes). Returns its length, or 0 if
 * the ring is empty; *was_full says whether the producer may be waiting for
 * the room this made. A length no frame can have is dropped and returns -1.
 */
static inline long bscnet_take(void *base, struct bscnet_ring r, unsigned char *buf, int *was_full)
{
	unsigned long long cons = BSCNET_RD(base, r.cons);
	unsigned long long used = BSCNET_RD(base, r.prod) - cons;
	unsigned long slot, len, i;

	if (used == 0)
		return 0;
	if (was_full)
		*was_full = used >= BSCNET_SLOTS;
	slot = r.slots + (unsigned long)(cons % BSCNET_SLOTS) * BSCNET_SLOT;
	len = (unsigned long)BSCNET_RD(base, slot);
	if (len == 0 || len > BSCNET_MAXLEN) {
		BSCNET_WR(base, r.cons, cons + 1);
		return -1;
	}
	for (i = 0; i < len; i += 8) {
		unsigned long long w = BSCNET_RD(base, slot + 8 + i);
		unsigned long k;

		for (k = 0; k < 8 && i + k < len; k++)
			buf[i + k] = (unsigned char)(w >> (8 * k));
	}
	BSCNET_WR(base, r.cons, cons + 1);
	return (long)len;
}

#endif
