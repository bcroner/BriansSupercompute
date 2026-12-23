// SPDX-License-Identifier: AGPL-3.0-or-later
// Lane testbench: 16 workers and the shared cache, in lockstep with 16
// reference models that share one memory.
//
//   Vlane +elf=prog.elf [+workers=N] [+memlat=MAX] [+seed=N] [+irq=PERCENT]
//         [+maxcycles=N] [+pin=HEXMASK64] [+trace]
//
// The testbench is the lane controller: it sets the reset vector, starts N
// workers and (with +irq) toggles their software and external interrupts at
// random. Unit memory sits behind the refill port with a random latency of
// 0..MAX cycles. Each worker's retirements are compared with its model (pc,
// instruction, trap, destination register, store address and data). An SC's
// outcome is taken from the RTL, since another worker may have broken the
// reservation. A program ends when every started worker has written its slot
// tohost + 8 * worker (1 = pass); the testbench then has the lane clean all
// lines and compares all of unit memory with the models' memory.
#include <cstdio>
#include <cstring>
#include <memory>
#include <random>
#include <string>
#include <vector>
#include "Vlane.h"
#include "verilated.h"
#include "elf.hpp"
#include "worker_iss.hpp"

static constexpr int NW = 16;

int main(int argc, char** argv) {
    std::string path;
    int nworkers = 16;
    unsigned memlat = 8, irq_pct = 0;
    uint64_t seed = 1, max_cycles = 20000000;
    uint64_t pin_lo = 0;
    bool check_db = false;
    bool trace = false;
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a.rfind("+elf=", 0) == 0) path = a.substr(5);
        else if (a.rfind("+workers=", 0) == 0) nworkers = std::stoi(a.substr(9));
        else if (a.rfind("+memlat=", 0) == 0) memlat = unsigned(std::stoul(a.substr(8)));
        else if (a.rfind("+seed=", 0) == 0) seed = std::stoull(a.substr(6));
        else if (a.rfind("+irq=", 0) == 0) irq_pct = unsigned(std::stoul(a.substr(5)));
        else if (a.rfind("+maxcycles=", 0) == 0) max_cycles = std::stoull(a.substr(11));
        else if (a == "+check_db") check_db = true;
        else if (a.rfind("+pin=", 0) == 0) pin_lo = std::stoull(a.substr(5), nullptr, 16);
        else if (a == "+trace") trace = true;
    }
    elf::Image img;
    if (!elf::load(path, img)) { std::printf("FAIL %s: cannot load\n", path.c_str()); return 1; }
    worker::Mem unit, model;                     // unit memory (behind the lane) and the models' memory
    for (auto& s : img.segs) std::memcpy(&unit.ram[s.addr - unit.base], s.bytes.data(), s.bytes.size());
    model.ram = unit.ram;
    std::vector<std::unique_ptr<worker::Iss>> iss;
    for (int w = 0; w < NW; w++) {
        iss.emplace_back(new worker::Iss(&model));
        iss.back()->hartid = w;
        iss.back()->pc = img.entry;
    }

    auto ctx = std::make_unique<VerilatedContext>();
    auto top = std::make_unique<Vlane>(ctx.get());
    std::mt19937_64 rng(seed);
    uint64_t mtime = 0;
    unsigned wait = 0;
    bool waiting = false;

    auto ctl_write = [&](unsigned addr, uint64_t v) { top->ctl_req_i = 1; top->ctl_we_i = 1; top->ctl_addr_i = addr; top->ctl_wdata_i = v; };
    auto ctl_idle = [&]() { top->ctl_req_i = 0; top->ctl_we_i = 0; };

    // one clock cycle; returns false on a lockstep failure
    std::string why;
    std::vector<int> done(NW, 0);
    uint64_t retired = 0;
    auto cycle = [&](bool check) -> bool {
        mtime++;
        top->mtime_i = mtime;
        top->eval();
        // refill port: answer after a random latency
        top->mem_ready_i = 0; top->mem_err_i = 0;
        bool do_write = false;
        if (top->mem_req_o) {
            if (!waiting) { waiting = true; wait = memlat ? unsigned(rng() % (memlat + 1)) : 0; }
            if (wait == 0) {
                uint64_t a = top->mem_addr_o;
                top->mem_ready_i = 1;
                if (!unit.in_ram(a, 128)) top->mem_err_i = 1;
                else if (!top->mem_we_o) {
                    for (int i = 0; i < 32; i++) top->mem_rdata_i[i] = uint32_t(unit.read(a + 4 * i, 4));
                } else do_write = true;
                waiting = false;
            } else wait--;
        }
        top->eval();
        uint64_t wa = top->mem_addr_o;
        std::vector<uint8_t> wd(128), wm(128);
        if (do_write && !top->mem_err_i) {
            for (int i = 0; i < 128; i++) {
                wd[i] = uint8_t(top->mem_wdata_o[i / 4] >> (8 * (i % 4)));
                wm[i] = (top->mem_wmask_o[i / 32] >> (i % 32)) & 1;
            }
        }
        if (trace && top->mem_req_o && top->mem_ready_i)
            std::printf("%8llu PORT %s [%016llx] err %d word0 %016llx\n", (unsigned long long)mtime, top->mem_we_o ? "WR" : "RD",
                        (unsigned long long)wa, top->mem_err_i,
                        (unsigned long long)(top->mem_we_o ? (uint64_t(top->mem_wdata_o[9]) << 32 | top->mem_wdata_o[8]) : (uint64_t(top->mem_rdata_i[9]) << 32 | top->mem_rdata_i[8])));
        top->clk = 1; top->eval();
        if (do_write && !top->mem_err_i)
            for (int i = 0; i < 128; i++) if (wm[i]) unit.ram[wa - unit.base + i] = wd[i];
        // lockstep
        if (check) {
            for (int w = 0; w < NW; w++) {
                if (!((top->rvfi_valid_o >> w) & 1)) continue;
                retired++;
                worker::Iss& m = *iss[w];
                m.mtime = mtime;
                worker::Retire r;
                bool irq = (top->rvfi_irq_o >> w) & 1;
                uint64_t pc = top->rvfi_pc_o[w], cause = top->rvfi_cause_o[w], tval = top->rvfi_tval_o[w];
                uint32_t insn = top->rvfi_insn_o[w];
                unsigned rd = top->rvfi_rd_o[w];
                uint64_t rdv = top->rvfi_rd_wdata_o[w], maddr = top->rvfi_mem_addr_o[w], mwdata = top->rvfi_mem_wdata_o[w];
                uint8_t wmask = top->rvfi_mem_wmask_o[w];
                bool trap = (top->rvfi_trap_o >> w) & 1, amo = (top->rvfi_mem_amo_o >> w) & 1;
                if (irq) {
                    int c = int(cause & 0xF);
                    bool en = ((m.mie >> c) & 1) && (m.priv < 3 || (m.mstatus & 8));
                    if (!en) { why = "worker " + std::to_string(w) + " took a disabled interrupt"; return false; }
                    r = m.take_irq(c);
                } else {
                    m.sc_force = wmask ? 0 : 1;
                    r = m.step();
                    m.sc_force = -1;
                }
                if (trace)
                    std::printf("%8llu w%-2d pc %016llx insn %08x%s rd x%u = %016llx  st [%016llx] %02x %016llx\n", (unsigned long long)mtime, w,
                                (unsigned long long)pc, insn, trap ? " TRAP" : "", rd, (unsigned long long)rdv,
                                (unsigned long long)maddr, wmask, (unsigned long long)mwdata);
                char buf[600];
                auto bad = [&](const char* what) {
                    std::snprintf(buf, sizeof buf, "worker %d, %s: RTL pc %016llx insn %08x trap %d cause %llx tval %llx rd x%u=%016llx "
                                  "store [%llx] mask %02x data %016llx | model pc %016llx insn %08x trap %d cause %llx tval %llx rd x%u=%016llx store %d [%llx]=%llx",
                                  w, what, (unsigned long long)pc, insn, trap, (unsigned long long)cause, (unsigned long long)tval, rd,
                                  (unsigned long long)rdv, (unsigned long long)maddr, wmask, (unsigned long long)mwdata,
                                  (unsigned long long)r.pc, r.insn, r.trap, (unsigned long long)r.cause, (unsigned long long)r.tval,
                                  r.rd, (unsigned long long)r.rd_val, r.store, (unsigned long long)r.maddr, (unsigned long long)r.mdata);
                    why = buf;
                    return false;
                };
                if (pc != r.pc || (!irq && insn != r.insn)) return bad("pc/instruction");
                if (trap != r.trap) return bad("trap");
                if (r.trap && (cause != ((r.irq ? 1ull << 63 : 0) | r.cause) || tval != (r.irq ? 0 : r.tval))) return bad("trap cause/value");
                if (!r.trap) {
                    if (rd != r.rd) return bad("destination register");
                    if (r.rd && rdv != r.rd_val) {
                        if (r.nondet) m.x[r.rd] = rdv;
                        else return bad("register value");
                    }
                    if (r.store != (wmask != 0)) return bad("store");
                    if (r.store) {
                        if (maddr != r.maddr) return bad("store address");
                        if (!amo) {
                            unsigned lo = unsigned(r.maddr & 7);
                            uint64_t d = mwdata >> (8 * lo);
                            if (r.msize < 8) d &= (1ull << (8 * r.msize)) - 1;
                            if (d != r.mdata) return bad("store data");
                        }
                        if (img.tohost && r.maddr >= img.tohost && r.maddr < img.tohost + 8 * NW && ((r.maddr - img.tohost) & 7) == 0) {
                            int slot = int((r.maddr - img.tohost) / 8);
                            if (r.mdata != 1) { why = "worker " + std::to_string(slot) + ": test " + std::to_string(r.mdata >> 1) + " failed"; return false; }
                            done[slot] = 1;
                        }
                    }
                }
            }
        }
        top->clk = 0; top->eval();
        return true;
    };

    // reset, then start the workers
    top->rst_n = 0; top->clk = 0; top->ctl_req_i = 0; top->eval();
    top->clk = 1; top->eval(); top->clk = 0; top->eval();
    top->rst_n = 1;
    ctl_write(0x008, img.entry); cycle(false);
    if (pin_lo) { ctl_write(0x040, pin_lo); cycle(false); }
    ctl_write(0x000, nworkers >= 16 ? 0xFFFF : ((1u << nworkers) - 1)); cycle(false);
    ctl_idle();

    bool ok = true;
    uint64_t cyc = 0;
    unsigned msip = 0, meip = 0;
    for (; cyc < max_cycles; cyc++) {
        if (irq_pct && (rng() % 100) < irq_pct) {
            int w = int(rng() % nworkers);
            if (rng() & 1) { msip ^= 1u << w; ctl_write(0x300 + 8 * w, (msip >> w) & 1); }
            else { meip ^= 1u << w; ctl_write(0x020, meip); }
        } else ctl_idle();
        if (!cycle(true)) { ok = false; break; }
        int n = 0;
        for (int w = 0; w < nworkers; w++) n += done[w];
        if (n == nworkers) break;
    }
    ctl_idle();
    if (ok && cyc >= max_cycles) { ok = false; why = "cycle limit"; }
    // write every dirty line back and compare unit memory with the models' memory
    if (ok) {
        ctl_write(0x000, 0); cycle(false);                 // stop the workers
        ctl_write(0x028, 2); cycle(false);                 // clean all
        ctl_idle();
        uint64_t n = 0;
        do { cycle(false); top->ctl_addr_i = 0x010; top->eval(); } while (((top->ctl_rdata_o >> 16) & 1) && ++n < 1000000);
        if (check_db) {                                   // lane_test: every worker rang its doorbell
            top->ctl_addr_i = 0x018; top->eval();
            uint64_t want = nworkers >= 16 ? 0xFFFF : ((1u << nworkers) - 1);
            if (top->ctl_rdata_o != want) { ok = false; why = "DOORBELL pending bits"; }
            if (!top->ctl_irq_o) { ok = false; why = "ctl_irq_o not raised for a pending doorbell"; }
            for (int w = 0; ok && w < nworkers; w++) {
                top->ctl_addr_i = 0x100 + 8 * w; top->eval();
                if (top->ctl_rdata_o != (0xD0000000ull | w)) { ok = false; why = "doorbell value of worker " + std::to_string(w); }
            }
            if (ok) {                                     // W1C clears exactly the bits written
                ctl_write(0x018, 0x5555); cycle(false); ctl_idle();
                top->ctl_addr_i = 0x018; top->eval();
                if (top->ctl_rdata_o != (want & ~0x5555ull)) { ok = false; why = "DOORBELL W1C"; }
                ctl_write(0x018, 0xFFFF); cycle(false); ctl_idle(); top->eval();
                if (top->ctl_irq_o) { ok = false; why = "ctl_irq_o stays raised after W1C"; }
            }
        }
        for (size_t i = 0; ok && i < unit.ram.size(); i++) {
            if (unit.ram[i] != model.ram[i]) {
                char b[160];
                std::snprintf(b, sizeof b, "after clean-all, unit memory at %llx is %02x, the models wrote %02x",
                              (unsigned long long)(unit.base + i), unit.ram[i], model.ram[i]);
                why = b; ok = false; break;
            }
        }
    }
    std::printf("%s %s (%llu cycles, %llu retired, %d workers)%s%s\n", ok ? "PASS" : "FAIL", path.c_str(),
                (unsigned long long)cyc, (unsigned long long)retired, nworkers, why.empty() ? "" : ": ", why.c_str());
    return ok ? 0 : 1;
}
