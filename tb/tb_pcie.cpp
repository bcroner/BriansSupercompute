// The board link to the BriansArch package (rtl/die/pcie_link.sv), on its own:
// link training, the mailbox, the window into the endpoint's memory and the
// DMA engine both ways, against a model of die HBM kept here.
#include <cstdio>
#include <cstring>
#include <map>
#include <verilated.h>

#include "Vpcie_link.h"

namespace {

Vpcie_link *t;
uint64_t cyc = 0;
std::map<uint64_t, uint64_t> hbm;          // the die's HBM, by byte offset
uint64_t hbm_reads = 0, hbm_writes = 0;

void tick()
{
    // the mesh edge port: answer the DMA engine's request next cycle. The
    // engine holds its request until the answer, so count only the first cycle
    // of each access.
    bool req = t->hbm_req_o && !t->hbm_rsp_i;
    uint64_t addr = t->hbm_addr_o, wdata = t->hbm_wdata_o;
    bool we = t->hbm_we_o;

    t->clk = 0;
    t->eval();
    t->clk = 1;
    t->eval();
    cyc++;

    if (req) {
        if (we) { hbm[addr] = wdata; hbm_writes++; }
        else    { t->hbm_rdata_i = hbm.count(addr) ? hbm[addr] : 0; hbm_reads++; }
        t->hbm_rsp_i = 1;
    } else {
        t->hbm_rsp_i = 0;
    }
}

uint64_t reg_read(uint16_t off)
{
    t->reg_req_i = 1;
    t->reg_we_i = 0;
    t->reg_addr_i = off;
    t->eval();
    uint64_t guard = 0;
    while (!t->reg_ready_o) {
        tick();
        t->eval();
        if (++guard > 100000) { std::printf("FAIL: register read 0x%x never answered\n", off); std::exit(1); }
    }
    uint64_t v = t->reg_rdata_o;
    tick();
    t->reg_req_i = 0;
    tick();
    return v;
}

void reg_write(uint16_t off, uint64_t val)
{
    t->reg_req_i = 1;
    t->reg_we_i = 1;
    t->reg_addr_i = off;
    t->reg_wdata_i = val;
    t->eval();
    uint64_t guard = 0;
    while (!t->reg_ready_o) {
        tick();
        t->eval();
        if (++guard > 100000) { std::printf("FAIL: register write 0x%x never answered\n", off); std::exit(1); }
    }
    tick();
    t->reg_req_i = 0;
    t->reg_we_i = 0;
    tick();
}

constexpr uint16_t CTRL = 0x000, STATUS = 0x008, MBOX_OUT = 0x010, MBOX_IN = 0x018;
constexpr uint16_t WIN_ADDR = 0x020, WIN_DATA = 0x028;
constexpr uint16_t DMA_EP = 0x030, DMA_HBM = 0x038, DMA_LEN = 0x040, DMA_GO = 0x048;

void dma_wait(const char *what)
{
    uint64_t guard = 0;
    while (!(reg_read(STATUS) & 4)) {
        if (++guard > 200000) { std::printf("FAIL: %s never finished\n", what); std::exit(1); }
    }
    reg_write(STATUS, 4);                   // clear done
}

}  // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    t = new Vpcie_link;

    t->rst_n = 0;
    t->reg_req_i = 0; t->reg_we_i = 0; t->reg_addr_i = 0; t->reg_wdata_i = 0;
    t->hbm_rsp_i = 0; t->hbm_rdata_i = 0;
    for (int i = 0; i < 4; i++) tick();
    t->rst_n = 1;
    for (int i = 0; i < 4; i++) tick();

    // 1. the link is down until it is enabled, then it trains
    if (reg_read(STATUS) & 1) { std::printf("FAIL: link up before it was enabled\n"); return 1; }
    reg_write(CTRL, 1);
    uint64_t train_start = cyc, guard = 0;
    while (!(reg_read(STATUS) & 1))
        if (++guard > 100000) { std::printf("FAIL: the link never came up\n"); return 1; }
    uint64_t status = reg_read(STATUS);
    std::printf("tb-pcie: link up after %llu cycles, gen %llu x%llu\n", (unsigned long long)(cyc - train_start),
                (unsigned long long)((status >> 16) & 0xFF), (unsigned long long)((status >> 8) & 0xFF));

    // 2. the mailbox round trip
    reg_write(MBOX_OUT, 0x1234);
    for (int i = 0; i < 8; i++) tick();
    if (reg_read(MBOX_IN) != 0x1235) {
        std::printf("FAIL: mailbox answer 0x%llx\n", (unsigned long long)reg_read(MBOX_IN));
        return 1;
    }

    // 3. the window into endpoint memory: write a pattern, read it back
    const int N = 64;
    reg_write(WIN_ADDR, 0x200);
    for (int i = 0; i < N; i++) reg_write(WIN_DATA, 0xA5A50000ull + uint64_t(i));
    reg_write(WIN_ADDR, 0x200);
    for (int i = 0; i < N; i++) {
        uint64_t v = reg_read(WIN_DATA);
        if (v != 0xA5A50000ull + uint64_t(i)) {
            std::printf("FAIL: window word %d read 0x%llx\n", i, (unsigned long long)v);
            return 1;
        }
    }

    // 4. DMA endpoint -> HBM
    reg_write(DMA_EP, 0x200);
    reg_write(DMA_HBM, 0x40000);
    reg_write(DMA_LEN, 8 * N);
    reg_write(DMA_GO, 1);
    dma_wait("endpoint -> HBM DMA");
    for (int i = 0; i < N; i++) {
        uint64_t a = 0x40000 + 8 * uint64_t(i);
        if (!hbm.count(a) || hbm[a] != 0xA5A50000ull + uint64_t(i)) {
            std::printf("FAIL: HBM word %d is 0x%llx\n", i, (unsigned long long)(hbm.count(a) ? hbm[a] : 0));
            return 1;
        }
    }

    // 5. DMA HBM -> endpoint, at another endpoint address
    for (int i = 0; i < N; i++) hbm[0x50000 + 8 * uint64_t(i)] = 0x5EED0000ull + uint64_t(i);
    reg_write(DMA_EP, 0x1000);
    reg_write(DMA_HBM, 0x50000);
    reg_write(DMA_LEN, 8 * N);
    reg_write(DMA_GO, 2);
    dma_wait("HBM -> endpoint DMA");
    reg_write(WIN_ADDR, 0x1000);
    for (int i = 0; i < N; i++) {
        uint64_t v = reg_read(WIN_DATA);
        if (v != 0x5EED0000ull + uint64_t(i)) {
            std::printf("FAIL: endpoint word %d after DMA is 0x%llx\n", i, (unsigned long long)v);
            return 1;
        }
    }

    // 6. the engine does not start while the link is down
    reg_write(CTRL, 0);
    reg_write(DMA_LEN, 8);
    reg_write(DMA_GO, 1);
    for (int i = 0; i < 64; i++) tick();
    if (reg_read(STATUS) & 2) { std::printf("FAIL: DMA started with the link down\n"); return 1; }

    std::printf("tb-pcie: %d doublewords each way (%llu HBM reads, %llu writes), %llu cycles: PASS\n", N,
                (unsigned long long)hbm_reads, (unsigned long long)hbm_writes, (unsigned long long)cyc);
    return 0;
}
