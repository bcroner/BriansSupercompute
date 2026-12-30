#include "Vbrians_supercompute_die.h"
#include "verilated.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>

#ifndef NUM_UNITS
#define NUM_UNITS 4
#endif

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* top = new Vbrians_supercompute_die;

    auto tick = [&]() {
        top->clk = 0; top->eval();
        top->clk = 1; top->eval();
    };

    top->rst_n = 0;
    top->unit_req_valid_i = 0;
    for (int i = 0; i < 4; i++) tick();
    top->rst_n = 1;

    // 1. Cold HBM reads across all NUM_UNITS on shared 3SAT clause table lines
    for (int pass = 0; pass < 2; pass++) {
        for (int line = 0; line < 32; line++) {
            uint64_t addr = 0x100000000ULL + (uint64_t)line * 128ULL;
            for (int u = 0; u < NUM_UNITS; u++) {
                top->unit_req_valid_i |= (1ULL << u);
                top->unit_req_addr_i[u] = addr;
                top->unit_req_we_i[u] = 0;
            }
            // Drain all NUM_UNITS requests through the mega-lane mesh
            for (int step = 0; step < NUM_UNITS; step++) {
                tick();
                for (int u = 0; u < NUM_UNITS; u++) {
                    if (top->unit_rsp_valid_o & (1ULL << u)) {
                        top->unit_req_valid_i &= ~(1ULL << u);
                    }
                }
            }
        }
    }

    printf("die-test (NUM_UNITS=%d, workers=%d): megalane_hits=%llu hbm_misses=%llu\n",
           NUM_UNITS, NUM_UNITS * 256,
           (unsigned long long)top->megalane_hits_o,
           (unsigned long long)top->hbm_misses_o);

    bool ok = (top->hbm_misses_o == 32) && (top->megalane_hits_o == (uint64_t)(NUM_UNITS * 64 - 32));
    delete top;
    if (!ok) {
        std::fprintf(stderr, "FAIL: unexpected mega-lane cache hit/miss ratio\n");
        return 1;
    }
    std::printf("PASS: mega-lane line-interleaved cache shared 3SAT clauses across %d units\n", NUM_UNITS);
    return 0;
}
