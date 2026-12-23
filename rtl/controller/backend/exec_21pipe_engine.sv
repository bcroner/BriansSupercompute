// Execution units.
//
//  * NUM_ALU single-cycle pipes: integer ALU (RV64I + W forms), the custom-0
//    IGDC bit-block swap, conditional branches, JAL/JALR (target check and
//    misprediction detection), and address generation for loads, stores and
//    CSR operands.
//  * One multiply/divide unit (RV64M): multiplies take MUL_LAT cycles, divides
//    use a radix-2 restoring divider (64 iterations). It accepts a new uop
//    when idle and is cancelled by a pipeline flush.
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module exec_21pipe_engine
    import riscv_mclass_pkg::*;
(
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     flush_i,

    // ALU pipes (operands already read from the register file)
    input  logic [NUM_ALU-1:0]       alu_valid_i,
    input  decoded_uop_t             alu_uop_i       [NUM_ALU],
    input  logic [PHYS_REG_BITS-1:0] alu_prd_i       [NUM_ALU],
    input  logic [ROB_IDX_BITS-1:0]  alu_rob_i       [NUM_ALU],
    input  logic [XLEN-1:0]          alu_a_i         [NUM_ALU],
    input  logic [XLEN-1:0]          alu_b_i         [NUM_ALU],
    output alu_wb_t                  alu_wb_o        [NUM_ALU],

    // Multiply / divide unit
    input  logic                     mdu_valid_i,
    input  decoded_uop_t             mdu_uop_i,
    input  logic [PHYS_REG_BITS-1:0] mdu_prd_i,
    input  logic [ROB_IDX_BITS-1:0]  mdu_rob_i,
    input  logic [XLEN-1:0]          mdu_a_i,
    input  logic [XLEN-1:0]          mdu_b_i,
    output logic                     mdu_ready_o,
    output logic                     mdu_wb_valid_o,
    output logic [PHYS_REG_BITS-1:0] mdu_wb_prd_o,
    output logic [ROB_IDX_BITS-1:0]  mdu_wb_rob_o,
    output logic [XLEN-1:0]          mdu_wb_data_o
);

    localparam int unsigned MUL_LAT = 3;

    // IGDC bit-block swap: block size 2^k[2:0] bits; when the block is at most
    // 32 bits, the two lowest adjacent blocks of the word are exchanged.
    function automatic logic [63:0] igdc_block_swap64(input logic [63:0] word, input logic [5:0] k);
        logic [63:0] res;
        int unsigned bs;
        res = word;
        bs  = 1 << k[2:0];
        if (bs <= 32)
            for (int b = 0; b < 32; b++)
                if (b < int'(bs)) begin
                    res[b]      = word[b + int'(bs)];
                    res[b + int'(bs)] = word[b];
                end
        return res;
    endfunction

    function automatic logic [XLEN-1:0] alu(input alu_op_e op, input logic [XLEN-1:0] a,
                                            input logic [XLEN-1:0] b, input logic w);
        logic [XLEN-1:0] r;
        logic [31:0]     r32;
        if (!w) begin
            case (op)
                A_ADD:   r = a + b;
                A_SUB:   r = a - b;
                A_SLL:   r = a << b[5:0];
                A_SLT:   r = {63'd0, $signed(a) < $signed(b)};
                A_SLTU:  r = {63'd0, a < b};
                A_XOR:   r = a ^ b;
                A_SRL:   r = a >> b[5:0];
                A_SRA:   r = $unsigned($signed(a) >>> b[5:0]);
                A_OR:    r = a | b;
                A_AND:   r = a & b;
                A_SWAP:  r = igdc_block_swap64(a, b[5:0]);
                default: r = '0;
            endcase
        end else begin
            case (op)
                A_ADD:   r32 = a[31:0] + b[31:0];
                A_SUB:   r32 = a[31:0] - b[31:0];
                A_SLL:   r32 = a[31:0] << b[4:0];
                A_SRL:   r32 = a[31:0] >> b[4:0];
                A_SRA:   r32 = $unsigned($signed(a[31:0]) >>> b[4:0]);
                default: r32 = '0;
            endcase
            r = {{32{r32[31]}}, r32};
        end
        return r;
    endfunction

    function automatic logic br_taken(input logic [2:0] f3, input logic [XLEN-1:0] a, input logic [XLEN-1:0] b);
        case (f3)
            3'b000:  return a == b;
            3'b001:  return a != b;
            3'b100:  return $signed(a) <  $signed(b);
            3'b101:  return $signed(a) >= $signed(b);
            3'b110:  return a <  b;
            default: return a >= b;
        endcase
    endfunction

    // ---------------- ALU pipes ----------------
    always_comb begin
        for (int p = 0; p < NUM_ALU; p++) begin
            decoded_uop_t    u;
            logic [XLEN-1:0] a, b, opb, tgt;
            logic            tk;
            tk  = 1'b0;
            u   = alu_uop_i[p];
            a   = alu_a_i[p];
            b   = alu_b_i[p];
            opb = u.use_imm ? u.imm : b;
            tgt = '0;

            alu_wb_o[p]         = '0;
            alu_wb_o[p].valid   = alu_valid_i[p];
            alu_wb_o[p].rob_idx = alu_rob_i[p];
            alu_wb_o[p].prd     = alu_prd_i[p];
            alu_wb_o[p].npc     = u.pc + (u.is_c ? 64'd2 : 64'd4);

            case (u.cls)
                C_ALU: begin
                    alu_wb_o[p].wr_reg = u.uses_rd;
                    alu_wb_o[p].result = alu(u.aluop, u.src1_pc ? u.pc : (u.uses_rs1 ? a : '0), opb, u.is_w);
                end
                C_BRANCH, C_JAL, C_JALR: begin
                    if (u.cls == C_BRANCH) begin
                        tk  = br_taken(u.funct3, a, b);
                        tgt = u.pc + u.imm;
                    end else if (u.cls == C_JAL) begin
                        tk  = 1'b1;
                        tgt = u.pc + u.imm;
                    end else begin
                        tk  = 1'b1;
                        tgt = (a + u.imm) & ~64'd1;
                    end
                    alu_wb_o[p].wr_reg  = u.uses_rd;
                    alu_wb_o[p].result  = u.pc + (u.is_c ? 64'd2 : 64'd4);
                    alu_wb_o[p].taken   = tk;
                    alu_wb_o[p].npc     = tk ? tgt : alu_wb_o[p].result;
                    alu_wb_o[p].mispred = (alu_wb_o[p].npc != u.pred_npc);
                    alu_wb_o[p].exc     = tk && tgt[0];   // IALIGN = 16 with the C extension
                    alu_wb_o[p].tval    = tgt;
                end
                C_LOAD, C_STORE: begin
                    alu_wb_o[p].result = a + u.imm;
                    alu_wb_o[p].data   = b;
                end
                C_FP: begin
                    alu_wb_o[p].data = a;      // integer rs1 (FCVT.fmt.int, FMV.fmt.X)
                end
                C_AMO: begin
                    alu_wb_o[p].result = a;
                    alu_wb_o[p].data   = b;
                end
                C_CSR: begin
                    alu_wb_o[p].data = u.funct3[2] ? u.imm : a;
                end
                default: ;
            endcase
        end
    end

    // ---------------- multiply / divide ----------------
    typedef enum logic [1:0] { M_IDLE, M_MUL, M_DIV, M_DONE } mstate_e;
    mstate_e                  mstate;
    logic [6:0]               mcount;
    logic [PHYS_REG_BITS-1:0] m_prd;
    logic [ROB_IDX_BITS-1:0]  m_rob;
    logic [XLEN-1:0]          m_result;
    logic [2:0]               m_f3;
    logic                     m_w;
    // divider state
    logic [XLEN:0]            d_rem;    // 65 bits
    logic [XLEN-1:0]          d_quo;
    logic [XLEN-1:0]          d_dvs;
    logic                     d_negq, d_negr;

    assign mdu_ready_o    = (mstate == M_IDLE);
    assign mdu_wb_valid_o = (mstate == M_DONE) && !flush_i;
    assign mdu_wb_prd_o   = m_prd;
    assign mdu_wb_rob_o   = m_rob;
    assign mdu_wb_data_o  = m_result;

    function automatic logic [XLEN-1:0] mul_result(input logic [2:0] f3, input logic w,
                                                   input logic [XLEN-1:0] a, input logic [XLEN-1:0] b);
        logic [127:0] p_ss, p_su, p_uu;
        p_ss = $unsigned($signed({{64{a[63]}}, a}) * $signed({{64{b[63]}}, b}));
        p_su = $unsigned($signed({{64{a[63]}}, a}) * $signed({64'd0, b}));
        p_uu = {64'd0, a} * {64'd0, b};
        if (w) return {{32{p_uu[31]}}, p_uu[31:0]};
        case (f3[1:0])
            2'b00:   return p_uu[63:0];
            2'b01:   return p_ss[127:64];
            2'b10:   return p_su[127:64];
            default: return p_uu[127:64];
        endcase
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            mstate   <= M_IDLE;
            mcount   <= '0;
            m_prd    <= '0;
            m_rob    <= '0;
            m_result <= '0;
            m_f3     <= '0;
            m_w      <= 1'b0;
            d_rem    <= '0;
            d_quo    <= '0;
            d_dvs    <= '0;
            d_negq   <= 1'b0;
            d_negr   <= 1'b0;
        end else if (flush_i) begin
            mstate <= M_IDLE;
        end else begin
            case (mstate)
                M_IDLE: if (mdu_valid_i) begin
                    logic [2:0]      f3;
                    logic            w, sgn;
                    logic [XLEN-1:0] a, b;
                    f3    = mdu_uop_i.funct3;
                    w     = mdu_uop_i.is_w;
                    m_prd <= mdu_prd_i;
                    m_rob <= mdu_rob_i;
                    m_f3  <= f3;
                    m_w   <= w;
                    if (mdu_uop_i.cls == C_MUL) begin
                        m_result <= mul_result(f3, w, mdu_a_i, mdu_b_i);
                        mcount   <= 7'(MUL_LAT - 1);
                        mstate   <= (MUL_LAT > 1) ? M_MUL : M_DONE;
                    end else begin
                        // DIV/DIVU/REM/REMU (f3 = 100/101/110/111) and W forms
                        sgn = !f3[0];
                        a   = mdu_a_i;
                        b   = mdu_b_i;
                        if (w) begin
                            a = sgn ? {{32{mdu_a_i[31]}}, mdu_a_i[31:0]} : {32'd0, mdu_a_i[31:0]};
                            b = sgn ? {{32{mdu_b_i[31]}}, mdu_b_i[31:0]} : {32'd0, mdu_b_i[31:0]};
                        end
                        if (b == '0) begin
                            // divide by zero: quotient all ones, remainder = dividend
                            m_result <= f3[1] ? (w ? {{32{a[31]}}, a[31:0]} : a) : '1;
                            mstate   <= M_DONE;
                        end else if (sgn && !w && a == 64'h8000_0000_0000_0000 && b == '1) begin
                            // signed overflow: quotient = dividend, remainder = 0
                            m_result <= f3[1] ? '0 : a;
                            mstate   <= M_DONE;
                        end else begin
                            d_negq <= sgn && (a[63] ^ b[63]);
                            d_negr <= sgn && a[63];
                            d_quo  <= (sgn && a[63]) ? -a : a;
                            d_dvs  <= (sgn && b[63]) ? -b : b;
                            d_rem  <= '0;
                            mcount <= 7'd64;
                            mstate <= M_DIV;
                        end
                    end
                end
                M_MUL: begin
                    if (mcount <= 7'd1) mstate <= M_DONE;
                    mcount <= mcount - 7'd1;
                end
                M_DIV: begin
                    logic [XLEN:0]   r;
                    logic [XLEN-1:0] q;
                    r = {d_rem[XLEN-1:0], d_quo[XLEN-1]};
                    q = {d_quo[XLEN-2:0], 1'b0};
                    if (r >= {1'b0, d_dvs}) begin
                        r    = r - {1'b0, d_dvs};
                        q[0] = 1'b1;
                    end
                    d_rem  <= r;
                    d_quo  <= q;
                    mcount <= mcount - 7'd1;
                    if (mcount == 7'd1) begin
                        logic [XLEN-1:0] qq, rr, res;
                        qq  = d_negq ? -q : q;
                        rr  = d_negr ? -r[XLEN-1:0] : r[XLEN-1:0];
                        res = m_f3[1] ? rr : qq;
                        if (m_w) res = {{32{res[31]}}, res[31:0]};
                        m_result <= res;
                        mstate   <= M_DONE;
                    end
                end
                default: mstate <= M_IDLE;  // M_DONE: result written back this cycle
            endcase
        end
    end

endmodule : exec_21pipe_engine
/* verilator lint_on UNUSEDSIGNAL */
