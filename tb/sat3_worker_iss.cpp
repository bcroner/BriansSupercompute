// Runs the worker image (the getfactors solver, sw/unit/getfactors) on the
// worker reference model, one partition per worker, without the RTL.
//
//   sat3_worker_iss worker_sat3.elf instance.bin CHOPS [WORKERS]
//
// It lays out the arena the way a unit controller does (sat3_arena.h): the
// instance at ARENA_HEADER, this unit's first global worker index and the
// workers' base hart id, then runs worker 0 .. WORKERS-1 in turn, takes each
// one's result out of the arena and checks any witness against the formula.
// Prints the instructions each worker executed, which is what the die
// simulation has to pay for in cycles.
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "elf.hpp"
#include "worker_iss.hpp"
extern "C" {
#include "../sw/unit/getfactors/sat3_arena.h"
}
#include "../sw/unit/getfactors/sat3_solver.h"

int main(int argc, char **argv)
{
    if (argc < 4) { std::printf("usage: sat3_worker_iss worker.elf instance.bin CHOPS [WORKERS]\n"); return 2; }
    const char *elf_path = argv[1], *inst_path = argv[2];
    unsigned chops = (unsigned)atoi(argv[3]);
    unsigned workers = argc > 4 ? (unsigned)atoi(argv[4]) : (1u << chops);

    elf::Image img;
    if (!elf::load(elf_path, img)) { std::printf("FAIL: cannot load %s\n", elf_path); return 1; }

    std::vector<uint8_t> inst;
    {
        FILE *f = std::fopen(inst_path, "rb");
        if (!f) { std::printf("FAIL: cannot open %s\n", inst_path); return 1; }
        uint8_t buf[4096];
        size_t n;
        while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) inst.insert(inst.end(), buf, buf + n);
        std::fclose(f);
    }
    sat3_header_t hdr{};
    std::memcpy(&hdr, inst.data(), sizeof hdr);
    hdr.chops = chops;
    hdr.total_workers = workers;
    const sat3_clause_t *cl = (const sat3_clause_t *)(inst.data() + sizeof(sat3_header_t));

    uint64_t witnesses = 0, sat_workers = 0, worst = 0;
    for (unsigned w = 0; w < workers; w++) {
        worker::Mem mem;
        mem.base = img.entry;                               // the arena starts at _start
        mem.ram.assign(ARENA_SIZE, 0);
        for (auto &s : img.segs)
            if (mem.in_ram(s.addr, unsigned(s.bytes.size())))
                std::memcpy(&mem.ram[s.addr - mem.base], s.bytes.data(), s.bytes.size());

        std::memcpy(&mem.ram[ARENA_HEADER], &hdr, sizeof hdr);
        std::memcpy(&mem.ram[ARENA_CLAUSES], cl, (size_t)hdr.num_clauses * sizeof(sat3_clause_t));
        uint64_t base_hart = 1;                             // one controller in this harness
        std::memcpy(&mem.ram[ARENA_BASE_HART], &base_hart, 8);
        uint64_t base_idx = 0;
        std::memcpy(&mem.ram[ARENA_BASE_IDX], &base_idx, 8);

        worker::Iss iss(&mem);
        iss.pc = img.entry;
        iss.hartid = base_hart + w;

        uint64_t n = 0;
        const uint64_t limit = 200000000;
        bool done = false;
        for (; n < limit && !done; n++) {
            worker::Retire r = iss.step();
            if (r.trap && !r.irq) { std::printf("FAIL worker %u: trap cause %llu at pc 0x%llx\n", w,
                                               (unsigned long long)r.cause, (unsigned long long)r.pc); return 1; }
            // the worker rings its lane doorbell when it is finished
            if (r.store && r.maddr >= 0x0200C000ull && r.maddr < 0x0200C080ull) done = true;
        }
        if (!done) { std::printf("FAIL worker %u: did not finish in %llu instructions\n", w,
                                 (unsigned long long)limit); return 1; }
        if (n > worst) worst = n;

        uint64_t res;
        std::memcpy(&res, &mem.ram[ARENA_RESULTS + 8 * w], 8);
        if (res >> 63) {
            uint64_t z = res & ~(1ULL << 63);
            if (!sat3_satisfies(cl, hdr.num_clauses, z)) {
                std::printf("FAIL worker %u: witness 0x%llx does not satisfy the formula\n", w,
                            (unsigned long long)z);
                return 1;
            }
            sat_workers++;
            witnesses = z;
        }
        if (workers <= 16 || (w % (workers / 16)) == 0)
            std::printf("  worker %3u: %10llu instructions%s\n", w, (unsigned long long)n,
                        (res >> 63) ? "  witness" : "");
    }

    std::printf("sat3-iss: %u workers, %u variables, %u clauses, 2^%u partitions: %llu found a witness",
                workers, hdr.num_vars - 2, hdr.num_clauses, chops, (unsigned long long)sat_workers);
    if (sat_workers) std::printf(" (0x%llx, checked)", (unsigned long long)witnesses);
    std::printf("; worst worker %llu instructions\n", (unsigned long long)worst);
    return sat_workers ? 0 : 0;
}
