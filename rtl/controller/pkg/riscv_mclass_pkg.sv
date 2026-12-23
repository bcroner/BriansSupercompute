// BriansRISCV M-Class core: shared parameters and types.
//
// The core is a superscalar out-of-order RV64IMAFDC + Zicsr + Zifencei
// core: register renaming onto a physical register file, a reorder buffer with
// precise traps, an issue queue with busy-table wakeup, NUM_ALU single-cycle
// integer/branch/address pipes and one multiply/divide unit. Loads, stores and
// CSR accesses are performed in order at retirement.
//
// Every size below can be overridden at build time for testing, e.g.
//   +define+BRV_WIDTH=2 +define+BRV_ROB=16  (Verilator command line)
package riscv_mclass_pkg;

    localparam int unsigned XLEN = 64;

`ifdef BRV_WIDTH
    localparam int unsigned DECODE_WIDTH = `BRV_WIDTH;
`else
    localparam int unsigned DECODE_WIDTH = 10;   // fetch / decode / rename / retire width
`endif
`ifdef BRV_ROB
    localparam int unsigned ROB_ENTRIES = `BRV_ROB;
`else
    localparam int unsigned ROB_ENTRIES = 640;   // reorder buffer entries
`endif
`ifdef BRV_PREGS
    localparam int unsigned PHYS_INT_REGS = `BRV_PREGS;
`else
    localparam int unsigned PHYS_INT_REGS = 384; // physical integer registers
`endif
`ifdef BRV_IQ
    localparam int unsigned IQ_ENTRIES = `BRV_IQ;
`else
    localparam int unsigned IQ_ENTRIES = 64;     // unified issue queue entries
`endif
`ifdef BRV_ALU
    localparam int unsigned NUM_ALU = `BRV_ALU;
`else
    localparam int unsigned NUM_ALU = 6;         // single-cycle ALU / branch / AGU pipes
`endif

    localparam int unsigned PHYS_REG_BITS = $clog2(PHYS_INT_REGS);
    localparam int unsigned ROB_IDX_BITS  = $clog2(ROB_ENTRIES);
    localparam int unsigned GHIST_LEN     = 160;  // global branch history (TAGE)
`ifdef BRV_RESET_PC
    localparam logic [XLEN-1:0] RESET_PC  = `BRV_RESET_PC;   // e.g. a boot ROM (BriansChip)
