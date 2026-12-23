// SPDX-License-Identifier: AGPL-3.0-or-later
// Worker core lockstep testbench: the RTL and the reference model (worker_iss.hpp)
// run the same program; every retired instruction or trap is compared (pc,
// instruction, trap cause and value, destination register and value), and
// every store the RTL performs is compared with the model's.
//
//   Vworker_core +elf=prog.elf [+elf=...] [+wait=PERCENT] [+seed=N]
//                [+irq=PERCENT] [+maxcycles=N] [+trace]
//
// +wait inserts random wait states on both buses. +irq toggles the interrupt
// inputs at random (for programs written to take interrupts). A program ends
// when it writes `tohost` (1 = pass).
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <memory>
#include <random>
#include <string>
#include <vector>
#include "Vworker_core.h"
#include "verilated.h"
#include "elf.hpp"
#include "worker_iss.hpp"

struct Store { uint64_t addr, data; unsigned size; };

struct Result { bool pass = false; std::string why; uint64_t cycles = 0, retired = 0; };

static Result run(const std::string& path, unsigned wait_pct, unsigned irq_pct, uint64_t seed, uint64_t max_cycles, bool trace) {
    Result res;
    elf::Image img;
    if (!elf::load(path, img)) { res.why = "cannot load"; return res; }
    worker::Mem mem_rtl, mem_iss;
    for (auto& s : img.segs) {
        if (!mem_rtl.in_ram(s.addr, unsigned(s.bytes.size()))) { res.why = "segment outside RAM"; return res; }
        std::memcpy(&mem_rtl.ram[s.addr - mem_rtl.base], s.bytes.data(), s.bytes.size());
    }
    mem_iss.ram = mem_rtl.ram;
    worker::Iss iss(&mem_iss);
    iss.pc = img.entry;

    auto ctx = std::make_unique<VerilatedContext>();
    auto top = std::make_unique<Vworker_core>(ctx.get());
    std::mt19937_64 rng(seed);
    auto chance = [&](unsigned pct) { return pct && (rng() % 100) < pct; };

    // memory side: reservation for LR/SC, the same rule as the model
    bool resv = false;
    uint64_t resv_addr = 0;
    std::deque<Store> stores;
    uint64_t mtime = 0;
    unsigned irq_bits = 0;
    // CLINT-style devices: msip 0x0200_0000, mtimecmp 0x0200_4000, mtime 0x0200_BFF8,
    // and an external-interrupt test register at 0x0C00_0000 (bit 0 drives meip)
    uint64_t mtimecmp = ~0ull;
    uint32_t msip_reg = 0, meip_reg = 0;
    auto dev_read = [&](uint64_t a) -> uint64_t {          // doubleword-aligned
        if (a == 0x02000000ull) return msip_reg;
        if (a == 0x02004000ull) return mtimecmp;
        if (a == 0x0200BFF8ull) return mtime;
        if (a == 0x0C000000ull) return meip_reg;
        return 0;
    };
    auto dev_write = [&](uint64_t a, uint64_t v, uint8_t m) {
        uint64_t bm = 0;
        for (int i = 0; i < 8; i++) if (m >> i & 1) bm |= 0xFFull << (8 * i);
        uint64_t cur = dev_read(a), nv = (cur & ~bm) | (v & bm);
        if (a == 0x02000000ull) msip_reg = nv & 1;
        if (a == 0x02004000ull) mtimecmp = nv;
        if (a == 0x0C000000ull) meip_reg = nv & 1;
    };

    top->reset_pc_i = 0x80000000ull;
    top->rst_n = 0; top->clk = 0; top->eval();
    top->clk = 1; top->eval(); top->clk = 0; top->eval();
    top->rst_n = 1;
    if (img.entry != 0x80000000ull) { res.why = "entry is not the reset vector"; return res; }

    uint64_t last_retire = 0;
    int missed = 0;
    for (uint64_t cyc = 0; cyc < max_cycles; cyc++) {
        // inputs for this cycle
        mtime += 1;
        top->mtime_i = mtime;
        if (irq_pct && chance(irq_pct)) irq_bits ^= 1u << (rng() % 3);
        top->msip_i = (irq_bits & 1) | msip_reg;
        top->mtip_i = ((irq_bits >> 1) & 1) | (mtime >= mtimecmp);
        top->meip_i = ((irq_bits >> 2) & 1) | meip_reg;
        iss.mip_ext = (uint64_t(top->msip_i) << 3) | (uint64_t(top->mtip_i) << 7) | (uint64_t(top->meip_i) << 11);
        bool iready = !chance(wait_pct), dready = !chance(wait_pct);
        top->eval();
        // instruction bus
        top->ibus_ready_i = 0; top->ibus_err_i = 0; top->ibus_rdata_i = 0;
        if (top->ibus_req_o) {
            uint64_t a = top->ibus_addr_o;
            top->ibus_ready_i = iready;
            if (mem_rtl.in_ram(a, 4)) top->ibus_rdata_i = uint32_t(mem_rtl.read(a, 4));
            else top->ibus_err_i = 1;
        }
        // data bus (answers combinationally; the write happens at the clock edge below)
        top->dbus_ready_i = 0; top->dbus_err_i = 0; top->dbus_rdata_i = 0;
        bool do_access = false;
        // the request as presented this cycle (outputs change after the edge)
        const uint64_t d_addr = top->dbus_addr_o, d_wdata = top->dbus_wdata_o;
        const uint8_t d_mask = top->dbus_wmask_o;
        const bool d_amo = top->dbus_amo_o, d_we = top->dbus_we_o;
        const unsigned d_f5 = top->dbus_amo_f5_o;
        if (top->dbus_req_o) {
            uint64_t a = top->dbus_addr_o;
            top->dbus_ready_i = dready;
            bool dev = !top->dbus_cbo_o && !top->dbus_amo_o && worker::Mem::is_dev(a, 8);
            bool ok = top->dbus_cbo_o ? mem_rtl.in_ram(a & ~127ull, 128) : mem_rtl.in_ram(a, 8);
            if (dev) {
                top->dbus_rdata_i = dev_read(a);
                do_access = dready;
            } else if (!ok) top->dbus_err_i = 1;
            else {
                uint64_t old = mem_rtl.read(a, 8);
                top->dbus_rdata_i = old;
                if (top->dbus_amo_o) {
                    unsigned lane = (top->dbus_wmask_o == 0xF0) ? 32 : 0;
                    uint64_t ea = a + (lane ? 4 : 0);
                    if (top->dbus_amo_f5_o == 3) top->dbus_rdata_i = uint64_t(!(resv && resv_addr == ea)) << lane;   // SC result
                }
                do_access = dready;
            }
        }
        top->eval();
        // clock edge
        top->clk = 1; top->eval();
        if (do_access && worker::Mem::is_dev(d_addr, 8)) {
            if (d_we) {
                dev_write(d_addr, d_wdata, d_mask);
                unsigned lo = __builtin_ctz(d_mask), n = __builtin_popcount(d_mask);
                uint64_t d = d_wdata >> (8 * lo);
                if (n < 8) d &= (1ull << (8 * n)) - 1;
                stores.push_back({d_addr + lo, d, n});
            }
        } else if (do_access) {
            uint64_t a = d_addr;
            uint64_t old = mem_rtl.read(a, 8);
            uint8_t m = d_mask;
            auto merge = [&](uint64_t nv) {
                uint64_t bm = 0;
                for (int i = 0; i < 8; i++) if (m >> i & 1) bm |= 0xFFull << (8 * i);
                return (old & ~bm) | (nv & bm);
            };
            unsigned lane = (m == 0xF0) ? 32 : 0;
            bool w = m != 0xFF;
            uint64_t ea = a + (lane ? 4 : 0);
            unsigned size = w ? 4 : 8;
            if (d_amo) {
                unsigned f5 = d_f5;
                uint64_t cur = w ? uint64_t(worker::sx(old >> lane, 32)) : old;
                uint64_t src = d_wdata >> lane;
                uint64_t s = w ? uint64_t(worker::sx(src, 32)) : src;
                int64_t sa = int64_t(cur), sb = int64_t(s);
                bool write = true;
                uint64_t nv = 0;
                switch (f5) {
                    case 2: resv = true; resv_addr = ea; write = false; break;           // LR
                    case 3:                                                              // SC
                        write = resv && resv_addr == ea; nv = s; resv = false; break;
                    case 1: nv = s; break;
                    case 0: nv = cur + s; break;
                    case 4: nv = cur ^ s; break;
                    case 12: nv = cur & s; break;
                    case 8: nv = cur | s; break;
                    case 16: nv = sa < sb ? cur : s; break;
                    case 20: nv = sa < sb ? s : cur; break;
                    case 24: nv = (w ? uint32_t(cur) < uint32_t(s) : cur < s) ? cur : s; break;
                    default: nv = (w ? uint32_t(cur) < uint32_t(s) : cur < s) ? s : cur; break;
                }
                if (write) {
                    mem_rtl.write(a, merge(nv << lane), 8);
                    stores.push_back({ea, w ? (nv & 0xFFFFFFFFull) : nv, size});
                    if (f5 != 3 && resv && (resv_addr >> 3) == (ea >> 3)) resv = false;
                }
            } else if (d_we) {
                mem_rtl.write(a, merge(d_wdata), 8);
                unsigned lo = __builtin_ctz(m), n = __builtin_popcount(m);
                uint64_t d = (d_wdata >> (8 * lo));
                if (n < 8) d &= (1ull << (8 * n)) - 1;
                stores.push_back({a + lo, d, n});
                if (resv && (resv_addr >> 3) == ((a + lo) >> 3)) resv = false;
            }
        }
        // retire comparison (the W stage outputs, after the edge)
        if (top->rvfi_valid_o) {
            last_retire = cyc;
            res.retired++;
            worker::Retire r;
            iss.mtime = mtime;
            // an interrupt pending and enabled for several retirements without being taken is a bug
            if (!top->rvfi_irq_o && iss.pending_irq() >= 0) {
                if (++missed > 3) { res.why = "interrupt " + std::to_string(iss.pending_irq()) + " pending and enabled but not taken"; res.cycles = cyc; return res; }
            } else missed = 0;
            if (top->rvfi_irq_o) {
                int c = int(top->rvfi_cause_o & 0xF);
                bool en = ((iss.mie >> c) & 1) && (iss.priv < 3 || (iss.mstatus & 8));
                if (!en) { res.why = "RTL took interrupt " + std::to_string(c) + " that the model has disabled"; res.cycles = cyc; return res; }
                r = iss.take_irq(c);
            } else {
                r = iss.step();
            }
            if (trace)
                std::printf("%8llu pc %016llx insn %08x%s rd x%u = %016llx\n", (unsigned long long)cyc,
                            (unsigned long long)top->rvfi_pc_o, top->rvfi_insn_o, top->rvfi_trap_o ? " TRAP" : "",
                            top->rvfi_rd_o, (unsigned long long)top->rvfi_rd_wdata_o);
            char buf[512];
            auto mismatch = [&](const char* what) {
                std::snprintf(buf, sizeof buf,
                    "%s at pc %016llx: RTL pc %016llx insn %08x trap %d cause %llx tval %llx rd x%u=%016llx | "
                    "model pc %016llx insn %08x trap %d cause %llx tval %llx rd x%u=%016llx",
                    what, (unsigned long long)r.pc, (unsigned long long)top->rvfi_pc_o, top->rvfi_insn_o, top->rvfi_trap_o,
                    (unsigned long long)top->rvfi_cause_o, (unsigned long long)top->rvfi_tval_o, top->rvfi_rd_o,
                    (unsigned long long)top->rvfi_rd_wdata_o, (unsigned long long)r.pc, r.insn, r.trap,
                    (unsigned long long)r.cause, (unsigned long long)r.tval, r.rd, (unsigned long long)r.rd_val);
                res.why = buf; res.cycles = cyc;
            };
            if (top->rvfi_pc_o != r.pc || (!r.irq && top->rvfi_insn_o != r.insn)) { mismatch("pc/instruction"); return res; }
            if (bool(top->rvfi_trap_o) != r.trap) { mismatch("trap"); return res; }
            if (r.trap && (top->rvfi_cause_o != ((r.irq ? 1ull << 63 : 0) | r.cause) || top->rvfi_tval_o != (r.irq ? 0 : r.tval))) {
                mismatch("trap cause/value"); return res;
            }
            if (!r.trap) {
                if (top->rvfi_rd_o != r.rd) { mismatch("destination register"); return res; }
                if (r.rd && top->rvfi_rd_wdata_o != r.rd_val) {
                    if (r.nondet) iss.x[r.rd] = top->rvfi_rd_wdata_o;        // mcycle, time, mip: take the RTL's
                    else { mismatch("register value"); return res; }
                }
                if (r.store != (top->rvfi_mem_wmask_o != 0)) { mismatch("trace store flag"); return res; }
                if (r.store) {
                    if (stores.empty()) { mismatch("model stored, RTL did not"); return res; }
                    Store s = stores.front(); stores.pop_front();
                    if (top->rvfi_mem_addr_o != r.maddr) { mismatch("trace store address"); return res; }
                    if (s.addr != r.maddr || s.data != r.mdata || s.size != r.msize) {
                        std::snprintf(buf, sizeof buf, "store at pc %016llx: RTL [%llx]=%llx/%u, model [%llx]=%llx/%u",
                                      (unsigned long long)r.pc, (unsigned long long)s.addr, (unsigned long long)s.data, s.size,
                                      (unsigned long long)r.maddr, (unsigned long long)r.mdata, r.msize);
                        res.why = buf; res.cycles = cyc; return res;
                    }
                    if (img.tohost && r.maddr == img.tohost) {
                        res.pass = r.mdata == 1;
                        if (!res.pass) res.why = "test " + std::to_string(r.mdata >> 1) + " failed";
                        res.cycles = cyc;
                        return res;
                    }
                } else if (!stores.empty()) { mismatch("RTL stored, model did not"); return res; }
            }
        }
        top->clk = 0; top->eval();
        if (cyc - last_retire > 20000 && !top->sleep_o) { res.why = "no instruction retired for 20000 cycles"; res.cycles = cyc; return res; }
    }
    res.why = "cycle limit"; res.cycles = max_cycles;
    return res;
}

