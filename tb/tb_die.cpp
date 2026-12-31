// SPDX-License-Identifier: AGPL-3.0-or-later
// Two runs of the whole die.
//
//   make die-getfactors   the 3SAT job, below.
//   make die-linux        Linux on the clusters (spec 6.1, 6.2): with
//                         +hostbin=FILE@ADDR (and +dctrlbin=) the testbench
//                         loads those binaries into the clusters' RAM instead
//                         of the bare-metal programs, releases reset, prints
//                         both consoles, types +input once +input_after has
//                         been printed, and passes when +pass_on appears.
//
// The 3SAT job (make die-getfactors): the testbench only preloads
// the host's and die controllers' programs and releases reset. From there the
// host loads every unit, puts the 3SAT instance in HBM, the die controllers
// hand out partitions per mega-lane, the units read the instance through
// their mega-lane caches and run it on their workers, and results come back
// through mailboxes and HBM. The host checks the witness and ends the run
// through tohost; this testbench checks the witness again against the instance,
// and that every unit either finished or was held in reset once the witness was
// in, as many of them as the host reported.
#include "Vbrians_supercompute_die.h"
#include "verilated.h"
#include "elf.hpp"
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

#ifndef NUM_UNITS
#define NUM_UNITS 4
#endif

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    std::string dir = "build/die";
    uint64_t maxcycles = 20000000;
    bool verbose = false;
    // Linux mode
    std::string hostbin, dctrlbin, input, input_after, pass_on;
    uint64_t hostbin_at = 0x80000000ull, dctrlbin_at = 0x80000000ull;
    auto unescape = [](const std::string& v) {
        std::string r;
        for (size_t i = 0; i < v.size(); i++) {
            if (v[i] == '\\' && i + 1 < v.size()) {
                char c = v[++i];
                r += (c == 'n') ? '\n' : (c == 'r') ? '\r' : (c == 't') ? '\t' : c;
            } else {
                r += v[i];
            }
        }
        return r;
    };
    auto bin_arg = [&](const std::string& v, uint64_t* at) {
        size_t at_pos = v.rfind('@');
        if (at_pos == std::string::npos) return v;
        *at = strtoull(v.c_str() + at_pos + 1, nullptr, 0);
        return v.substr(0, at_pos);
    };
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (!strncmp(argv[i], "+dir=", 5)) dir = argv[i] + 5;
        if (!strncmp(argv[i], "+maxcycles=", 11)) maxcycles = strtoull(argv[i] + 11, nullptr, 0);
        if (!strcmp(argv[i], "+verbose")) verbose = true;
        if (a.rfind("+hostbin=", 0) == 0) hostbin = bin_arg(a.substr(9), &hostbin_at);
        if (a.rfind("+dctrlbin=", 0) == 0) dctrlbin = bin_arg(a.substr(10), &dctrlbin_at);
        if (a.rfind("+input=", 0) == 0) input = unescape(a.substr(7));
        if (a.rfind("+input_after=", 0) == 0) input_after = unescape(a.substr(13));
        if (a.rfind("+pass_on=", 0) == 0) pass_on = unescape(a.substr(9));
    }
    const bool linux_mode = !hostbin.empty() || !dctrlbin.empty();

    auto read_bin = [](const std::string& path, std::vector<uint8_t>& out) {
        std::ifstream f(path, std::ios::binary);
        if (!f) return false;
        out.assign(std::istreambuf_iterator<char>(f), std::istreambuf_iterator<char>());
        return true;
    };
    std::vector<uint8_t> hbin, dbin;
    elf::Image host, dctrl;
    if (linux_mode) {
        if (!hostbin.empty() && !read_bin(hostbin, hbin)) {
            std::fprintf(stderr, "cannot read %s\n", hostbin.c_str());
            return 1;
        }
        if (!dctrlbin.empty() && !read_bin(dctrlbin, dbin)) {
            std::fprintf(stderr, "cannot read %s\n", dctrlbin.c_str());
            return 1;
        }
    } else if (!elf::load(dir + "/host.elf", host) || !elf::load(dir + "/dctrl.elf", dctrl)) {
        std::fprintf(stderr, "missing %s/host.elf or dctrl.elf (make -C sw/die)\n", dir.c_str());
        return 1;
    }

    auto* t = new Vbrians_supercompute_die;
    uint64_t cyc = 0;
    auto tick = [&]() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); cyc++; };
    t->rst_n = 0;
    t->unit_load_en_i = 0; t->host_load_en_i = 0; t->dctrl_load_en_i = 0; t->hbm_load_en_i = 0;
    t->host_uart_rx_valid_i = 0; t->host_uart_rx_data_i = 0;
    t->dctrl_uart_rx_valid_i = 0; t->dctrl_uart_rx_data_i = 0;
    tick();
    auto preload = [&](const elf::Image& img, bool is_host) {
        for (auto& s : img.segs)
            for (size_t o = 0; o < s.bytes.size(); o += 8) {
                uint64_t w = 0;
                std::memcpy(&w, &s.bytes[o], std::min<size_t>(8, s.bytes.size() - o));
                t->load_addr_i = s.addr + o;
                t->load_data_i = w;
                t->host_load_en_i = is_host; t->dctrl_load_en_i = !is_host;
                tick();
            }
        t->host_load_en_i = 0; t->dctrl_load_en_i = 0;
    };
    auto preload_bin = [&](const std::vector<uint8_t>& b, uint64_t at, bool is_host) {
        for (size_t o = 0; o < b.size(); o += 8) {
            uint64_t w = 0;
            std::memcpy(&w, &b[o], std::min<size_t>(8, b.size() - o));
            t->load_addr_i = at + o;
            t->load_data_i = w;
            t->host_load_en_i = is_host; t->dctrl_load_en_i = !is_host;
            tick();
        }
        t->host_load_en_i = 0; t->dctrl_load_en_i = 0;
    };
    if (linux_mode) {
        if (!hbin.empty()) preload_bin(hbin, hostbin_at, true);
        if (!dbin.empty()) preload_bin(dbin, dctrlbin_at, false);
        t->host_tohost_addr_i = 0;
        std::printf("tb: Linux mode: host %zu KB at 0x%llx, die controllers %zu KB at 0x%llx\n",
                    hbin.size() >> 10, (unsigned long long)hostbin_at,
                    dbin.size() >> 10, (unsigned long long)dctrlbin_at);
    } else {
        preload(host, true);
        preload(dctrl, false);
        t->host_tohost_addr_i = host.tohost;
    }
    tick();
    t->rst_n = 1;

    std::string hline, dline, out, dout;
    std::vector<std::string> uline(NUM_UNITS);
    uint64_t exitv = 0;
    bool exited = false, passed = false;
    size_t input_pos = 0;
    uint64_t next_input = 0;
    uint64_t first_run = 0, all_done = 0, ran = 0;
    while (cyc < maxcycles && !exited && !passed) {
        tick();
        if (linux_mode) {
            // type +input into the console once +input_after has been printed
            t->host_uart_rx_valid_i = 0;
            if (input_pos < input.size() && cyc >= next_input && t->host_uart_rx_ready_o &&
                (input_after.empty() || out.find(input_after) != std::string::npos)) {
                t->host_uart_rx_valid_i = 1;
                t->host_uart_rx_data_i = uint8_t(input[input_pos++]);
                next_input = cyc + 2000;              // a character every 2,000 cycles
            }
            if (!pass_on.empty() && (out.find(pass_on) != std::string::npos ||
                                     dout.find(pass_on) != std::string::npos))
                passed = true;
        }
        if (t->host_uart_valid_o) {
            char c = (char)t->host_uart_data_o;
            out += c;
            if (c == '\n') { std::printf("%s", hline.c_str()); std::printf("\n"); hline.clear(); } else hline += c;
        }
        if (t->dctrl_uart_valid_o) {
            char c = (char)t->dctrl_uart_data_o;
            dout += c;
            if (c == '\n') { std::printf("dctrl: %s\n", dline.c_str()); dline.clear(); } else dline += c;
        }
        if (!first_run && t->unit_running_o) first_run = cyc;
        ran |= (uint64_t)t->unit_running_o;
        if (!all_done && first_run && t->unit_exited_o == ((1ULL << NUM_UNITS) - 1)) {
            all_done = cyc;
            if (verbose) std::printf("tb: all %d units finished, cycle %llu\n", NUM_UNITS, (unsigned long long)cyc);
        }
        if (t->host_exit_valid_o) { exited = true; exitv = t->host_exit_val_o; }
    }

    if (linux_mode) {
        if (!hline.empty()) std::printf("%s\n", hline.c_str());
        if (!dline.empty()) std::printf("dctrl: %s\n", dline.c_str());
        std::printf("tb: %llu cycles, %zu bytes from the host console, %zu from the die controllers\n",
                    (unsigned long long)cyc, out.size(), dout.size());
        if (passed) {
            std::printf("tb: PASS (saw \"%s\")\n", pass_on.c_str());
        } else {
            std::printf("tb: FAIL: never saw \"%s\" in %llu cycles\n", pass_on.c_str(),
                        (unsigned long long)cyc);
        }
        delete t;
        return passed ? 0 : 1;
    }

    // check the witness the host printed against the instance, independently of the host
    bool witness_ok = false;
    size_t p = out.find("witness=0x");
    if (p != std::string::npos) {
        uint64_t z = strtoull(out.c_str() + p + 8, nullptr, 16);
        std::ifstream f(dir + "/instance.bin", std::ios::binary);
        std::vector<char> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        uint32_t nvars, ncl;
        std::memcpy(&nvars, &b[0], 4); std::memcpy(&ncl, &b[4], 4);
        witness_ok = b.size() >= 32 + 8 * ncl;
        for (uint32_t c = 0; c < ncl && witness_ok; c++) {
            int16_t l[3];
            std::memcpy(l, &b[32 + 8 * c], 6);
            bool s = false;
            for (int j = 0; j < 3; j++) {
                int v = l[j] > 0 ? l[j] - 1 : -l[j] - 1;
                if ((l[j] > 0) == (((z >> v) & 1) != 0)) s = true;
            }
            witness_ok = s;
        }
    }
    // every unit must have finished or been held in reset, and the host must
    // have reported exactly the ones that were held
    const uint64_t all = (NUM_UNITS >= 64) ? ~0ULL : ((1ULL << NUM_UNITS) - 1);
    uint64_t exited_mask = (uint64_t)t->unit_exited_o;
    uint64_t held = all & ~exited_mask;
    bool held_ok = (held & (uint64_t)t->unit_running_o) == 0 && (held & ~ran) == 0;
    int held_n = 0;
    for (uint64_t m = held; m; m &= m - 1) held_n++;
    int host_held = 0;
    size_t hp = out.find(" held in reset");
    if (hp != std::string::npos) {
        size_t b = out.rfind(' ', hp - 1);
        host_held = atoi(out.c_str() + b + 1);
    }

    std::printf("tb: %d units, %llu cycles (units ran %llu-%llu); mega-lane hits %llu misses %llu write-backs %llu; "
                "HBM reads %llu writes %llu\n",
                NUM_UNITS, (unsigned long long)cyc, (unsigned long long)first_run,
                (unsigned long long)(all_done ? all_done : cyc),
                (unsigned long long)t->ml_hits_o, (unsigned long long)t->ml_misses_o,
                (unsigned long long)t->ml_writebacks_o, (unsigned long long)t->hbm_reads_o,
                (unsigned long long)t->hbm_writes_o);
    if (held_n)
        std::printf("tb: %d of %d units held in reset once the witness was in (host reported %d)\n",
                    held_n, NUM_UNITS, host_held);
    bool ok = exited && exitv == 1 && witness_ok && t->hbm_oob_o == 0 && t->ml_hits_o > 0 && t->ml_writebacks_o > 0 &&
              held_ok && held_n == host_held;
    if (!ok)
        std::printf("tb: FAIL exited=%d tohost=0x%llx witness_ok=%d oob=%llu units_exited=0x%llx held=0x%llx "
                    "(%d, host says %d)\n", exited, (unsigned long long)exitv, witness_ok,
                    (unsigned long long)t->hbm_oob_o, (unsigned long long)exited_mask,
                    (unsigned long long)held, held_n, host_held);
    else
        std::printf("tb: PASS\n");
    delete t;
    return ok ? 0 : 1;
}
