// Reference instruction-set simulator for the BriansRISCV verification harness.
//
// Implements exactly the architecture the RTL claims: RV64IMAFDC + Zicsr +
// Zifencei, machine, supervisor and user modes with trap delegation,
// floating point through Berkeley SoftFloat (RISC-V NaN rules), the custom-0 IGDC bit-block swap, precise
// traps, MRET, and the same CSR set (unimplemented CSRs trap as illegal).
// The harness steps one Hart per retired instruction reported by the RTL and
// compares the results.
#pragma once
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

extern "C" {
#include "softfloat.h"
}

namespace iss {

struct Memory {
    // RAM at base, and an optional second region at base2 (the unit's HBM partition)
    uint64_t base = 0x80000000ULL, base2 = 0x100000000ULL;
    std::vector<uint8_t> bytes, bytes2;
    explicit Memory(uint64_t size, uint64_t size2 = 0) : bytes(size, 0), bytes2(size2, 0) {}
    bool in_ram(uint64_t a, unsigned n) const {
        return (a >= base && a - base + n <= bytes.size()) || (a >= base2 && a - base2 + n <= bytes2.size());
    }
    uint8_t* at(uint64_t a) { return a >= base2 && a - base2 < bytes2.size() ? &bytes2[a - base2] : &bytes[a - base]; }
    const uint8_t* at(uint64_t a) const { return const_cast<Memory*>(this)->at(a); }
    uint64_t read(uint64_t a, unsigned n) const {
        uint64_t v = 0;
        const uint8_t* p = at(a);
        for (unsigned i = 0; i < n; ++i) v |= uint64_t(p[i]) << (8 * i);
        return v;
    }
    void write(uint64_t a, unsigned n, uint64_t v) {
        uint8_t* p = at(a);
        for (unsigned i = 0; i < n; ++i) p[i] = uint8_t(v >> (8 * i));
    }
};

struct Outcome {
    bool trap = false;
    uint64_t cause = 0, tval = 0;
    bool rd_we = false;
    unsigned rd = 0;
    uint64_t rd_val = 0;
    bool nondet = false;          // value comes from outside the model (MMIO, mcycle, mip)
    bool is_load = false, is_store = false;
    bool amo = false, sc = false;     // AMO read-modify-write; SC (result taken from the RTL)
    uint64_t maddr = 0, mdata = 0;
    uint64_t paddr = 0;           // physical address of a load/store/AMO
    uint32_t inst = 0;            // the instruction fetched at pc
    unsigned msize = 0;
    uint64_t npc = 0;
    bool wrote_minstret = false;
    // deferred side effects
    bool csr_we = false;
    unsigned csr_addr = 0;
    uint64_t csr_val = 0;
    bool mret = false, sret = false;
    // floating point
    bool f_we = false;            // writes FP register frd
    unsigned frd = 0;
    uint64_t f_val = 0;
    unsigned fflags_or = 0;       // exception flags raised
    bool fs_dirty = false;        // sets mstatus.FS to Dirty
};

static inline int64_t sx(uint64_t v, unsigned bits) {
    return int64_t(v << (64 - bits)) >> (64 - bits);
}

static inline uint64_t igdc_block_swap64(uint64_t w, unsigned k) {
    unsigned bs = 1u << (k & 7);
    uint64_t r = w;
    if (bs <= 32)
        for (unsigned b = 0; b < bs; ++b) {
            uint64_t lo = (w >> b) & 1, hi = (w >> (b + bs)) & 1;
            r = (r & ~(1ULL << b)) | (hi << b);
            r = (r & ~(1ULL << (b + bs))) | (lo << (b + bs));
        }
    return r;
}

struct Hart {
    Memory* mem = nullptr;
    unsigned hartid = 0;
    uint64_t x[32] = {0};
    uint64_t pc = 0x80000000ULL;
    unsigned priv = 3;           // 0 U, 1 S, 3 M
    bool mie_bit = false, mpie_bit = false, sie_bit = false, spie_bit = false, spp = false;
    bool mprv = false, sum = false, mxr = false, tvm = false, tw = false, tsr = false;
    unsigned mpp = 3;
    uint64_t mie = 0, mtvec = 0, mscratch = 0, mepc = 0, mcause = 0, mtval = 0, minstret = 0;
    uint64_t stvec = 0, sscratch = 0, sepc = 0, scause = 0, stval = 0, satp = 0;
    uint64_t medeleg = 0, mideleg = 0, mip_sw = 0;
    uint32_t mcounteren = 0, scounteren = 0;
    bool menvcfg = false, senvcfg = false;
    uint64_t pmpcfg0 = 0, pmpcfg2 = 0, pmpaddr[16] = {0};
    uint64_t mcycle_shadow = 0;  // last value seen from the RTL

    static constexpr uint64_t MISA = (2ULL << 62) | (1ULL << 0) | (1ULL << 8) | (1ULL << 12) |
                                     (1ULL << 18) | (1ULL << 20) | (1ULL << 2) | (1ULL << 3) | (1ULL << 5);
    static constexpr uint64_t SSTATUS_MASK = 0x80000003000C6122ULL;   // ... and SD, FS

    uint64_t f[32] = {0};
    unsigned frm = 0, fflags = 0, fs = 0;      // fs: mstatus.FS (0 Off, 3 Dirty)

    uint64_t mstatus() const {
        return (2ULL << 34) | (2ULL << 32) | (uint64_t(tsr) << 22) | (uint64_t(tw) << 21) |
               (uint64_t(tvm) << 20) | (uint64_t(mxr) << 19) | (uint64_t(sum) << 18) | (uint64_t(mprv) << 17) |
               (uint64_t(mpp) << 11) | (uint64_t(spp) << 8) | (uint64_t(mpie_bit) << 7) | (uint64_t(spie_bit) << 5) |
               (uint64_t(mie_bit) << 3) | (uint64_t(sie_bit) << 1) | (uint64_t(fs) << 13) |
               (uint64_t(fs == 3) << 63);
    }

