// Lockstep verification harness for the BriansRISCV cluster.
//
// The RTL reports every retired instruction and every trap through DPI
// (brv_commit / brv_trap, compiled in with +define+BRV_TRACE). Each report is
// checked against the reference ISS for that hart: pc, instruction word,
// destination register and value, load/store address and store data, trap
// cause and tval, and that interrupts were enabled when taken. Stores are
// applied to the reference memory at the end of the cycle in which the RTL
// performed them, so racing harts are checked in the RTL's global order.
#pragma once
#include <cinttypes>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "rv64_iss.hpp"
#include "verilated.h"

struct RunResult {
    bool pass = false;
    std::string why;
    uint64_t cycles = 0;
    uint64_t retired = 0;   // instructions checked against the ISS
    uint64_t traps = 0;
    uint64_t irqs = 0;
    std::string uart;
};

class Harness;
static Harness* g_harness = nullptr;

class Harness {
public:
    static constexpr uint64_t RAM_BASE = 0x80000000ULL;
#ifdef BRV_RAM_MB
    static constexpr uint64_t RAM_BYTES = uint64_t(BRV_RAM_MB) << 20;
#else
    static constexpr uint64_t RAM_BYTES = 8ULL << 20;
#endif

#ifdef UNIT_HBM_MB
    iss::Memory mem{RAM_BYTES, uint64_t(UNIT_HBM_MB) << 20};   // unit: RAM + HBM partition
#else
    iss::Memory mem{RAM_BYTES};
#endif
    std::vector<iss::Hart> harts;
    struct Store { uint64_t addr; unsigned n; uint64_t data; };
    std::vector<Store> pending;
    RunResult res;
    bool failed = false;
    uint64_t cycle = 0;
    uint64_t last_retire_cycle = 0;
    bool verbose = false;
    std::function<void()> pre_edge;   // called each cycle before the clock edge (unit: lane write-backs)

    explicit Harness(unsigned n) : harts(n) {
        for (unsigned h = 0; h < n; ++h) { harts[h].mem = &mem; harts[h].hartid = h; }
        g_harness = this;
    }

    void fail(const std::string& why) {
        if (!failed) {
            failed = true;
            res.why = why;
        }
    }

