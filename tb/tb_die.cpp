// SPDX-License-Identifier: AGPL-3.0-or-later
// The whole die, end to end (make die-getfactors): the testbench only preloads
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
    setvbuf(stdout, nullptr, _IOLBF, 0);         // the Linux run takes most of an hour: show it as it goes
    std::string dir = "build/die";
    uint64_t maxcycles = 20000000;
    bool verbose = false;
    // Linux on the clusters (make die-linux): raw images FILE@ADDR loaded into a
    // cluster's RAM in place of its bare-metal ELF; the run ends when the host
    // powers off (its finisher) and its user space must have printed PASS.
    // With +pass_on=TEXT the images are a shell instead (make die-linux-shell):
    // +input is typed on the host's console once +input_after has been printed,
    // and the run passes when either console has printed TEXT.
    std::vector<std::pair<std::string, uint64_t>> host_bins, dctrl_bins;
    bool linux_run = false;
    std::string input, input_after, pass_on;
    // +plain=TEXT: some other bare-metal programs in +dir (make die-net). The run
    // passes when the host ends it through tohost with 1 and has printed TEXT;
    // nothing about getfactors is checked.
    std::string plain;
    // +unit_consoles: also print what each unit's UART sends, straight from the
    // die's pins, as "[unitN] line". Watching only. Without it a unit's console
    // is seen only if the host's software relays it, and a long run whose units
    // are still booting shows nothing at all (the two-unit run with the units'
    // memory behind the die port was stopped after ten hours for that reason).
    bool unit_consoles = false;
    auto unescape = [](const std::string& v) {
        std::string r;
        for (size_t i = 0; i < v.size(); i++)
            if (v[i] == '\\' && i + 1 < v.size()) { char c = v[++i]; r += (c == 'n') ? '\n' : (c == 'r') ? '\r' : c; }
            else r += v[i];
        return r;
    };
    auto bin_arg = [](const char* a) {
        std::string s(a);
        size_t at = s.rfind('@');
        return std::make_pair(s.substr(0, at), (uint64_t)strtoull(s.c_str() + at + 1, nullptr, 0));
    };
    for (int i = 1; i < argc; i++) {
        if (!strncmp(argv[i], "+host_bin=", 10)) host_bins.push_back(bin_arg(argv[i] + 10));
        if (!strncmp(argv[i], "+dctrl_bin=", 11)) dctrl_bins.push_back(bin_arg(argv[i] + 11));
        if (!strcmp(argv[i], "+linux")) linux_run = true;
        if (!strncmp(argv[i], "+input=", 7)) input = unescape(argv[i] + 7);
        if (!strncmp(argv[i], "+input_after=", 13)) input_after = unescape(argv[i] + 13);
        if (!strncmp(argv[i], "+pass_on=", 9)) pass_on = unescape(argv[i] + 9);
        if (!strncmp(argv[i], "+dir=", 5)) dir = argv[i] + 5;
        if (!strncmp(argv[i], "+maxcycles=", 11)) maxcycles = strtoull(argv[i] + 11, nullptr, 0);
        if (!strcmp(argv[i], "+verbose")) verbose = true;
        if (!strncmp(argv[i], "+plain=", 7)) plain = unescape(argv[i] + 7);
        if (!strcmp(argv[i], "+unit_consoles")) unit_consoles = true;
    }
    elf::Image host, dctrl;
    auto from_bins = [](const std::vector<std::pair<std::string, uint64_t>>& bins, elf::Image& img) {
        for (auto& b : bins) {
            std::ifstream f(b.first, std::ios::binary);
            if (!f) { std::fprintf(stderr, "cannot read %s\n", b.first.c_str()); return false; }
            elf::Image::Seg sg;
            sg.addr  = b.second;
            sg.bytes.assign((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
            img.segs.push_back(sg);
        }
        return true;
    };
    const bool shell = !pass_on.empty();      // a cluster without an image then has nothing to run
    if (shell) linux_run = true;
    bool hok = shell && host_bins.empty() ? true : host_bins.empty() ? elf::load(dir + "/host.elf", host) : from_bins(host_bins, host);
    bool dok = shell && dctrl_bins.empty() ? true : dctrl_bins.empty() ? elf::load(dir + "/dctrl.elf", dctrl) : from_bins(dctrl_bins, dctrl);
    if (!hok || !dok) {
        std::fprintf(stderr, "missing %s/host.elf or dctrl.elf (make -C sw/die)\n", dir.c_str());
        return 1;
    }
    if (linux_run) host.tohost = 0;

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
                if (w == 0) continue;           // cluster RAM starts zeroed
                t->load_addr_i = s.addr + o;
                t->load_data_i = w;
                t->host_load_en_i = is_host; t->dctrl_load_en_i = !is_host;
                tick();
            }
        t->host_load_en_i = 0; t->dctrl_load_en_i = 0;
    };
    preload(host, true);
    preload(dctrl, false);
    t->host_tohost_addr_i = host.tohost;
    tick();
    t->rst_n = 1;

    std::string hline, dline, out, dout;
    size_t input_pos = 0;
    uint64_t next_input = 0;
    bool passed = false;
    std::vector<std::string> uline(NUM_UNITS);
    uint64_t exitv = 0;
    bool exited = false;
    uint64_t first_run = 0, all_done = 0, ran = 0;
    while (cyc < maxcycles && !exited && !passed) {
        tick();
        if (shell) {
            t->host_uart_rx_valid_i = 0;
            if (input_pos < input.size() && cyc >= next_input && t->host_uart_rx_ready_o &&
                (input_after.empty() || out.find(input_after) != std::string::npos)) {
                t->host_uart_rx_valid_i = 1;
                t->host_uart_rx_data_i = uint8_t(input[input_pos++]);
                next_input = cyc + 2000;              // a character every 2,000 cycles
            }
            // the shell echoes what is typed: only text it printed itself counts
            if ((t->host_uart_valid_o || t->dctrl_uart_valid_o) &&
                (out.find("\n" + pass_on) != std::string::npos || dout.find("\n" + pass_on) != std::string::npos))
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
        if (unit_consoles)
            for (int u = 0; u < NUM_UNITS; u++)
                if ((t->unit_uart_valid_o >> u) & 1) {
                    char c = (char)t->unit_uart_data_o[u];
                    if (c == '\n') { std::printf("[unit%d] %s\n", u, uline[u].c_str()); uline[u].clear(); }
                    else if (c != '\r') uline[u] += c;
                }
        if (!first_run && t->unit_running_o) first_run = cyc;
        ran |= (uint64_t)t->unit_running_o;
        if (!all_done && first_run && t->unit_exited_o == ((1ULL << NUM_UNITS) - 1)) {
            all_done = cyc;
            if (verbose) std::printf("tb: all %d units finished, cycle %llu\n", NUM_UNITS, (unsigned long long)cyc);
        }
        if (t->host_exit_valid_o) { exited = true; exitv = t->host_exit_val_o; }
    }

    if (shell) {
        std::printf("%s\ntb: %llu cycles: %s\n", hline.c_str(), (unsigned long long)cyc, passed ? "PASS" : "FAIL");
        delete t;
        return passed ? 0 : 1;
    }

    if (!plain.empty()) {
        const bool ok = exited && exitv == 1 && out.find(plain) != std::string::npos;
        std::printf("tb: %d units, %llu cycles; mega-lane hits %llu misses %llu write-backs %llu: %s\n", NUM_UNITS,
                    (unsigned long long)cyc, (unsigned long long)t->ml_hits_o, (unsigned long long)t->ml_misses_o,
                    (unsigned long long)t->ml_writebacks_o, ok ? "PASS" : "FAIL");
        if (!ok) std::printf("tb: exited=%d tohost=0x%llx\n", exited, (unsigned long long)exitv);
        delete t;
        return ok ? 0 : 1;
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
    // every unit that ran tried its neighbour's partition once each way through
    // the shared window (sw/die/unit_ctrl.S), and the die refused both
    const uint64_t denied_want = 2ULL * (uint64_t)(NUM_UNITS - held_n);
    std::printf("tb: partition accesses refused %llu (want %llu)\n",
                (unsigned long long)t->part_denied_o, (unsigned long long)denied_want);
    const bool host_ok = linux_run ? exitv == 0 && out.find("DIE-GETFACTORS PASS") != std::string::npos : exitv == 1;
    bool ok = exited && host_ok && witness_ok && t->hbm_oob_o == 0 && t->ml_hits_o > 0 && t->ml_writebacks_o > 0 &&
              held_ok && held_n == host_held && t->part_denied_o == denied_want;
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
