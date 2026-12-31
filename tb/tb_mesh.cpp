// Random test of the mega-lane mesh and HBM (rtl/mesh/megalane_mesh.sv, rtl/die/hbm3.sv).
//
// Every row owns a region of HBM that all its units read and write at random
// (RD, WR with random byte masks, CLEAN, FLUSH); each edge port owns a region
// of its own. Within a row every line has one home slice, so the row sees one
// copy: each read must return the last value written in that row (the golden
// model is updated when the response comes back, since a row serves one
// request at a time). Slices are tiny (+define+ in the Makefile) so lines are
// evicted and written back all the time. At the end every unit flushes every
// line of its row's region and an edge port reads all of HBM back: it must
// equal the golden model.
#include "Vmegalane_mesh.h"
#include "verilated.h"
#include <cstdio>
#include <cstdint>
#include <cstdlib>
#include <map>
#include <random>
#include <vector>

#ifndef NU
#define NU 4
#endif
#ifndef RUNITS
#define RUNITS 2
#endif
#define NE 2

static const int ROWS = NU / RUNITS;
static const uint64_t REGION = 64 * 128;           // 64 lines per row / edge region

struct Req { bool busy = false; int op = 0; uint64_t a = 0, d = 0; uint8_t m = 0; };

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint32_t seed = 1;
    long nops = 20000;
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "+seed=", 6)) seed = atoi(argv[i] + 6);
        if (!strncmp(argv[i], "+ops=", 5)) nops = atol(argv[i] + 5);
    }
    std::mt19937_64 rng(seed);
    auto* t = new Vmegalane_mesh;
    uint64_t cyc = 0;
    auto tick = [&]() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); cyc++; };

    t->rst_n = 0; t->u_req_i = 0; t->e_req_i = 0; t->hbm_load_en_i = 0;
    tick(); tick(); t->rst_n = 1; tick();

    std::map<uint64_t, uint64_t> gold;               // HBM word address -> value
    auto rd = [&](uint64_t a) { auto it = gold.find(a); return it == gold.end() ? 0ULL : it->second; };
    auto wr = [&](uint64_t a, uint64_t d, uint8_t m) {
        uint64_t o = rd(a);
        for (int b = 0; b < 8; b++) if (m >> b & 1) o = (o & ~(0xFFULL << 8 * b)) | (d & (0xFFULL << 8 * b));
        gold[a] = o;
    };
    auto row_base  = [&](int r) { return 0x100000ULL + r * REGION; };
    auto edge_base = [&](int e) { return 0x200000ULL + e * REGION; };

    std::vector<Req> ur(NU), er(NE);
    long issued = 0, done = 0, errors = 0;
    auto mk = [&](Req& q, uint64_t base, bool edge) {
        q.busy = true;
        int x = rng() % 16;
        q.op = x < 7 ? 0 : x < 13 ? 1 : x < 15 ? 2 : 3;
        if (edge && q.op > 1) q.op = rng() & 1;
        q.a = base + (rng() % (REGION / 8)) * 8;
        q.d = rng();
        q.m = (rng() & 1) ? 0xFF : (uint8_t)(rng() | 1);
        issued++;
    };
    auto check = [&](const Req& q, uint64_t got, const char* who, int i) {
        if (q.op == 0) {
            uint64_t want = rd(q.a);
            if (got != want && errors++ < 10)
                std::printf("MISMATCH %s %d read 0x%llx: got 0x%llx want 0x%llx (cycle %llu)\n", who, i,
                            (unsigned long long)q.a, (unsigned long long)got, (unsigned long long)want, (unsigned long long)cyc);
        } else if (q.op == 1) wr(q.a, q.d, q.m);
    };

    while (done < nops && cyc < 50000000ULL) {
        for (int u = 0; u < NU; u++) if (!ur[u].busy && issued < nops) mk(ur[u], row_base(u / RUNITS), false);
        for (int e = 0; e < NE; e++) if (!er[e].busy && issued < nops) mk(er[e], edge_base(e), true);
        uint64_t ureq = 0;
        for (int u = 0; u < NU; u++) {
            if (ur[u].busy) ureq |= 1ULL << u;
            t->u_op_i[u] = ur[u].op; t->u_addr_i[u] = ur[u].a; t->u_wdata_i[u] = ur[u].d; t->u_wmask_i[u] = ur[u].m;
        }
        t->u_req_i = ureq;
        uint32_t ereq = 0;
        for (int e = 0; e < NE; e++) {
            if (er[e].busy) ereq |= 1u << e;
            t->e_op_i[e] = er[e].op; t->e_addr_i[e] = er[e].a; t->e_wdata_i[e] = er[e].d; t->e_wmask_i[e] = er[e].m;
        }
        t->e_req_i = ereq;
        t->clk = 0; t->eval();
        // responses are registered: sample them before the edge
        for (int u = 0; u < NU; u++) if (ur[u].busy && (t->u_rsp_o >> u & 1)) {
            check(ur[u], t->u_rdata_o[u], "unit", u); ur[u].busy = false; done++;
        }
        for (int e = 0; e < NE; e++) if (er[e].busy && (t->e_rsp_o >> e & 1)) {
            check(er[e], t->e_rdata_o[e], "edge", e); er[e].busy = false; done++;
        }
        // a finished request is withdrawn before the clock edge
        ureq = 0; for (int u = 0; u < NU; u++) if (ur[u].busy) ureq |= 1ULL << u;
        ereq = 0; for (int e = 0; e < NE; e++) if (er[e].busy) ereq |= 1u << e;
        t->u_req_i = ureq; t->e_req_i = ereq;
        t->eval();
        t->clk = 1; t->eval(); cyc++;
    }
    long random_done = done;

    // flush every line of every row's region from one unit of the row, then read HBM back from edge 0
    auto one = [&](bool edge, int i, int op, uint64_t a) -> uint64_t {
        if (edge) { t->e_req_i = 1u << i; t->e_op_i[i] = op; t->e_addr_i[i] = a; t->e_wmask_i[i] = 0; }
        else      { t->u_req_i = 1ULL << i; t->u_op_i[i] = op; t->u_addr_i[i] = a; t->u_wmask_i[i] = 0; }
        for (int k = 0; k < 100000; k++) {
            t->clk = 0; t->eval();
            bool r = edge ? (t->e_rsp_o >> i & 1) : (t->u_rsp_o >> i & 1);
            if (r) {
                uint64_t v = edge ? t->e_rdata_o[i] : t->u_rdata_o[i];
                t->u_req_i = 0; t->e_req_i = 0; t->eval();
                t->clk = 1; t->eval(); cyc++;
                return v;
            }
            t->clk = 1; t->eval(); cyc++;
        }
        std::printf("TIMEOUT\n"); exit(1);
    };
    for (int r = 0; r < ROWS; r++)
        for (uint64_t a = row_base(r); a < row_base(r) + REGION; a += 128) one(false, r * RUNITS + (int)(a / 128 % RUNITS), 3, a);
    long hbm_checked = 0;
    for (auto& kv : gold) {
        uint64_t v = one(true, 0, 0, kv.first);
        hbm_checked++;
        if (v != kv.second && errors++ < 20)
            std::printf("HBM MISMATCH 0x%llx: got 0x%llx want 0x%llx\n", (unsigned long long)kv.first,
                        (unsigned long long)v, (unsigned long long)kv.second);
    }
    std::printf("mesh: %d units in %d rows, %ld random ops, %ld HBM words checked after flush; "
                "mega-lane hits %llu misses %llu write-backs %llu, HBM reads %llu writes %llu, %llu cycles\n",
                NU, ROWS, random_done, hbm_checked, (unsigned long long)t->ml_hits_o, (unsigned long long)t->ml_misses_o,
                (unsigned long long)t->ml_writebacks_o, (unsigned long long)t->hbm_reads_o,
                (unsigned long long)t->hbm_writes_o, (unsigned long long)cyc);
    bool ok = errors == 0 && random_done == nops && t->hbm_oob_o == 0 && t->ml_writebacks_o > 0;
    std::printf("%s\n", ok ? "PASS" : "FAIL");
    delete t;
    return ok ? 0 : 1;
}
