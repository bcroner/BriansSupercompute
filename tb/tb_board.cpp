// SPDX-License-Identifier: AGPL-3.0-or-later
// The board as two packages (spec section 9): this die's host cluster and root
// complex (rtl/die/cluster_with_pcie.sv, EXT_EP) and the BriansArch package
// (BriansChip's own brians_chip, from a checkout of that repo), each verilated
// from its own repository's RTL, joined here at the PCIe link's pins and
// nowhere else. Until this testbench each side was only ever tested against a
// model of the other.
//
//   Vboard +hostbin=FILE@ADDR [+hostbin=...] +chipelf=FILE [+maxcycles=N]
//          [+input_after=TEXT] [+input=TEXT] [+pass_on=TEXT] [+chiplat=N]
//
// The host cluster runs +hostbin (sw/board/host_board.c, or the host's Linux
// image with its PCIe driver); the chip's harts run +chipelf (BriansChip's
// sw/pcie_board.c), loaded into its HBM model the way its own testbench does.
// The run passes when the host program exits 0 (or the host console prints
// +pass_on) -- the chip's own exit is reported but the host is the judge.
//
// Around the two packages this testbench is: the chip's HBM (one model per
// pseudo-channel, as in BriansChip's tb/tb_chip.cpp), this die's HBM behind
// the link's DMA engine and the host's HBM window, and the two consoles.
//
// One clock drives both. In silicon each package has its own and the PHYs
// (vendor IP, rtl/controller/VENDOR.md) cross between them; what is tested here
// is the two packages' logic against each other.
#include "Vcluster_with_pcie.h"
#include "Vbrians_chip.h"
#include "verilated.h"
#include <array>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include <deque>
#include <fstream>
#include <map>
#include <string>
#include <type_traits>
#include <unordered_map>
#include <vector>

#ifndef TB_NCH
#define TB_NCH 4
#endif
#ifndef TB_TW
#define TB_TW 4
#endif
#ifndef TB_CORES
#define TB_CORES 4
#endif

namespace {
using Line = std::array<uint8_t, 64>;
constexpr uint64_t CHIP_RAM = 0x80000000ull;
constexpr uint64_t HBM_WIN  = 0x4000000000ull;      // this die's HBM, seen from the host cluster

// the chip's memory: what is behind its HBM ports
struct ChipMem {
    std::unordered_map<uint64_t, Line> lines;
    Line& line(uint64_t ln) {
        auto it = lines.find(ln);
        if (it == lines.end()) { Line z{}; it = lines.emplace(ln, z).first; }
        return it->second;
    }
    void write(uint64_t a, const uint8_t* b, size_t n) {
        for (size_t i = 0; i < n; ++i, ++a) line((a - CHIP_RAM) >> 6)[(a - CHIP_RAM) & 63] = b[i];
    }
};

bool load_elf(const std::string& path, ChipMem& mem) {
    std::ifstream f(path, std::ios::binary);
    if (!f) return false;
    std::vector<uint8_t> b((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
    auto rd = [&](size_t off, unsigned n) {
        uint64_t v = 0;
        for (unsigned i = 0; i < n; ++i) v |= uint64_t(b.at(off + i)) << (8 * i);
        return v;
    };
    if (b.size() < 64 || b[0] != 0x7F || b[1] != 'E' || b[4] != 2) return false;
    const uint64_t phoff = rd(0x20, 8);
    const unsigned phnum = unsigned(rd(0x38, 2));
    for (unsigned i = 0; i < phnum; ++i) {
        const size_t ph = size_t(phoff) + 56 * i;
        if (rd(ph, 4) != 1) continue;
        const uint64_t off = rd(ph + 8, 8), paddr = rd(ph + 24, 8), filesz = rd(ph + 32, 8);
        if (filesz) mem.write(paddr, &b.at(size_t(off)), size_t(filesz));
    }
    return true;
}

struct Pending { uint64_t ready; uint32_t tag; Line data; };

// bit access to a Verilator port: a plain integer or a VlWide word array
template <class T> uint32_t get_bit(const T& w, unsigned i) {
    if constexpr (std::is_integral_v<T>) return unsigned((uint64_t(w) >> i) & 1u);
    else return (w[i / 32] >> (i % 32)) & 1u;
}
template <class T> void set_bit(T& w, unsigned i, unsigned v) {
    if constexpr (std::is_integral_v<T>) {
        if (v) w = T(w | (T(1) << i)); else w = T(w & ~(T(1) << i));
    } else {
        if (v) w[i / 32] |= (1u << (i % 32)); else w[i / 32] &= ~(1u << (i % 32));
    }
}
template <class T> uint64_t get_field(const T& w, unsigned lo, unsigned n) {
    uint64_t v = 0;
    for (unsigned i = 0; i < n; ++i) v |= uint64_t(get_bit(w, lo + i)) << i;
    return v;
}
}  // namespace

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    uint64_t maxcycles = 20000000, chiplat = 100;
    std::string input, input_after, pass_on, chipelf;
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
        if (a.rfind("+hostbin=", 0) == 0) {
            std::string v = a.substr(9);
            size_t at = v.rfind('@');
            bins.emplace_back(v.substr(0, at), at == std::string::npos ? 0x80000000ull
                                                                       : strtoull(v.c_str() + at + 1, nullptr, 0));
        } else if (a.rfind("+chipelf=", 0) == 0) chipelf = a.substr(9);
        else if (a.rfind("+maxcycles=", 0) == 0) maxcycles = strtoull(a.c_str() + 11, nullptr, 0);
        else if (a.rfind("+chiplat=", 0) == 0) chiplat = strtoull(a.c_str() + 9, nullptr, 0);
        else if (a.rfind("+input=", 0) == 0) input = unescape(a.substr(7));
        else if (a.rfind("+input_after=", 0) == 0) input_after = unescape(a.substr(13));
        else if (a.rfind("+pass_on=", 0) == 0) pass_on = unescape(a.substr(9));
    }
    if (bins.empty() || chipelf.empty()) { std::printf("give +hostbin=FILE@ADDR and +chipelf=FILE\n"); return 2; }

