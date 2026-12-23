// SPDX-License-Identifier: AGPL-3.0-or-later
// Reference model of the BriansSupercompute worker core (README section 3):
// RV64IMAC + Zicsr + Zifencei + Zicbom, M and U modes, 4 PMP entries, no MMU,
// no F/D. Used standalone (iss_run) and in lockstep with the RTL (tb_worker).
//
// step() executes one instruction (or takes one trap) and returns what it did,
// so the testbench can compare it with what the RTL retired.
#pragma once
#include <cstdint>
#include <cstring>
#include <functional>
#include <vector>

namespace worker {

struct Mem {
    uint64_t base = 0x80000000ull;
    std::vector<uint8_t> ram = std::vector<uint8_t>(8u << 20);   // unit RAM, 8 MB
    bool in_ram(uint64_t a, unsigned n) const { return a >= base && a - base + n <= ram.size(); }
    // device registers (the testbench's CLINT and interrupt test register): loads
    // and stores are allowed; the model doesn't know their values
    static bool is_dev(uint64_t a, unsigned n) {
        return (a >= 0x02000000ull && a + n <= 0x02010000ull) || (a >= 0x0C000000ull && a + n <= 0x0C001000ull);
    }
    uint64_t read(uint64_t a, unsigned n) const {
        uint64_t v = 0;
        std::memcpy(&v, &ram[a - base], n);
        return v;
    }
    void write(uint64_t a, uint64_t v, unsigned n) { std::memcpy(&ram[a - base], &v, n); }
};

struct Retire {
    uint64_t pc = 0;
    uint32_t insn = 0;            // the instruction (16-bit parcel zero-extended for C)
    bool trap = false, irq = false;
    uint64_t cause = 0, tval = 0;
    unsigned rd = 0;              // 0: no register written
    uint64_t rd_val = 0;
    bool nondet = false;          // rd value comes from outside (mcycle, time, mip)
    bool store = false;           // for the testbench's tohost check
    uint64_t maddr = 0, mdata = 0;
    unsigned msize = 0;
};

static inline int64_t sx(uint64_t v, unsigned bits) { return int64_t(v << (64 - bits)) >> (64 - bits); }

struct Iss {
    // architectural state
    uint64_t x[32] = {};
    uint64_t pc = 0x80000000ull;
    unsigned priv = 3;            // 3 = M, 0 = U
    uint64_t mstatus = 0, mtvec = 0, mepc = 0, mcause = 0, mtval = 0, mscratch = 0, mie = 0;
    uint64_t mcycle = 0, minstret = 0, mcounteren = 0, menvcfg = 0;
    uint8_t pmpcfg[4] = {};
    uint64_t pmpaddr[4] = {};
    uint64_t hartid = 0;
    uint64_t mip_ext = 0;         // MSIP/MTIP/MEIP inputs (bits 3, 7, 11)
    uint64_t mtime = 0;           // time CSR input
    bool resv_valid = false;
    uint64_t resv_addr = 0;
    int sc_force = -1;            // >= 0: the next SC's outcome is given (0 success), e.g. by
                                  // another hart having broken the reservation
    Mem* mem;
    explicit Iss(Mem* m) : mem(m) {}

    static constexpr uint64_t MISA = (2ull << 62) | (1u << 0) | (1u << 2) | (1u << 8) | (1u << 12) | (1u << 20);  // RV64 AC I M U
    static constexpr uint64_t MSTATUS_W = (1u << 3) | (1u << 7) | (3u << 11) | (1u << 17) | (1u << 21);
    uint64_t mstatus_read() const { return (mstatus & MSTATUS_W) | (2ull << 32); }   // UXL = 64
    uint64_t mip() const { return mip_ext & 0x888; }

