// Unit testbench: NL + 1 controllers in lockstep with the BriansRISCV reference
// model (tb/controller), NL lanes of 16 workers, 8 MB unit RAM.
//
//   Vunit +elf=prog.elf                       bare-metal program (tohost or finisher ends it)
//   Vunit +bin=fw_payload.bin@0x80000000 [+bin=file@addr ...]
//         [+input_after=TEXT] [+input=TEXT] [+exit_on=TEXT] [+verbose]
//   common: +maxcycles=N +traps=N +commits=N +trace_from=CYCLE
//
// Every controller instruction is checked against the model. Lane write-backs
// are applied to the model memory in the cycle the unit performs them, so
// controllers that read what workers wrote stay in lockstep. (The workers are
// checked instruction by instruction in tb_lane; here their results are
// checked by the programs that run on the controllers.)
#include <cinttypes>
#include <cstdio>
#include <string>
#include <vector>

#include <map>

#include "Vunit.h"
#include "brv_harness.hpp"

#ifndef UNIT_LANES
#define UNIT_LANES 2
#endif

#ifdef UNIT_HBM_VIA_DIE
// The unit's HBM partition is on the die (spec 5.3): the unit reaches it over
// its die port, so this testbench stands in for the mega-lane cache and the
// HBM behind it. Everything the unit writes there is also given to the
// controllers' model, because a lane's line write-back no longer passes
// through the unit's bus where the model picks those up.
static constexpr uint64_t HBM_WIN_BASE = 0x100000000ull;
static constexpr uint64_t EXT_BASE     = 0x4000000000ull;
static constexpr uint64_t HBM_DIE_OFF  = 0;      // one unit here, so partition 0
#endif

int main(int argc, char** argv) {
    std::vector<std::string> elfs;
    std::vector<std::pair<std::string, uint64_t>> bins;
    uint64_t max_cycles = 5000000;
    bool verbose = false;
    unsigned trace_traps = 0, trace_commits = 0;
    uint64_t trace_from = 0;
    std::string exit_on, input, input_after;
    auto unescape = [](std::string v) {
        std::string o;
        for (size_t i = 0; i < v.size(); ++i)
            if (v[i] == '\\' && i + 1 < v.size()) { char c = v[++i]; o += c == 'n' ? '\n' : c == 'r' ? '\r' : c; }
            else o += v[i];
        return o;
    };
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a.rfind("+elf=", 0) == 0) elfs.push_back(a.substr(5));
        else if (a.rfind("+bin=", 0) == 0) {
            std::string v = a.substr(5);
            size_t at = v.rfind('@');
            if (at == std::string::npos) { printf("+bin needs file@address\n"); return 2; }
            bins.push_back({v.substr(0, at), std::stoull(v.substr(at + 1), nullptr, 0)});
        }
        else if (a.rfind("+maxcycles=", 0) == 0) max_cycles = std::stoull(a.substr(11));
        else if (a == "+verbose") verbose = true;
        else if (a.rfind("+traps=", 0) == 0) trace_traps = unsigned(std::stoul(a.substr(7)));
        else if (a.rfind("+commits=", 0) == 0) trace_commits = unsigned(std::stoul(a.substr(9)));
        else if (a.rfind("+trace_from=", 0) == 0) trace_from = std::stoull(a.substr(12));
        else if (a.rfind("+exit_on=", 0) == 0) exit_on = unescape(a.substr(9));
        else if (a.rfind("+input=", 0) == 0) input = unescape(a.substr(7));
        else if (a.rfind("+input_after=", 0) == 0) input_after = unescape(a.substr(13));
    }
    if (elfs.size() + bins.size() == 0) { printf("give +elf=FILE or +bin=FILE@ADDR\n"); return 2; }

    unsigned failures = 0;
#ifdef UNIT_HBM_VIA_DIE
    uint64_t ext_lat = 3;                        // cycles the die port takes to answer
    for (int i = 1; i < argc; i++)
        if (!strncmp(argv[i], "+extlat=", 8)) ext_lat = strtoull(argv[i] + 8, nullptr, 0);