    ChipMem cmem;
    if (!load_elf(chipelf, cmem)) { std::printf("cannot load %s\n", chipelf.c_str()); return 1; }

    auto* host = new Vcluster_with_pcie;       // this package
    auto* chip = new Vbrians_chip;             // the other one
    uint64_t cyc = 0;

    // ---- the link: the only wires between the two packages ----
    // Each side's outputs are the other's inputs. pcie_ep answers its own
    // registers in the cycle they are asked, so the pins are settled (both
    // models evaluated until nothing moves) before each clock edge.
    auto settle = [&]() {
        for (int it = 0; it < 8; it++) {
            const bool     req = host->lnk_req_o, we = host->lnk_we_o, up = host->lnk_up_o;
            const uint32_t addr = host->lnk_addr_o;
            const uint64_t wdata = host->lnk_wdata_o;
            const uint8_t  wmask = host->lnk_wmask_o;
            const bool     ready = chip->pcie_lnk_ready;
            const uint64_t rdata = chip->pcie_lnk_rdata;
            const bool same = chip->pcie_lnk_req == req && chip->pcie_lnk_we == we && chip->pcie_lnk_up == up &&
                              chip->pcie_lnk_addr == addr && chip->pcie_lnk_wdata == wdata &&
                              chip->pcie_lnk_wmask == wmask && host->lnk_ready_i == ready &&
                              host->lnk_rdata_i == rdata;
            if (same && it > 0) return;
            chip->pcie_lnk_req = req; chip->pcie_lnk_we = we; chip->pcie_lnk_up = up;
            chip->pcie_lnk_addr = addr; chip->pcie_lnk_wdata = wdata; chip->pcie_lnk_wmask = wmask;
            host->lnk_ready_i = ready; host->lnk_rdata_i = rdata;
            host->eval();
            chip->eval();
        }
        std::printf("tb-board: the link's pins did not settle at cycle %llu\n", (unsigned long long)cyc);
        std::exit(1);
    };