    // ---------------- Sv39 ----------------
    enum Acc { FETCH = 0, LOAD = 1, STORE = 2 };

    // PTE flags {D,A,G,U,X,W,R,V}; Svade: hardware never sets A or D.
    bool pte_allows(uint64_t f, int acc, unsigned ep) const {
        if (!((f >> 6) & 1)) return false;
        if (acc == STORE && !((f >> 7) & 1)) return false;
        bool u = (f >> 4) & 1;
        if (ep == 0 && !u) return false;
        if (ep == 1 && u && (acc == FETCH || !sum)) return false;
        if (acc == FETCH) return (f >> 3) & 1;
        if (acc == LOAD) return ((f >> 1) & 1) || (mxr && ((f >> 3) & 1));
        return (f >> 2) & 1;
    }

    // ---------------- PMP ----------------
    uint8_t pmp_cfg(unsigned i) const { return uint8_t((i < 8 ? pmpcfg0 : pmpcfg2) >> (8 * (i & 7))); }

    bool pmp_ok(uint64_t pa, uint64_t len, int acc, unsigned ep) const {
        uint64_t end = pa + len;
        for (unsigned i = 0; i < 16; ++i) {
            uint8_t c = pmp_cfg(i);
            unsigned a = (c >> 3) & 3;
            if (!a) continue;
            uint64_t lo, hi, ad = pmpaddr[i];
            if (a == 1) { lo = i ? pmpaddr[i - 1] << 2 : 0; hi = ad << 2; }
            else if (a == 2) { lo = ad << 2; hi = lo + 4; }
            else { uint64_t m = ad ^ (ad + 1); lo = (ad & ~m) << 2; hi = ((ad & ~m) + m + 1) << 2; }
            if (!(pa < hi && end > lo)) continue;
            if (pa < lo || end > hi) return false;                  // partial match
            if (ep == 3 && !(c & 0x80)) return true;
            return acc == FETCH ? (c >> 2) & 1 : acc == LOAD ? c & 1 : (c >> 1) & 1;
        }
        return ep == 3;
    }

    enum Xlat { XL_OK, XL_PAGE, XL_ACCESS };

    // Translate va for an access and check PMP on the result.
    Xlat translate(uint64_t va, int acc, uint64_t& pa, unsigned len) const {
        unsigned ep = (acc != FETCH && mprv && priv == 3) ? mpp : priv;
        Xlat x = walk(va, acc, ep, pa);
        if (x != XL_OK) return x;
        return pmp_ok(pa, len, acc, ep) ? XL_OK : XL_ACCESS;
    }

    Xlat walk(uint64_t va, int acc, unsigned ep, uint64_t& pa) const {
        if (ep == 3 || (satp >> 60) != 8) { pa = va; return XL_OK; }
        if (uint64_t(int64_t(va << 25) >> 25) != va) return XL_PAGE;
        const uint64_t PPN = (1ULL << 44) - 1;
        uint64_t a = (satp & PPN) << 12;
        for (int lvl = 2; lvl >= 0; --lvl) {
            uint64_t pa_pte = a + ((va >> (12 + 9 * lvl)) & 511) * 8;
            // page tables must be in RAM; their reads are checked by PMP as S-mode loads
            if (!mem->in_ram(pa_pte, 8) || !pmp_ok(pa_pte, 8, LOAD, 1)) return XL_ACCESS;
            uint64_t pte = mem->read(pa_pte, 8);
            bool v = pte & 1, r = (pte >> 1) & 1, w = (pte >> 2) & 1, x = (pte >> 3) & 1;
            if (!v || (!r && w) || (pte >> 54)) return XL_PAGE;
            uint64_t ppn = (pte >> 10) & PPN;
            if (r || x) {
                if (lvl > 0 && (ppn & ((1ULL << (9 * lvl)) - 1))) return XL_PAGE;   // misaligned superpage
                if (!pte_allows(pte & 0xFF, acc, ep)) return XL_PAGE;
                uint64_t m = (1ULL << (12 + 9 * lvl)) - 1;
                pa = ((ppn << 12) & ~m) | (va & m);
                return XL_OK;
            }
            if (lvl == 0 || (pte & 0xD0)) return XL_PAGE;   // D, A or U set on a non-leaf
            a = ppn << 12;
        }
        return XL_PAGE;
    }

