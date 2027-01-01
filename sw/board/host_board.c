// SPDX-License-Identifier: AGPL-3.0-or-later
// The board as two packages (spec section 9): this is the host cluster's
// program for tb/tb_board.cpp, where this die's root complex
// (rtl/die/pcie_link.sv, EXT_EP) is wired to BriansChip's own endpoint
// (rtl/chip/pcie_ep.sv there) and BriansChip's harts run sw/pcie_board.c.
//
// Everything the link is for, end to end between the two packages' RTL:
//   1. train the link;
//   2. the mailbox, answered by the other chip's software from its interrupt;
//   3. host -> chip memory through the BAR, read back by the chip's own CPU;
//   4. chip -> host: the chip's CPU stores, this host reads through the BAR;
//   5. coherence: a line the chip's CPU has cached, rewritten from here, must
//      read new over there (the endpoint's write invalidates its caches);
//   6. DMA: chip memory -> die HBM, checked in HBM from here, changed, and
//      HBM -> chip memory, checked by the chip's CPU;
//   7. the chip's count of BAR accesses and of interrupts matches what was sent.
#include "../die/die.h"

#define RC(o)        (0x20000000UL + (o))
#define RC_CTRL      0x00
#define RC_STATUS    0x08
#define RC_MBOX_OUT  0x10
#define RC_MBOX_IN   0x18
#define RC_WIN_ADDR  0x20
#define RC_WIN_DATA  0x28
#define RC_DMA_EP    0x30
#define RC_DMA_HBM   0x38
#define RC_DMA_LEN   0x40
#define RC_DMA_GO    0x48

#define EP_REGS      0x10000000UL        // the endpoint's registers, just above its 256 MB BAR
#define EP_STATUS    0x10

#define CMD_PEEK     (0xA1UL << 56)
#define CMD_POKE     (0xA2UL << 56)
#define CMD_DONE     (0xAFUL << 56)
#define CHIP_PAT(off) (0xC41B0A2D00000000UL ^ ((off) * 0x9E3779B97F4A7C15UL))   // sw/pcie_board.c over there

#define A_HOST       0x100000UL          // BAR offsets: this host writes here
#define A_CHIP       0x110000UL          // the chip's CPU writes here
#define A_BACK       0x120000UL          // DMA from HBM lands here
#define H_OUT        0x40000UL           // die HBM offsets
#define H_BACK       0x50000UL
#define N            16

static void putx(u64 v) {
    puts_("0x");
    for (int i = 60; i >= 0; i -= 4) putc_("0123456789abcdef"[(v >> i) & 15]);
}
static void finish(u64 code) {
    if (code) { puts_("host: FAIL at step "); putx(code); putc_('\n'); }
    *(volatile u32*)FINISHER = code ? (u32)((code << 16) | 0x3333) : 0x5555;
    for (;;) __asm__ volatile("wfi");
}

static u64 bar_words, asked;
static u64 win_rd(u64 a)        { wr(RC(RC_WIN_ADDR), a); return rd(RC(RC_WIN_DATA)); }
static void win_wr(u64 a, u64 v) { wr(RC(RC_WIN_ADDR), a); wr(RC(RC_WIN_DATA), v); }

// leave a word for the chip, wait until its software has answered
static u64 ask(u64 cmd, u64 step) {
    wr(RC(RC_MBOX_OUT), cmd);
    asked++;
    for (u64 i = 0; !(win_rd(EP_REGS + EP_STATUS) & 1); i++)
        if (i > 200000) { puts_("host: the chip never answered\n"); finish(step); }
    return rd(RC(RC_MBOX_IN));
}
static void dma(u64 ep, u64 hbm, u64 bytes, u64 dir, u64 step) {
    wr(RC(RC_DMA_EP), ep); wr(RC(RC_DMA_HBM), hbm); wr(RC(RC_DMA_LEN), bytes);
    wr(RC(RC_DMA_GO), dir);
    for (u64 i = 0; !(rd(RC(RC_STATUS)) & 4); i++)
        if (i > 2000000) { puts_("host: DMA never finished\n"); finish(step); }
    wr(RC(RC_STATUS), 4);
    bar_words += bytes / 8;
}
static u64 host_pat(u64 i) { return 0x5C0A2D0000000000UL ^ (i * 0xD1B54A32D192ED03UL); }

int main(u64 hart) {
    if (hart != 0) for (;;) __asm__ volatile("wfi");

    // 1. the link
    wr(RC(RC_CTRL), 1);
    for (u64 i = 0; !(rd(RC(RC_STATUS)) & 1); i++) if (i > 100000) finish(1);
    const u64 st = rd(RC(RC_STATUS));
    puts_("host: link up, gen "); putc_('0' + ((st >> 16) & 0xFF)); puts_(" x16\n");

    // 2. the mailbox
    if (ask(0x1234, 2) != 0x1235) finish(2);
    puts_("host: the chip's software answered the mailbox\n");

    // 3. host -> chip memory, read by the chip's CPU
    for (u64 i = 0; i < N; i++) { win_wr(A_HOST + 8 * i, host_pat(i)); bar_words++; }
    for (u64 i = 0; i < N; i++)
        if (ask(CMD_PEEK | (A_HOST + 8 * i), 3) != host_pat(i)) finish(3);
    puts_("host: the chip's CPU read what the host wrote through the BAR\n");

    // 4. chip -> host
    for (u64 i = 0; i < N / 2; i++) {
        const u64 a = A_CHIP + 8 * i, v = ask(CMD_POKE | a, 4);
        bar_words++;
        if (v != CHIP_PAT(a) || win_rd(a) != v) finish(4);
    }
    puts_("host: the host read what the chip's CPU stored\n");

    // 5. a line the chip has cached, rewritten from here
    win_wr(A_HOST, 0xFEEDFACECAFEF00DUL); bar_words++;
    if (ask(CMD_PEEK | A_HOST, 5) != 0xFEEDFACECAFEF00DUL) finish(5);
    win_wr(A_HOST, host_pat(0)); bar_words++;
    if (ask(CMD_PEEK | A_HOST, 5) != host_pat(0)) finish(5);
    puts_("host: a line cached over there reads new after a write from here\n");

    // 6. DMA: chip memory -> die HBM -> (changed) -> chip memory
    dma(A_HOST, H_OUT, 8 * N, 1, 6);
    for (u64 i = 0; i < N; i++) {
        const u64 v = rd(HBM_WIN + H_OUT + 8 * i);
        if (v != host_pat(i)) finish(6);
        wr(HBM_WIN + H_BACK + 8 * i, ~v);
    }
    dma(A_BACK, H_BACK, 8 * N, 2, 7);
    for (u64 i = 0; i < N; i++)
        if (ask(CMD_PEEK | (A_BACK + 8 * i), 7) != ~host_pat(i)) finish(7);
    puts_("host: DMA chip -> die HBM -> chip, checked at both ends\n");

    // 7. the chip's own counts
    const u64 d = ask(CMD_DONE, 8);
    if ((d & 0xFFFFFFFFUL) != bar_words || (d >> 32) != asked) {
        puts_("host: the chip counted "); putx(d); puts_(", sent "); putx((asked << 32) | bar_words); putc_('\n');
        finish(8);
    }
    puts_("host: the chip counted every BAR access and every mailbox word\n");
    puts_("host: BOARD PASS\n");
    finish(0);
    return 0;
}
