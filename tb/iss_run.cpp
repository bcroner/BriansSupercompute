// SPDX-License-Identifier: AGPL-3.0-or-later
// Runs riscv-tests (or any tohost program) on the worker reference model alone.
//   iss_run prog.elf [prog.elf ...]
#include <cstdio>
#include <string>
#include "elf.hpp"
#include "worker_iss.hpp"

int main(int argc, char** argv) {
    int fails = 0;
    for (int i = 1; i < argc; i++) {
        elf::Image img;
        worker::Mem mem;
        if (!elf::load(argv[i], img)) { std::printf("FAIL %s: cannot load\n", argv[i]); fails++; continue; }
        for (auto& s : img.segs)
            if (mem.in_ram(s.addr, unsigned(s.bytes.size()))) std::memcpy(&mem.ram[s.addr - mem.base], s.bytes.data(), s.bytes.size());
        worker::Iss iss(&mem);
        iss.pc = img.entry;
        uint64_t code = 0, n = 0;
        for (; n < 5000000 && !code; n++) {
            worker::Retire r = iss.step();
            if (r.store && img.tohost && r.maddr == img.tohost) code = r.mdata;
        }
        bool pass = code == 1;
        if (!pass) fails++;
        std::string why = !code ? ", no result" : pass ? "" : ", test " + std::to_string(code >> 1) + " failed";
        std::printf("%s %s (%llu instructions%s)\n", pass ? "PASS" : "FAIL", argv[i], (unsigned long long)n, why.c_str());
    }
    std::printf("%d of %d failed\n", fails, argc - 1);
    return fails != 0;
}
