// The crossing between a unit and the mesh (rtl/die/unit_port_cdc.sv), on its
// own: a requester in the unit's clock issues random reads and writes against a
// golden memory on the die side, which answers after a random delay, and every
// read must return exactly what was written. Run at several unit/die clock
// ratios. Now and then the unit is reset with an access under way: the die side
// must see that access through unchanged (the mesh is already working on it),
// and the next access must not take its answer.
//
//   tb_cdc [+ops=N] [+seed=S]
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <random>
#include <verilated.h>

#include "Vunit_port_cdc.h"

namespace {

struct Run {
    Vunit_port_cdc *t;
    std::map<uint64_t, uint64_t> mem;          // the die side's memory
    std::mt19937_64 rng;
    uint64_t cyc = 0;

    // the unit's clock is uclk_num reference cycles high and the same low, so
    // uclk_div = 1 is the reference itself and 3 is a third of it
    int uclk_div;
    int uclk_cnt = 0;
    int ucycles = 0;

    // the die side's answer
    int delay = 0;
    bool answering = false;
    bool moved = false;                        // the payload changed under a request
    uint64_t h_addr = 0, h_wdata = 0;
    bool h_we = false;

    Run(int div, uint64_t seed) : uclk_div(div), rng(seed)
    {
        t = new Vunit_port_cdc;
        t->uclk = 0; t->urst_n = 0; t->clk = 0; t->rst_n = 0;
        t->u_req_i = 0; t->u_we_i = 0; t->u_addr_i = 0; t->u_wdata_i = 0; t->u_wmask_i = 0;
        t->d_ready_i = 0; t->d_rdata_i = 0;
        for (int i = 0; i < 8; i++) half();
        t->urst_n = 1; t->rst_n = 1;
        for (int i = 0; i < 8; i++) half();
    }
    ~Run() { delete t; }

    // one half period of the die reference; the unit's clock is derived from it
    void half()
    {
        t->clk = !t->clk;
        if (t->clk) {
            if (++uclk_cnt >= uclk_div) {
                uclk_cnt = 0;
                t->uclk = !t->uclk;
                if (t->uclk) ucycles++;
            }
        }
        t->eval();
        if (t->clk) cyc++;
    }

    // the die side: answer a request after a random delay, like the mesh
    void die_side()
    {
        if (t->d_req_o) {
            if (!answering) {
                answering = true; delay = int(rng() % 40) ? int(rng() % 6) : 60;
                h_addr = t->d_addr_o; h_wdata = t->d_wdata_o; h_we = t->d_we_o;
            }
            if (t->d_addr_o != h_addr || t->d_wdata_o != h_wdata || t->d_we_o != h_we) moved = true;
            if (delay > 0) { delay--; t->d_ready_i = 0; return; }
            if (t->d_we_o) mem[t->d_addr_o] = t->d_wdata_o;
            else           t->d_rdata_i = mem.count(t->d_addr_o) ? mem[t->d_addr_o] : 0;
            t->d_ready_i = 1;
        } else {
            if (answering && !t->d_ready_i) moved = true;     // withdrawn before the answer
            t->d_ready_i = 0;
            answering = false;
        }
    }

    void step()
    {
        die_side();
        half();
        half();
    }
};

}  // namespace

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    int ops = 400;
    uint64_t seed = 1;
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "+ops=", 5)) ops = atoi(argv[i] + 5);
        if (!strncmp(argv[i], "+seed=", 6)) seed = strtoull(argv[i] + 6, nullptr, 0);
    }

    for (int div : {1, 2, 3, 5}) {
        Run r(div, seed + uint64_t(div));
        std::map<uint64_t, uint64_t> model;
        uint64_t reads = 0, writes = 0, resets = 0;

        for (int op = 0; op < ops; op++) {
            // the answer of the previous access is taken for one unit clock;
            // wait for it to go away before asking for the next one, as the
            // unit's bus does
            while (r.t->u_ready_o) r.step();

            bool we = (r.rng() & 1) != 0;
            uint64_t addr = (r.rng() % 16) * 8;
            uint64_t wdata = r.rng();

            r.t->u_req_i = 1;
            r.t->u_we_i = we;
            r.t->u_addr_i = addr;
            r.t->u_wdata_i = wdata;
            r.t->u_wmask_i = 0xFF;

            if (r.rng() % 8 == 0) {
                // the unit goes back into reset somewhere in this access, for a
                // few cycles, then makes the same access again
                for (int i = int(r.rng() % 24); i > 0 && !r.t->u_ready_o; i--) r.step();
                r.t->u_req_i = 0;
                r.t->urst_n = 0;
                for (int i = 4 + int(r.rng() % 6); i > 0; i--) r.step();
                r.t->urst_n = 1;
                r.t->u_req_i = 1;
                resets++;
            }

            uint64_t guard = 0;
            while (!r.t->u_ready_o) {
                r.step();
                if (++guard > 100000) {
                    std::printf("FAIL (div %d): access %d never answered\n", div, op);
                    return 1;
                }
            }
            uint64_t got = r.t->u_rdata_o;
            if (we) { model[addr] = wdata; writes++; }
            else {
                uint64_t want = model.count(addr) ? model[addr] : 0;
                if (got != want) {
                    std::printf("FAIL (div %d): read of 0x%llx returned 0x%llx, expected 0x%llx (access %d)\n",
                                div, (unsigned long long)addr, (unsigned long long)got,
                                (unsigned long long)want, op);
                    return 1;
                }
                reads++;
            }

            if (r.moved) {
                std::printf("FAIL (div %d): the die side's request changed or was withdrawn (access %d)\n", div, op);
                return 1;
            }

            // drop the request, as the unit's bus does, and idle for a while
            r.t->u_req_i = 0;
            r.t->u_we_i = 0;
            int idle = int(r.rng() % 4);
            for (int i = 0; i <= idle; i++) r.step();
        }

        std::printf("tb-cdc: unit clock = reference / %d: %llu reads, %llu writes, %llu resets mid-access, "
                    "%llu reference cycles (%d unit clocks)\n",
                    div, (unsigned long long)reads, (unsigned long long)writes, (unsigned long long)resets,
                    (unsigned long long)r.cyc, r.ucycles);
    }

    std::printf("tb-cdc: PASS\n");
    return 0;
}