    void on_commit(int h, uint64_t pc, uint32_t inst, int rd_we, int rd, uint64_t rd_val,
                   uint64_t maddr, uint64_t mdata) {
        if (failed) return;
        if (trace_commits && cycle >= trace_from) {
            --trace_commits;
            printf("  commit hart %d cycle %" PRIu64 " pc %016" PRIx64 " inst %08x priv %u rd x%d=%016" PRIx64 " ma %016" PRIx64 "\n",
                   h, cycle, pc, inst, harts[unsigned(h)].priv, rd, rd_val, maddr);
        }
        last_retire_cycle = cycle;
        iss::Hart& H = harts[unsigned(h)];
        char buf[512];
        if (H.pc != pc) {
            snprintf(buf, sizeof buf, "hart %d cycle %" PRIu64 ": retired pc %016" PRIx64 ", reference pc %016" PRIx64,
                     h, cycle, pc, H.pc);
            return fail(buf);
        }
        iss::Outcome o = H.step();
        uint32_t in = o.inst;
        if (trace_mmio && cycle >= trace_from && (o.is_load || o.is_store) &&
            o.paddr >= 0x0C000000 && o.paddr < 0x10000100)
            printf("  mmio cycle %" PRIu64 " pc %016" PRIx64 " %s pa %08" PRIx64 " rd %016" PRIx64
                   " st %016" PRIx64 "\n", cycle, pc, o.is_store ? "store" : "load ", o.paddr, rd_val, mdata);
        if (o.trap) {
            snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 " inst %08x: retired, but the reference traps (cause %" PRIu64 ")",
                     h, pc, in, o.cause);
            return fail(buf);
        }
        if (in != inst) {
            snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 ": instruction %08x, memory holds %08x", h, pc, inst, in);
            return fail(buf);
        }
        // the RTL reports FP destination registers as rd 32..63
        bool dut_fwe = rd_we && rd >= 32;
        if (dut_fwe != o.f_we || (o.f_we && (unsigned(rd) != 32 + o.frd || (!o.nondet && rd_val != o.f_val)))) {
            snprintf(buf, sizeof buf,
                     "hart %d pc %016" PRIx64 " inst %08x: f write f%d=%016" PRIx64 " (we %d), reference f%u=%016" PRIx64 " (we %d)",
                     h, pc, in, rd - 32, rd_val, dut_fwe, o.frd, o.f_val, o.f_we);
            return fail(buf);
        }
        bool dut_we = rd_we && rd != 0 && rd < 32;
        if (dut_we != o.rd_we || (o.rd_we && (unsigned(rd) != o.rd || (!o.nondet && rd_val != o.rd_val)))) {
            snprintf(buf, sizeof buf,
                     "hart %d pc %016" PRIx64 " inst %08x: rd write x%d=%016" PRIx64 " (we %d), reference x%u=%016" PRIx64 " (we %d)",
                     h, pc, in, rd, rd_val, dut_we, o.rd, o.rd_val, o.rd_we);
            return fail(buf);
        }
        if ((o.is_load || o.is_store) && maddr != o.maddr) {
            snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 ": memory address %016" PRIx64 ", reference %016" PRIx64,
                     h, pc, maddr, o.maddr);
            return fail(buf);
        }
        if (o.sc && rd_val > 1) {
            snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 ": SC returned %016" PRIx64 ", must be 0 or 1", h, pc, rd_val);
            return fail(buf);
        }
        if (o.is_store) {
            uint64_t m = o.msize == 8 ? ~0ULL : ((1ULL << (8 * o.msize)) - 1);
            // the RTL reports rs2 for an AMO; the reference holds the value to write
            uint64_t want = o.amo ? (H.x[(inst >> 20) & 31] & m) : o.mdata;
            if ((mdata & m) != want) {
                snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 ": store data %016" PRIx64 ", reference %016" PRIx64,
                         h, pc, mdata & m, want);
                return fail(buf);
            }
            if (mem.in_ram(o.paddr, o.msize) && !(o.sc && rd_val != 0))
                pending.push_back({o.paddr, o.msize, o.mdata});
        }
        H.retire(o, o.nondet, rd_val);
        ++res.retired;
    }

    std::string exit_on;        // +exit_on=TEXT: pass once the console has printed TEXT
    std::string input;          // +input=TEXT: typed into the UART ...
    std::string input_after;    // ... once the console has printed this (+input_after=TEXT)
    size_t input_pos = 0;
    uint64_t next_input_cycle = 0;
    uint64_t trace_from = 0;    // +trace_from=CYCLE: traces below start at this cycle
    bool trace_mmio = false;    // +mmio: print device loads and stores (PLIC, UART)
    unsigned trace_traps = 0;   // +traps=N: print the first N traps
    unsigned trace_commits = 0; // +commits=N: print the first N retired instructions

    void on_trap(int h, uint64_t cause, uint64_t epc, uint64_t tval) {
        if (failed) return;
        if (trace_traps && cycle >= trace_from) {
            --trace_traps;
            printf("  trap hart %d cycle %" PRIu64 " cause %" PRIx64 " epc %016" PRIx64 " tval %016" PRIx64 "\n",
                   h, cycle, cause, epc, tval);
        }
        last_retire_cycle = cycle;
        iss::Hart& H = harts[unsigned(h)];
        char buf[512];
        if (H.pc != epc) {
            snprintf(buf, sizeof buf, "hart %d: trap at pc %016" PRIx64 ", reference pc %016" PRIx64, h, epc, H.pc);
            return fail(buf);
        }
        if (cause >> 63) {
            unsigned code = unsigned(cause & 63);
            if (!H.irq_enabled(code)) {
                snprintf(buf, sizeof buf, "hart %d pc %016" PRIx64 ": interrupt %u taken while disabled", h, epc, code);
                return fail(buf);
            }
            H.take_trap(cause, 0);
            ++res.irqs;
            return;
        }
        iss::Outcome o = H.step();
        if (!o.trap || o.cause != cause || o.tval != tval) {
            snprintf(buf, sizeof buf,
                     "hart %d pc %016" PRIx64 " inst %08x: trap cause %" PRIu64 " tval %016" PRIx64
                     ", reference trap=%d cause %" PRIu64 " tval %016" PRIx64,
                     h, epc, o.inst, cause, tval, o.trap, o.cause, o.tval);
            return fail(buf);
        }
        H.take_trap(cause, tval);
        ++res.traps;
    }

    void end_of_cycle() {
        for (auto& s : pending) mem.write(s.addr, s.n, s.data);
        pending.clear();
    }

    // ---------------- image loading ----------------
    std::map<uint64_t, uint64_t> image;   // doubleword address -> value

    void add_word(uint64_t a, uint32_t w) {
        uint64_t d = a & ~7ULL;
        uint64_t& v = image[d];
        unsigned sh = unsigned(a & 4) * 8;
        v = (v & ~(0xFFFFFFFFULL << sh)) | (uint64_t(w) << sh);
        mem.write(a, 4, w);
    }
    bool add_bytes(uint64_t a, const uint8_t* p, size_t n) {
        if (!mem.in_ram(a, unsigned(n ? 1 : 0)) || (n && !mem.in_ram(a + n - 1, 1))) {
            fprintf(stderr, "image bytes %016" PRIx64 "+%zx are outside RAM\n", a, n);
            return false;
        }
        for (size_t i = 0; i < n; ++i) {
            uint64_t d = (a + i) & ~7ULL;
            unsigned sh = unsigned((a + i) & 7) * 8;
            image[d] = (image[d] & ~(0xFFULL << sh)) | (uint64_t(p[i]) << sh);
            mem.write(a + i, 1, p[i]);
        }
        return true;
    }

    // A flat binary at a physical address (e.g. OpenSBI's fw_*.bin, a kernel Image).
    bool load_bin(const std::string& path, uint64_t addr) {
        std::ifstream f(path, std::ios::binary);
        if (!f) return false;
        std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        return add_bytes(addr, b.data(), b.size());
    }

    // Minimal ELF64 loader: PT_LOAD segments and the "tohost" symbol.
    bool load_elf(const std::string& path, uint64_t& tohost) {
        std::ifstream f(path, std::ios::binary);
        if (!f) return false;
        std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        auto rd = [&](size_t off, unsigned n) {
            uint64_t v = 0;
            for (unsigned i = 0; i < n; ++i) v |= uint64_t(b.at(off + i)) << (8 * i);
            return v;
        };
        if (b.size() < 64 || b[0] != 0x7F || b[1] != 'E' || b[4] != 2) return false;
        uint64_t phoff = rd(0x20, 8), shoff = rd(0x28, 8);
        unsigned phnum = unsigned(rd(0x38, 2)), shnum = unsigned(rd(0x3C, 2));
        for (unsigned i = 0; i < phnum; ++i) {
            size_t ph = size_t(phoff) + 56 * i;
            if (rd(ph, 4) != 1) continue;
            uint64_t off = rd(ph + 8, 8), paddr = rd(ph + 24, 8), filesz = rd(ph + 32, 8);
            if (!add_bytes(paddr, &b.at(size_t(off)), size_t(filesz))) return false;
        }
        tohost = 0;
        for (unsigned i = 0; i < shnum; ++i) {
            size_t sh = size_t(shoff) + 64 * i;
            if (rd(sh + 4, 4) != 2) continue;   // SHT_SYMTAB
            uint64_t off = rd(sh + 24, 8), size = rd(sh + 32, 8);
            unsigned link = unsigned(rd(sh + 40, 4));
            uint64_t stroff = rd(size_t(shoff) + 64 * link + 24, 8);
            for (uint64_t s = 0; s + 24 <= size; s += 24) {
                const char* name = reinterpret_cast<const char*>(&b.at(size_t(stroff + rd(size_t(off + s), 4))));
                if (std::string(name) == "tohost") tohost = rd(size_t(off + s + 8), 8);
            }
        }
        return true;
    }

    // ---------------- running ----------------
    template <typename Top>
    RunResult run(Top* top, uint64_t tohost, uint64_t max_cycles) {
        auto tick = [&]() {
            top->clk = 0;
            top->eval();
            if (pre_edge && top->rst_n) pre_edge();
            top->clk = 1;
            top->eval();
            ++cycle;
            end_of_cycle();
        };
        top->rst_n = 0;
        top->load_en_i = 0;
        top->uart_rx_valid_i = 0;
        top->uart_rx_data_i = 0;
        top->tohost_addr_i = tohost;
        top->clk = 0;
        top->eval();
        for (auto& kv : image) {
            top->load_en_i = 1;
            top->load_addr_i = kv.first;
            top->load_data_i = kv.second;
            tick();
        }
        top->load_en_i = 0;
        for (int i = 0; i < 4; ++i) tick();
        top->rst_n = 1;
        cycle = 0;
        last_retire_cycle = 0;

        while (!failed && cycle < max_cycles) {
            tick();
            if (top->uart_tx_valid_o) {
                char ch = char(top->uart_tx_data_o);
                res.uart += ch;
                if (verbose) { putchar(ch); fflush(stdout); }
                if (!exit_on.empty() && res.uart.size() >= exit_on.size() &&
                    res.uart.compare(res.uart.size() - exit_on.size(), exit_on.size(), exit_on) == 0) {
                    res.pass = true;
                    break;
                }
            }
            // typed input: one byte at a time, a few thousand cycles apart
            top->uart_rx_valid_i = 0;
            if (input_pos < input.size() && cycle >= next_input_cycle && top->uart_rx_ready_o &&
                (input_after.empty() || res.uart.find(input_after) != std::string::npos)) {
                top->uart_rx_valid_i = 1;
                top->uart_rx_data_i = uint8_t(input[input_pos++]);
                next_input_cycle = cycle + 5000;
            }
            if (top->exit_valid_o) {
                uint64_t v = top->exit_val_o;
                if (top->exit_src_o) {
                    res.pass = (v == 1);
                    if (!res.pass) res.why = "tohost reports failure in test " + std::to_string(v >> 1);
                } else {
                    res.pass = (v == 0);
                    if (!res.pass) res.why = "finisher reports failure code " + std::to_string(v);
                }
                break;
            }
            if (cycle - last_retire_cycle > 20000) fail("no instruction retired for 20000 cycles (deadlock)");
        }
        if (!failed && !res.pass && !top->exit_valid_o && cycle >= max_cycles) fail("cycle limit reached");
        if (failed) res.pass = false;
        res.cycles = cycle;
        return res;
    }
};

extern "C" void brv_commit(int hart, long long pc, int inst, int rd_we, int rd, long long rd_val,
                           long long maddr, long long mdata) {
    g_harness->on_commit(hart, uint64_t(pc), uint32_t(inst), rd_we, rd, uint64_t(rd_val), uint64_t(maddr),
                         uint64_t(mdata));
}

extern "C" void brv_trap(int hart, long long cause, long long epc, long long tval) {
    g_harness->on_trap(hart, uint64_t(cause), uint64_t(epc), uint64_t(tval));
}