#endif
    auto one = [&](const std::string& name, auto load) {
        Harness H(UNIT_LANES + 1);
        H.verbose = verbose;
        H.trace_traps = trace_traps;
        H.trace_commits = trace_commits;
        H.trace_from = trace_from;
        H.exit_on = exit_on;
        H.input = input;
        H.input_after = input_after;
        uint64_t tohost = 0;
        if (!load(H, tohost)) { printf("cannot load %s\n", name.c_str()); return false; }
        auto ctx = std::make_unique<VerilatedContext>();
        auto top = std::make_unique<Vunit>(ctx.get());
        uint64_t lane_words = 0, worker_retired = 0;
        Vunit* t = top.get();
#ifdef UNIT_HBM_VIA_DIE
        std::map<uint64_t, uint64_t> die_mem;    // the die's HBM, by die-port address
        uint64_t ext_wait = 0, ext_reads = 0, ext_writes = 0;
        t->ext_ready_i = 0;
        t->ext_rdata_i = 0;
        // the image's HBM words are on the die, not in the unit
        for (auto it = H.image.begin(); it != H.image.end();) {
            if (it->first >= HBM_WIN_BASE) {
                die_mem[EXT_BASE + HBM_DIE_OFF + (it->first - HBM_WIN_BASE)] = it->second;
                it = H.image.erase(it);
            } else {
                ++it;
            }
        }
#endif
        H.pre_edge = [&]() {
#ifdef UNIT_HBM_VIA_DIE
            if (t->ext_req_o) {
                if (ext_wait < ext_lat) {
                    ext_wait++;
                    t->ext_ready_i = 0;
                } else {
                    uint64_t a = t->ext_addr_o;
                    if (t->ext_we_o) {
                        uint64_t v = die_mem.count(a) ? die_mem[a] : 0;
                        for (unsigned b = 0; b < 8; b++)
                            if ((t->ext_wmask_o >> b) & 1) {
                                uint64_t byte = (t->ext_wdata_o >> (8 * b)) & 0xFF;
                                v = (v & ~(0xFFULL << (8 * b))) | (byte << (8 * b));
                                // A lane's write-back goes to the model's memory,
                                // because it no longer passes through the unit's
                                // bus where the model picks those up. A
                                // controller's store or atomic does not: the
                                // model performs it itself.
                                if (t->ext_lane_o)
                                    H.pending.push_back(
                                        {HBM_WIN_BASE + (a - EXT_BASE - HBM_DIE_OFF) + b, 1, byte});
                            }
                        die_mem[a] = v;
                        ext_writes++;
                    } else {
                        t->ext_rdata_i = die_mem.count(a) ? die_mem[a] : 0;
                        ext_reads++;
                    }
                    t->ext_ready_i = 1;
                }
            } else {
                t->ext_ready_i = 0;
                ext_wait = 0;
            }
#endif
            if (t->lw_valid_o) {
                for (unsigned b = 0; b < 8; b++)
                    if ((t->lw_mask_o >> b) & 1)
                        H.pending.push_back({t->lw_addr_o + b, 1, (t->lw_data_o >> (8 * b)) & 0xFF});
                ++lane_words;
            }
            for (unsigned i = 0; i < (UNIT_LANES * 16 + 31) / 32; i++)
                worker_retired += __builtin_popcount(
#if UNIT_LANES * 16 > 64
                    t->worker_retire_o[i]
#else
                    uint32_t(uint64_t(t->worker_retire_o) >> (32 * i))
#endif
                );
        };
        RunResult r = H.run(t, tohost, max_cycles);
        top->final();
        printf("%-28s %s  cycles %10" PRIu64 "  controller instructions %10" PRIu64 "  worker instructions %10" PRIu64
               "  lane write-back words %8" PRIu64 "%s%s\n",
               name.c_str(), r.pass ? "PASS" : "FAIL", r.cycles, r.retired, worker_retired, lane_words,
               r.pass ? "" : "  ", r.pass ? "" : r.why.c_str());
#ifdef UNIT_HBM_VIA_DIE
        printf("    die port: %" PRIu64 " reads, %" PRIu64 " writes of the unit's HBM partition "
               "(answered after %" PRIu64 " cycles)%s\n", ext_reads, ext_writes, ext_lat,
               r.pass ? "" : "");
        if (!r.pass)
            printf("    die port at the end: req %d we %d lane %d addr %016" PRIx64 " dbg %04x\n",
                   int(t->ext_req_o), int(t->ext_we_o), int(t->ext_lane_o), uint64_t(t->ext_addr_o),
                   unsigned(t->dbg_die_o));
#endif
        if (!r.uart.empty() && !verbose) printf("    uart: %s\n", r.uart.c_str());
        return r.pass;
    };

    if (!bins.empty()) {
        bool ok = one(bins[0].first.substr(bins[0].first.find_last_of('/') + 1), [&](Harness& H, uint64_t&) {
            for (auto& b : bins) if (!H.load_bin(b.first, b.second)) return false;
            return true;
        });
        failures += !ok;
    }
    for (auto& e : elfs) {
        bool ok = one(e.substr(e.find_last_of('/') + 1), [&](Harness& H, uint64_t& tohost) { return H.load_elf(e, tohost); });
        failures += !ok;
    }
    return failures ? 1 : 0;
}