    // ---------------- PMP ----------------
    enum Acc { FETCH, LOAD, STORE };
    bool pmp_ok(uint64_t pa, unsigned len, unsigned p, Acc acc) const {
        uint64_t end = pa + len;
        for (int i = 0; i < 4; i++) {
            uint8_t c = pmpcfg[i];
            uint64_t a = pmpaddr[i], lo, hi;
            switch ((c >> 3) & 3) {
                case 1: lo = i ? pmpaddr[i - 1] << 2 : 0; hi = a << 2; break;                  // TOR
                case 2: lo = a << 2; hi = lo + 4; break;                                       // NA4
                case 3: { uint64_t m = a ^ (a + 1); lo = (a & ~m) << 2; hi = ((a & ~m) + m + 1) << 2; break; }  // NAPOT
                default: continue;                                                             // OFF
            }
            if (!(pa < hi && end > lo)) continue;              // no byte in this entry
            if (!(pa >= lo && end <= hi)) return false;        // partly in: fails
            if (p == 3 && !(c & 0x80)) return true;            // M mode, unlocked
            unsigned bit = acc == FETCH ? 4 : acc == LOAD ? 1 : 2;
            return (c & bit) != 0;
        }
        return p == 3;
    }
    unsigned data_priv() const { return (priv == 3 && (mstatus & (1u << 17))) ? unsigned((mstatus >> 11) & 3) : priv; }

    // ---------------- CSRs ----------------
    // returns false if the access is illegal
    bool csr_read(unsigned a, uint64_t& v, bool& nondet) const {
        nondet = false;
        unsigned need = (a >> 8) & 3;
        if (need == 1 || need == 2 || priv < need) return false;   // no S or H CSRs
        auto counter_ok = [&](unsigned i) { return priv == 3 || ((mcounteren >> i) & 1); };
        switch (a) {
            case 0xC00: if (!counter_ok(0)) return false; v = mcycle; nondet = true; return true;   // cycle
            case 0xC01: if (!counter_ok(1)) return false; v = mtime; nondet = true; return true;    // time
            case 0xC02: if (!counter_ok(2)) return false; v = minstret; return true;                // instret
            case 0x300: v = mstatus_read(); return true;
            case 0x301: v = MISA; return true;
            case 0x304: v = mie; return true;
            case 0x305: v = mtvec; return true;
            case 0x306: v = mcounteren; return true;
            case 0x30A: v = menvcfg; return true;
            case 0x340: v = mscratch; return true;
            case 0x341: v = mepc; return true;
            case 0x342: v = mcause; return true;
            case 0x343: v = mtval; return true;
            case 0x344: v = mip(); nondet = true; return true;
            case 0x3A0: v = 0; for (int i = 0; i < 4; i++) v |= uint64_t(pmpcfg[i]) << (8 * i); return true;
            case 0xB00: v = mcycle; nondet = true; return true;
            case 0xB02: v = minstret; return true;
            case 0xF11: case 0xF12: case 0xF13: case 0xF15: v = 0; return true;    // vendor, arch, impl, configptr
            case 0xF14: v = hartid; return true;
        }
        if (a >= 0x3A1 && a <= 0x3AF) { if (a & 1) return false; v = 0; return true; }   // pmpcfg2..14 (even): zero
        if (a >= 0x3B0 && a <= 0x3EF) { v = a < 0x3B4 ? pmpaddr[a - 0x3B0] : 0; return true; }
        if (a >= 0xB03 && a <= 0xB1F) { v = 0; return true; }         // mhpmcounter3..31: zero
        if (a >= 0x323 && a <= 0x33F) { v = 0; return true; }         // mhpmevent3..31: zero
        if (a >= 0xC03 && a <= 0xC1F) { if (!counter_ok(a - 0xC00)) return false; v = 0; return true; }
        return false;
    }
    // write (after a legal read); returns false if the CSR is read-only
    bool csr_write(unsigned a, uint64_t v, bool& wrote_minstret) {
        if ((a >> 10) == 3) return false;
        switch (a) {
            case 0x300: {
                uint64_t mpp = (v >> 11) & 3;
                if (mpp != 0 && mpp != 3) mpp = (mstatus >> 11) & 3;      // WARL: only U or M
                mstatus = (v & MSTATUS_W & ~(3ull << 11)) | (mpp << 11);
                return true;
            }
            case 0x301: return true;                                     // misa: read-only value
            case 0x304: mie = v & 0x888; return true;
            case 0x305: mtvec = v & ~2ull; return true;                  // modes 0 (direct) and 1 (vectored)
            case 0x306: mcounteren = v & 7; return true;
            case 0x30A: {
                uint64_t cbie = (v >> 4) & 3;
                if (cbie == 2) cbie = 0;                                 // reserved encoding
                menvcfg = (v & (1u << 6)) | (cbie << 4);
                return true;
            }
            case 0x340: mscratch = v; return true;
            case 0x341: mepc = v & ~1ull; return true;
            case 0x342: mcause = v & (0x800000000000000Full | 0xF); return true;   // WARL: interrupt bit + 4-bit code
            case 0x343: mtval = v; return true;
            case 0x344: return true;                                     // mip: all bits read-only here
            case 0x3A0:
                for (int i = 0; i < 4; i++) {
                    if (pmpcfg[i] & 0x80) continue;                      // locked
                    uint8_t c = uint8_t(v >> (8 * i)) & 0x9F;
                    if ((c & 3) == 2) c &= ~2;                           // W without R: reserved, clear W
                    pmpcfg[i] = c;
                }
                return true;
            case 0xB00: mcycle = v; return true;
            case 0xB02: minstret = v; wrote_minstret = true; return true;
        }
        if (a >= 0x3B0 && a <= 0x3B3) {
            unsigned i = a - 0x3B0;
            bool locked = pmpcfg[i] & 0x80;
            bool next_tor_locked = i < 3 && (pmpcfg[i + 1] & 0x80) && ((pmpcfg[i + 1] >> 3) & 3) == 1;
            if (!locked && !next_tor_locked) pmpaddr[i] = v & ((1ull << 54) - 1);
            return true;
        }
        return true;   // other legal CSRs (zero counters, upper pmp entries): writes ignored
    }

