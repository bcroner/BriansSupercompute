// SPDX-License-Identifier: AGPL-3.0-or-later
// One of the die's clusters on its own (rtl/die/die_cluster.sv, spec 6.1 and
// 6.2): the module the die instantiates for the host cluster and for the
// die-controller cluster, here with nothing else around it so a Linux boot is
// hours rather than days of simulation.
//
//   Vdie_cluster +bin=FILE@ADDR [+bin=...] [+maxcycles=N] [+input_after=TEXT]
//                [+input=TEXT] [+pass_on=TEXT] [+quiet]
//
// The die port is answered with zeros: this testbench is the cluster, not the
// die, and nothing in a boot reaches the fabric unless a driver asks for it.
//
// Built with WITH_PCIE the top is cluster_with_pcie, the host cluster with the
// board link attached as the die attaches it, and this testbench also answers
// the link's DMA engine out of a memory of its own, standing in for the die's
// HBM.
#ifdef WITH_PCIE
#include "Vcluster_with_pcie.h"
#define TOP Vcluster_with_pcie
#else
#include "Vdie_cluster.h"
#define TOP Vdie_cluster
#endif
#include "verilated.h"
#include <map>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <fstream>
#include <string>
#include <vector>

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint64_t maxcycles = 2000000000;
    std::string input, input_after, pass_on;
    bool quiet = false;
    constexpr uint64_t HBM_WINDOW = 0x4000000000ull;    // die HBM, from a cluster
    std::vector<uint8_t> hbm_img;
    uint64_t hbm_off = 0, hbm_reads = 0;
    std::map<uint64_t, uint64_t> hbm_wr;
    std::vector<std::pair<std::string, uint64_t>> bins;

    auto unescape = [](const std::string& v) {
        std::string r;
        for (size_t i = 0; i < v.size(); i++) {
            if (v[i] == '\\' && i + 1 < v.size()) {
                char c = v[++i];
                r += (c == 'n') ? '\n' : (c == 'r') ? '\r' : (c == 't') ? '\t' : c;
            } else r += v[i];
        }
        return r;
    };
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        if (a.rfind("+bin=", 0) == 0) {
            std::string v = a.substr(5);
            size_t at = v.rfind('@');
            bins.emplace_back(v.substr(0, at), at == std::string::npos ? 0x80000000ull
                                                                       : strtoull(v.c_str() + at + 1, nullptr, 0));
        } else if (a.rfind("+maxcycles=", 0) == 0) maxcycles = strtoull(a.c_str() + 11, nullptr, 0);
        else if (a.rfind("+input=", 0) == 0) input = unescape(a.substr(7));
        else if (a.rfind("+input_after=", 0) == 0) input_after = unescape(a.substr(13));
        else if (a.rfind("+pass_on=", 0) == 0) pass_on = unescape(a.substr(9));
        else if (a == "+quiet") quiet = true;
        else if (a.rfind("+hbm_bin=", 0) == 0) {
            // FILE@OFFSET: the file is in die HBM at that offset (the host's root
            // file system, make cluster-distro); the die port's HBM window then
            // reads it, and writes go to a copy kept here
            std::string v = a.substr(9);
            size_t at = v.rfind('@');
            hbm_off = at == std::string::npos ? 0 : strtoull(v.c_str() + at + 1, nullptr, 0);
            std::ifstream f(v.substr(0, at), std::ios::binary);
            if (!f) { std::printf("cannot read %s\n", v.substr(0, at).c_str()); return 1; }
            hbm_img.assign((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
            hbm_img.resize((hbm_img.size() + 7) & ~size_t(7));
            std::printf("tb-cluster: %zu KB in die HBM at 0x%llx\n", hbm_img.size() >> 10, (unsigned long long)hbm_off);
        }
    }
    if (bins.empty()) { std::printf("give +bin=FILE@ADDR\n"); return 2; }

    auto* t = new TOP;
    uint64_t cyc = 0;
    auto tick = [&]() { t->clk = 0; t->eval(); t->clk = 1; t->eval(); cyc++; };

    t->rst_n = 0;
    t->load_en_i = 0; t->load_addr_i = 0; t->load_data_i = 0; t->tohost_addr_i = 0;
    t->uart_rx_valid_i = 0; t->uart_rx_data_i = 0;
    t->ext_ready_i = 0; t->ext_rdata_i = 0;
#ifndef WITH_PCIE
    t->unit_irq_i = 0; t->pcie_irq_i = 0;
#endif
    tick();

    for (auto& b : bins) {
        std::ifstream f(b.first, std::ios::binary);
        if (!f) { std::printf("cannot read %s\n", b.first.c_str()); return 1; }
        std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        for (size_t o = 0; o < bytes.size(); o += 8) {
            uint64_t w = 0;
            std::memcpy(&w, &bytes[o], std::min<size_t>(8, bytes.size() - o));
            t->load_addr_i = b.second + o;
            t->load_data_i = w;
            t->load_en_i = 1;
            tick();
        }
        t->load_en_i = 0;
        std::printf("tb-cluster: %zu KB at 0x%llx\n", bytes.size() >> 10, (unsigned long long)b.second);
    }
    tick();
    t->rst_n = 1;

#ifdef WITH_PCIE
    std::map<uint64_t, uint64_t> hbm;
    uint64_t dma_reads = 0, dma_writes = 0;
    t->dma_rsp_i = 0;
    t->dma_rdata_i = 0;
#endif
    std::string line, out;
    size_t input_pos = 0;
    uint64_t next_input = 0;
    bool passed = false, exited = false;
    uint64_t exitv = 0;
    while (cyc < maxcycles && !passed && !exited) {
        tick();
        if (t->uart_tx_valid_o) {
            char c = (char)t->uart_tx_data_o;
            out += c;
            if (c == '\n') {
                if (!quiet) { std::printf("%s\n", line.c_str()); std::fflush(stdout); }
                line.clear();
            } else line += c;
        }
        // the die port: die HBM if there is an image in it (+hbm_bin), zeros otherwise
        t->ext_ready_i = t->ext_req_o;
        t->ext_rdata_i = 0;
        if (t->ext_req_o && !hbm_img.empty() && t->ext_addr_o >= HBM_WINDOW) {
            const uint64_t a = (t->ext_addr_o - HBM_WINDOW) & ~7ull;
            uint64_t v = 0;
            auto w = hbm_wr.find(a);
            if (w != hbm_wr.end()) v = w->second;
            else if (a >= hbm_off && a - hbm_off + 8 <= hbm_img.size()) std::memcpy(&v, &hbm_img[a - hbm_off], 8);
            if (t->ext_we_o) {
                for (int b = 0; b < 8; b++)
                    if ((t->ext_wmask_o >> b) & 1)
                        v = (v & ~(0xFFull << (8 * b))) | (t->ext_wdata_o & (0xFFull << (8 * b)));
                hbm_wr[a] = v;
            } else {
                hbm_reads++;
            }
            t->ext_rdata_i = v;
        }
#ifdef WITH_PCIE
        // the link's DMA engine, against a memory standing in for die HBM
        if (t->dma_req_o && !t->dma_rsp_i) {
            if (t->dma_we_o) { hbm[t->dma_addr_o] = t->dma_wdata_o; dma_writes++; }
            else { t->dma_rdata_i = hbm.count(t->dma_addr_o) ? hbm[t->dma_addr_o] : 0; dma_reads++; }
            t->dma_rsp_i = 1;
        } else {
            t->dma_rsp_i = 0;
        }
#endif
        // type +input once +input_after has been printed
        t->uart_rx_valid_i = 0;
        if (input_pos < input.size() && cyc >= next_input && t->uart_rx_ready_o &&
            (input_after.empty() || out.find(input_after) != std::string::npos)) {
            t->uart_rx_valid_i = 1;
            t->uart_rx_data_i = uint8_t(input[input_pos++]);
            next_input = cyc + 2000;
        }
        if (!pass_on.empty() && out.find(pass_on) != std::string::npos) passed = true;
        if (t->exit_valid_o) { exited = true; exitv = t->exit_val_o; }
    }
    if (!line.empty() && !quiet) std::printf("%s\n", line.c_str());

    if (!hbm_img.empty())
        std::printf("tb-cluster: %llu doublewords read from die HBM, %zu written\n",
                    (unsigned long long)hbm_reads, hbm_wr.size());
    std::printf("tb-cluster: %llu cycles, %zu bytes of console output%s\n", (unsigned long long)cyc,
                out.size(), exited ? " (the program exited)" : "");
#ifdef WITH_PCIE
    std::printf("tb-cluster: the link's DMA engine did %llu reads and %llu writes of die HBM%s\n",
                (unsigned long long)dma_reads, (unsigned long long)dma_writes,
                t->link_up_o ? ", link up" : ", link down");
#endif
    if (passed) std::printf("tb-cluster: PASS (saw \"%s\")\n", pass_on.c_str());
    else if (exited && exitv == 1) std::printf("tb-cluster: PASS (tohost 1)\n");
    else std::printf("tb-cluster: FAIL (tohost 0x%llx, never saw \"%s\")\n", (unsigned long long)exitv,
                     pass_on.c_str());
    delete t;
    return (passed || (exited && exitv == 1)) ? 0 : 1;
}
