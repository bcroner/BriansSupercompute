// Parallel RV64IMAFDC + Zicsr + Zifencei decoder with LUI+ADDI macro-op fusion.
// Purely combinational: the rename stage decodes the fetch buffer in the
// same cycle it renames it.
module decode_10wide
    import riscv_mclass_pkg::*;
(
    input  logic [DECODE_WIDTH-1:0] fetch_valid_i,
    input  logic [XLEN-1:0]         fetch_pc_i      [DECODE_WIDTH],
    input  logic [31:0]             fetch_inst_i    [DECODE_WIDTH],
    input  logic [DECODE_WIDTH-1:0] fetch_pred_tk_i,
    input  logic [XLEN-1:0]         fetch_pred_tg_i [DECODE_WIDTH],
    input  logic [DECODE_WIDTH-1:0] fetch_isc_i,     // 16-bit instruction (already expanded)
    input  logic [15:0]             fetch_craw_i    [DECODE_WIDTH],
    input  logic                    fetch_iwalk_i,   // slot 0 is a C_IWALK marker
    input  logic [XLEN-1:0]         fetch_iwalk_va_i,
    output decoded_uop_t            uops_o          [DECODE_WIDTH]
);

    function automatic decoded_uop_t decode_one(input logic [XLEN-1:0] pc, input logic [31:0] inst);
        decoded_uop_t u;
        logic [6:0] opcode;
        logic [2:0] f3;
        logic [6:0] f7;
        logic       ill;

        opcode = inst[6:0];
        f3     = inst[14:12];
        f7     = inst[31:25];
        ill    = 1'b0;

        u          = '0;
        u.pc       = pc;
        u.inst     = inst;
        u.funct3   = f3;
        u.rd       = inst[11:7];
        u.rs1      = inst[19:15];
        u.rs2      = inst[24:20];
        u.cls      = C_ALU;
        u.aluop    = A_ADD;
        u.pred_npc = pc + 64'd4;

        case (opcode)
            7'b0110111, 7'b0010111: begin  // LUI / AUIPC
                u.uses_rd = 1'b1;
                u.use_imm = 1'b1;
                u.src1_pc = (opcode == 7'b0010111);
                u.imm     = {{32{inst[31]}}, inst[31:12], 12'd0};
            end
            7'b1101111: begin  // JAL
                u.cls     = C_JAL;
                u.uses_rd = 1'b1;
                u.imm     = {{44{inst[31]}}, inst[19:12], inst[20], inst[30:21], 1'b0};
            end
            7'b1100111: begin  // JALR
                u.cls      = C_JALR;
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.imm      = {{52{inst[31]}}, inst[31:20]};
                ill        = (f3 != 3'b000);
            end
            7'b1100011: begin  // conditional branches
                u.cls      = C_BRANCH;
                u.uses_rs1 = 1'b1;
                u.uses_rs2 = 1'b1;
                u.imm      = {{52{inst[31]}}, inst[7], inst[30:25], inst[11:8], 1'b0};
                ill        = (f3 == 3'b010) || (f3 == 3'b011);
            end
            7'b0000011: begin  // loads
                u.cls      = C_LOAD;
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.imm      = {{52{inst[31]}}, inst[31:20]};
                ill        = (f3 == 3'b111);
            end
            7'b0100011: begin  // stores
                u.cls      = C_STORE;
                u.uses_rs1 = 1'b1;
                u.uses_rs2 = 1'b1;
                u.imm      = {{52{inst[31]}}, inst[31:25], inst[11:7]};
                ill        = f3[2];
            end
            7'b0010011, 7'b0011011: begin  // OP-IMM / OP-IMM-32
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.use_imm  = 1'b1;
                u.is_w     = (opcode == 7'b0011011);
                u.imm      = {{52{inst[31]}}, inst[31:20]};
                case (f3)
                    3'b000: u.aluop = A_ADD;
                    3'b010: begin u.aluop = A_SLT;  ill = u.is_w; end
                    3'b011: begin u.aluop = A_SLTU; ill = u.is_w; end
                    3'b100: begin u.aluop = A_XOR;  ill = u.is_w; end
                    3'b110: begin u.aluop = A_OR;   ill = u.is_w; end
                    3'b111: begin u.aluop = A_AND;  ill = u.is_w; end
                    3'b001: begin
                        u.aluop = A_SLL;
                        ill = u.is_w ? (f7 != 7'd0) : (inst[31:26] != 6'd0);
                    end
                    default: begin  // 3'b101
                        u.aluop = inst[30] ? A_SRA : A_SRL;
                        ill = u.is_w ? (f7 != 7'd0 && f7 != 7'b0100000)
                                     : (inst[31:26] != 6'd0 && inst[31:26] != 6'b010000);
                    end
                endcase
            end
            7'b0110011, 7'b0111011: begin  // OP / OP-32
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.uses_rs2 = 1'b1;
                u.is_w     = (opcode == 7'b0111011);
                if (f7 == 7'b0000001) begin
                    u.cls = f3[2] ? C_DIV : C_MUL;
                    ill   = u.is_w && (f3 == 3'b001 || f3 == 3'b010 || f3 == 3'b011);
                end else if (f7 == 7'b0000000) begin
                    case (f3)
                        3'b000: u.aluop = A_ADD;
                        3'b001: u.aluop = A_SLL;
                        3'b010: begin u.aluop = A_SLT;  ill = u.is_w; end
                        3'b011: begin u.aluop = A_SLTU; ill = u.is_w; end
                        3'b100: begin u.aluop = A_XOR;  ill = u.is_w; end
                        3'b101: u.aluop = A_SRL;
                        3'b110: begin u.aluop = A_OR;   ill = u.is_w; end
                        default: begin u.aluop = A_AND; ill = u.is_w; end
                    endcase
                end else if (f7 == 7'b0100000) begin
                    if (f3 == 3'b000)      u.aluop = A_SUB;
                    else if (f3 == 3'b101) u.aluop = A_SRA;
                    else                   ill = 1'b1;
                end else begin
                    ill = 1'b1;
                end
            end
            7'b0101111: begin  // AMO: LR, SC, AMOSWAP/ADD/XOR/AND/OR/MIN/MAX/MINU/MAXU
                u.cls      = C_AMO;
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.uses_rs2 = (inst[31:27] != AMO_LR);
                ill        = !(f3 inside {3'b010, 3'b011}) ||
                             !(inst[31:27] inside {5'b00000, 5'b00001, 5'b00010, 5'b00011, 5'b00100,
                                                   5'b01000, 5'b01100, 5'b10000, 5'b10100, 5'b11000, 5'b11100}) ||
                             (inst[31:27] == AMO_LR && inst[24:20] != 5'd0);
            end
            7'b0000111, 7'b0100111: begin  // FLW, FLD, FSW, FSD
                u.is_fp    = 1'b1;
                u.cls      = (opcode == 7'b0000111) ? C_LOAD : C_STORE;
                u.uses_rs1 = 1'b1;
                u.imm      = (opcode == 7'b0000111) ? {{52{inst[31]}}, inst[31:20]}
                                                    : {{52{inst[31]}}, inst[31:25], inst[11:7]};
                ill        = !(f3 inside {3'b010, 3'b011});
            end
            7'b1000011, 7'b1000111, 7'b1001011, 7'b1001111: begin  // FMADD FMSUB FNMSUB FNMADD
                u.is_fp = 1'b1;
                u.cls   = C_FP;
                ill     = inst[26] || f3 inside {3'b101, 3'b110};
            end
            7'b1010011: begin  // OP-FP
                logic [4:0] f5;
                f5      = inst[31:27];
                u.is_fp = 1'b1;
                u.cls   = C_FP;
                ill     = inst[26];
                case (f5)
                    5'd0, 5'd1, 5'd2, 5'd3: ill = ill || f3 inside {3'b101, 3'b110};
                    5'd11: ill = ill || inst[24:20] != 5'd0 || f3 inside {3'b101, 3'b110};
                    5'd4:  ill = ill || f3 > 3'd2;
                    5'd5:  ill = ill || f3 > 3'd1;
                    5'd8:  ill = ill || inst[24:20] != (inst[25] ? 5'd0 : 5'd1) || f3 inside {3'b101, 3'b110};
                    5'd20: begin ill = ill || f3 > 3'd2;                u.uses_rd = 1'b1; end
                    5'd24: begin ill = ill || inst[24:20] > 5'd3 || f3 inside {3'b101, 3'b110}; u.uses_rd = 1'b1; end
                    5'd26: begin ill = ill || inst[24:20] > 5'd3 || f3 inside {3'b101, 3'b110}; u.uses_rs1 = 1'b1; end
                    5'd28: begin ill = ill || inst[24:20] != 5'd0 || f3 > 3'd1; u.uses_rd = 1'b1; end
                    5'd30: begin ill = ill || inst[24:20] != 5'd0 || f3 != 3'd0; u.uses_rs1 = 1'b1; end
                    default: ill = 1'b1;
                endcase
            end
            7'b0001011: begin  // custom-0: IGDC bit-block swap, R-type
                u.uses_rd  = 1'b1;
                u.uses_rs1 = 1'b1;
                u.uses_rs2 = 1'b1;
                u.aluop    = A_SWAP;
                ill        = (f3 != 3'b000) || (f7 != 7'd0);
            end
            7'b0001111: begin  // MISC-MEM
                if (f3 == 3'b000)      u.cls = C_FENCE;
                else if (f3 == 3'b001) u.cls = C_FENCEI;
                else                   ill = 1'b1;
            end
            7'b1110011: begin  // SYSTEM
                if (f3 == 3'b000 && f7 == 7'b0001001 && inst[11:7] == 5'd0) begin
                    u.cls = C_SFENCE;   // SFENCE.VMA (flushes all translations)
                end else if (f3 == 3'b000) begin
                    case (inst)
                        32'h0000_0073: u.cls = C_ECALL;
                        32'h0010_0073: u.cls = C_EBREAK;
                        32'h3020_0073: u.cls = C_MRET;
                        32'h1020_0073: u.cls = C_SRET;
                        32'h1050_0073: u.cls = C_WFI;
                        default:       ill = 1'b1;
                    endcase
                end else if (f3 == 3'b100) begin
                    ill = 1'b1;
                end else begin
                    u.cls      = C_CSR;
                    u.uses_rd  = 1'b1;
                    u.uses_rs1 = !f3[2];   // CSRR*I use the rs1 field as an immediate
                    u.imm      = {59'd0, inst[19:15]};
                end
            end
            default: ill = 1'b1;
        endcase

        if (ill) begin
            u.cls      = C_ILLEGAL;
            u.uses_rd  = 1'b0;
            u.uses_rs1 = 1'b0;
            u.uses_rs2 = 1'b0;
        end
        if (u.rd == 5'd0) u.uses_rd = 1'b0;
        return u;
    endfunction

    always_comb begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            uops_o[i]            = decode_one(fetch_pc_i[i], fetch_inst_i[i]);
            uops_o[i].valid      = fetch_valid_i[i];
            uops_o[i].pred_taken = fetch_pred_tk_i[i];
            uops_o[i].is_c       = fetch_isc_i[i];
            uops_o[i].craw       = fetch_craw_i[i];
            if (fetch_isc_i[i]) uops_o[i].pred_npc = fetch_pc_i[i] + 64'd2;
            if (uops_o[i].cls inside {C_BRANCH, C_JAL, C_JALR})
                uops_o[i].pred_npc = fetch_pred_tg_i[i];
        end

        if (fetch_iwalk_i) begin
            uops_o[0].cls      = C_IWALK;
            uops_o[0].uses_rd  = 1'b0;
            uops_o[0].uses_rs1 = 1'b0;
            uops_o[0].uses_rs2 = 1'b0;
            uops_o[0].imm      = fetch_iwalk_va_i;
        end

        // Macro-op fusion: LUI rd, hi ; ADDI rd, rd, lo  ->  one uop rd = hi + lo
        for (int i = 0; i < DECODE_WIDTH - 1; i++) begin
            if (uops_o[i].valid && uops_o[i+1].valid && !uops_o[i].fused &&
                !uops_o[i].is_c && !uops_o[i+1].is_c &&
                uops_o[i].inst[6:0] == 7'b0110111 && uops_o[i].uses_rd &&
                uops_o[i+1].inst[6:0] == 7'b0010011 && uops_o[i+1].funct3 == 3'b000 &&
                uops_o[i+1].rd == uops_o[i].rd && uops_o[i+1].rs1 == uops_o[i].rd) begin
                uops_o[i].imm      = uops_o[i].imm + uops_o[i+1].imm;
                uops_o[i].fused    = 1'b1;
                uops_o[i].inst2    = uops_o[i+1].inst;
                uops_o[i].pred_npc = uops_o[i].pc + 64'd8;
                uops_o[i+1].valid  = 1'b0;
            end
        end
    end

endmodule : decode_10wide
