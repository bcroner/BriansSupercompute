#include "Vbrians_supercompute_die.h"
#include "verilated.h"
#include "elf.hpp"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <fstream>
#include <vector>

#ifndef NUM_UNITS
#define NUM_UNITS 4
#endif
#ifndef UNIT_LANES
#define UNIT_LANES 4
#endif

struct __attribute__((packed)) sat3_clause_t {
    int16_t lit[3];
    int16_t pad;
};

struct sat3_header_t {
    uint32_t num_vars;
    uint32_t num_clauses;
    uint32_t chops;
    uint32_t total_workers;
    uint64_t fixed_mask;
    uint64_t reserved;
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    const char* ctrl_elf = "build/getfactors/die_sat3_unit.elf";
    const char* work_bin = "build/getfactors/worker_sat3.bin";

    auto* top = new Vbrians_supercompute_die;
    auto tick = [&]() {
        top->clk = 0; top->eval();
        top->clk = 1; top->eval();
    };

    top->rst_n = 0;
    top->load_en_i = 0;
    top->unit_req_valid_i = 0;
    for (int i = 0; i < 4; i++) tick();

    auto write_unit_dword = [&](int u, uint64_t addr, uint64_t data) {
        top->load_en_i = (1ULL << u);
        top->load_addr_i = addr;
        top->load_data_i = data;
        tick();
        top->load_en_i = 0;
    };

    // Load controller ELF into each unit's RAM (0x8000_0000)
    uint64_t tohost_addr = 0;
    for (int u = 0; u < NUM_UNITS; u++) {
        uint64_t entry = load_elf(ctrl_elf, [&](uint64_t addr, uint64_t data) {
            write_unit_dword(u, addr, data);
        }, &tohost_addr);
        (void)entry;
    }
    top->tohost_addr_i = tohost_addr;

    // Load freestanding RV64IMAC getfactors worker binary into ARENA (0x8002_0000) on all units
    std::ifstream wf(work_bin, std::ios::binary);
    if (!wf) { std::fprintf(stderr, "missing %s\n", work_bin); return 1; }
    std::vector<uint8_t> wbytes((std::istreambuf_iterator<char>(wf)), std::istreambuf_iterator<char>());
    while (wbytes.size() % 8 != 0) wbytes.push_back(0);

    const uint64_t ARENA = 0x80020000ULL;
    const uint32_t workers_per_unit = UNIT_LANES * 16;
    const uint32_t total_workers = NUM_UNITS * workers_per_unit;
    uint32_t chops = 0;
    while ((1U << chops) < total_workers) chops++;

    // Build a 14-variable, 56-clause 3SAT formula with a unique planted witness in the final unit
    const uint32_t nvars = 14;
    const uint32_t nclauses = 56;
    const uint64_t target_worker = total_workers - 5; // lands on Unit (NUM_UNITS - 1)
    const uint64_t secret_z = (target_worker << (nvars - chops)) | 0x1DULL;

    std::vector<sat3_clause_t> clauses(nclauses);
    for (uint32_t c = 0; c < nclauses; c++) {
        int16_t v0 = (int16_t)((c % nvars) + 1);
        int16_t v1 = (int16_t)(((c * 3 + 1) % nvars) + 1);
        int16_t v2 = (int16_t)(((c * 7 + 2) % nvars) + 1);
        clauses[c].lit[0] = ((secret_z >> (v0 - 1)) & 1ULL) ? v0 : -v0;
        clauses[c].lit[1] = (c & 1) ? v1 : -v1;
        clauses[c].lit[2] = (c & 2) ? v2 : -v2;
        clauses[c].pad = 0;
    }

    sat3_header_t hdr{};
    hdr.num_vars = nvars;
    hdr.num_clauses = nclauses;
    hdr.chops = chops;
    hdr.total_workers = total_workers;

    std::printf("Launching getfactors 3SAT across %d units x %d lanes (%u RV64IMAC workers, chops=%u, vars=%u, clauses=%u)...\n",
                NUM_UNITS, UNIT_LANES, total_workers, chops, nvars, nclauses);

    for (int u = 0; u < NUM_UNITS; u++) {
        for (size_t i = 0; i < wbytes.size(); i += 8) {
            uint64_t dw = *reinterpret_cast<const uint64_t*>(&wbytes[i]);
            write_unit_dword(u, ARENA + i, dw);
        }
        write_unit_dword(u, ARENA + 0x7F0, (uint64_t)u * workers_per_unit); // unit global worker offset
        write_unit_dword(u, ARENA + 0x7F8, UNIT_LANES + 1);                 // base_hartid

        const uint64_t* hdw = reinterpret_cast<const uint64_t*>(&hdr);
        for (size_t i = 0; i < sizeof(hdr) / 8; i++) {
            write_unit_dword(u, ARENA + 0x10800 + i * 8, hdw[i]);
        }
        const uint64_t* cdw = reinterpret_cast<const uint64_t*>(clauses.data());
        for (size_t i = 0; i < (clauses.size() * sizeof(sat3_clause_t)) / 8; i++) {
            write_unit_dword(u, ARENA + 0x10820 + i * 8, cdw[i]);
        }
    }

    // Release reset and run all NUM_UNITS units concurrently across the mega-lane row!
    top->rst_n = 1;
    uint32_t exited_mask = 0;
    uint64_t found_witness = 0;
    int winning_unit = -1;
    uint64_t cycles = 0;
    const uint64_t max_cycles = 10000000ULL;

    while (cycles < max_cycles && exited_mask != ((1U << NUM_UNITS) - 1U)) {
        tick();
        cycles++;
        for (int u = 0; u < NUM_UNITS; u++) {
            if ((top->unit_exit_valid_o & (1ULL << u)) && !(exited_mask & (1U << u))) {
                exited_mask |= (1U << u);
                uint64_t val = top->unit_exit_val_o[u];
                std::printf("  [Mega-Lane Row | Unit %d] finished at cycle %llu -> tohost=0x%llx\n",
                            u, (unsigned long long)cycles, (unsigned long long)val);
                if (val != 0xDEADULL && val != 0ULL) {
                    found_witness = val;
                    winning_unit = u;
                }
            }
        }
    }

    delete top;
    if (exited_mask != ((1U << NUM_UNITS) - 1U) || found_witness != secret_z) {
        std::fprintf(stderr, "FAIL: exited=0x%x found_witness=0x%llx expected=0x%llx\n",
                     exited_mask, (unsigned long long)found_witness, (unsigned long long)secret_z);
        return 1;
    }
    std::printf("PASS: die-sat3 solved getfactors 3SAT across %d units (%u RV64IMAC workers, chops=%u) in %llu cycles! Winner=Unit %d witness=0x%llx\n",
                NUM_UNITS, total_workers, chops, (unsigned long long)cycles, winning_unit, (unsigned long long)found_witness);
    return 0;
}
