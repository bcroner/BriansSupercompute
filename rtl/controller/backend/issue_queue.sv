// Unified issue queue with a physical-register busy table.
//
// Renamed uops wait here until their source registers are ready. Each cycle
// up to NUM_ALU ready ALU-class uops (integer, branch, jump, and address
// generation for loads, stores and CSR accesses) and one multiply/divide uop
// are selected. ALU pipes complete in the cycle they issue, so a dependent
// uop can issue in the very next cycle.
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module issue_queue
    import riscv_mclass_pkg::*;
(
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     flush_i,

    // Dispatch
    input  logic [DECODE_WIDTH-1:0]  disp_valid_i,
    input  logic [DECODE_WIDTH-1:0]  disp_iq_i,
    input  decoded_uop_t             disp_uop_i      [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0] disp_prs1_i     [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0] disp_prs2_i     [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0] disp_prd_i      [DECODE_WIDTH],
    input  logic [ROB_IDX_BITS-1:0]  disp_rob_i      [DECODE_WIDTH],
    output logic [$clog2(IQ_ENTRIES+1)-1:0] iq_space_o,

    // Late register writes (multiply/divide unit, loads and CSR reads at retirement)
    input  logic                     mdu_wb_valid_i,
    input  logic [PHYS_REG_BITS-1:0] mdu_wb_prd_i,
    input  logic                     cm_wb_valid_i,
    input  logic [PHYS_REG_BITS-1:0] cm_wb_prd_i,

    // ALU pipes
    output logic [NUM_ALU-1:0]       alu_valid_o,
    output decoded_uop_t             alu_uop_o       [NUM_ALU],
    output logic [PHYS_REG_BITS-1:0] alu_prs1_o      [NUM_ALU],
    output logic [PHYS_REG_BITS-1:0] alu_prs2_o      [NUM_ALU],
    output logic [PHYS_REG_BITS-1:0] alu_prd_o       [NUM_ALU],
    output logic [ROB_IDX_BITS-1:0]  alu_rob_o       [NUM_ALU],

    // Multiply / divide unit
    input  logic                     mdu_ready_i,
    output logic                     mdu_valid_o,
    output decoded_uop_t             mdu_uop_o,
    output logic [PHYS_REG_BITS-1:0] mdu_prs1_o,
    output logic [PHYS_REG_BITS-1:0] mdu_prs2_o,
    output logic [PHYS_REG_BITS-1:0] mdu_prd_o,
    output logic [ROB_IDX_BITS-1:0]  mdu_rob_o
);

    localparam int unsigned IQB = $clog2(IQ_ENTRIES + 1);

    typedef struct packed {
        decoded_uop_t             uop;
        logic [PHYS_REG_BITS-1:0] prs1;
        logic [PHYS_REG_BITS-1:0] prs2;
        logic [PHYS_REG_BITS-1:0] prd;
        logic [ROB_IDX_BITS-1:0]  rob;
    } iq_entry_t;

    logic [IQ_ENTRIES-1:0]    iq_valid;
    iq_entry_t                iq   [IQ_ENTRIES];
    logic [PHYS_INT_REGS-1:0] busy;

    function automatic logic alu_writes_reg(input decoded_uop_t u);
        return u.uses_rd && (u.cls inside {C_ALU, C_JAL, C_JALR});
    endfunction

    // ---------------- select ----------------
    logic [IQ_ENTRIES-1:0] issue_now;

    always_comb begin
        int unsigned na;
        int unsigned nfree;
        logic        msel;
        na    = 0;
        nfree = 0;
        msel  = 1'b0;
        issue_now   = '0;
        alu_valid_o = '0;
        mdu_valid_o = 1'b0;
        mdu_uop_o   = '0;
        mdu_prs1_o  = '0;
        mdu_prs2_o  = '0;
        mdu_prd_o   = '0;
        mdu_rob_o   = '0;
        for (int a = 0; a < NUM_ALU; a++) begin
            alu_uop_o[a]  = '0;
            alu_prs1_o[a] = '0;
            alu_prs2_o[a] = '0;
            alu_prd_o[a]  = '0;
            alu_rob_o[a]  = '0;
        end
        for (int e = 0; e < IQ_ENTRIES; e++) begin
            if (!iq_valid[e]) begin
                nfree = nfree + 1;
            end else if ((!iq[e].uop.uses_rs1 || !busy[iq[e].prs1]) &&
                         (!iq[e].uop.uses_rs2 || !busy[iq[e].prs2])) begin
                if (iq[e].uop.cls inside {C_MUL, C_DIV}) begin
                    if (mdu_ready_i && !msel) begin
                        msel         = 1'b1;
                        issue_now[e] = 1'b1;
                        mdu_valid_o  = 1'b1;
                        mdu_uop_o    = iq[e].uop;
                        mdu_prs1_o   = iq[e].prs1;
                        mdu_prs2_o   = iq[e].prs2;
                        mdu_prd_o    = iq[e].prd;
                        mdu_rob_o    = iq[e].rob;
                    end
                end else if (na < NUM_ALU) begin
                    issue_now[e]   = 1'b1;
                    alu_valid_o[na] = 1'b1;
                    alu_uop_o[na]  = iq[e].uop;
                    alu_prs1_o[na] = iq[e].prs1;
                    alu_prs2_o[na] = iq[e].prs2;
                    alu_prd_o[na]  = iq[e].prd;
                    alu_rob_o[na]  = iq[e].rob;
                    na = na + 1;
                end
            end
        end
        iq_space_o = IQB'(nfree);
    end

    // ---------------- placement: k-th dispatched uop -> k-th free slot ----------------
    logic [IQ_ENTRIES-1:0] place_en;
    localparam int unsigned LB = $clog2(DECODE_WIDTH + 1);
    logic [LB-1:0]         place_lane [IQ_ENTRIES];

    always_comb begin
        int unsigned slot;
        slot     = 0;
        place_en = '0;
        for (int e = 0; e < IQ_ENTRIES; e++) place_lane[e] = '0;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic placed;
            placed = 1'b0;
            if (disp_valid_i[i] && disp_iq_i[i]) begin
                for (int e = 0; e < IQ_ENTRIES; e++) begin
                    if (!placed && !iq_valid[e] && e >= int'(slot)) begin
                        place_en[e]   = 1'b1;
                        place_lane[e] = LB'(i);
                        placed        = 1'b1;
                        slot          = e + 1;
                    end
                end
            end
        end
    end

    genvar ge;
    generate
        for (ge = 0; ge < IQ_ENTRIES; ge++) begin : gen_entry
            always_ff @(posedge clk) begin
                if (place_en[ge]) begin
                    iq[ge].uop  <= disp_uop_i [place_lane[ge]];
                    iq[ge].prs1 <= disp_prs1_i[place_lane[ge]];
                    iq[ge].prs2 <= disp_prs2_i[place_lane[ge]];
                    iq[ge].prd  <= disp_prd_i [place_lane[ge]];
                    iq[ge].rob  <= disp_rob_i [place_lane[ge]];
                end
            end
        end
    endgenerate

    // ---------------- valid bits and busy table ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy     <= '0;
            iq_valid <= '0;
        end else if (flush_i) begin
            busy     <= '0;
            iq_valid <= '0;
        end else begin
            logic [PHYS_INT_REGS-1:0] b;
            b = busy;
            for (int a = 0; a < NUM_ALU; a++)
                if (alu_valid_o[a] && alu_writes_reg(alu_uop_o[a])) b[alu_prd_o[a]] = 1'b0;
            if (mdu_wb_valid_i) b[mdu_wb_prd_i] = 1'b0;
            if (cm_wb_valid_i)  b[cm_wb_prd_i]  = 1'b0;
            for (int i = 0; i < DECODE_WIDTH; i++)
                if (disp_valid_i[i] && disp_uop_i[i].uses_rd) b[disp_prd_i[i]] = 1'b1;
            busy     <= b;
            iq_valid <= (iq_valid & ~issue_now) | place_en;
        end
    end

endmodule : issue_queue
/* verilator lint_on UNUSEDSIGNAL */