    // ---- the chip's HBM, as its own testbench models it ----
    std::vector<std::deque<Pending>> q(TB_NCH);
    constexpr unsigned CAW = 36 - 6 - __builtin_ctz(TB_NCH);
    auto chip_before_edge = [&]() {           // with clk low and the pins settled
        const uint32_t valid = uint32_t(get_field(chip->hbm_req_valid, 0, TB_NCH)) &
                               uint32_t(get_field(chip->hbm_req_ready, 0, TB_NCH));
        for (int c = 0; c < TB_NCH; ++c) {
            if (!((valid >> c) & 1)) continue;
            const bool we = (chip->hbm_req_we >> c) & 1;
            const uint64_t caddr = get_field(chip->hbm_req_addr, unsigned(c) * CAW, CAW);
            const uint32_t tag = uint32_t(get_field(chip->hbm_req_tag, unsigned(c) * TB_TW, TB_TW));
            Line& L = cmem.line(caddr * TB_NCH + uint64_t(c));
            if (we) {
                const uint8_t* wd = reinterpret_cast<const uint8_t*>(&chip->hbm_req_wdata[0]) + 64 * c;
                for (unsigned byte = 0; byte < 64; ++byte)
                    if (get_bit(chip->hbm_req_wmask, unsigned(c) * 64 + byte)) L[byte] = wd[byte];
            } else {
                q[size_t(c)].push_back({cyc + chiplat, tag, L});
            }
        }
        for (int c = 0; c < TB_NCH; ++c)
            if ((chip->hbm_rsp_valid >> c) & 1) q[size_t(c)].pop_front();
    };
    auto chip_answers = [&]() {                // answers due this cycle, one per channel
        chip->hbm_rsp_valid = 0;
        for (int c = 0; c < TB_NCH; ++c) {
            if (!q[size_t(c)].empty() && q[size_t(c)].front().ready <= cyc) {
                const Pending& p = q[size_t(c)].front();
                chip->hbm_rsp_valid |= (1u << c);
                for (unsigned i = 0; i < TB_TW; ++i)
                    set_bit(chip->hbm_rsp_tag, unsigned(c) * TB_TW + i, (p.tag >> i) & 1);
                std::memcpy(reinterpret_cast<uint8_t*>(&chip->hbm_rsp_rdata[0]) + 64 * c, p.data.data(), 64);
            }
        }
    };

    uint64_t lnk_reads = 0, lnk_writes = 0, lnk_mem = 0;
    auto tick = [&]() {
        chip_answers();
        host->clk = 0; chip->clk = 0;
        host->eval(); chip->eval();
        settle();
        // what crosses the link at this edge: a request the endpoint is answering
        if (host->lnk_req_o && chip->pcie_lnk_ready) {
            if (host->lnk_we_o) lnk_writes++; else lnk_reads++;
            if (host->lnk_addr_o < 0x10000000u) lnk_mem++;      // below the endpoint's registers: its BAR
        }
        chip_before_edge();
        host->clk = 1; chip->clk = 1;          // both edges see the same settled pins
        host->eval(); chip->eval();
        cyc++;
        for (int c = 0; c < TB_NCH; ++c) {
            if (q[size_t(c)].size() >= 64) chip->hbm_req_ready &= ~(1u << c);
            else chip->hbm_req_ready |= (1u << c);
        }
    };