`else
    localparam logic [XLEN-1:0] RESET_PC  = 64'h0000_0000_8000_0000;
`endif

    // Uop classes. Classes from C_LOAD upward retire alone at the ROB head.
    typedef enum logic [4:0] {
        C_ALU     = 5'd0,
        C_BRANCH  = 5'd1,
        C_JAL     = 5'd2,
        C_JALR    = 5'd3,
        C_MUL     = 5'd4,
        C_DIV     = 5'd5,
        C_LOAD    = 5'd6,
        C_STORE   = 5'd7,
        C_CSR     = 5'd8,
        C_ECALL   = 5'd9,
        C_EBREAK  = 5'd10,
        C_MRET    = 5'd11,
        C_FENCE   = 5'd12,
        C_FENCEI  = 5'd13,
        C_WFI     = 5'd14,
        C_ILLEGAL = 5'd15,
        C_AMO     = 5'd16,  // LR, SC and AMOs (A extension), performed by the cluster bus
        C_SRET    = 5'd17,
        C_SFENCE  = 5'd18,  // SFENCE.VMA
        C_IWALK   = 5'd19,  // fetch could not translate pc: walk at the ROB head, then refetch
        C_FP      = 5'd20   // F/D arithmetic, conversions, moves (executed at the ROB head)
    } uop_class_e;

    // AMO funct5 codes (inst[31:27])
    localparam logic [4:0] AMO_LR = 5'b00010, AMO_SC = 5'b00011;

    typedef enum logic [3:0] {
        A_ADD  = 4'd0,
        A_SUB  = 4'd1,
        A_SLL  = 4'd2,
        A_SLT  = 4'd3,
        A_SLTU = 4'd4,
        A_XOR  = 4'd5,
        A_SRL  = 4'd6,
        A_SRA  = 4'd7,
        A_OR   = 4'd8,
        A_AND  = 4'd9,
        A_SWAP = 4'd10  // custom-0 IGDC bit-block swap
    } alu_op_e;

    typedef struct packed {
        logic               valid;
        logic [XLEN-1:0]    pc;
        logic [31:0]        inst;       // the 32-bit instruction (compressed ones expanded)
        logic               is_c;       // a 16-bit instruction (pc steps by 2)
        logic [15:0]        craw;       // its original encoding
        logic               is_fp;      // F/D instruction (C_FP, or an FP load/store)
        logic               fused;      // LUI rd + ADDI rd,rd fused into one uop
        logic [31:0]        inst2;      // the absorbed ADDI (trace only)
        uop_class_e         cls;
        alu_op_e            aluop;
        logic [2:0]         funct3;
        logic               is_w;       // 32-bit (W) operation
        logic [4:0]         rd;
        logic [4:0]         rs1;
        logic [4:0]         rs2;
        logic               uses_rd;    // writes a register other than x0
        logic               uses_rs1;
        logic               uses_rs2;
        logic               use_imm;    // second ALU operand is imm
        logic               src1_pc;    // first ALU operand is pc (AUIPC)
        logic [XLEN-1:0]    imm;
        logic               pred_taken;
        logic [XLEN-1:0]    pred_npc;   // predicted next pc (control uops)
    } decoded_uop_t;

    // Result of one ALU pipe, written back in the cycle it issues.
    typedef struct packed {
        logic                     valid;
        logic [ROB_IDX_BITS-1:0]  rob_idx;
        logic                     wr_reg;     // write prd in the register file
        logic [PHYS_REG_BITS-1:0] prd;
        logic [XLEN-1:0]          result;     // rd value, or address for loads/stores
        logic [XLEN-1:0]          data;       // store data / CSR source operand
        logic                     mispred;
        logic [XLEN-1:0]          npc;        // actual next pc for control uops
        logic                     taken;
        logic                     exc;        // instruction-address-misaligned
        logic [XLEN-1:0]          tval;
    } alu_wb_t;

    // Sv39 access types and the leaf-PTE permission check (Svade: A and D are
    // never set by hardware; a clear A, or a clear D on a store, faults).
    // perm = PTE bits {D, A, G, U, X, W, R, V}; priv = effective privilege.
    localparam logic [1:0] ACC_FETCH = 2'd0, ACC_LOAD = 2'd1, ACC_STORE = 2'd2;

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic pte_allows(input logic [7:0] perm, input logic [1:0] acc,
                                        input logic [1:0] priv, input logic sum, input logic mxr);
        if (!perm[6]) return 1'b0;                                  // A
        if (acc == ACC_STORE && !perm[7]) return 1'b0;              // D
        if (priv == 2'd0 && !perm[4]) return 1'b0;                  // U mode needs a U page
        if (priv == 2'd1 && perm[4] && (acc == ACC_FETCH || !sum)) return 1'b0;
        case (acc)
            ACC_FETCH: return perm[3];
            ACC_LOAD:  return perm[1] || (mxr && perm[3]);
            default:   return perm[2];
        endcase
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */


    // RV64C: expand a 16-bit instruction to its 32-bit equivalent. Returns
    // 32'h0 (an illegal encoding) for reserved encodings.
    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic [31:0] c_expand(input logic [15:0] c);
        logic [4:0]  rd, rs1, rs2, rdp, rs1p, rs2p;
        logic [11:0] imm6, imm;
        logic [20:0] joff;
        logic [12:0] boff;
        rd   = c[11:7];
        rs1  = c[11:7];
        rs2  = c[6:2];
        rdp  = {2'b01, c[4:2]};
        rs1p = {2'b01, c[9:7]};
        rs2p = {2'b01, c[4:2]};
        imm6 = {{7{c[12]}}, c[6:2]};
        joff = {{10{c[12]}}, c[8], c[10:9], c[6], c[7], c[2], c[11], c[5:3], 1'b0};
        boff = {{5{c[12]}}, c[6:5], c[2], c[11:10], c[4:3], 1'b0};
        case ({c[15:13], c[1:0]})
            // ---- quadrant 0
            5'b000_00: begin  // C.ADDI4SPN
                imm = {2'b00, c[10:7], c[12:11], c[5], c[6], 2'b00};
                return (imm == '0) ? 32'h0 : {imm, 5'd2, 3'b000, rdp, 7'b0010011};
            end
            5'b010_00: begin  // C.LW
                imm = {5'd0, c[5], c[12:10], c[6], 2'b00};
                return {imm, rs1p, 3'b010, rdp, 7'b0000011};
            end
            5'b011_00: begin  // C.LD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                return {imm, rs1p, 3'b011, rdp, 7'b0000011};
            end
            5'b110_00: begin  // C.SW
                imm = {5'd0, c[5], c[12:10], c[6], 2'b00};
                return {imm[11:5], rs2p, rs1p, 3'b010, imm[4:0], 7'b0100011};
            end
            5'b001_00: begin  // C.FLD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                return {imm, rs1p, 3'b011, rdp, 7'b0000111};
            end
            5'b101_00: begin  // C.FSD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                return {imm[11:5], rs2p, rs1p, 3'b011, imm[4:0], 7'b0100111};
            end
            5'b111_00: begin  // C.SD
                imm = {4'd0, c[6:5], c[12:10], 3'b000};
                return {imm[11:5], rs2p, rs1p, 3'b011, imm[4:0], 7'b0100011};
            end
            // ---- quadrant 1
            5'b000_01: return {imm6, rd, 3'b000, rd, 7'b0010011};                  // C.ADDI / C.NOP
            5'b001_01: return (rd == 5'd0) ? 32'h0 : {imm6, rd, 3'b000, rd, 7'b0011011};  // C.ADDIW
            5'b010_01: return {imm6, 5'd0, 3'b000, rd, 7'b0010011};               // C.LI
            5'b011_01: begin
                if (rd == 5'd2) begin  // C.ADDI16SP
                    imm = {{3{c[12]}}, c[4:3], c[5], c[2], c[6], 4'd0};
                    return (imm == '0) ? 32'h0 : {imm, 5'd2, 3'b000, 5'd2, 7'b0010011};
                end
                // C.LUI
                if ({c[12], c[6:2]} == 6'd0) return 32'h0;
                return {{15{c[12]}}, c[6:2], rd, 7'b0110111};
            end
            5'b100_01: begin
                case (c[11:10])
                    2'b00: return {6'b000000, c[12], c[6:2], rs1p, 3'b101, rs1p, 7'b0010011};  // C.SRLI
                    2'b01: return {6'b010000, c[12], c[6:2], rs1p, 3'b101, rs1p, 7'b0010011};  // C.SRAI
                    2'b10: return {imm6, rs1p, 3'b111, rs1p, 7'b0010011};                     // C.ANDI
                    default: begin
                        case ({c[12], c[6:5]})
                            3'b000: return {7'b0100000, rs2p, rs1p, 3'b000, rs1p, 7'b0110011};  // C.SUB
                            3'b001: return {7'b0000000, rs2p, rs1p, 3'b100, rs1p, 7'b0110011};  // C.XOR
                            3'b010: return {7'b0000000, rs2p, rs1p, 3'b110, rs1p, 7'b0110011};  // C.OR
                            3'b011: return {7'b0000000, rs2p, rs1p, 3'b111, rs1p, 7'b0110011};  // C.AND
                            3'b100: return {7'b0100000, rs2p, rs1p, 3'b000, rs1p, 7'b0111011};  // C.SUBW
                            3'b101: return {7'b0000000, rs2p, rs1p, 3'b000, rs1p, 7'b0111011};  // C.ADDW
                            default: return 32'h0;
                        endcase
                    end
                endcase
            end
            5'b101_01: return {joff[20], joff[10:1], joff[11], joff[19:12], 5'd0, 7'b1101111};   // C.J
            5'b110_01: return {boff[12], boff[10:5], 5'd0, rs1p, 3'b000, boff[4:1], boff[11], 7'b1100011};  // C.BEQZ
            5'b111_01: return {boff[12], boff[10:5], 5'd0, rs1p, 3'b001, boff[4:1], boff[11], 7'b1100011};  // C.BNEZ
            // ---- quadrant 2
            5'b000_10: return {6'b000000, c[12], c[6:2], rd, 3'b001, rd, 7'b0010011};      // C.SLLI
            5'b001_10: begin  // C.FLDSP
                imm = {3'd0, c[4:2], c[12], c[6:5], 3'b000};
                return {imm, 5'd2, 3'b011, rd, 7'b0000111};
            end
            5'b101_10: begin  // C.FSDSP
                imm = {3'd0, c[9:7], c[12:10], 3'b000};
                return {imm[11:5], rs2, 5'd2, 3'b011, imm[4:0], 7'b0100111};
            end
            5'b010_10: begin  // C.LWSP
                imm = {4'd0, c[3:2], c[12], c[6:4], 2'b00};
                return (rd == 5'd0) ? 32'h0 : {imm, 5'd2, 3'b010, rd, 7'b0000011};
            end
            5'b011_10: begin  // C.LDSP
                imm = {3'd0, c[4:2], c[12], c[6:5], 3'b000};
                return (rd == 5'd0) ? 32'h0 : {imm, 5'd2, 3'b011, rd, 7'b0000011};
            end
            5'b100_10: begin
                if (!c[12]) begin
                    if (rs2 == 5'd0) return (rs1 == 5'd0) ? 32'h0 : {12'd0, rs1, 3'b000, 5'd0, 7'b1100111};  // C.JR
                    return {7'd0, rs2, 5'd0, 3'b000, rd, 7'b0110011};                                     // C.MV
                end
                if (rs1 == 5'd0 && rs2 == 5'd0) return 32'h0010_0073;                                     // C.EBREAK
                if (rs2 == 5'd0) return {12'd0, rs1, 3'b000, 5'd1, 7'b1100111};                           // C.JALR
                return {7'd0, rs2, rd, 3'b000, rd, 7'b0110011};                                           // C.ADD
            end
            5'b110_10: begin  // C.SWSP
                imm = {4'd0, c[8:7], c[12:9], 2'b00};
                return {imm[11:5], rs2, 5'd2, 3'b010, imm[4:0], 7'b0100011};
            end
            5'b111_10: begin  // C.SDSP
                imm = {3'd0, c[9:7], c[12:10], 3'b000};
                return {imm[11:5], rs2, 5'd2, 3'b011, imm[4:0], 7'b0100011};
            end
            default: return 32'h0;   // reserved
        endcase
    endfunction
    /* verilator lint_on UNUSEDSIGNAL */

    function automatic logic is_head_only(uop_class_e c);
        return c >= C_LOAD;
    endfunction

endpackage : riscv_mclass_pkg