    // RV64C: the 32-bit equivalent of a 16-bit instruction, or 0 (illegal).
    static constexpr bool rvc_fp = true;     // D present: C.FLD/FSD/FLDSP/FSDSP decode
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
                case 1: if (rvc_fp) return I(int32_t((b(6, 5) << 6) | (b(12, 10) << 3)), rs1p, 3, rdp, 0x07);   // C.FLD
                        return 0;
                case 5: if (rvc_fp) return S(int32_t((b(6, 5) << 6) | (b(12, 10) << 3)), rdp, rs1p, 3, 0x27);  // C.FSD
                        return 0;
                default: return 0;   // reserved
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
                case 1: if (rvc_fp) return I(int32_t((b(4, 2) << 6) | (bit(12) << 5) | (b(6, 5) << 3)), 2, 3, rd, 0x07);  // C.FLDSP
                        return 0;
                case 5: if (rvc_fp) return S(int32_t((b(9, 7) << 6) | (b(12, 10) << 3)), rs2, 2, 3, 0x27);   // C.FSDSP
                        return 0;
                default: return 0;
            }
        }
        return 0;
    }

    // Fetch (with translation) and execute the instruction at pc. Each 16-bit
    // parcel is translated and PMP-checked on its own; a fault on the upper
    // parcel reports pc + 2.
    Outcome step() const {
        auto fault = [&](Xlat x, uint64_t va) {
            Outcome o; o.trap = true; o.cause = x == XL_PAGE ? 12 : 1; o.tval = va; o.npc = pc + 2;
            return o;
        };
        uint64_t pa, pa2;
        Xlat x = translate(pc, FETCH, pa, 2);
        if (x != XL_OK) return fault(x, pc);
        uint32_t lo = mem->in_ram(pa, 2) ? uint32_t(mem->read(pa, 2)) : 0;
        if ((lo & 3) != 3) {
            Outcome o = execute(c_expand(lo), 2);
            if (o.trap && o.cause == 2) o.tval = lo;     // illegal: tval is the 16-bit encoding
            o.inst = lo;
            return o;
        }
        x = translate(pc + 2, FETCH, pa2, 2);
        if (x != XL_OK) return fault(x, pc + 2);
        uint32_t hi = mem->in_ram(pa2, 2) ? uint32_t(mem->read(pa2, 2)) : 0;
        uint32_t in = lo | (hi << 16);
        Outcome o = execute(in, 4);
        o.inst = in;
        return o;
    }

    static bool csr_exists(unsigned a) {
        switch (a) {
            case 0x300: case 0x301: case 0x302: case 0x303: case 0x304: case 0x305: case 0x306: case 0x30A:
            case 0x340: case 0x341: case 0x342: case 0x343: case 0x344:
            case 0x100: case 0x104: case 0x105: case 0x106: case 0x10A:
            case 0x140: case 0x141: case 0x142: case 0x143: case 0x144: case 0x180:
            case 0x3A0: case 0x3A2:
            case 0xB00: case 0xB02: case 0xC00: case 0xC01: case 0xC02:
            case 0xF11: case 0xF12: case 0xF13: case 0xF14: case 0xF15: return true;
            case 0x001: case 0x002: case 0x003: return true;
            default: break;
        }
        return (a >= 0xB03 && a <= 0xB1F) || (a >= 0xC03 && a <= 0xC1F) || (a >= 0x323 && a <= 0x33F) ||
               (a >= 0x3B0 && a <= 0x3BF);
    }
    static bool csr_nondet(unsigned a) {
        return a == 0xB00 || a == 0xC00 || a == 0xC01 || a == 0x344 || a == 0x144;
    }
    bool csr_ok(unsigned a, bool w) const {
        if (!csr_exists(a)) return false;
        if (a >= 1 && a <= 3 && fs == 0) return false;        // fcsr needs mstatus.FS on
        if (priv < ((a >> 8) & 3)) return false;
        if (w && (a >> 10) == 3) return false;
        if (a == 0x180 && priv == 1 && tvm) return false;
        if (a >= 0xC00 && a <= 0xC1F) {
            if (priv != 3 && !((mcounteren >> (a & 31)) & 1)) return false;
            if (priv == 0 && !((scounteren >> (a & 31)) & 1)) return false;
        }
        return true;
    }
    // Would the RTL be allowed to take interrupt `code` now?
    bool irq_enabled(unsigned code) const {
        if (!((mie >> code) & 1)) return false;
        if ((mideleg >> code) & 1) return priv == 0 || (priv == 1 && sie_bit);
        return priv != 3 || mie_bit;
    }

    uint64_t csr_read(unsigned a) const {
        switch (a) {
            case 0x300: return mstatus();
            case 0x301: return MISA;
            case 0x302: return medeleg;
            case 0x303: return mideleg;
            case 0x304: return mie;
            case 0x305: return mtvec;
            case 0x306: return mcounteren;
            case 0x30A: return menvcfg;
            case 0x340: return mscratch;
            case 0x341: return mepc;
            case 0x342: return mcause;
            case 0x343: return mtval;
            case 0x344: return mip_sw;                 // external bits come from the RTL
            case 0x100: return mstatus() & SSTATUS_MASK;
            case 0x104: return mie & mideleg;
            case 0x105: return stvec;
            case 0x106: return scounteren;
            case 0x10A: return senvcfg;
            case 0x140: return sscratch;
            case 0x141: return sepc;
            case 0x142: return scause;
            case 0x143: return stval;
            case 0x144: return mip_sw & mideleg;
            case 0x180: return satp;
            case 0x3A0: return pmpcfg0;
            case 0x3A2: return pmpcfg2;
            case 0xB00: case 0xC00: return mcycle_shadow;
            case 0xB02: case 0xC02: return minstret;
            case 0xF14: return hartid;
            case 0x001: return fflags;
            case 0x002: return frm;
            case 0x003: return (frm << 5) | fflags;
            default: return (a >= 0x3B0 && a <= 0x3BF) ? pmpaddr[a & 15] : 0;
        }
    }

    void csr_write(unsigned a, uint64_t v) {
        switch (a) {
            case 0x300: {
                sie_bit = (v >> 1) & 1; mie_bit = (v >> 3) & 1; spie_bit = (v >> 5) & 1; mpie_bit = (v >> 7) & 1;
                spp = (v >> 8) & 1;
                unsigned m = (v >> 11) & 3; mpp = m == 2 ? 0 : m;
                mprv = (v >> 17) & 1; sum = (v >> 18) & 1; mxr = (v >> 19) & 1;
                tvm = (v >> 20) & 1; tw = (v >> 21) & 1; tsr = (v >> 22) & 1;
                fs = (v >> 13) & 3;
                break;
            }
            case 0x001: fflags = v & 31; fs = 3; break;
            case 0x002: frm = v & 7; fs = 3; break;
            case 0x003: fflags = v & 31; frm = (v >> 5) & 7; fs = 3; break;
            case 0x100:
                sie_bit = (v >> 1) & 1; spie_bit = (v >> 5) & 1; spp = (v >> 8) & 1;
                sum = (v >> 18) & 1; mxr = (v >> 19) & 1;
                fs = (v >> 13) & 3;
                break;
            case 0x302: medeleg = v & 0xB3FF; break;
            case 0x303: mideleg = v & 0x222; break;
            case 0x304: mie = v & 0xAAA; break;
            case 0x104: mie = (mie & ~mideleg) | (v & mideleg); break;
            case 0x305: mtvec = (v & ~3ULL) | (v & 1); break;
            case 0x105: stvec = (v & ~3ULL) | (v & 1); break;
            case 0x306: mcounteren = uint32_t(v); break;
            case 0x106: scounteren = uint32_t(v); break;
            case 0x30A: menvcfg = v & 1; break;
            case 0x10A: senvcfg = v & 1; break;
            case 0x340: mscratch = v; break;
            case 0x341: mepc = v & ~1ULL; break;
            case 0x342: mcause = v; break;
            case 0x343: mtval = v; break;
            case 0x344: mip_sw = v & 0x222; break;
            case 0x140: sscratch = v; break;
            case 0x141: sepc = v & ~1ULL; break;
            case 0x142: scause = v; break;
            case 0x143: stval = v; break;
            case 0x144: mip_sw = (mip_sw & ~(mideleg & 2)) | (v & mideleg & 2); break;
            case 0x180:
                if ((v >> 60) == 0 || (v >> 60) == 8) satp = (v & (0xFULL << 60)) | (v & ((1ULL << 44) - 1));
                break;
            case 0x3A0: case 0x3A2: {
                uint64_t& r = a == 0x3A0 ? pmpcfg0 : pmpcfg2;
                for (unsigned k = 0; k < 8; ++k)
                    if (!((r >> (8 * k + 7)) & 1)) r = (r & ~(0xFFULL << (8 * k))) | (v & (0xFFULL << (8 * k)));
                break;
            }
            case 0xB02: minstret = v; break;
            default:
                if (a >= 0x3B0 && a <= 0x3BF) {
                    unsigned i = a & 15;
                    uint8_t nxt = i < 15 ? pmp_cfg(i + 1) : 0;
                    if (!(pmp_cfg(i) & 0x80) && !((nxt & 0x80) && ((nxt >> 3) & 3) == 1))
                        pmpaddr[i] = v & ((1ULL << 54) - 1);
                }
                break;
        }
    }


    // ---------------- F and D ----------------
    static constexpr uint64_t BOX = 0xFFFFFFFF00000000ULL;
    static constexpr uint32_t QNAN32 = 0x7FC00000u;
    static constexpr uint64_t QNAN64 = 0x7FF8000000000000ULL;
    static bool f32_isNaN(float32_t a) { return ((a.v >> 23) & 0xFF) == 0xFF && (a.v & 0x7FFFFF); }
    static bool f64_isNaN(float64_t a) { return ((a.v >> 52) & 0x7FF) == 0x7FF && (a.v & ((1ULL << 52) - 1)); }
    uint32_t fs32(unsigned r) const { return (f[r] & BOX) == BOX ? uint32_t(f[r]) : QNAN32; }   // unbox

    static uint64_t fclass32(uint32_t v) {
        bool s = v >> 31; uint32_t e = (v >> 23) & 0xFF, m = v & 0x7FFFFF;
        if (e == 0xFF) return m ? ((m >> 22) ? 512 : 256) : (s ? 1 : 128);
        if (e == 0) return m ? (s ? 4 : 32) : (s ? 8 : 16);
        return s ? 2 : 64;
    }
    static uint64_t fclass64(uint64_t v) {
        bool s = v >> 63; uint64_t e = (v >> 52) & 0x7FF, m = v & ((1ULL << 52) - 1);
        if (e == 0x7FF) return m ? ((m >> 51) ? 512 : 256) : (s ? 1 : 128);
        if (e == 0) return m ? (s ? 4 : 32) : (s ? 8 : 16);
        return s ? 2 : 64;
    }

    // Execute an FP instruction (opcodes 07, 27, 43, 47, 4B, 4F, 53). Returns false: illegal.
    bool fp_exec(uint32_t in, Outcome& o) const {
        unsigned op = in & 0x7F, rd = (in >> 7) & 31, f3 = (in >> 12) & 7, rs1 = (in >> 15) & 31,
                 rs2 = (in >> 20) & 31, rs3 = in >> 27, fmt = (in >> 25) & 3, f5 = in >> 27;
        if (fs == 0) return false;
        unsigned rm = f3 == 7 ? frm : f3;
        bool rm_ok = rm <= 4;
        auto wf = [&](uint64_t v) { o.f_we = true; o.frd = rd; o.f_val = v; o.fs_dirty = true; };
        auto wx = [&](uint64_t v) { o.rd_we = rd != 0; o.rd = rd; o.rd_val = v; };
        auto flags = [&]() {
            o.fflags_or = softfloat_exceptionFlags & 31;
            if (o.fflags_or) o.fs_dirty = true;
        };
        softfloat_exceptionFlags = 0;
        softfloat_roundingMode = uint_fast8_t(rm);

        if (op == 0x07 || op == 0x27) return true;     // loads/stores: handled with memory below
        if (op == 0x43 || op == 0x47 || op == 0x4B || op == 0x4F) {
            if (fmt > 1 || !rm_ok) return false;
            bool np = op == 0x4B || op == 0x4F, nc = op == 0x47 || op == 0x4F;   // negate product, addend
            if (fmt == 0) {
                float32_t a{fs32(rs1) ^ (np ? 0x80000000u : 0)}, b{fs32(rs2)}, c{fs32(rs3) ^ (nc ? 0x80000000u : 0)};
                wf(BOX | f32_mulAdd(a, b, c).v);
            } else {
                float64_t a{f[rs1] ^ (np ? 1ULL << 63 : 0)}, b{f[rs2]}, c{f[rs3] ^ (nc ? 1ULL << 63 : 0)};
                wf(f64_mulAdd(a, b, c).v);
            }
            flags();
            return true;
        }
        if (op != 0x53 || fmt > 1) return false;
        bool D = fmt == 1;
        float32_t a32{fs32(rs1)}, b32{fs32(rs2)};
        float64_t a64{f[rs1]}, b64{f[rs2]};
        switch (f5) {
            case 0: case 1: case 2: case 3:                      // FADD FSUB FMUL FDIV
                if (!rm_ok) return false;
                if (!D) wf(BOX | (f5 == 0 ? f32_add(a32, b32) : f5 == 1 ? f32_sub(a32, b32) :
                                  f5 == 2 ? f32_mul(a32, b32) : f32_div(a32, b32)).v);
                else    wf((f5 == 0 ? f64_add(a64, b64) : f5 == 1 ? f64_sub(a64, b64) :
                            f5 == 2 ? f64_mul(a64, b64) : f64_div(a64, b64)).v);
                flags();
                return true;
            case 11:                                             // FSQRT
                if (!rm_ok || rs2) return false;
                if (!D) wf(BOX | f32_sqrt(a32).v); else wf(f64_sqrt(a64).v);
                flags();
                return true;
            case 4: {                                            // FSGNJ / FSGNJN / FSGNJX
                if (f3 > 2) return false;
                if (!D) {
                    uint32_t x = a32.v, y = b32.v, sb = f3 == 0 ? (y & 0x80000000u) : f3 == 1 ? (~y & 0x80000000u)
                                                                                      : ((x ^ y) & 0x80000000u);
                    wf(BOX | (x & 0x7FFFFFFFu) | sb);
                } else {
                    uint64_t x = a64.v, y = b64.v, m = 1ULL << 63;
                    uint64_t sb = f3 == 0 ? (y & m) : f3 == 1 ? (~y & m) : ((x ^ y) & m);
                    wf((x & ~m) | sb);
                }
                return true;
            }
            case 5: {                                            // FMIN / FMAX
                if (f3 > 1) return false;
                bool mx = f3 == 1;
                if (!D) {
                    bool an = f32_isNaN(a32), bn = f32_isNaN(b32);
                    if (f32_isSignalingNaN(a32) || f32_isSignalingNaN(b32)) softfloat_exceptionFlags |= 16;
                    uint32_t r;
                    if (an && bn) r = QNAN32;
                    else if (an) r = b32.v;
                    else if (bn) r = a32.v;
                    else {
                        bool lt = f32_lt_quiet(a32, b32) || (f32_eq(a32, b32) && (a32.v >> 31) && !(b32.v >> 31));
                        r = (lt != mx) ? a32.v : b32.v;
                    }
                    wf(BOX | r);
                } else {
                    bool an = f64_isNaN(a64), bn = f64_isNaN(b64);
                    if (f64_isSignalingNaN(a64) || f64_isSignalingNaN(b64)) softfloat_exceptionFlags |= 16;
                    uint64_t r;
                    if (an && bn) r = QNAN64;
                    else if (an) r = b64.v;
                    else if (bn) r = a64.v;
                    else {
                        bool lt = f64_lt_quiet(a64, b64) || (f64_eq(a64, b64) && (a64.v >> 63) && !(b64.v >> 63));
                        r = (lt != mx) ? a64.v : b64.v;
                    }
                    wf(r);
                }
                flags();
                return true;
            }
            case 8:                                              // FCVT.S.D / FCVT.D.S
                if (!rm_ok) return false;
                if (!D && rs2 == 1) wf(BOX | f64_to_f32(a64).v);
                else if (D && rs2 == 0) wf(f32_to_f64(a32).v);
                else return false;
                flags();
                return true;
            case 20: {                                           // FEQ FLT FLE
                if (f3 > 2) return false;
                bool r = !D ? (f3 == 2 ? f32_eq(a32, b32) : f3 == 1 ? f32_lt(a32, b32) : f32_le(a32, b32))
                            : (f3 == 2 ? f64_eq(a64, b64) : f3 == 1 ? f64_lt(a64, b64) : f64_le(a64, b64));
                wx(r);
                flags();
                return true;
            }
            case 24: {                                           // FCVT.W/WU/L/LU.fmt
                if (!rm_ok || rs2 > 3) return false;
                uint64_t r;
                switch (rs2) {
                    case 0: r = uint64_t(int64_t(!D ? f32_to_i32(a32, rm, true) : f64_to_i32(a64, rm, true))); break;
                    case 1: r = uint64_t(sx(uint32_t(!D ? f32_to_ui32(a32, rm, true) : f64_to_ui32(a64, rm, true)), 32)); break;
                    case 2: r = uint64_t(!D ? f32_to_i64(a32, rm, true) : f64_to_i64(a64, rm, true)); break;
                    default: r = !D ? f32_to_ui64(a32, rm, true) : f64_to_ui64(a64, rm, true); break;
                }
                wx(r);
                flags();
                return true;
            }
            case 26: {                                           // FCVT.fmt.W/WU/L/LU
                if (!rm_ok || rs2 > 3) return false;
                uint64_t v = x[rs1];
                if (!D) {
                    float32_t r = rs2 == 0 ? i32_to_f32(int32_t(v)) : rs2 == 1 ? ui32_to_f32(uint32_t(v))
                                : rs2 == 2 ? i64_to_f32(int64_t(v)) : ui64_to_f32(v);
                    wf(BOX | r.v);
                } else {
                    float64_t r = rs2 == 0 ? i32_to_f64(int32_t(v)) : rs2 == 1 ? ui32_to_f64(uint32_t(v))
                                : rs2 == 2 ? i64_to_f64(int64_t(v)) : ui64_to_f64(v);
                    wf(r.v);
                }
                flags();
                return true;
            }
            case 28:                                             // FMV.X.W/D, FCLASS
                if (rs2) return false;
                if (f3 == 0) wx(!D ? uint64_t(sx(uint32_t(f[rs1]), 32)) : f[rs1]);
                else if (f3 == 1) wx(!D ? fclass32(a32.v) : fclass64(a64.v));
                else return false;
                return true;
            case 30:                                             // FMV.W.X / FMV.D.X
                if (rs2 || f3) return false;
                wf(!D ? (BOX | uint32_t(x[rs1])) : x[rs1]);
                return true;
            default:
                return false;
        }
    }

    // Execute the instruction at pc without committing architectural state.
    Outcome execute(uint32_t in, unsigned ilen = 4) const {
        Outcome o;
        o.npc = pc + ilen;
        auto ill = [&]() { o.trap = true; o.cause = 2; o.tval = in; return o; };
        unsigned op = in & 0x7F, rd = (in >> 7) & 31, f3 = (in >> 12) & 7, rs1 = (in >> 15) & 31,
                 rs2 = (in >> 20) & 31, f7 = in >> 25;
        uint64_t a = x[rs1], b = x[rs2];
        int64_t immI = sx(in >> 20, 12);
        int64_t immS = sx(((in >> 25) << 5) | ((in >> 7) & 31), 12);
        int64_t immB = sx((((in >> 31) & 1) << 12) | (((in >> 7) & 1) << 11) | (((in >> 25) & 63) << 5) |
                          (((in >> 8) & 15) << 1), 13);
        int64_t immU = sx(in & 0xFFFFF000u, 32);
        int64_t immJ = sx((((in >> 31) & 1) << 20) | (((in >> 12) & 0xFF) << 12) | (((in >> 20) & 1) << 11) |
                          (((in >> 21) & 0x3FF) << 1), 21);
        auto wr = [&](uint64_t v) { o.rd_we = rd != 0; o.rd = rd; o.rd_val = v; };
        auto w32 = [](uint64_t v) { return uint64_t(sx(v & 0xFFFFFFFFULL, 32)); };
        auto jump = [&](uint64_t t) -> bool {
            if (t & 1) { o.trap = true; o.cause = 0; o.tval = t; return false; }   // IALIGN = 16
            o.npc = t;
            return true;
        };

        switch (op) {
            case 0x37: wr(uint64_t(immU)); break;
            case 0x17: wr(pc + uint64_t(immU)); break;
            case 0x6F: if (jump(pc + uint64_t(immJ))) wr(pc + ilen); break;
            case 0x67:
                if (f3) return ill();
                if (jump((a + uint64_t(immI)) & ~1ULL)) wr(pc + ilen);
                break;
            case 0x63: {
                bool t;
                switch (f3) {
                    case 0: t = a == b; break;
                    case 1: t = a != b; break;
                    case 4: t = int64_t(a) < int64_t(b); break;
                    case 5: t = int64_t(a) >= int64_t(b); break;
                    case 6: t = a < b; break;
                    case 7: t = a >= b; break;
                    default: return ill();
                }
                if (t) jump(pc + uint64_t(immB));
                break;
            }
            case 0x03: {
                if (f3 == 7) return ill();
                unsigned n = 1u << (f3 & 3);
                uint64_t ad = a + uint64_t(immI);
                if (ad & (n - 1)) { o.trap = true; o.cause = 4; o.tval = ad; return o; }
                uint64_t pa;
                if (Xlat x = translate(ad, LOAD, pa, n); x != XL_OK) {
                    o.trap = true; o.cause = x == XL_PAGE ? 13 : 5; o.tval = ad; return o;
                }
                o.is_load = true; o.maddr = ad; o.paddr = pa; o.msize = n;
                uint64_t v = 0;
                if (mem->in_ram(pa, n)) v = mem->read(pa, n); else o.nondet = true;
                if (!(f3 & 4) && n < 8) v = uint64_t(sx(v, 8 * n));
                wr(v);
                break;
            }
            case 0x23: {
                if (f3 & 4) return ill();
                unsigned n = 1u << f3;
                uint64_t ad = a + uint64_t(immS);
                if (ad & (n - 1)) { o.trap = true; o.cause = 6; o.tval = ad; return o; }
                uint64_t pa;
                if (Xlat x = translate(ad, STORE, pa, n); x != XL_OK) {
                    o.trap = true; o.cause = x == XL_PAGE ? 15 : 7; o.tval = ad; return o;
                }
                o.is_store = true; o.maddr = ad; o.paddr = pa; o.msize = n;
                o.mdata = n == 8 ? b : (b & ((1ULL << (8 * n)) - 1));
                break;
            }
            case 0x13: {
                unsigned sh = (in >> 20) & 63;
                switch (f3) {
                    case 0: wr(a + uint64_t(immI)); break;
                    case 2: wr(int64_t(a) < immI); break;
                    case 3: wr(a < uint64_t(immI)); break;
                    case 4: wr(a ^ uint64_t(immI)); break;
                    case 6: wr(a | uint64_t(immI)); break;
                    case 7: wr(a & uint64_t(immI)); break;
                    case 1: if (in >> 26) return ill(); wr(a << sh); break;
                    case 5:
                        if ((in >> 26) == 0) wr(a >> sh);
                        else if ((in >> 26) == 0x10) wr(uint64_t(int64_t(a) >> sh));
                        else return ill();
                        break;
                }
                break;
            }
            case 0x1B: {
                unsigned sh = (in >> 20) & 31;
                switch (f3) {
                    case 0: wr(w32(a + uint64_t(immI))); break;
                    case 1: if (f7) return ill(); wr(w32(uint32_t(a) << sh)); break;
                    case 5:
                        if (f7 == 0) wr(w32(uint32_t(a) >> sh));
                        else if (f7 == 0x20) wr(w32(uint32_t(int32_t(uint32_t(a)) >> sh)));
                        else return ill();
                        break;
                    default: return ill();
                }
                break;
            }
            case 0x33: {
                if (f7 == 1) {
                    __int128 sa = int64_t(a), sb = int64_t(b);
                    unsigned __int128 ua = a, ub = b;
                    switch (f3) {
                        case 0: wr(a * b); break;
                        case 1: wr(uint64_t((sa * sb) >> 64)); break;
                        case 2: wr(uint64_t((sa * __int128(ub)) >> 64)); break;
                        case 3: wr(uint64_t((ua * ub) >> 64)); break;
                        case 4: wr(b == 0 ? ~0ULL : (int64_t(a) == INT64_MIN && int64_t(b) == -1) ? a
                                                   : uint64_t(int64_t(a) / int64_t(b))); break;
                        case 5: wr(b == 0 ? ~0ULL : a / b); break;
                        case 6: wr(b == 0 ? a : (int64_t(a) == INT64_MIN && int64_t(b) == -1) ? 0
                                                 : uint64_t(int64_t(a) % int64_t(b))); break;
                        case 7: wr(b == 0 ? a : a % b); break;
                    }
                } else if (f7 == 0) {
                    switch (f3) {
                        case 0: wr(a + b); break;
                        case 1: wr(a << (b & 63)); break;
                        case 2: wr(int64_t(a) < int64_t(b)); break;
                        case 3: wr(a < b); break;
                        case 4: wr(a ^ b); break;
                        case 5: wr(a >> (b & 63)); break;
                        case 6: wr(a | b); break;
                        case 7: wr(a & b); break;
                    }
                } else if (f7 == 0x20 && f3 == 0) wr(a - b);
                else if (f7 == 0x20 && f3 == 5) wr(uint64_t(int64_t(a) >> (b & 63)));
                else return ill();
                break;
            }
            case 0x3B: {
                int32_t sa = int32_t(uint32_t(a)), sb = int32_t(uint32_t(b));
                uint32_t ua = uint32_t(a), ub = uint32_t(b);
                if (f7 == 1) {
                    switch (f3) {
                        case 0: wr(w32(uint64_t(ua) * ub)); break;
                        case 4: wr(ub == 0 ? ~0ULL : (sa == INT32_MIN && sb == -1) ? w32(uint32_t(sa))
                                                    : w32(uint32_t(sa / sb))); break;
                        case 5: wr(ub == 0 ? ~0ULL : w32(ua / ub)); break;
                        case 6: wr(ub == 0 ? w32(ua) : (sa == INT32_MIN && sb == -1) ? 0
                                                    : w32(uint32_t(sa % sb))); break;
                        case 7: wr(ub == 0 ? w32(ua) : w32(ua % ub)); break;
                        default: return ill();
                    }
                } else if (f7 == 0) {
                    switch (f3) {
                        case 0: wr(w32(ua + ub)); break;
                        case 1: wr(w32(ua << (ub & 31))); break;
                        case 5: wr(w32(ua >> (ub & 31))); break;
                        default: return ill();
                    }
                } else if (f7 == 0x20 && f3 == 0) wr(w32(ua - ub));
                else if (f7 == 0x20 && f3 == 5) wr(w32(uint32_t(sa >> (ub & 31))));
                else return ill();
                break;
            }
            case 0x2F: {   // A extension
                unsigned f5 = in >> 27;
                if (f3 != 2 && f3 != 3) return ill();
                static const bool ok[32] = {1,1,1,1,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0};
                if (!ok[f5] || (f5 == 2 && rs2 != 0)) return ill();
                unsigned n = f3 == 2 ? 4 : 8;
                if (a & (n - 1)) { o.trap = true; o.cause = f5 == 2 ? 4 : 6; o.tval = a; return o; }
                uint64_t pa;
                if (Xlat x = translate(a, f5 == 2 ? LOAD : STORE, pa, n); x != XL_OK) {
                    o.trap = true; o.tval = a;
                    o.cause = x == XL_PAGE ? (f5 == 2 ? 13 : 15) : (f5 == 2 ? 5 : 7);
                    return o;
                }
                o.maddr = a; o.paddr = pa; o.msize = n;
                uint64_t m = n == 8 ? ~0ULL : 0xFFFFFFFFULL;
                auto ext = [&](uint64_t v) { return n == 8 ? v : uint64_t(sx(v, 32)); };
                if (!mem->in_ram(pa, n)) { o.nondet = true; o.is_load = true; wr(0); break; }
                uint64_t old = ext(mem->read(pa, n));
                if (f5 == 2) { o.is_load = true; wr(old); break; }                 // LR
                if (f5 == 3) { o.is_store = true; o.sc = true; o.nondet = true; o.mdata = b & m; wr(0); break; }
                uint64_t bb = ext(b), nv;
                switch (f5) {
                    case 1:  nv = bb; break;
                    case 0:  nv = old + bb; break;
                    case 4:  nv = old ^ bb; break;
                    case 12: nv = old & bb; break;
                    case 8:  nv = old | bb; break;
                    case 16: nv = int64_t(old) < int64_t(bb) ? old : bb; break;
                    case 20: nv = int64_t(old) < int64_t(bb) ? bb : old; break;
                    case 24: nv = old < bb ? old : bb; break;
                    default: nv = old < bb ? bb : old; break;
                }
                o.is_store = true; o.amo = true; o.mdata = nv & m;
                wr(old);
                break;
            }
            case 0x07: case 0x27: {                              // FLW FLD FSW FSD
                if (fs == 0 || (f3 != 2 && f3 != 3)) return ill();
                unsigned n = f3 == 2 ? 4 : 8;
                bool st = op == 0x27;
                uint64_t ad = a + uint64_t(st ? immS : immI);
                if (ad & (n - 1)) { o.trap = true; o.cause = st ? 6 : 4; o.tval = ad; return o; }
                uint64_t pa;
                if (Xlat xl = translate(ad, st ? STORE : LOAD, pa, n); xl != XL_OK) {
                    o.trap = true; o.tval = ad;
                    o.cause = xl == XL_PAGE ? (st ? 15 : 13) : (st ? 7 : 5);
                    return o;
                }
                o.maddr = ad; o.paddr = pa; o.msize = n;
                if (st) {
                    o.is_store = true;
                    o.mdata = n == 8 ? f[(in >> 20) & 31] : (f[(in >> 20) & 31] & 0xFFFFFFFFULL);
                } else {
                    o.is_load = true;
                    uint64_t v = mem->in_ram(pa, n) ? mem->read(pa, n) : 0;
                    if (!mem->in_ram(pa, n)) o.nondet = true;
                    o.f_we = true; o.frd = rd; o.f_val = n == 8 ? v : (BOX | v); o.fs_dirty = true;
                }
                break;
            }
            case 0x43: case 0x47: case 0x4B: case 0x4F: case 0x53:
                if (!fp_exec(in, o)) return ill();
                break;
            case 0x0B:
                if (f3 || f7) return ill();
                wr(igdc_block_swap64(a, b & 63));
                break;
            case 0x0F:
                if (f3 > 1) return ill();
                break;  // FENCE / FENCE.I
            case 0x73: {
                if (f3 == 0) {
                    if (f7 == 0x09 && rd == 0) {                           // SFENCE.VMA
                        if (priv == 0 || (priv == 1 && tvm)) return ill();
                        break;
                    }
                    if (in == 0x00000073) { o.trap = true; o.cause = 8 + priv; o.tval = 0; return o; }
                    if (in == 0x00100073) { o.trap = true; o.cause = 3; o.tval = pc; return o; }
                    if (in == 0x30200073) {
                        if (priv != 3) return ill();
                        o.mret = true; o.npc = mepc; return o;
                    }
                    if (in == 0x10200073) {
                        if (priv == 0 || (priv == 1 && tsr)) return ill();
                        o.sret = true; o.npc = sepc; return o;
                    }
                    if (in == 0x10500073) {                                 // WFI
                        if (priv == 0 || (priv == 1 && tw)) return ill();
                        break;
                    }
                    return ill();
                }
                if (f3 == 4) return ill();
                unsigned ca = in >> 20;
                uint64_t src = (f3 & 4) ? rs1 : a;
                bool w = (f3 & 3) == 1 || rs1 != 0;
                if (!csr_ok(ca, w)) return ill();
                uint64_t old = csr_read(ca);
                o.nondet = csr_nondet(ca);
                wr(old);
                if (w) {
                    o.csr_we = true;
                    o.csr_addr = ca;
                    o.csr_val = (f3 & 3) == 1 ? src : (f3 & 3) == 2 ? (old | src) : (old & ~src);
                    o.wrote_minstret = (ca == 0xB02);
                }
                break;
            }
            default: return ill();
        }
        return o;
    }

    // Commit an executed instruction. rd_override supplies nondeterministic values.
    void retire(const Outcome& o, bool use_override, uint64_t rd_override) {
        if (o.rd_we) x[o.rd] = use_override ? rd_override : o.rd_val;
        if (o.f_we) f[o.frd] = use_override ? rd_override : o.f_val;
        fflags |= o.fflags_or;
        if (o.fs_dirty) fs = 3;
        if (o.csr_we) csr_write(o.csr_addr, o.csr_val);
        if (o.mret) {
            priv = mpp; mie_bit = mpie_bit; mpie_bit = true;
            if (mpp != 3) mprv = false;
            mpp = 0;
        }
        if (o.sret) {
            priv = spp ? 1 : 0; sie_bit = spie_bit; spie_bit = true; spp = false; mprv = false;
        }
        if (!o.wrote_minstret) ++minstret;
        pc = o.npc;
    }

    void take_trap(uint64_t cause, uint64_t tval) {
        bool irq = cause >> 63;
        unsigned code = unsigned(cause & 63);
        bool to_s = irq ? ((mideleg >> code) & 1) : (priv != 3 && ((medeleg >> code) & 1));
        uint64_t tvec;
        if (to_s) {
            sepc = pc; scause = cause; stval = tval;
            spp = priv == 1; spie_bit = sie_bit; sie_bit = false; priv = 1;
            tvec = stvec;
        } else {
            mepc = pc; mcause = cause; mtval = tval;
            mpp = priv; mpie_bit = mie_bit; mie_bit = false; priv = 3;
            tvec = mtvec;
        }
        uint64_t base = tvec & ~3ULL;
        pc = ((tvec & 1) && irq) ? base + 4 * code : base;
    }
};

}  // namespace iss