    // ---- reset, and the host's image ----
    host->rst_n = 0; chip->rst_n = 0;
    host->load_en_i = 0; host->load_addr_i = 0; host->load_data_i = 0; host->tohost_addr_i = 0;
    host->uart_rx_valid_i = 0; host->uart_rx_data_i = 0;
    host->ext_ready_i = 0; host->ext_rdata_i = 0;
    host->dma_rsp_i = 0; host->dma_rdata_i = 0;
    host->lnk_ready_i = 0; host->lnk_rdata_i = 0;
    chip->uart_rx_valid = 0; chip->uart_rx_data = 0;
    chip->hbm_rsp_valid = 0;
    for (int c = 0; c < TB_NCH; ++c) chip->hbm_req_ready |= (1u << c);
    tick();
    for (auto& b : bins) {
        std::ifstream f(b.first, std::ios::binary);
        if (!f) { std::printf("cannot read %s\n", b.first.c_str()); return 1; }
        std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(f)), std::istreambuf_iterator<char>());
        for (size_t o = 0; o < bytes.size(); o += 8) {
            uint64_t w = 0;
            std::memcpy(&w, &bytes[o], std::min<size_t>(8, bytes.size() - o));
            host->load_addr_i = b.second + o;
            host->load_data_i = w;
            host->load_en_i = 1;
            host->clk = 0; host->eval(); host->clk = 1; host->eval();   // the host alone: the chip waits in reset
        }
        host->load_en_i = 0;
        std::printf("tb-board: host image %zu KB at 0x%llx\n", bytes.size() >> 10, (unsigned long long)b.second);
    }
    for (int i = 0; i < 4; i++) tick();
    host->rst_n = 1; chip->rst_n = 1;
    cyc = 0;                                   // cycles are counted from the release of reset

    // ---- the run ----
    std::map<uint64_t, uint64_t> hbm;          // this die's HBM, by doubleword offset
    uint64_t dma_reads = 0, dma_writes = 0, host_done_at = 0;
    std::string hline, cline, hout;
    size_t input_pos = 0;
    uint64_t next_input = 0;
    bool passed = false, exited = false, chip_exited = false;
    uint64_t exitv = 0, chip_exitv = 0;

    // until the host is done, then a little longer for the chip's program to
    // say so too (it ends when the host tells it to)
    while (cyc < maxcycles) {
        if (passed || exited) {
            if (!host_done_at) host_done_at = cyc;
            if (chip_exited || (exited && exitv != 0) || cyc - host_done_at > 300000) break;
        }
        tick();

        if (host->uart_tx_valid_o) {
            char c = (char)host->uart_tx_data_o;
            hout += c;
            if (c == '\n') { std::printf("%s\n", hline.c_str()); std::fflush(stdout); hline.clear(); }
            else hline += c;
        }
        if (chip->uart_tx_valid) {
            char c = (char)chip->uart_tx_data;
            if (c == '\n') { std::printf("                                        | %s\n", cline.c_str()); std::fflush(stdout); cline.clear(); }
            else cline += c;
        }
        // the host's die port: this die's HBM window; anything else reads zero
        host->ext_ready_i = host->ext_req_o;
        host->ext_rdata_i = 0;
        if (host->ext_req_o && host->ext_addr_o >= HBM_WIN) {
            const uint64_t a = (host->ext_addr_o - HBM_WIN) & ~7ull;
            uint64_t v = hbm.count(a) ? hbm[a] : 0;
            if (host->ext_we_o) {
                for (int b = 0; b < 8; b++)
                    if ((host->ext_wmask_o >> b) & 1)
                        v = (v & ~(0xFFull << (8 * b))) | (host->ext_wdata_o & (0xFFull << (8 * b)));
                hbm[a] = v;
            }
            host->ext_rdata_i = v;
        }
        // the link's DMA engine, into the same HBM
        if (host->dma_req_o && !host->dma_rsp_i) {
            const uint64_t a = uint64_t(host->dma_addr_o) & ~7ull;
            if (host->dma_we_o) { hbm[a] = host->dma_wdata_o; dma_writes++; }
            else { host->dma_rdata_i = hbm.count(a) ? hbm[a] : 0; dma_reads++; }
            host->dma_rsp_i = 1;
        } else {
            host->dma_rsp_i = 0;
        }
        // type +input at the host once +input_after has been printed
        host->uart_rx_valid_i = 0;
        if (input_pos < input.size() && cyc >= next_input && host->uart_rx_ready_o &&
            (input_after.empty() || hout.find(input_after) != std::string::npos)) {
            host->uart_rx_valid_i = 1;
            host->uart_rx_data_i = uint8_t(input[input_pos++]);
            next_input = cyc + 2000;
        }
        if (!pass_on.empty() && hout.find(pass_on) != std::string::npos) passed = true;
        if (host->exit_valid_o && !exited) { exited = true; exitv = host->exit_val_o; }
        if (chip->exit_valid && !chip_exited) { chip_exited = true; chip_exitv = chip->exit_code; }
    }
    if (!hline.empty()) std::printf("%s\n", hline.c_str());
    if (!cline.empty()) std::printf("                                        | %s\n", cline.c_str());

    std::printf("tb-board: %llu cycles; %llu reads and %llu writes crossed the link, %llu of them the chip's "
                "memory; the DMA engine did %llu reads and %llu writes of die HBM\n",
                (unsigned long long)(host_done_at ? host_done_at : cyc), (unsigned long long)lnk_reads,
                (unsigned long long)lnk_writes, (unsigned long long)lnk_mem,
                (unsigned long long)dma_reads, (unsigned long long)dma_writes);
    if (chip_exited) std::printf("tb-board: the chip's program ended with status %llu\n", (unsigned long long)chip_exitv);
    const bool ok = (passed || (exited && exitv == 0)) && !(chip_exited && chip_exitv != 0);
    if (ok) std::printf("tb-board: PASS (%s)\n", passed ? ("saw \"" + pass_on + "\"").c_str() : "the host program exited 0");
    else    std::printf("tb-board: FAIL (host exit %s 0x%llx%s)\n", exited ? "code" : "never,",
                        (unsigned long long)exitv, chip_exited && chip_exitv ? ", the chip's program failed" : "");
    delete host;
    delete chip;
    return ok ? 0 : 1;
}