    // ---------------- RVC expansion (from BriansRISCV's model, F/D removed) ----------------
    static uint32_t c_expand(uint32_t c) {
        auto b = [&](unsigned hi, unsigned lo) { return (c >> lo) & ((1u << (hi - lo + 1)) - 1); };
        auto bit = [&](unsigned n) { return (c >> n) & 1; };
        auto R = [](unsigned f7, unsigned rs2, unsigned rs1, unsigned f3, unsigned rd, unsigned op) {
            return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op; };
        auto I = [](int32_t imm, unsigned rs1, unsigned f3, unsigned rd, unsigned op) {
            return (uint32_t(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op; };
        auto S = [](int32_t imm, unsigned rs2, unsigned rs1, unsigned f3, unsigned op) {
            uint32_t u = uint32_t(imm) & 0xFFF;
            return ((u >> 5) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | ((u & 31) << 7) | op; };
        auto B = [](int32_t off, unsigned rs2, unsigned rs1, unsigned f3) {
            uint32_t u = uint32_t(off);
            return (((u >> 12) & 1) << 31) | (((u >> 5) & 63) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
                   (((u >> 1) & 15) << 8) | (((u >> 11) & 1) << 7) | 0x63; };
        auto J = [](int32_t off, unsigned rd) {
            uint32_t u = uint32_t(off);
            return (((u >> 20) & 1) << 31) | (((u >> 1) & 0x3FF) << 21) | (((u >> 11) & 1) << 20) |
                   (((u >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F; };
        auto sext = [](uint32_t v, unsigned bits) { return int32_t(v << (32 - bits)) >> (32 - bits); };
        unsigned rd = b(11, 7), rs2 = b(6, 2), rdp = 8 + b(4, 2), rs1p = 8 + b(9, 7);
        int32_t imm6 = sext((bit(12) << 5) | b(6, 2), 6);
        unsigned q = c & 3, f = b(15, 13);
        if (q == 0) {
            switch (f) {
                case 0: { unsigned u = (b(10, 7) << 6) | (b(12, 11) << 4) | (bit(5) << 3) | (bit(6) << 2);
                          return u ? I(int32_t(u), 2, 0, rdp, 0x13) : 0; }
                case 2: return I(int32_t((bit(5) << 6) | (b(12, 10) << 3) | (bit(6) << 2)), rs1p, 2, rdp, 0x03);
                case 3: return I(int32_t((b(6, 5) << 6) | (b(12, 10) << 3)), rs1p, 3, rdp, 0x03);
                case 6: return S(int32_t((bit(5) << 6) | (b(12, 10) << 3) | (bit(6) << 2)), rdp, rs1p, 2, 0x23);
                case 7: return S(int32_t((b(6, 5) << 6) | (b(12, 10) << 3)), rdp, rs1p, 3, 0x23);
                default: return 0;   // C.FLD, C.FSD (no F/D) and reserved
            }
        }
        if (q == 1) {
            switch (f) {
                case 0: return I(imm6, rd, 0, rd, 0x13);
                case 1: return rd ? I(imm6, rd, 0, rd, 0x1B) : 0;
                case 2: return I(imm6, 0, 0, rd, 0x13);
                case 3:
                    if (rd == 2) {
                        int32_t n = sext((bit(12) << 9) | (b(4, 3) << 7) | (bit(5) << 6) | (bit(2) << 5) | (bit(6) << 4), 10);
                        return n ? I(n, 2, 0, 2, 0x13) : 0;
                    }
                    if (!imm6) return 0;
                    return (uint32_t(imm6) << 12) | (rd << 7) | 0x37;
                case 4: {
                    unsigned sh = (bit(12) << 5) | b(6, 2);
                    switch (b(11, 10)) {
                        case 0: return I(int32_t(sh), rs1p, 5, rs1p, 0x13);
                        case 1: return I(int32_t(0x400 | sh), rs1p, 5, rs1p, 0x13);
                        case 2: return I(imm6, rs1p, 7, rs1p, 0x13);
                        default: {
                            unsigned k = (bit(12) << 2) | b(6, 5), r2 = 8 + b(4, 2);
                            static const unsigned f3[] = {0, 4, 6, 7, 0, 0};
                            if (k == 0) return R(0x20, r2, rs1p, 0, rs1p, 0x33);
                            if (k < 4)  return R(0, r2, rs1p, f3[k], rs1p, 0x33);
                            if (k == 4) return R(0x20, r2, rs1p, 0, rs1p, 0x3B);
                            if (k == 5) return R(0, r2, rs1p, 0, rs1p, 0x3B);
                            return 0;
                        }
                    }
                }
                case 5: return J(sext((bit(12) << 11) | (bit(8) << 10) | (b(10, 9) << 8) | (bit(6) << 7) | (bit(7) << 6) |
                                      (bit(2) << 5) | (bit(11) << 4) | (b(5, 3) << 1), 12), 0);
                default: {
                    int32_t off = sext((bit(12) << 8) | (b(6, 5) << 6) | (bit(2) << 5) | (b(11, 10) << 3) | (b(4, 3) << 1), 9);
                    return B(off, 0, rs1p, f == 6 ? 0 : 1);
                }
            }
        }
        if (q == 2) {
            switch (f) {
                case 0: return I(int32_t((bit(12) << 5) | b(6, 2)), rd, 1, rd, 0x13);
                case 2: return rd ? I(int32_t((b(3, 2) << 6) | (bit(12) << 5) | (b(6, 4) << 2)), 2, 2, rd, 0x03) : 0;
                case 3: return rd ? I(int32_t((b(4, 2) << 6) | (bit(12) << 5) | (b(6, 5) << 3)), 2, 3, rd, 0x03) : 0;
                case 4:
                    if (!bit(12)) {
                        if (!rs2) return rd ? I(0, rd, 0, 0, 0x67) : 0;      // C.JR
                        return R(0, rs2, 0, 0, rd, 0x33);                    // C.MV
                    }
                    if (!rd && !rs2) return 0x00100073;                       // C.EBREAK
                    if (!rs2) return I(0, rd, 0, 1, 0x67);                   // C.JALR
                    return R(0, rs2, rd, 0, rd, 0x33);                       // C.ADD
                case 6: return S(int32_t((b(8, 7) << 6) | (b(12, 9) << 2)), rs2, 2, 2, 0x23);
                case 7: return S(int32_t((b(9, 7) << 6) | (b(12, 10) << 3)), rs2, 2, 3, 0x23);
                default: return 0;   // C.FLDSP, C.FSDSP (no F/D)
            }
        }
        return 0;
    }

    // ---------------- traps ----------------
    void trap(Retire& r, uint64_t cause, uint64_t tval, bool irq) {
        r.trap = true; r.irq = irq; r.cause = cause; r.tval = tval; r.rd = 0;
        mepc = pc;
        mcause = (irq ? (1ull << 63) : 0) | cause;
        mtval = irq ? 0 : tval;
        uint64_t mie_bit = (mstatus >> 3) & 1;
        mstatus = (mstatus & ~((1ull << 7) | (1ull << 3) | (3ull << 11))) | (mie_bit << 7) | (uint64_t(priv) << 11);
        priv = 3;
        pc = (irq && (mtvec & 1)) ? (mtvec & ~3ull) + 4 * cause : (mtvec & ~3ull);
        mcycle++;
    }

    // the interrupt that would be taken now, or -1
    int pending_irq() const {
        uint64_t p = mip() & mie;
        bool en = priv < 3 || (mstatus & (1u << 3));
        if (!p || !en) return -1;
        for (int c : {11, 3, 7}) if (p & (1ull << c)) return c;
        return -1;
    }
    Retire take_irq(int cause) {
        Retire r; r.pc = pc;
        bool at_wfi = mem->in_ram(pc, 4) && uint32_t(mem->read(pc, 4)) == 0x10500073u;
        trap(r, uint64_t(cause), 0, true);
        if (at_wfi) mepc += 4;             // the interrupt ends the WFI: taken after it
        return r;
    }

    // ---------------- one instruction ----------------
    Retire step() {
        Retire r;
        r.pc = pc;
        // fetch, one 16-bit parcel at a time
        auto fetch_ok = [&](uint64_t a) { return mem->in_ram(a, 2) && pmp_ok(a, 2, priv, FETCH); };
        if (!fetch_ok(pc)) { trap(r, 1, pc, false); return r; }
        uint32_t lo = uint32_t(mem->read(pc, 2));
        uint32_t inst;
        unsigned len;
        if ((lo & 3) != 3) {
            len = 2;
            r.insn = lo;
            inst = c_expand(lo);
            if (!inst) { trap(r, 2, lo, false); return r; }
        } else {
            if (!fetch_ok(pc + 2)) { trap(r, 1, pc + 2, false); return r; }
            len = 4;
            inst = lo | (uint32_t(mem->read(pc + 2, 2)) << 16);
            r.insn = inst;
        }
        return execute(r, inst, len);
    }

    Retire execute(Retire& r, uint32_t inst, unsigned len) {
        const uint64_t npc_seq = pc + len;
        uint64_t npc = npc_seq;
        unsigned op = inst & 0x7F, rd = (inst >> 7) & 31, f3 = (inst >> 12) & 7, rs1 = (inst >> 15) & 31,
                 rs2 = (inst >> 20) & 31, f7 = inst >> 25;
        uint64_t a = x[rs1], b = x[rs2];
        int64_t immI = sx(inst >> 20, 12);
        int64_t immS = sx(((inst >> 25) << 5) | ((inst >> 7) & 31), 12);
        int64_t immB = sx((((inst >> 31) & 1) << 12) | (((inst >> 7) & 1) << 11) | (((inst >> 25) & 63) << 5) | (((inst >> 8) & 15) << 1), 13);
        int64_t immU = sx(inst & 0xFFFFF000u, 32);
        int64_t immJ = sx((((inst >> 31) & 1) << 20) | (((inst >> 12) & 0xFF) << 12) | (((inst >> 20) & 1) << 11) | (((inst >> 21) & 0x3FF) << 1), 21);
        const uint64_t illegal_tval = r.insn;
        bool wb = false, wrote_minstret = false;
        uint64_t res = 0;
        auto illegal = [&]() { trap(r, 2, illegal_tval, false); return r; };

        switch (op) {
            case 0x37: wb = true; res = uint64_t(immU); break;                           // LUI
            case 0x17: wb = true; res = pc + uint64_t(immU); break;                      // AUIPC
            case 0x6F: wb = true; res = npc_seq; npc = pc + uint64_t(immJ); break;      // JAL
            case 0x67: if (f3) return illegal();                                         // JALR
                       wb = true; res = npc_seq; npc = (a + uint64_t(immI)) & ~1ull; break;
            case 0x63: {                                                                 // branches
                bool t;
                switch (f3) {
                    case 0: t = a == b; break; case 1: t = a != b; break;
                    case 4: t = int64_t(a) < int64_t(b); break; case 5: t = int64_t(a) >= int64_t(b); break;
                    case 6: t = a < b; break; case 7: t = a >= b; break;
                    default: return illegal();
                }
                if (t) npc = pc + uint64_t(immB);
                break;
            }
            case 0x03: {                                                                 // loads
                static const unsigned sz[] = {1, 2, 4, 8, 1, 2, 4, 0};
                unsigned n = sz[f3];
                if (!n) return illegal();
                uint64_t ea = a + uint64_t(immI);
                if (ea & (n - 1)) { trap(r, 4, ea, false); return r; }
                bool dev = Mem::is_dev(ea, n);
                if (!(mem->in_ram(ea, n) || dev) || !pmp_ok(ea, n, data_priv(), LOAD)) { trap(r, 5, ea, false); return r; }
                uint64_t v = dev ? 0 : mem->read(ea, n);
                r.nondet = dev;
                res = f3 < 4 ? uint64_t(sx(v, 8 * n)) : v;
                wb = true;
                break;
            }
            case 0x23: {                                                                 // stores
                if (f3 > 3) return illegal();
                unsigned n = 1u << f3;
                uint64_t ea = a + uint64_t(immS);
                if (ea & (n - 1)) { trap(r, 6, ea, false); return r; }
                bool dev = Mem::is_dev(ea, n);
                if (!(mem->in_ram(ea, n) || dev) || !pmp_ok(ea, n, data_priv(), STORE)) { trap(r, 7, ea, false); return r; }
                uint64_t v = n == 8 ? b : b & ((1ull << (8 * n)) - 1);
                if (!dev) mem->write(ea, v, n);
                r.store = true; r.maddr = ea; r.mdata = v; r.msize = n;
                if (resv_valid && (resv_addr >> 3) == (ea >> 3)) resv_valid = false;
                break;
            }
            case 0x13: case 0x1B: {                                                      // OP-IMM, OP-IMM-32
                bool w = op == 0x1B;
                unsigned sh = w ? ((inst >> 20) & 31) : ((inst >> 20) & 63);
                switch (f3) {
                    case 0: res = a + uint64_t(immI); break;
                    case 1: if ((inst >> (w ? 25 : 26)) != 0) return illegal(); res = a << sh; break;
                    case 5: {
                        unsigned hi = inst >> (w ? 25 : 26);
                        if (hi == 0) res = w ? uint64_t(uint32_t(a) >> sh) : a >> sh;
                        else if (hi == (w ? 0x20u : 0x10u)) res = w ? uint64_t(int64_t(int32_t(uint32_t(a))) >> sh) : uint64_t(int64_t(a) >> sh);
                        else return illegal();
                        break;
                    }
                    default:
                        if (w) return illegal();
                        switch (f3) {
                            case 2: res = int64_t(a) < immI; break;
                            case 3: res = a < uint64_t(immI); break;
                            case 4: res = a ^ uint64_t(immI); break;
                            case 6: res = a | uint64_t(immI); break;
                            case 7: res = a & uint64_t(immI); break;
                        }
                }
                if (w) res = uint64_t(sx(res, 32));
                wb = true;
                break;
            }
            case 0x33: case 0x3B: {                                                      // OP, OP-32
                bool w = op == 0x3B;
                if (f7 == 1) {                                                           // M extension
                    if (w && (f3 == 1 || f3 == 2 || f3 == 3)) return illegal();
                    if (w) {
                        int32_t sa = int32_t(a), sb = int32_t(b);
                        uint32_t ua = uint32_t(a), ub = uint32_t(b);
                        int32_t v;
                        switch (f3) {
                            case 0: v = int32_t(ua * ub); break;
                            case 4: v = sb == 0 ? -1 : (sa == INT32_MIN && sb == -1) ? sa : sa / sb; break;
                            case 5: v = int32_t(ub == 0 ? 0xFFFFFFFFu : ua / ub); break;
                            case 6: v = sb == 0 ? sa : (sa == INT32_MIN && sb == -1) ? 0 : sa % sb; break;
                            default: v = int32_t(ub == 0 ? ua : ua % ub); break;
                        }
                        res = uint64_t(int64_t(v));
                    } else {
                        int64_t sa = int64_t(a), sb = int64_t(b);
                        switch (f3) {
                            case 0: res = a * b; break;
                            case 1: res = uint64_t((__int128(sa) * __int128(sb)) >> 64); break;
                            case 2: res = uint64_t((__int128(sa) * (unsigned __int128)b) >> 64); break;
                            case 3: res = uint64_t(((unsigned __int128)a * b) >> 64); break;
                            case 4: res = sb == 0 ? ~0ull : (sa == INT64_MIN && sb == -1) ? a : uint64_t(sa / sb); break;
                            case 5: res = b == 0 ? ~0ull : a / b; break;
                            case 6: res = sb == 0 ? a : (sa == INT64_MIN && sb == -1) ? 0 : uint64_t(sa % sb); break;
                            default: res = b == 0 ? a : a % b; break;
                        }
                    }
                    wb = true;
                    break;
                }
                if (f7 != 0 && !(f7 == 0x20 && (f3 == 0 || f3 == 5))) return illegal();
                if (w && !(f3 == 0 || f3 == 1 || f3 == 5)) return illegal();
                unsigned sh = w ? (b & 31) : (b & 63);
                switch (f3) {
                    case 0: res = f7 ? a - b : a + b; break;
                    case 1: res = a << sh; break;
                    case 2: res = int64_t(a) < int64_t(b); break;
                    case 3: res = a < b; break;
                    case 4: res = a ^ b; break;
                    case 5: res = w ? (f7 ? uint64_t(int64_t(int32_t(uint32_t(a))) >> sh) : uint64_t(uint32_t(a) >> sh))
                                    : (f7 ? uint64_t(int64_t(a) >> sh) : a >> sh); break;
                    case 6: res = a | b; break;
                    case 7: res = a & b; break;
                }
                if (w) res = uint64_t(sx(res, 32));
                wb = true;
                break;
            }
            case 0x2F: {                                                                 // A extension
                if (f3 != 2 && f3 != 3) return illegal();
                unsigned n = f3 == 2 ? 4 : 8, f5 = inst >> 27;
                uint64_t ea = a;
                bool lr = f5 == 2, sc = f5 == 3;
                if (lr && rs2) return illegal();
                static const bool ok5[32] = {1,1,1,1,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0};
                if (!ok5[f5]) return illegal();
                if (ea & (n - 1)) { trap(r, lr ? 4 : 6, ea, false); return r; }
                bool okm = mem->in_ram(ea, n) && pmp_ok(ea, n, data_priv(), lr ? LOAD : STORE) &&
                           (lr || pmp_ok(ea, n, data_priv(), LOAD));
                if (!okm) { trap(r, lr ? 5 : 7, ea, false); return r; }
                uint64_t old = mem->read(ea, n);
                uint64_t olds = n == 4 ? uint64_t(sx(old, 32)) : old;
                if (lr) { res = olds; resv_valid = true; resv_addr = ea; }
                else if (sc) {
                    bool ok = sc_force >= 0 ? sc_force == 0 : (resv_valid && resv_addr == ea);
                    if (ok) {
                        mem->write(ea, b, n);
                        r.store = true; r.maddr = ea; r.mdata = n == 4 ? (b & 0xFFFFFFFFull) : b; r.msize = n;
                        res = 0;
                    } else res = 1;
                    resv_valid = false;
                } else {
                    uint64_t bb = n == 4 ? uint64_t(sx(b, 32)) : b, nv;
                    int64_t sa = int64_t(olds), sb = int64_t(bb);
                    switch (f5) {
                        case 1: nv = bb; break;
                        case 0: nv = olds + bb; break;
                        case 4: nv = olds ^ bb; break;
                        case 12: nv = olds & bb; break;
                        case 8: nv = olds | bb; break;
                        case 16: nv = sa < sb ? olds : bb; break;
                        case 20: nv = sa < sb ? bb : olds; break;
                        case 24: nv = (n == 4 ? uint32_t(olds) < uint32_t(bb) : olds < bb) ? olds : bb; break;
                        default: nv = (n == 4 ? uint32_t(olds) < uint32_t(bb) : olds < bb) ? bb : olds; break;
                    }
                    mem->write(ea, nv, n);
                    r.store = true; r.maddr = ea; r.mdata = n == 4 ? (nv & 0xFFFFFFFFull) : nv; r.msize = n;
                    res = olds;
                    if (resv_valid && (resv_addr >> 3) == (ea >> 3)) resv_valid = false;
                }
                wb = true;
                break;
            }
            case 0x0F: {                                                                 // FENCE, FENCE.I, CBO
                if (f3 == 0 || f3 == 1) break;
                if (f3 == 2 && rd == 0) {                                                // Zicbom
                    unsigned imm = inst >> 20;
                    if (imm > 2) return illegal();
                    if (priv < 3) {
                        unsigned cbie = (menvcfg >> 4) & 3;
                        bool cbcfe = (menvcfg >> 6) & 1;
                        if (imm == 0 ? cbie == 0 : !cbcfe) return illegal();
                    }
                    uint64_t blk = a & ~127ull;                                          // 128-byte line
                    bool okm = mem->in_ram(blk, 128) &&
                               (pmp_ok(blk, 128, data_priv(), LOAD) || pmp_ok(blk, 128, data_priv(), STORE));
                    if (!okm) { trap(r, 7, a, false); return r; }
                    break;                                                               // no architectural effect
                }
                return illegal();
            }
            case 0x73: {                                                                 // SYSTEM
                if (f3 == 0) {
                    if (inst == 0x00000073) { trap(r, priv == 3 ? 11 : 8, 0, false); return r; }   // ECALL
                    if (inst == 0x00100073) { trap(r, 3, pc, false); return r; }                    // EBREAK
                    if (inst == 0x30200073) {                                                       // MRET
                        if (priv != 3) return illegal();
                        unsigned mpp = (mstatus >> 11) & 3;
                        uint64_t mpie = (mstatus >> 7) & 1;
                        mstatus = (mstatus & ~((1ull << 3) | (3ull << 11))) | (mpie << 3) | (1ull << 7);
                        if (mpp != 3) mstatus &= ~(1ull << 17);
                        priv = mpp;
                        npc = mepc;
                        break;
                    }
                    if (inst == 0x10500073) {                                                       // WFI
                        if (priv < 3 && (mstatus & (1u << 21))) return illegal();
                        break;
                    }
                    return illegal();
                }
                if (f3 == 4) return illegal();
                unsigned csr = inst >> 20;
                uint64_t src = (f3 & 4) ? rs1 : a;
                bool do_write = (f3 & 3) == 1 || rs1 != 0;
                uint64_t old;
                bool nd;
                if (!csr_read(csr, old, nd)) return illegal();
                if (do_write) {
                    uint64_t nv = (f3 & 3) == 1 ? src : (f3 & 3) == 2 ? (old | src) : (old & ~src);
                    if ((csr >> 10) == 3) return illegal();
                    csr_write(csr, nv, wrote_minstret);
                }
                if ((f3 & 3) == 1 && rd == 0) { /* CSRRW x0: no read side effects modelled */ }
                res = old; wb = true; r.nondet = nd;
                break;
            }
            default: return illegal();
        }
        if (wb && rd) { x[rd] = res; r.rd = rd; r.rd_val = res; }
        pc = npc;
        mcycle++;
        if (!wrote_minstret) minstret++;
        return r;
    }
};

}  // namespace worker