int main(int argc, char** argv) {
    std::vector<std::string> elfs;
    unsigned wait_pct = 0, irq_pct = 0;
    uint64_t seed = 1, max_cycles = 2000000;
    bool trace = false;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a.rfind("+elf=", 0) == 0) elfs.push_back(a.substr(5));
        else if (a.rfind("+wait=", 0) == 0) wait_pct = unsigned(std::stoul(a.substr(6)));
        else if (a.rfind("+irq=", 0) == 0) irq_pct = unsigned(std::stoul(a.substr(5)));
        else if (a.rfind("+seed=", 0) == 0) seed = std::stoull(a.substr(6));
        else if (a.rfind("+maxcycles=", 0) == 0) max_cycles = std::stoull(a.substr(11));
        else if (a == "+trace") trace = true;
    }
    int fails = 0;
    for (auto& e : elfs) {
        Result r = run(e, wait_pct, irq_pct, seed, max_cycles, trace);
        std::printf("%s %s (%llu cycles, %llu retired)%s%s\n", r.pass ? "PASS" : "FAIL", e.c_str(),
                    (unsigned long long)r.cycles, (unsigned long long)r.retired, r.why.empty() ? "" : ": ", r.why.c_str());
        if (!r.pass) fails++;
    }
    std::printf("%zu runs, %d failures\n", elfs.size(), fails);
    return fails != 0;
}
