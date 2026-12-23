// IEEE 754 single and double floating-point unit for RV64F and RV64D.
//
// Used at the ROB head, one instruction at a time. Every operation is
// combinational (result in the cycle the operands are presented) except
// FDIV and FSQRT, which take about 65 cycles in an iterative unit.
//
// Arithmetic is exact before a single rounding step (fp_round): additions
// align in a 257-bit window with a sticky bit for anything shifted further,
// products are kept whole (106 bits), FMA adds the exact product to the
// exact addend, division and square root produce 64+ quotient/root bits and
// a sticky remainder. Rounding implements RNE, RTZ, RDN, RUP and RMM, the
// five exception flags, subnormals, and detects tininess after rounding, as
// RISC-V specifies. NaN results are the canonical NaN; single-precision
// results are NaN-boxed and single operands that are not properly boxed are
// read as the canonical NaN.
//
// op_i is the instruction word (OP-FP or one of the four FMA opcodes);
// rm_i is the resolved rounding mode (0-4).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off WIDTHTRUNC */
module fpu (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush_i,

    input  logic        start_i,     // an FP instruction is at the ROB head and may execute
    input  logic [31:0] op_i,
    input  logic [2:0]  rm_i,
    input  logic [63:0] a_i,         // fs1
    input  logic [63:0] b_i,         // fs2
    input  logic [63:0] c_i,         // fs3 (FMA)
    input  logic [63:0] x_i,         // integer rs1 (FCVT.fmt.int, FMV.fmt.X)

    output logic        done_o,      // result valid this cycle
    output logic [63:0] result_o,
    output logic [4:0]  flags_o      // NV DZ OF UF NX
);

    localparam logic [63:0] BOX    = 64'hFFFF_FFFF_0000_0000;
    localparam logic [63:0] QNAN_S = 64'hFFFF_FFFF_7FC0_0000;
    localparam logic [63:0] QNAN_D = 64'h7FF8_0000_0000_0000;
    localparam logic [2:0]  RNE = 3'd0, RTZ = 3'd1, RDN = 3'd2, RUP = 3'd3, RMM = 3'd4;

    typedef struct packed {
        logic               s;
        logic signed [15:0] e;      // value = 1.m * 2^e (m[52] is the leading 1)
        logic [52:0]        m;
        logic               zero, inf, nan, snan;
    } unp_t;

    // ---------------- helpers ----------------
    function automatic logic [63:0] unbox(input logic [63:0] v);
        return (v[63:32] == 32'hFFFF_FFFF) ? v : QNAN_S;
    endfunction

    function automatic unp_t unpack(input logic d, input logic [63:0] raw);
        unp_t        u;
        logic [10:0] ex;
        logic [52:0] mm;
        int          sh;
        u = '0;
        if (d) begin
            u.s = raw[63]; ex = raw[62:52]; mm = {1'b0, raw[51:0]};
            if (ex == 11'h7FF) begin
                u.inf = (raw[51:0] == '0); u.nan = !u.inf; u.snan = u.nan && !raw[51];
            end else if (ex == '0) begin
                if (raw[51:0] == '0) u.zero = 1'b1;
                else begin
                    sh = 0;
                    for (int i = 52; i >= 0; i--) if (mm[i] == 1'b0 && sh == 52 - i) sh = sh + 1;
                    u.m = mm << sh;
                    u.e = 16'(-1022 - sh);
                end
            end else begin
                u.m = {1'b1, raw[51:0]};
                u.e = 16'($signed({5'd0, ex}) - 16'sd1023);
            end
        end else begin
            logic [63:0] v;
            v = unbox(raw);
            u.s = v[31]; ex = {3'd0, v[30:23]}; mm = {1'b0, v[22:0], 29'd0};
            if (v[30:23] == 8'hFF) begin
                u.inf = (v[22:0] == '0); u.nan = !u.inf; u.snan = u.nan && !v[22];
            end else if (v[30:23] == '0) begin
                if (v[22:0] == '0) u.zero = 1'b1;
                else begin
                    sh = 0;
                    for (int i = 52; i >= 0; i--) if (mm[i] == 1'b0 && sh == 52 - i) sh = sh + 1;
                    u.m = mm << sh;
                    u.e = 16'(-126 - sh);
                end
            end else begin
                u.m = {1'b1, v[22:0], 29'd0};
                u.e = 16'($signed({8'd0, v[30:23]}) - 16'sd127);
            end
        end
        return u;
    endfunction

    function automatic logic rnd_up(input logic [2:0] rm, input logic s, input logic lsb,
                                    input logic g, input logic rest);
        case (rm)
            RNE:     return g && (rest || lsb);
            RTZ:     return 1'b0;
            RDN:     return s && (g || rest);
            RUP:     return !s && (g || rest);
            default: return g;                                   // RMM
        endcase
    endfunction

    // Round (s, 1.m64[62:0] * 2^e, plus sticky) to single (d=0) or double.
    // m64[63] must be the leading 1. Returns {flags, result}.
    function automatic logic [68:0] fp_round(input logic d, input logic [2:0] rm, input logic s,
                                             input logic signed [15:0] e, input logic [63:0] m64,
                                             input logic st);
        int                 p, emin, emax, bias, dsh;
        logic [63:0]        mm, rmask;
        logic               sticky, g, rest, up, inx, tiny, of, carry_u;
        logic [53:0]        mant, mr;
        logic signed [15:0] ee;
        logic [63:0]        res;
        logic [10:0]        bexp;
        logic [4:0]         fl;
        p    = d ? 53 : 24;
        emin = d ? -1022 : -126;
        emax = d ? 1023 : 127;
        bias = d ? 1023 : 127;
        // tininess after rounding: would the value, rounded to p bits with an
        // unbounded exponent, still be below 2^emin?
        begin
            logic [53:0] mu;
            logic        gu, ru;
            mu      = 54'(m64 >> (64 - p));
            gu      = m64[63 - p];
            rmask   = (64'd1 << (63 - p)) - 64'd1;
            ru      = ((m64 & rmask) != '0) || st;
            carry_u = rnd_up(rm, s, mu[0], gu, ru) && (mu == ((54'd1 << p) - 54'd1));
            tiny    = (int'(e) < emin - 1) || (int'(e) == emin - 1 && !carry_u);
        end
        // denormalize below emin
        mm     = m64;
        sticky = st;
        ee     = e;
        if (int'(e) < emin) begin
            dsh = emin - int'(e);
            if (dsh >= 64) begin
                sticky = sticky || (m64 != '0);
                mm     = '0;
            end else begin
                sticky = sticky || ((m64 & ((64'd1 << dsh) - 64'd1)) != '0);
                mm     = m64 >> dsh;
            end
            ee = 16'(emin);
        end
        mant  = 54'(mm >> (64 - p));
        g     = mm[63 - p];
        rmask = (64'd1 << (63 - p)) - 64'd1;
        rest  = ((mm & rmask) != '0) || sticky;
        inx   = g || rest;
        up    = rnd_up(rm, s, mant[0], g, rest);
        mr    = mant + 54'(up);
        if (mr[p]) begin
            mr = mr >> 1;
            ee = ee + 16'sd1;
        end
        of = int'(ee) > emax;
        fl = {2'b00, of, tiny && inx, inx || of};
        if (of) begin
            logic to_inf;
            to_inf = (rm == RNE) || (rm == RMM) || (rm == RUP && !s) || (rm == RDN && s);
            if (d) res = to_inf ? {s, 11'h7FF, 52'd0} : {s, 11'h7FE, {52{1'b1}}};
            else   res = BOX | (to_inf ? {32'd0, s, 8'hFF, 23'd0} : {32'd0, s, 8'hFE, {23{1'b1}}});
        end else begin
            bexp = mr[p - 1] ? 11'(int'(ee) + bias) : 11'd0;
            if (d) res = {s, bexp, mr[51:0]};
            else   res = BOX | {32'd0, s, bexp[7:0], mr[22:0]};
        end
        return {fl, res};
    endfunction

    function automatic int clz64(input logic [63:0] v);
        int n;
        n = 0;
        for (int i = 63; i >= 0; i--) if (v[i] == 1'b0 && n == 63 - i) n = n + 1;
        return n;
    endfunction

    // Exact sum of two operands (value = M * 2^(E - 127), M[127] the leading
    // 1 or M = 0), normalized for fp_round. Returns {zero, s, e, m64, sticky}.
    function automatic logic [82:0] add_wide(input logic sa, input logic signed [15:0] ea, input logic [127:0] ma,
                                             input logic sb, input logic signed [15:0] eb, input logic [127:0] mb);
        logic               s, swp, jam;
        logic signed [15:0] e1, e2, er;
        logic [127:0]       m1, m2;
        logic [256:0]       A, B, S, T;
        int                 dd, lz;
        swp = (mb != '0) && (ma == '0 || eb > ea);
        if (swp) begin
            m1 = mb; e1 = eb; m2 = ma; e2 = ea;
        end else begin
            m1 = ma; e1 = ea; m2 = mb; e2 = eb;
        end
        A   = {1'b0, m1, 128'd0};
        dd  = (m2 == '0) ? 0 : int'(e1) - int'(e2);
        jam = 1'b0;
        if (dd >= 256) begin
            B   = '0;
            jam = (m2 != '0);
        end else begin
            logic [256:0] full;
            full = {1'b0, m2, 128'd0};
            B    = full >> dd;
            jam  = ((full & ((257'd1 << dd) - 257'd1)) != '0);
        end
        B[0] = B[0] | jam;
        if ((swp ? sb : sa) == (swp ? sa : sb)) begin
            S = A + B;
            s = swp ? sb : sa;
        end else if (A >= B) begin
            S = A - B;
            s = swp ? sb : sa;
        end else begin
            S = B - A;
            s = swp ? sa : sb;
        end
        if (S == '0) return {1'b1, 82'd0};
        lz = 0;
        for (int i = 256; i >= 0; i--) if (S[i] == 1'b0 && lz == 256 - i) lz = lz + 1;
        T  = S << lz;
        er = 16'(int'(e1) + 1 - lz);
        return {1'b0, s, er, T[256:193], (T[192:0] != '0)};
    endfunction

    // ---------------- decode ----------------
    wire [6:0] opc = op_i[6:0];
    wire [4:0] f5  = op_i[31:27];
    wire       dbl = op_i[25];               // fmt: 0 single, 1 double
    wire [2:0] f3  = op_i[14:12];
    wire [4:0] rs2 = op_i[24:20];
    wire       is_fma = opc inside {7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111};
    wire       is_iter = !is_fma && (f5 == 5'b00011 || f5 == 5'b01011);   // FDIV, FSQRT

    // ---------------- iterative divide / square root ----------------
    typedef enum logic [1:0] { I_IDLE, I_RUN, I_DONE } istate_e;
    istate_e      ist;
    logic [6:0]   icnt;
    logic         i_sqrt, i_d, i_s;
    logic signed [15:0] i_e;
    logic [2:0]   i_rm;
    logic [54:0]  dv_r, dv_b;        // division remainder, divisor
    logic [64:0]  dv_q;
    logic [127:0] sq_rad;            // square root radicand
    logic [66:0]  sq_rem;
    logic [63:0]  sq_root;
    logic [63:0]  i_result;
    logic [4:0]   i_flags;

    // ---------------- combinational operations ----------------
    logic [63:0] c_result;
    logic [4:0]  c_flags;
    logic        c_special;          // div/sqrt with a special-case answer (no iteration)

    always_comb begin
        unp_t        ua, ub, uc;
        logic [68:0] r;
        logic [63:0] qn;
        c_result  = '0;
        c_flags   = '0;
        c_special = 1'b0;
        ua = unpack(dbl, a_i);
        ub = unpack(dbl, b_i);
        uc = unpack(dbl, c_i);
        qn = dbl ? QNAN_D : QNAN_S;

        if (is_fma) begin
            logic np, nc, ps;
            np = (opc == 7'b1001011) || (opc == 7'b1001111);   // FNMSUB, FNMADD: negate product
            nc = (opc == 7'b1000111) || (opc == 7'b1001111);   // FMSUB, FNMADD: negate addend
            ps = ua.s ^ ub.s ^ np;
            if (ua.nan || ub.nan || uc.nan) begin
                c_result = qn;
                c_flags  = {(ua.snan || ub.snan || uc.snan || ((ua.inf && ub.zero) || (ua.zero && ub.inf))), 4'd0};
            end else if ((ua.inf && ub.zero) || (ua.zero && ub.inf)) begin
                c_result = qn;
                c_flags  = 5'b10000;
            end else if ((ua.inf || ub.inf) && uc.inf && (ps != (uc.s ^ nc))) begin
                c_result = qn;                                   // inf - inf
                c_flags  = 5'b10000;
            end else if (ua.inf || ub.inf) begin
                c_result = dbl ? {ps, 11'h7FF, 52'd0} : BOX | {32'd0, ps, 8'hFF, 23'd0};
            end else if (uc.inf) begin
                c_result = dbl ? {uc.s ^ nc, 11'h7FF, 52'd0} : BOX | {32'd0, uc.s ^ nc, 8'hFF, 23'd0};
            end else if ((ua.zero || ub.zero) && uc.zero) begin
                logic zs;
                zs = (ps == (uc.s ^ nc)) ? ps : (rm_i == RDN);
                c_result = dbl ? {zs, 63'd0} : BOX | {32'd0, zs, 31'd0};
            end else begin
                logic [105:0]       pr;
                logic [127:0]       pm, cm;
                logic signed [15:0] pe;
                logic [82:0]        w;
                pr = 106'(ua.m) * 106'(ub.m);
                if (ua.zero || ub.zero) begin
                    pm = '0; pe = '0;
                end else if (pr[105]) begin
                    pm = {pr, 22'd0}; pe = ua.e + ub.e + 16'sd1;
                end else begin
                    pm = {pr[104:0], 23'd0}; pe = ua.e + ub.e;
                end
                cm = uc.zero ? '0 : {uc.m, 75'd0};
                w  = add_wide(ps, pe, pm, uc.s ^ nc, uc.e, cm);
                if (w[82]) begin
                    logic zs;
                    zs = (rm_i == RDN);
                    c_result = dbl ? {zs, 63'd0} : BOX | {32'd0, zs, 31'd0};
                end else begin
                    r = fp_round(dbl, rm_i, w[81], w[80:65], w[64:1], w[0]);
                    c_result = r[63:0];
                    c_flags  = r[68:64];
                end
            end
        end else begin
            case (f5)
                5'b00000, 5'b00001: begin                        // FADD, FSUB
                    logic bs;
                    bs = ub.s ^ (f5 == 5'b00001);
                    if (ua.nan || ub.nan) begin
                        c_result = qn; c_flags = {ua.snan || ub.snan, 4'd0};
                    end else if (ua.inf && ub.inf && ua.s != bs) begin
                        c_result = qn; c_flags = 5'b10000;
                    end else if (ua.inf || ub.inf) begin
                        logic is_;
                        is_ = ua.inf ? ua.s : bs;
                        c_result = dbl ? {is_, 11'h7FF, 52'd0} : BOX | {32'd0, is_, 8'hFF, 23'd0};
                    end else if (ua.zero && ub.zero) begin
                        logic zs;
                        zs = (ua.s == bs) ? ua.s : (rm_i == RDN);
                        c_result = dbl ? {zs, 63'd0} : BOX | {32'd0, zs, 31'd0};
                    end else begin
                        logic [82:0] w;
                        w = add_wide(ua.s, ua.e, ua.zero ? 128'd0 : {ua.m, 75'd0},
                                     bs,   ub.e, ub.zero ? 128'd0 : {ub.m, 75'd0});
                        if (w[82]) begin
                            logic zs;
                            zs = (rm_i == RDN);
                            c_result = dbl ? {zs, 63'd0} : BOX | {32'd0, zs, 31'd0};
                        end else begin
                            r = fp_round(dbl, rm_i, w[81], w[80:65], w[64:1], w[0]);
                            c_result = r[63:0]; c_flags = r[68:64];
                        end
                    end
                end
                5'b00010: begin                                  // FMUL
                    logic ps;
                    ps = ua.s ^ ub.s;
                    if (ua.nan || ub.nan) begin
                        c_result = qn; c_flags = {ua.snan || ub.snan, 4'd0};
                    end else if ((ua.inf && ub.zero) || (ua.zero && ub.inf)) begin
                        c_result = qn; c_flags = 5'b10000;
                    end else if (ua.inf || ub.inf) begin
                        c_result = dbl ? {ps, 11'h7FF, 52'd0} : BOX | {32'd0, ps, 8'hFF, 23'd0};
                    end else if (ua.zero || ub.zero) begin
                        c_result = dbl ? {ps, 63'd0} : BOX | {32'd0, ps, 31'd0};
                    end else begin
                        logic [105:0]       pr;
                        logic [63:0]        m64;
                        logic               st;
                        logic signed [15:0] pe;
                        pr = 106'(ua.m) * 106'(ub.m);
                        if (pr[105]) begin
                            m64 = pr[105:42]; st = (pr[41:0] != '0); pe = ua.e + ub.e + 16'sd1;
                        end else begin
                            m64 = pr[104:41]; st = (pr[40:0] != '0); pe = ua.e + ub.e;
                        end
                        r = fp_round(dbl, rm_i, ps, pe, m64, st);
                        c_result = r[63:0]; c_flags = r[68:64];
                    end
                end
                5'b00011: begin                                  // FDIV: special cases here
                    logic qs;
                    qs = ua.s ^ ub.s;
                    c_special = 1'b1;
                    if (ua.nan || ub.nan) begin
                        c_result = qn; c_flags = {ua.snan || ub.snan, 4'd0};
                    end else if ((ua.inf && ub.inf) || (ua.zero && ub.zero)) begin
                        c_result = qn; c_flags = 5'b10000;
                    end else if (ua.inf || ub.zero) begin
                        c_result = dbl ? {qs, 11'h7FF, 52'd0} : BOX | {32'd0, qs, 8'hFF, 23'd0};
                        c_flags  = (ub.zero && !ua.inf) ? 5'b01000 : 5'b00000;
                    end else if (ua.zero || ub.inf) begin
                        c_result = dbl ? {qs, 63'd0} : BOX | {32'd0, qs, 31'd0};
                    end else c_special = 1'b0;
                end
                5'b01011: begin                                  // FSQRT: special cases here
                    c_special = 1'b1;
                    if (ua.nan) begin
                        c_result = qn; c_flags = {ua.snan, 4'd0};
                    end else if (ua.zero) begin
                        c_result = dbl ? {ua.s, 63'd0} : BOX | {32'd0, ua.s, 31'd0};
                    end else if (ua.s) begin
                        c_result = qn; c_flags = 5'b10000;
                    end else if (ua.inf) begin
                        c_result = dbl ? {1'b0, 11'h7FF, 52'd0} : BOX | {32'd0, 1'b0, 8'hFF, 23'd0};
                    end else c_special = 1'b0;
                end
                5'b00100: begin                                  // FSGNJ, FSGNJN, FSGNJX
                    logic [63:0] x, y;
                    logic        sb;
                    x = dbl ? a_i : unbox(a_i);
                    y = dbl ? b_i : unbox(b_i);
                    if (dbl) begin
                        sb = (f3 == 3'd0) ? y[63] : (f3 == 3'd1) ? !y[63] : (x[63] ^ y[63]);
                        c_result = {sb, x[62:0]};
                    end else begin
                        sb = (f3 == 3'd0) ? y[31] : (f3 == 3'd1) ? !y[31] : (x[31] ^ y[31]);
                        c_result = BOX | {32'd0, sb, x[30:0]};
                    end
                end
                5'b00101: begin                                  // FMIN, FMAX
                    logic lt, mx, eqz;
                    logic [63:0] x, y;
                    mx = (f3 == 3'd1);
                    x  = dbl ? a_i : unbox(a_i);
                    y  = dbl ? b_i : unbox(b_i);
                    c_flags = {ua.snan || ub.snan, 4'd0};
                    // a < b as reals, with -0 < +0
                    eqz = ua.zero && ub.zero;
                    if (eqz) lt = ua.s && !ub.s;
                    else if (ua.s != ub.s) lt = ua.s;
                    else lt = ua.s ? (dbl ? x[62:0] > y[62:0] : x[30:0] > y[30:0])
                                   : (dbl ? x[62:0] < y[62:0] : x[30:0] < y[30:0]);
                    if (ua.nan && ub.nan) c_result = qn;
                    else if (ua.nan)      c_result = dbl ? y : BOX | y;
                    else if (ub.nan)      c_result = dbl ? x : BOX | x;
                    else                  c_result = ((lt != mx) ? x : y) | (dbl ? 64'd0 : BOX);
                end
                5'b01000: begin                                  // FCVT.S.D, FCVT.D.S
                    unp_t u;
                    u = unpack(!dbl, a_i);       // source is the other format
                    if (u.nan) begin
                        c_result = qn; c_flags = {u.snan, 4'd0};
                    end else if (u.inf) begin
                        c_result = dbl ? {u.s, 11'h7FF, 52'd0} : BOX | {32'd0, u.s, 8'hFF, 23'd0};
                    end else if (u.zero) begin
                        c_result = dbl ? {u.s, 63'd0} : BOX | {32'd0, u.s, 31'd0};
                    end else begin
                        r = fp_round(dbl, rm_i, u.s, u.e, {u.m, 11'd0}, 1'b0);
                        c_result = r[63:0]; c_flags = r[68:64];
                    end
                end
                5'b10100: begin                                  // FLE, FLT, FEQ
                    logic eq, lt;
                    logic [63:0] x, y;
                    x  = dbl ? a_i : unbox(a_i);
                    y  = dbl ? b_i : unbox(b_i);
                    eq = (ua.zero && ub.zero) || (dbl ? x == y : x[31:0] == y[31:0]);
                    if (ua.zero && ub.zero) lt = 1'b0;
                    else if (ua.s != ub.s) lt = ua.s;
                    else lt = ua.s ? (dbl ? x[62:0] > y[62:0] : x[30:0] > y[30:0])
                                   : (dbl ? x[62:0] < y[62:0] : x[30:0] < y[30:0]);
                    if (ua.nan || ub.nan) begin
                        c_result = '0;
                        c_flags  = {(f3 == 3'd2) ? (ua.snan || ub.snan) : 1'b1, 4'd0};
                    end else
                        c_result = {63'd0, (f3 == 3'd2) ? eq : (f3 == 3'd1) ? lt : (lt || eq)};
                end
                5'b11000: begin                                  // FCVT.W/WU/L/LU.fmt
                    logic [127:0] X;
                    logic [64:0]  I;
                    logic         g, st, up, nv, wide, uns, inx;
                    logic [63:0]  mx, res;
                    int           sh;
                    wide = rs2[1];
                    uns  = rs2[0];
                    nv   = 1'b0;
                    I    = '0; g = 1'b0; st = 1'b0;
                    if (!ua.nan && !ua.inf && !ua.zero && int'(ua.e) < 64) begin
                        sh = int'(ua.e) + 12;
                        if (sh < 0) begin
                            st = 1'b1;
                        end else begin
                            X  = {75'd0, ua.m} << sh;
                            I  = {1'b0, X[127:64]};
                            g  = X[63];
                            st = (X[62:0] != '0);
                        end
                    end
                    up  = !ua.nan && !ua.inf && rnd_up(rm_i, ua.s, I[0], g, st);
                    I   = I + 65'(up);
                    inx = g || st;
                    if (ua.nan) nv = 1'b1;
                    else if (ua.inf || (!ua.zero && int'(ua.e) >= 64)) nv = 1'b1;
                    else if (uns) nv = (ua.s && I != '0) || (!ua.s && (wide ? I[64] : I > 65'h0_FFFF_FFFF));
                    else nv = ua.s ? (wide ? I > 65'h0_8000_0000_0000_0000 : I > 65'h0_8000_0000)
                                   : (wide ? I > 65'h0_7FFF_FFFF_FFFF_FFFF : I > 65'h0_7FFF_FFFF);
                    if (nv) begin
                        logic pos;
                        pos = ua.nan || !ua.s;
                        if (uns) res = pos ? (wide ? 64'hFFFF_FFFF_FFFF_FFFF : 64'hFFFF_FFFF_FFFF_FFFF) : 64'd0;
                        else     res = pos ? (wide ? 64'h7FFF_FFFF_FFFF_FFFF : 64'h0000_0000_7FFF_FFFF)
                                           : (wide ? 64'h8000_0000_0000_0000 : 64'hFFFF_FFFF_8000_0000);
                        c_flags = 5'b10000;
                    end else begin
                        res = ua.s ? -I[63:0] : I[63:0];
                        if (!wide) res = {{32{res[31]}}, res[31:0]};
                        c_flags = {4'd0, inx};
                    end
                    c_result = res;
                end
                5'b11010: begin                                  // FCVT.fmt.W/WU/L/LU
                    logic [63:0] v, mag;
                    logic        neg;
                    int          lz;
                    case (rs2[1:0])
                        2'd0:    v = {{32{x_i[31]}}, x_i[31:0]};
                        2'd1:    v = {32'd0, x_i[31:0]};
                        default: v = x_i;
                    endcase
                    neg = !rs2[0] && v[63];
                    mag = neg ? -v : v;
                    if (mag == '0) c_result = dbl ? 64'd0 : BOX;
                    else begin
                        lz = clz64(mag);
                        r  = fp_round(dbl, rm_i, neg, 16'(63 - lz), mag << lz, 1'b0);
                        c_result = r[63:0]; c_flags = r[68:64];
                    end
                end
                5'b11100: begin                                  // FMV.X.W/D, FCLASS
                    if (f3 == 3'd0) c_result = dbl ? a_i : {{32{a_i[31]}}, a_i[31:0]};
                    else begin
                        logic [9:0] cl;
                        logic       sub;
                        sub = dbl ? (a_i[62:52] == '0 && a_i[51:0] != '0)
                                  : (unbox(a_i) >> 23 & 64'hFF) == 0 && (unbox(a_i) & 64'h7FFFFF) != 0;
                        cl = '0;
                        if (ua.inf)       cl[ua.s ? 0 : 7] = 1'b1;
                        else if (ua.nan)  cl[ua.snan ? 8 : 9] = 1'b1;
                        else if (ua.zero) cl[ua.s ? 3 : 4] = 1'b1;
                        else if (sub)     cl[ua.s ? 2 : 5] = 1'b1;
                        else              cl[ua.s ? 1 : 6] = 1'b1;
                        c_result = {54'd0, cl};
                    end
                end
                5'b11110: c_result = dbl ? x_i : BOX | {32'd0, x_i[31:0]};   // FMV.W.X, FMV.D.X
                default: ;
            endcase
        end
    end

    // ---------------- iterative unit ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ist      <= I_IDLE;
            icnt     <= '0;
            i_sqrt   <= 1'b0;
            i_d      <= 1'b0;
            i_s      <= 1'b0;
            i_e      <= '0;
            i_rm     <= '0;
            dv_r     <= '0;
            dv_b     <= '0;
            dv_q     <= '0;
            sq_rad   <= '0;
            sq_rem   <= '0;
            sq_root  <= '0;
        end else if (flush_i || !start_i) begin
            ist <= I_IDLE;
        end else begin
            case (ist)
                I_IDLE: if (is_iter && !c_special) begin
                    unp_t ua, ub;
                    ua     = unpack(dbl, a_i);
                    ub     = unpack(dbl, b_i);
                    i_sqrt <= (f5 == 5'b01011);
                    i_d    <= dbl;
                    i_rm   <= rm_i;
                    if (f5 == 5'b01011) begin
                        logic [53:0] mo;
                        logic signed [15:0] ev;
                        ev      = ua.e[0] ? ua.e - 16'sd1 : ua.e;
                        mo      = ua.e[0] ? {ua.m, 1'b0} : {1'b0, ua.m};
                        sq_rad  <= {mo, 74'd0};
                        sq_rem  <= '0;
                        sq_root <= '0;
                        i_s     <= 1'b0;
                        i_e     <= ev >>> 1;
                        icnt    <= 7'd64;
                    end else begin
                        logic [54:0] r0;
                        logic        q64;
                        q64  = ({2'b00, ua.m} >= {2'b00, ub.m});
                        r0   = q64 ? {2'b00, ua.m} - {2'b00, ub.m} : {2'b00, ua.m};
                        dv_r <= r0;
                        dv_b <= {2'b00, ub.m};
                        dv_q <= {q64, 64'd0};
                        i_s  <= ua.s ^ ub.s;
                        i_e  <= ua.e - ub.e;
                        icnt <= 7'd64;
                    end
                    ist <= I_RUN;
                end
                I_RUN: begin
                    if (i_sqrt) begin
                        logic [66:0] rem, trial;
                        rem   = {sq_rem[64:0], sq_rad[127:126]};
                        trial = {1'b0, sq_root, 2'b01};
                        if (rem >= trial) begin
                            sq_rem  <= rem - trial;
                            sq_root <= {sq_root[62:0], 1'b1};
                        end else begin
                            sq_rem  <= rem;
                            sq_root <= {sq_root[62:0], 1'b0};
                        end
                        sq_rad <= sq_rad << 2;
                    end else begin
                        logic [54:0] rr;
                        rr = dv_r << 1;
                        if (rr >= dv_b) begin
                            dv_r <= rr - dv_b;
                            dv_q[icnt - 7'd1] <= 1'b1;
                        end else begin
                            dv_r <= rr;
                        end
                    end
                    icnt <= icnt - 7'd1;
                    if (icnt == 7'd1) ist <= I_DONE;
                end
                default: ist <= I_IDLE;   // I_DONE: the head retires the result this cycle
            endcase
        end
    end

    // final rounding of the iterative result
    always_comb begin
        logic [68:0] r;
        if (i_sqrt) begin
            r = fp_round(i_d, i_rm, 1'b0, i_e, sq_root, sq_rem != '0);
        end else if (dv_q[64]) begin
            r = fp_round(i_d, i_rm, i_s, i_e, dv_q[64:1], dv_q[0] || dv_r != '0);
        end else begin
            r = fp_round(i_d, i_rm, i_s, i_e - 16'sd1, dv_q[63:0], dv_r != '0);
        end
        i_result = r[63:0];
        i_flags  = r[68:64];
    end

    assign done_o   = start_i && (!is_iter || c_special || ist == I_DONE);
    assign result_o = (is_iter && !c_special) ? i_result : c_result;
    assign flags_o  = (is_iter && !c_special) ? i_flags : c_flags;

endmodule : fpu
/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on WIDTHEXPAND */
/* verilator lint_on UNUSEDSIGNAL */
