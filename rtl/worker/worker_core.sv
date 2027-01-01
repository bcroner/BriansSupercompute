// SPDX-License-Identifier: CERN-OHL-S-2.0
// BriansSupercompute worker core (README section 3).
//
// RV64IMAC + Zicsr + Zifencei + Zicbom, M and U modes, 4 PMP entries, no MMU,
// no F/D. Single-issue, in order, 5 stages:
//
//   F  fetch: a 2-word buffer assembles 16- and 32-bit instructions (a 32-bit
//      instruction may straddle two words); each 16-bit parcel is PMP-checked
//   D  decode (and C expansion), register read, load-use hazard check
//   E  ALU, branch resolution (static not-taken), address generation,
//      iterative multiply/divide
//   M  memory access, CSRs, exceptions and interrupts: the commit point
//   W  register write-back and the retire trace
//
// Traps, MRET, CSR instructions and FENCE.I commit in M, flush the younger
// stages and refetch. Interrupts are taken at an instruction boundary in M,
// never while a data access is outstanding. WFI waits in M until an enabled
// interrupt is pending (mip & mie), then retires.
//
// Buses (both may answer in the same cycle as the request):
//   ibus: 32-bit aligned word reads. The address may change any cycle; ready
//         answers the address presented in that cycle.
//   dbus: one doubleword-aligned access at a time, held until ready. Stores
//         carry a byte mask; atomics (amo, with funct5) and cache-block
//         operations (cbo, 128-byte line) are performed by the memory side.
//         For SC, rdata returns 0 (success) or 1 in the addressed word lane.
//         CBO.INVAL from U mode with menvcfg.CBIE = 01 is sent as a flush.
module worker_core #(
    parameter logic [63:0] HARTID   = 64'd0
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic [63:0] reset_pc_i,      // where the worker starts after reset
    // instruction bus
    output logic        ibus_req_o,
    output logic [63:0] ibus_addr_o,
    input  logic        ibus_ready_i,
    input  logic [31:0] ibus_rdata_i,
    input  logic        ibus_err_i,
    // data bus
    output logic        dbus_req_o,
    output logic        dbus_we_o,
    output logic [63:0] dbus_addr_o,
    output logic [63:0] dbus_wdata_o,
    output logic [7:0]  dbus_wmask_o,
    output logic        dbus_amo_o,
    output logic [4:0]  dbus_amo_f5_o,
    output logic        dbus_cbo_o,
    output logic [1:0]  dbus_cbo_op_o,   // 0 inval, 1 clean, 2 flush
    input  logic        dbus_ready_i,
    input  logic [63:0] dbus_rdata_i,
    input  logic        dbus_err_i,
    // interrupts and time
    input  logic        msip_i,
    input  logic        mtip_i,
    input  logic        meip_i,
    input  logic [63:0] mtime_i,
    output logic        sleep_o,         // waiting in WFI
    // retire trace (one record per retired instruction or taken trap)
    output logic        rvfi_valid_o,
    output logic [63:0] rvfi_pc_o,
    output logic [31:0] rvfi_insn_o,
    output logic        rvfi_trap_o,
    output logic        rvfi_irq_o,
    output logic [63:0] rvfi_cause_o,
    output logic [63:0] rvfi_tval_o,
    output logic [4:0]  rvfi_rd_o,
    output logic [63:0] rvfi_rd_wdata_o,
    output logic [63:0] rvfi_mem_addr_o,   // byte address of a store, AMO or successful SC
    output logic [7:0]  rvfi_mem_wmask_o,  // bytes written (0: none; SC that failed: 0)
    output logic [63:0] rvfi_mem_wdata_o,  // store data, at the addressed bytes (AMO: the operand)
    output logic        rvfi_mem_amo_o     // an AMO (its new value is computed by the memory side)
);

    // =====================================================================
    // Instruction classes and decode
    // =====================================================================
    typedef enum logic [4:0] {
        K_ALU, K_BR, K_JAL, K_JALR, K_LOAD, K_STORE, K_AMO, K_CSR, K_MD,
        K_FENCE, K_FENCEI, K_CBO, K_ECALL, K_EBREAK, K_MRET, K_WFI, K_ILL
    } kind_e;
    typedef enum logic [3:0] {
        A_ADD, A_SUB, A_SLL, A_SLT, A_SLTU, A_XOR, A_SRL, A_SRA, A_OR, A_AND, A_B
    } alu_e;

    typedef struct packed {
        kind_e      kind;
        alu_e       alu;
        logic       w;          // 32-bit operation
        logic       a_pc;       // ALU a = pc (else rs1)
        logic       b_imm;      // ALU b = imm (else rs2)
        logic       wb;         // writes rd
        logic [4:0] rd, rs1, rs2;
        logic       use1, use2;
        logic [63:0] imm;
        logic [2:0] f3;
        logic [4:0] f5;
    } ctrl_t;

    function automatic logic [63:0] sext(input logic [63:0] v, input int bits);
        return 64'($signed(v << (64 - bits)) >>> (64 - bits));
    endfunction

    // RV64C (no F/D) to its 32-bit form; 0 if reserved or illegal
    function automatic logic [31:0] c_expand(input logic [15:0] c);
        logic [4:0] rd, rs2, rdp, rs1p;
        logic [11:0] imm6, u;
        logic [31:0] r;
        logic [5:0] sh;
        logic [2:0] k;
        rd = c[11:7]; rs2 = c[6:2]; rdp = {2'b01, c[4:2]}; rs1p = {2'b01, c[9:7]};
        imm6 = {{6{c[12]}}, c[12], c[6:2]};
        r = 32'd0;
        case (c[1:0])
            2'b00: case (c[15:13])
                3'd0: begin
                    u = {2'd0, c[10:7], c[12:11], c[5], c[6], 2'b00};
                    r = (u != 0) ? {u, 5'd2, 3'd0, rdp, 7'h13} : 32'd0;              // C.ADDI4SPN
                end
                3'd2: r = {5'd0, c[5], c[12:10], c[6], 2'b00, rs1p, 3'd2, rdp, 7'h03};  // C.LW
                3'd3: r = {4'd0, c[6:5], c[12:10], 3'b000, rs1p, 3'd3, rdp, 7'h03};     // C.LD
                3'd6: r = {5'd0, c[5], c[12], rdp, rs1p, 3'd2, c[11:10], c[6], 2'b00, 7'h23};  // C.SW
                3'd7: r = {4'd0, c[6:5], c[12], rdp, rs1p, 3'd3, c[11:10], 3'b000, 7'h23};     // C.SD
                default: r = 32'd0;
            endcase
            2'b01: case (c[15:13])
                3'd0: r = {imm6, rd, 3'd0, rd, 7'h13};                                    // C.ADDI
                3'd1: r = (rd != 0) ? {imm6, rd, 3'd0, rd, 7'h1B} : 32'd0;               // C.ADDIW
                3'd2: r = {imm6, 5'd0, 3'd0, rd, 7'h13};                                  // C.LI
                3'd3: begin
                    if (rd == 5'd2) begin                                                 // C.ADDI16SP
                        u = {{2{c[12]}}, c[12], c[4:3], c[5], c[2], c[6], 4'b0000};
                        r = (u != 0) ? {u, 5'd2, 3'd0, 5'd2, 7'h13} : 32'd0;
                    end else begin                                                        // C.LUI
                        r = (imm6 != 0) ? {{14{c[12]}}, c[12], c[6:2], rd, 7'h37} : 32'd0;
                    end
                end
                3'd4: begin
                    sh = {c[12], c[6:2]};
                    case (c[11:10])
                        2'd0: r = {6'd0, sh, rs1p, 3'd5, rs1p, 7'h13};                    // C.SRLI
                        2'd1: r = {6'b010000, sh, rs1p, 3'd5, rs1p, 7'h13};               // C.SRAI
                        2'd2: r = {imm6, rs1p, 3'd7, rs1p, 7'h13};                        // C.ANDI
                        default: begin
                            k = {c[12], c[6:5]};
                            case (k)
                                3'd0: r = {7'h20, rdp, rs1p, 3'd0, rs1p, 7'h33};          // C.SUB
                                3'd1: r = {7'h00, rdp, rs1p, 3'd4, rs1p, 7'h33};          // C.XOR
                                3'd2: r = {7'h00, rdp, rs1p, 3'd6, rs1p, 7'h33};          // C.OR
                                3'd3: r = {7'h00, rdp, rs1p, 3'd7, rs1p, 7'h33};          // C.AND
                                3'd4: r = {7'h20, rdp, rs1p, 3'd0, rs1p, 7'h3B};          // C.SUBW
                                3'd5: r = {7'h00, rdp, rs1p, 3'd0, rs1p, 7'h3B};          // C.ADDW
                                default: r = 32'd0;
                            endcase
                        end
                    endcase
                end
                3'd5: r = {c[12], c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], c[12], {8{c[12]}}, 5'd0, 7'h6F};  // C.J
                default: r = {{4{c[12]}}, c[6:5], c[2], 5'd0, rs1p, 2'b00, c[13], c[11:10], c[4:3], c[12], 7'h63};  // C.BEQZ/BNEZ
            endcase
            2'b10: case (c[15:13])
                3'd0: r = {6'd0, c[12], c[6:2], rd, 3'd1, rd, 7'h13};                     // C.SLLI
                3'd2: r = (rd != 0) ? {4'd0, c[3:2], c[12], c[6:4], 2'b00, 5'd2, 3'd2, rd, 7'h03} : 32'd0;  // C.LWSP
                3'd3: r = (rd != 0) ? {3'd0, c[4:2], c[12], c[6:5], 3'b000, 5'd2, 3'd3, rd, 7'h03} : 32'd0;  // C.LDSP
                3'd4: begin
                    if (!c[12]) begin
                        if (rs2 == 0) r = (rd != 0) ? {12'd0, rd, 3'd0, 5'd0, 7'h67} : 32'd0;   // C.JR
                        else          r = {7'd0, rs2, 5'd0, 3'd0, rd, 7'h33};                 // C.MV
                    end else begin
                        if (rd == 0 && rs2 == 0) r = 32'h0010_0073;                          // C.EBREAK
                        else if (rs2 == 0)       r = {12'd0, rd, 3'd0, 5'd1, 7'h67};          // C.JALR
                        else                     r = {7'd0, rs2, rd, 3'd0, rd, 7'h33};        // C.ADD
                    end
                end
                3'd6: r = {4'd0, c[8:7], c[12], rs2, 5'd2, 3'd2, c[11:9], 2'b00, 7'h23};  // C.SWSP
                3'd7: r = {3'd0, c[9:7], c[12], rs2, 5'd2, 3'd3, c[11:10], 3'b000, 7'h23};  // C.SDSP
                default: r = 32'd0;
            endcase
            default: r = 32'd0;
        endcase
        return r;
    endfunction

    function automatic ctrl_t decode(input logic [31:0] i);
        ctrl_t d;
        logic [6:0] op, f7;
        logic [2:0] f3;
        op = i[6:0]; f3 = i[14:12]; f7 = i[31:25];
        d = '0;
        d.kind = K_ILL;
        d.alu  = A_ADD;
        d.rd = i[11:7]; d.rs1 = i[19:15]; d.rs2 = i[24:20];
        d.f3 = f3; d.f5 = i[31:27];
        case (op)
            7'h37: begin d.kind = K_ALU; d.alu = A_B; d.b_imm = 1; d.wb = 1; d.imm = sext({32'd0, i[31:12], 12'd0}, 32); end
            7'h17: begin d.kind = K_ALU; d.a_pc = 1; d.b_imm = 1; d.wb = 1; d.imm = sext({32'd0, i[31:12], 12'd0}, 32); end
            7'h6F: begin d.kind = K_JAL; d.wb = 1; d.imm = sext({43'd0, i[31], i[19:12], i[20], i[30:21], 1'b0}, 21); end
            7'h67: if (f3 == 0) begin d.kind = K_JALR; d.wb = 1; d.use1 = 1; d.imm = sext({52'd0, i[31:20]}, 12); end
            7'h63: if (f3 != 3'd2 && f3 != 3'd3) begin
                       d.kind = K_BR; d.use1 = 1; d.use2 = 1;
                       d.imm = sext({51'd0, i[31], i[7], i[30:25], i[11:8], 1'b0}, 13);
                   end
            7'h03: if (f3 != 3'd7) begin d.kind = K_LOAD; d.wb = 1; d.use1 = 1; d.imm = sext({52'd0, i[31:20]}, 12); end
            7'h23: if (!f3[2]) begin d.kind = K_STORE; d.use1 = 1; d.use2 = 1; d.imm = sext({52'd0, i[31:25], i[11:7]}, 12); end
            7'h13, 7'h1B: begin
                logic w, ok;
                w = op == 7'h1B;
                ok = 1'b1;
                d.w = w; d.b_imm = 1; d.wb = 1; d.use1 = 1;
                d.imm = sext({52'd0, i[31:20]}, 12);
                case (f3)
                    3'd0: d.alu = A_ADD;
                    3'd1: begin d.alu = A_SLL; ok = w ? (i[31:25] == 0) : (i[31:26] == 0); end
                    3'd5: begin
                        if (w ? (i[31:25] == 0) : (i[31:26] == 0)) d.alu = A_SRL;
                        else if (w ? (i[31:25] == 7'h20) : (i[31:26] == 6'h10)) d.alu = A_SRA;
                        else ok = 1'b0;
                    end
                    3'd2: begin d.alu = A_SLT;  ok = !w; end
                    3'd3: begin d.alu = A_SLTU; ok = !w; end
                    3'd4: begin d.alu = A_XOR;  ok = !w; end
                    3'd6: begin d.alu = A_OR;   ok = !w; end
                    default: begin d.alu = A_AND; ok = !w; end
                endcase
                if (ok) d.kind = K_ALU;
            end
            7'h33, 7'h3B: begin
                logic w32;
                w32 = op == 7'h3B;
                d.w = w32; d.wb = 1; d.use1 = 1; d.use2 = 1;
                if (f7 == 7'h01) begin
                    if (!(w32 && (f3 == 3'd1 || f3 == 3'd2 || f3 == 3'd3))) d.kind = K_MD;
                end else if (f7 == 7'h00 || (f7 == 7'h20 && (f3 == 3'd0 || f3 == 3'd5))) begin
                    if (!w32 || f3 == 3'd0 || f3 == 3'd1 || f3 == 3'd5) begin
                        d.kind = K_ALU;
                        case (f3)
                            3'd0: d.alu = f7[5] ? A_SUB : A_ADD;
                            3'd1: d.alu = A_SLL;
                            3'd2: d.alu = A_SLT;
                            3'd3: d.alu = A_SLTU;
                            3'd4: d.alu = A_XOR;
                            3'd5: d.alu = f7[5] ? A_SRA : A_SRL;
                            3'd6: d.alu = A_OR;
                            default: d.alu = A_AND;
                        endcase
                    end
                end
            end
            7'h2F: begin
                logic [4:0] f5;
                f5 = i[31:27];
                if ((f3 == 3'd2 || f3 == 3'd3) &&
                    (f5 == 5'd0 || f5 == 5'd1 || f5 == 5'd2 || f5 == 5'd3 || f5 == 5'd4 || f5 == 5'd8 ||
                     f5 == 5'd12 || f5 == 5'd16 || f5 == 5'd20 || f5 == 5'd24 || f5 == 5'd28) &&
                    !(f5 == 5'd2 && i[24:20] != 0)) begin
                    d.kind = K_AMO; d.wb = 1; d.use1 = 1; d.use2 = f5 != 5'd2;
                end
            end
            7'h0F: begin
                if (f3 == 3'd0) d.kind = K_FENCE;
                else if (f3 == 3'd1) d.kind = K_FENCEI;
                else if (f3 == 3'd2 && i[11:7] == 0 && i[31:20] <= 12'd2) begin d.kind = K_CBO; d.use1 = 1; end
            end
            7'h73: begin
                if (f3 == 3'd0) begin
                    case (i)
                        32'h0000_0073: d.kind = K_ECALL;
                        32'h0010_0073: d.kind = K_EBREAK;
                        32'h3020_0073: d.kind = K_MRET;
                        32'h1050_0073: d.kind = K_WFI;
                        default:       d.kind = K_ILL;
                    endcase
                end else if (f3 != 3'd4) begin
                    d.kind = K_CSR; d.wb = 1; d.use1 = !f3[2];
                    d.imm = {59'd0, i[19:15]};
                end
            end
            default: d.kind = K_ILL;
        endcase
        if (d.kind == K_ILL) begin d.wb = 0; d.use1 = 0; d.use2 = 0; end
        return d;
    endfunction

    // =====================================================================
    // Architectural state
    // =====================================================================
    logic [63:0] rf [0:31];                    // x0 is never written
    logic        priv_m;                       // 1: M mode, 0: U mode
    logic        st_mie, st_mpie, st_mpp_m, st_mprv, st_tw;
    logic [63:0] mtvec, mepc, mcause, mtval, mscratch, mcycle, minstret;
    logic [11:0] mie_r;                        // bits 3, 7, 11
    logic [2:0]  mcounteren;
    logic [6:0]  menvcfg;                      // bits 6 (CBCFE), 5:4 (CBIE)
    logic [7:0]  pmpcfg [4];
    logic [53:0] pmpaddr [4];

    logic [31:0]     pmp_cfg_flat;
    logic [4*54-1:0] pmp_addr_flat;
    always_comb begin
        for (int i = 0; i < 4; i++) begin
            pmp_cfg_flat[i*8 +: 8]    = pmpcfg[i];
            pmp_addr_flat[i*54 +: 54] = pmpaddr[i];
        end
    end
    logic [63:0] mip_v;
    assign mip_v = {52'd0, meip_i, 3'd0, mtip_i, 3'd0, msip_i, 3'd0};
    logic [63:0] mstatus_v;
    assign mstatus_v = {30'd0, 2'd2, 10'd0, st_tw, 3'd0, st_mprv, 4'd0, st_mpp_m, st_mpp_m, 3'd0, st_mpie, 3'd0, st_mie, 3'd0};
    logic data_m;                              // effective data privilege is M
    assign data_m = priv_m && !(st_mprv && !st_mpp_m);

    // =====================================================================
    // Pipeline registers
    // =====================================================================
    // F -> D
    logic        fd_valid, fd_fault, fd_c;
    logic [63:0] fd_pc, fd_tval;
    logic [31:0] fd_raw;
    // D -> E
    logic        de_valid, de_c;
    logic [63:0] de_pc, de_a, de_b;
    logic [31:0] de_raw;
    ctrl_t       de;
    logic        de_exc;
    logic [3:0]  de_cause;
    logic [63:0] de_tval;
    // E -> M
    /* verilator lint_off UNUSEDSIGNAL */   // M uses only some fields of the decoded control
    logic        em_valid, em_c;
    logic [63:0] em_pc, em_res, em_addr, em_sdata;
    logic [31:0] em_raw;
    ctrl_t       em;
    /* verilator lint_on UNUSEDSIGNAL */
    logic        em_exc;
    logic [3:0]  em_cause;
    logic [63:0] em_tval;
    // M -> W
    logic        mw_valid, mw_trap, mw_irq, mw_wb;
    logic [63:0] mw_pc, mw_cause, mw_tval, mw_data, mw_maddr, mw_mwdata;
    logic [7:0]  mw_mwmask;
    logic        mw_amo;
    logic [31:0] mw_insn;
    logic [4:0]  mw_rd;

    // control
    logic stall_m, stall_e, stall_d, flush_m, redirect_e;
    logic [63:0] m_target, e_target;
    logic fencei_commit;

    // =====================================================================
    // F: fetch
    // =====================================================================
    logic [63:0] pc_f;
    logic        halt_f;                       // after issuing a fetch fault, until redirect
    logic        b_v [2];
    logic [61:0] b_a [2];
    logic [31:0] b_d [2];

    logic [61:0] wa_lo, wa_hi;
    logic        lo_buf, hi_buf, lo_bus, hi_bus;
    logic [31:0] w_lo;
    /* verilator lint_off UNUSEDSIGNAL */   // only the low parcel of the high word is used
    logic [31:0] w_hi;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [15:0] p_lo, p_hi;
    logic        is32, need_hi, pmp_lo_ok, pmp_hi_ok, req_lo, req_hi;
    logic        f_valid, f_fault;
    logic [63:0] f_tval;

    worker_pmp u_pmp_f0 (.cfg_i(pmp_cfg_flat), .addr_i(pmp_addr_flat), .pa_i(pc_f), .len_i(8'd2),
                         .m_i(priv_m), .acc_i(2'd0), .ok_o(pmp_lo_ok));
    worker_pmp u_pmp_f1 (.cfg_i(pmp_cfg_flat), .addr_i(pmp_addr_flat), .pa_i(pc_f + 64'd2), .len_i(8'd2),
                         .m_i(priv_m), .acc_i(2'd0), .ok_o(pmp_hi_ok));

    // the fetch request depends only on state, never on ibus_ready_i (no combinational loop)
    logic [31:0] wb_lo, wb_hi;
    logic        buf_is32;
    always_comb begin
        wa_lo = pc_f[63:2];
        wa_hi = pc_f[63:2] + 62'd1;
        lo_buf = 1'b0; hi_buf = 1'b0; wb_lo = '0; wb_hi = '0;
        for (int i = 0; i < 2; i++) begin
            if (b_v[i] && b_a[i] == wa_lo) begin lo_buf = 1'b1; wb_lo = b_d[i]; end
            if (b_v[i] && b_a[i] == wa_hi) begin hi_buf = 1'b1; wb_hi = b_d[i]; end
        end
        // requests: the low word first, then (for a straddling instruction) the high word
        need_hi = pc_f[1];
        buf_is32 = (pc_f[1] ? wb_lo[17:16] : wb_lo[1:0]) == 2'b11;
        req_lo = !halt_f && pmp_lo_ok && !lo_buf;
        req_hi = !halt_f && pmp_lo_ok && lo_buf && buf_is32 && need_hi && pmp_hi_ok && !hi_buf;
        ibus_req_o  = req_lo || req_hi;
        ibus_addr_o = {req_lo ? wa_lo : wa_hi, 2'b00};
    end

    always_comb begin
        lo_bus = req_lo && ibus_ready_i && !ibus_err_i;
        hi_bus = req_hi && ibus_ready_i && !ibus_err_i;
        w_lo = lo_bus ? ibus_rdata_i : wb_lo;
        w_hi = hi_bus ? ibus_rdata_i : wb_hi;
        p_lo = pc_f[1] ? w_lo[31:16] : w_lo[15:0];
        is32 = p_lo[1:0] == 2'b11;
        p_hi = need_hi ? w_hi[15:0] : w_lo[31:16];
        // the instruction (or fault) offered to D this cycle
        f_valid = 1'b0; f_fault = 1'b0; f_tval = pc_f;
        if (!halt_f) begin
            if (!pmp_lo_ok || (req_lo && ibus_ready_i && ibus_err_i)) begin
                f_valid = 1'b1; f_fault = 1'b1; f_tval = pc_f;
            end else if (lo_buf || lo_bus) begin
                if (!is32) f_valid = 1'b1;
                else if (!pmp_hi_ok || (req_hi && ibus_ready_i && ibus_err_i)) begin
                    f_valid = 1'b1; f_fault = 1'b1; f_tval = pc_f + 64'd2;
                end else if (!need_hi || hi_buf || hi_bus) f_valid = 1'b1;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc_f <= reset_pc_i; halt_f <= 1'b0;
            for (int i = 0; i < 2; i++) begin b_v[i] <= 1'b0; b_a[i] <= '0; b_d[i] <= '0; end
        end else begin
            // fill the word buffer
            if (ibus_req_o && ibus_ready_i && !ibus_err_i) begin
                logic victim;
                if (req_lo) victim = b_v[0] && b_a[0] == wa_hi;   // keep a buffered high word
                else        victim = b_v[0] && b_a[0] == wa_lo;   // keep the low word
                b_v[victim] <= 1'b1;
                b_a[victim] <= ibus_addr_o[63:2];
                b_d[victim] <= ibus_rdata_i;
            end
            if (fencei_commit) begin b_v[0] <= 1'b0; b_v[1] <= 1'b0; end
            // program counter
            if (flush_m) begin
                pc_f <= m_target; halt_f <= 1'b0;
            end else if (redirect_e) begin
                pc_f <= e_target; halt_f <= 1'b0;
            end else if (!stall_d && f_valid) begin
                if (f_fault) halt_f <= 1'b1;
                else pc_f <= pc_f + (is32 ? 64'd4 : 64'd2);
            end
        end
    end

    // F -> D register
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fd_valid <= 1'b0; fd_fault <= 1'b0; fd_c <= 1'b0; fd_pc <= '0; fd_tval <= '0; fd_raw <= '0;
        end else if (flush_m || redirect_e) begin
            fd_valid <= 1'b0;
        end else if (!stall_d) begin
            fd_valid <= f_valid;
            fd_fault <= f_fault;
            fd_pc    <= pc_f;
            fd_tval  <= f_tval;
            fd_c     <= !is32;
            fd_raw   <= f_fault ? 32'd0 : is32 ? {p_hi, p_lo} : {16'd0, p_lo};   // no instruction on a fetch fault
        end
    end

    // =====================================================================
    // D: decode, register read, hazards
    // =====================================================================
    logic [31:0] d_inst;
    ctrl_t       d_ctrl;
    logic        d_ill;
    logic [63:0] d_a, d_b;
    logic        hazard_d;
    always_comb begin
        d_inst = fd_c ? c_expand(fd_raw[15:0]) : fd_raw;
        d_ctrl = decode(d_inst);
        d_ill  = !fd_fault && (d_ctrl.kind == K_ILL || (fd_c && d_inst == 32'd0));
        if (fd_fault || d_ill) begin d_ctrl.wb = 1'b0; d_ctrl.use1 = 1'b0; d_ctrl.use2 = 1'b0; end
        // register read, with the write-back stage bypassed
        d_a = (d_ctrl.rs1 == 0) ? 64'd0 : (mw_valid && mw_wb && mw_rd == d_ctrl.rs1) ? mw_data : rf[d_ctrl.rs1];
        d_b = (d_ctrl.rs2 == 0) ? 64'd0 : (mw_valid && mw_wb && mw_rd == d_ctrl.rs2) ? mw_data : rf[d_ctrl.rs2];
        // load-use (and CSR, atomic) hazard: the result is ready only after M
        hazard_d = fd_valid && de_valid && de.wb && de.rd != 0 &&
                   (de.kind == K_LOAD || de.kind == K_AMO || de.kind == K_CSR) &&
                   ((d_ctrl.use1 && d_ctrl.rs1 == de.rd) || (d_ctrl.use2 && d_ctrl.rs2 == de.rd));
    end

    // =====================================================================
    // E: execute
    // =====================================================================
    logic [63:0] e_a, e_b, alu_a, alu_b, alu_r, e_link;
    logic        e_taken;
    logic        md_start, md_busy, md_done, md_have;
    logic [63:0] md_out, md_res;

    always_comb begin
        // forwarding: M (results computed in E) and W
        e_a = de_a; e_b = de_b;
        if (de.use1 && de.rs1 != 0) begin
            if (em_valid && em.wb && em.rd == de.rs1 && !em_exc &&
                em.kind != K_LOAD && em.kind != K_AMO && em.kind != K_CSR) e_a = em_res;
            else if (mw_valid && mw_wb && mw_rd == de.rs1) e_a = mw_data;
        end
        if (de.use2 && de.rs2 != 0) begin
            if (em_valid && em.wb && em.rd == de.rs2 && !em_exc &&
                em.kind != K_LOAD && em.kind != K_AMO && em.kind != K_CSR) e_b = em_res;
            else if (mw_valid && mw_wb && mw_rd == de.rs2) e_b = mw_data;
        end
        alu_a = de.a_pc ? de_pc : e_a;
        alu_b = de.b_imm ? de.imm : e_b;
        case (de.alu)
            A_ADD:  alu_r = alu_a + alu_b;
            A_SUB:  alu_r = alu_a - alu_b;
            A_SLL:  alu_r = de.w ? {32'd0, alu_a[31:0] << alu_b[4:0]} : alu_a << alu_b[5:0];
            A_SLT:  alu_r = {63'd0, $signed(alu_a) < $signed(alu_b)};
            A_SLTU: alu_r = {63'd0, alu_a < alu_b};
            A_XOR:  alu_r = alu_a ^ alu_b;
            A_SRL:  alu_r = de.w ? {32'd0, alu_a[31:0] >> alu_b[4:0]} : alu_a >> alu_b[5:0];
            A_SRA:  alu_r = de.w ? {32'd0, 32'($signed(alu_a[31:0]) >>> alu_b[4:0])} : 64'($signed(alu_a) >>> alu_b[5:0]);
            A_OR:   alu_r = alu_a | alu_b;
            A_AND:  alu_r = alu_a & alu_b;
            default: alu_r = alu_b;
        endcase
        if (de.w) alu_r = {{32{alu_r[31]}}, alu_r[31:0]};
        case (de.f3)
            3'd0: e_taken = e_a == e_b;
            3'd1: e_taken = e_a != e_b;
            3'd4: e_taken = $signed(e_a) < $signed(e_b);
            3'd5: e_taken = $signed(e_a) >= $signed(e_b);
            3'd6: e_taken = e_a < e_b;
            default: e_taken = e_a >= e_b;
        endcase
        e_link = de_pc + (de_c ? 64'd2 : 64'd4);
        e_target = (de.kind == K_JALR) ? ((e_a + de.imm) & ~64'd1) : (de_pc + de.imm);
    end

    assign md_start = de_valid && !de_exc && de.kind == K_MD && !md_busy && !md_have && !flush_m;
    worker_muldiv u_md (
        .clk(clk), .rst_n(rst_n), .start_i(md_start), .kill_i(flush_m),
        .f3_i(de.f3), .w_i(de.w), .a_i(e_a), .b_i(e_b),
        .busy_o(md_busy), .done_o(md_done), .result_o(md_out)
    );

    assign stall_e = stall_m || (de_valid && !de_exc && de.kind == K_MD && !md_have);
    assign redirect_e = de_valid && !de_exc && !stall_e && !flush_m &&
                        (de.kind == K_JAL || de.kind == K_JALR || (de.kind == K_BR && e_taken));
    assign stall_d = stall_e || hazard_d;

    // D -> E register
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            de_valid <= 1'b0; de_c <= 1'b0; de_pc <= '0; de_a <= '0; de_b <= '0; de_raw <= '0; de <= '0;
            de_exc <= 1'b0; de_cause <= '0; de_tval <= '0;
        end else if (flush_m || redirect_e) begin
            de_valid <= 1'b0;
        end else if (stall_e) begin
            de_a <= e_a; de_b <= e_b;            // keep forwarded operands while held
        end else if (hazard_d || !fd_valid) begin
            de_valid <= 1'b0;
        end else begin
            de_valid <= 1'b1;
            de_c     <= fd_c;
            de_pc    <= fd_pc;
            de_raw   <= fd_raw;
            de       <= d_ctrl;
            de_a     <= d_a;
            de_b     <= d_b;
            de_exc   <= fd_fault || d_ill;
            de_cause <= fd_fault ? 4'd1 : 4'd2;
            de_tval  <= fd_fault ? fd_tval : {32'd0, fd_raw};
        end
    end

    // multiply/divide result held until E advances
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin md_have <= 1'b0; md_res <= '0; end
        else if (flush_m) md_have <= 1'b0;
        else if (md_done) begin md_have <= 1'b1; md_res <= md_out; end
        else if (!stall_e && de_valid && de.kind == K_MD) md_have <= 1'b0;
    end

    // E -> M register
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            em_valid <= 1'b0; em_c <= 1'b0; em_pc <= '0; em_res <= '0; em_addr <= '0; em_sdata <= '0;
            em_raw <= '0; em <= '0; em_exc <= 1'b0; em_cause <= '0; em_tval <= '0;
        end else if (flush_m) begin
            em_valid <= 1'b0;
        end else if (stall_m) begin
            // hold
        end else if (stall_e) begin
            em_valid <= 1'b0;
        end else begin
            em_valid <= de_valid;
            em_c     <= de_c;
            em_pc    <= de_pc;
            em_raw   <= de_raw;
            em       <= de;
            em_exc   <= de_exc;
            em_cause <= de_cause;
            em_tval  <= de_tval;
            em_res   <= (de.kind == K_JAL || de.kind == K_JALR) ? e_link : (de.kind == K_MD) ? md_res :
                        (de.kind == K_CSR) ? (de.f3[2] ? de.imm : e_a) : alu_r;
            em_addr  <= (de.kind == K_AMO || de.kind == K_CBO) ? e_a : e_a + de.imm;
            em_sdata <= e_b;
        end
    end

    // =====================================================================
    // M: memory, CSRs, traps (commit)
    // =====================================================================
    logic [3:0]  m_n;                          // access size in bytes (log2 in m_sz)
    logic [1:0]  m_sz;
    logic        m_mem, m_load_like, m_misal, m_pmp_r, m_pmp_w, m_pmp_ok, m_busy;
    logic [63:0] m_pa;
    logic [7:0]  m_len;
    logic        irq_take;
    logic [3:0]  irq_cause;
    logic        m_exc;
    logic [63:0] m_cause, m_tval;
    logic        csr_ok, csr_do_write, csr_nondet_unused;
    logic [63:0] csr_old, csr_new;
    logic [63:0] ld_data;

    worker_pmp u_pmp_r (.cfg_i(pmp_cfg_flat), .addr_i(pmp_addr_flat), .pa_i(m_pa), .len_i(m_len),
                        .m_i(data_m), .acc_i(2'd1), .ok_o(m_pmp_r));
    worker_pmp u_pmp_w (.cfg_i(pmp_cfg_flat), .addr_i(pmp_addr_flat), .pa_i(m_pa), .len_i(m_len),
                        .m_i(data_m), .acc_i(2'd2), .ok_o(m_pmp_w));

    // CSR read and legality (as in the reference model)
    always_comb begin
        logic [11:0] a;
        logic [1:0]  need;
        logic        cnt_ok;
        a = em_raw[31:20];
        need = a[9:8];
        csr_ok = 1'b0; csr_old = '0; csr_nondet_unused = 1'b0;
        cnt_ok = priv_m || (a[4:0] < 5'd3 && mcounteren[a[1:0]]);
        if (!(need == 2'd1 || need == 2'd2 || (!priv_m && need == 2'd3))) begin
            casez (a)
                12'hC00: begin csr_ok = cnt_ok; csr_old = mcycle; end
                12'hC01: begin csr_ok = cnt_ok; csr_old = mtime_i; end
                12'hC02: begin csr_ok = cnt_ok; csr_old = minstret; end
                12'h300: begin csr_ok = 1; csr_old = mstatus_v; end
                12'h301: begin csr_ok = 1; csr_old = {2'd2, 36'd0, 26'h0_0101_105}; end   // RV64 A C I M U
                12'h304: begin csr_ok = 1; csr_old = {52'd0, mie_r}; end
                12'h305: begin csr_ok = 1; csr_old = mtvec; end
                12'h306: begin csr_ok = 1; csr_old = {61'd0, mcounteren}; end
                12'h30A: begin csr_ok = 1; csr_old = {57'd0, menvcfg}; end
                12'h340: begin csr_ok = 1; csr_old = mscratch; end
                12'h341: begin csr_ok = 1; csr_old = mepc; end
                12'h342: begin csr_ok = 1; csr_old = mcause; end
                12'h343: begin csr_ok = 1; csr_old = mtval; end
                12'h344: begin csr_ok = 1; csr_old = mip_v; end
                12'h3A0: begin csr_ok = 1; csr_old = {32'd0, pmp_cfg_flat}; end
                12'hB00: begin csr_ok = 1; csr_old = mcycle; end
                12'hB02: begin csr_ok = 1; csr_old = minstret; end
                12'hF11, 12'hF12, 12'hF13, 12'hF15: begin csr_ok = 1; csr_old = '0; end
                12'hF14: begin csr_ok = 1; csr_old = HARTID; end
                default: begin
                    if (a >= 12'h3A1 && a <= 12'h3AF) csr_ok = !a[0];                       // pmpcfg2..14: zero
                    else if (a >= 12'h3B0 && a <= 12'h3EF) begin
                        csr_ok = 1; csr_old = (a < 12'h3B4) ? {10'd0, pmpaddr[a[1:0]]} : '0;
                    end
                    else if ((a >= 12'hB03 && a <= 12'hB1F) || (a >= 12'h323 && a <= 12'h33F)) csr_ok = 1;
                    else if (a >= 12'hC03 && a <= 12'hC1F) csr_ok = priv_m;                // hpmcounters: zero
                end
            endcase
        end
        csr_do_write = em.f3[1:0] == 2'd1 || em.rs1 != 0;
        case (em.f3[1:0])
            2'd1:    csr_new = em_res;
            2'd2:    csr_new = csr_old | em_res;
            default: csr_new = csr_old & ~em_res;
        endcase
        if (csr_do_write && a[11:10] == 2'b11) csr_ok = 1'b0;
    end

    // memory access shape (kept apart from the PMP results it feeds)
    always_comb begin
        m_mem = em.kind == K_LOAD || em.kind == K_STORE || em.kind == K_AMO || em.kind == K_CBO;
        m_load_like = em.kind == K_LOAD || (em.kind == K_AMO && em.f5 == 5'd2);
        m_sz  = em.f3[1:0];
        m_n   = 4'd1 << m_sz;
        m_pa  = (em.kind == K_CBO) ? {em_addr[63:7], 7'd0} : em_addr;
        m_len = (em.kind == K_CBO) ? 8'd128 : {4'd0, m_n};
        m_misal = em.kind != K_CBO && ((em_addr & {60'd0, m_n - 4'd1}) != 64'd0);
    end

    always_comb begin
        logic legal;
        legal = 1'b0;
        if (em.kind == K_LOAD || (em.kind == K_AMO && em.f5 == 5'd2)) m_pmp_ok = m_pmp_r;
        else if (em.kind == K_STORE)                                   m_pmp_ok = m_pmp_w;
        else if (em.kind == K_AMO)                                     m_pmp_ok = m_pmp_r && m_pmp_w;
        else                                                           m_pmp_ok = m_pmp_r || m_pmp_w;   // CBO

        // interrupts: at an instruction boundary, not during a data access
        irq_cause = 4'd0;
        irq_take  = 1'b0;
        if (em_valid && !m_busy && (priv_m ? st_mie : 1'b1)) begin
            if      (meip_i && mie_r[11]) begin irq_take = 1; irq_cause = 4'd11; end
            else if (msip_i && mie_r[3])  begin irq_take = 1; irq_cause = 4'd3;  end
            else if (mtip_i && mie_r[7])  begin irq_take = 1; irq_cause = 4'd7;  end
        end

        // exceptions in priority order
        m_exc = 1'b0; m_cause = '0; m_tval = '0;
        if (irq_take) begin
            m_exc = 1; m_cause = {1'b1, 59'd0, irq_cause};
        end else if (em_exc) begin
            m_exc = 1; m_cause = {60'd0, em_cause}; m_tval = em_tval;
        end else begin
            case (em.kind)
                K_ECALL:  begin m_exc = 1; m_cause = priv_m ? 64'd11 : 64'd8; end
                K_EBREAK: begin m_exc = 1; m_cause = 64'd3; m_tval = em_pc; end
                K_MRET:   if (!priv_m) begin m_exc = 1; m_cause = 64'd2; m_tval = {32'd0, em_raw}; end
                K_WFI:    if (!priv_m && st_tw) begin m_exc = 1; m_cause = 64'd2; m_tval = {32'd0, em_raw}; end
                K_CSR:    if (!csr_ok) begin m_exc = 1; m_cause = 64'd2; m_tval = {32'd0, em_raw}; end
                K_CBO: begin
                    legal = priv_m || (em_raw[31:20] == 12'd0 ? menvcfg[5:4] != 2'd0 : menvcfg[6]);
                    if (!legal)          begin m_exc = 1; m_cause = 64'd2; m_tval = {32'd0, em_raw}; end
                    else if (!m_pmp_ok)  begin m_exc = 1; m_cause = 64'd7; m_tval = em_addr; end
                end
                K_LOAD, K_STORE, K_AMO: begin
                    if (m_misal)        begin m_exc = 1; m_cause = m_load_like ? 64'd4 : 64'd6; m_tval = em_addr; end
                    else if (!m_pmp_ok) begin m_exc = 1; m_cause = m_load_like ? 64'd5 : 64'd7; m_tval = em_addr; end
                end
                default: ;
            endcase
        end
    end

    // data bus
    always_comb begin
        dbus_req_o    = em_valid && m_mem && !m_exc;
        dbus_we_o     = em.kind == K_STORE;
        dbus_addr_o   = {m_pa[63:3], 3'd0};
        dbus_wdata_o  = em_sdata << {em_addr[2:0], 3'd0};
        dbus_wmask_o  = 8'((16'(1) << m_n) - 16'd1) << em_addr[2:0];
        dbus_amo_o    = em.kind == K_AMO;
        dbus_amo_f5_o = em.f5;
        dbus_cbo_o    = em.kind == K_CBO;
        // CBO.INVAL in U mode with menvcfg.CBIE = 01 is performed as a flush
        dbus_cbo_op_o = (em_raw[21:20] == 2'd0 && !priv_m && menvcfg[5:4] == 2'b01) ? 2'd2 : em_raw[21:20];
        // load data: the addressed bytes, sign- or zero-extended
        begin
            logic [63:0] sh;
            sh = dbus_rdata_i >> {em_addr[2:0], 3'd0};
            case (em.kind == K_AMO ? {1'b0, em.f3[1:0]} : em.f3)
                3'd0: ld_data = {{56{sh[7]}},  sh[7:0]};
                3'd1: ld_data = {{48{sh[15]}}, sh[15:0]};
                3'd2: ld_data = {{32{sh[31]}}, sh[31:0]};
                3'd4: ld_data = {56'd0, sh[7:0]};
                3'd5: ld_data = {48'd0, sh[15:0]};
                3'd6: ld_data = {32'd0, sh[31:0]};
                default: ld_data = sh;
            endcase
        end
    end

    // a data access waiting for its answer, or WFI waiting for an interrupt
    logic wfi_wait, bus_err_now;
    assign bus_err_now = dbus_req_o && dbus_ready_i && dbus_err_i;
    assign wfi_wait = em_valid && !m_exc && em.kind == K_WFI && ((mip_v & {52'd0, mie_r}) == 64'd0);
    assign stall_m  = (dbus_req_o && !dbus_ready_i) || wfi_wait;
    assign sleep_o  = wfi_wait;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) m_busy <= 1'b0;
        else        m_busy <= dbus_req_o && !dbus_ready_i;
    end

    // commit
    logic        commit, trap_now;
    logic [63:0] trap_cause, trap_tval;
    always_comb begin
        commit     = em_valid && !stall_m;
        trap_now   = commit && (m_exc || bus_err_now);
        trap_cause = m_exc ? m_cause : (m_load_like ? 64'd5 : 64'd7);
        trap_tval  = m_exc ? m_tval : em_addr;
        flush_m    = commit && (trap_now || em.kind == K_MRET || em.kind == K_CSR || em.kind == K_FENCEI);
        fencei_commit = commit && !trap_now && em.kind == K_FENCEI;
        if (trap_now)
            m_target = (trap_cause[63] && mtvec[0]) ? ({mtvec[63:2], 2'b00} + {trap_cause[61:0], 2'b00})
                                                     : {mtvec[63:2], 2'b00};
        else if (em.kind == K_MRET)
            m_target = mepc;
        else
            m_target = em_pc + (em_c ? 64'd2 : 64'd4);
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            priv_m <= 1'b1; st_mie <= 1'b0; st_mpie <= 1'b0; st_mpp_m <= 1'b0; st_mprv <= 1'b0; st_tw <= 1'b0;
            mtvec <= '0; mepc <= '0; mcause <= '0; mtval <= '0; mscratch <= '0; mcycle <= '0; minstret <= '0;
            mie_r <= '0; mcounteren <= '0; menvcfg <= '0;
            for (int i = 0; i < 4; i++) begin pmpcfg[i] <= '0; pmpaddr[i] <= '0; end
        end else begin
            mcycle <= mcycle + 64'd1;
            if (trap_now) begin
                // an interrupt that ends a WFI is taken after it: mepc is the next instruction
                mepc     <= (trap_cause[63] && em.kind == K_WFI) ? em_pc + 64'd4 : em_pc;
                mcause   <= trap_cause;
                mtval    <= trap_cause[63] ? 64'd0 : trap_tval;
                st_mpie  <= st_mie;
                st_mie   <= 1'b0;
                st_mpp_m <= priv_m;
                priv_m   <= 1'b1;
            end else if (commit) begin
                logic wrote_instret;
                wrote_instret = 1'b0;
                if (em.kind == K_MRET) begin
                    st_mie   <= st_mpie;
                    st_mpie  <= 1'b1;
                    st_mpp_m <= 1'b0;
                    if (!st_mpp_m) st_mprv <= 1'b0;
                    priv_m   <= st_mpp_m;
                end
                if (em.kind == K_CSR && csr_do_write) begin
                    logic [11:0] a;
                    a = em_raw[31:20];
                    case (a)
                        12'h300: begin
                            st_mie <= csr_new[3]; st_mpie <= csr_new[7]; st_mprv <= csr_new[17]; st_tw <= csr_new[21];
                            if (csr_new[12:11] == 2'b11) st_mpp_m <= 1'b1;
                            else if (csr_new[12:11] == 2'b00) st_mpp_m <= 1'b0;
                        end
                        12'h304: mie_r <= csr_new[11:0] & 12'h888;
                        12'h305: mtvec <= csr_new & ~64'd2;
                        12'h306: mcounteren <= csr_new[2:0];
                        12'h30A: menvcfg <= {csr_new[6], (csr_new[5:4] == 2'd2) ? 2'd0 : csr_new[5:4], 4'd0};
                        12'h340: mscratch <= csr_new;
                        12'h341: mepc <= csr_new & ~64'd1;
                        12'h342: mcause <= csr_new & 64'h8000_0000_0000_000F;
                        12'h343: mtval <= csr_new;
                        12'h3A0: for (int i = 0; i < 4; i++) begin
                            if (!pmpcfg[i][7]) begin
                                logic [7:0] c;
                                c = csr_new[i*8 +: 8] & 8'h9F;
                                if (c[1:0] == 2'b10) c[1] = 1'b0;
                                pmpcfg[i] <= c;
                            end
                        end
                        12'h3B0, 12'h3B1, 12'h3B2, 12'h3B3: begin
                            logic locked, next_tor_locked;
                            locked = pmpcfg[a[1:0]][7];
                            next_tor_locked = (a[1:0] != 2'd3) && pmpcfg[a[1:0] + 2'd1][7] &&
                                              pmpcfg[a[1:0] + 2'd1][4:3] == 2'd1;
                            if (!locked && !next_tor_locked) pmpaddr[a[1:0]] <= csr_new[53:0];
                        end
                        12'hB00: mcycle <= csr_new;
                        12'hB02: begin minstret <= csr_new; wrote_instret = 1'b1; end
                        default: ;
                    endcase
                end
                if (!wrote_instret) minstret <= minstret + 64'd1;
            end
        end
    end

    // M -> W register (the retire record)
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mw_valid <= 1'b0; mw_trap <= 1'b0; mw_irq <= 1'b0; mw_wb <= 1'b0; mw_pc <= '0; mw_cause <= '0;
            mw_tval <= '0; mw_data <= '0; mw_insn <= '0; mw_rd <= '0;
            mw_maddr <= '0; mw_mwmask <= '0; mw_mwdata <= '0; mw_amo <= 1'b0;
        end else begin
            mw_maddr  <= em_addr;
            mw_mwdata <= dbus_wdata_o;
            mw_amo    <= em.kind == K_AMO && em.f5 != 5'd2 && em.f5 != 5'd3;
            // bytes written: stores, AMOs, and SCs that succeeded (the memory side returned 0)
            mw_mwmask <= (commit && !trap_now && (em.kind == K_STORE ||
                          (em.kind == K_AMO && em.f5 != 5'd2 && (em.f5 != 5'd3 || ld_data == 64'd0))))
                         ? dbus_wmask_o : 8'd0;
            mw_valid <= commit;
            mw_pc    <= em_pc;
            mw_insn  <= em_raw;
            mw_trap  <= trap_now;
            mw_irq   <= trap_now && trap_cause[63];
            mw_cause <= trap_cause;
            mw_tval  <= trap_cause[63] ? 64'd0 : trap_tval;
            mw_rd    <= em.rd;
            mw_wb    <= commit && !trap_now && em.wb && em.rd != 0;
            mw_data  <= (em.kind == K_LOAD || em.kind == K_AMO) ? ld_data : (em.kind == K_CSR) ? csr_old : em_res;
        end
    end

    // =====================================================================
    // W: register write-back and the retire trace
    // =====================================================================
    always_ff @(posedge clk) begin
        if (mw_valid && mw_wb) rf[mw_rd] <= mw_data;
    end

    assign rvfi_valid_o    = mw_valid;
    assign rvfi_pc_o       = mw_pc;
    assign rvfi_insn_o     = mw_insn;
    assign rvfi_trap_o     = mw_trap;
    assign rvfi_irq_o      = mw_irq;
    assign rvfi_cause_o    = mw_cause;
    assign rvfi_tval_o     = mw_tval;
    assign rvfi_rd_o       = mw_wb ? mw_rd : 5'd0;
    assign rvfi_rd_wdata_o = mw_wb ? mw_data : 64'd0;
    assign rvfi_mem_addr_o  = mw_maddr;
    assign rvfi_mem_wmask_o = mw_mwmask;
    assign rvfi_mem_wdata_o = mw_mwdata;
    assign rvfi_mem_amo_o   = mw_amo;

endmodule
