// Rename / dispatch stage.
//
// Maps architectural registers onto the physical register file with a
// speculative register alias table (RAT), allocating destinations from a
// circular free list. Up to DECODE_WIDTH uops are renamed per cycle with
// intra-bundle dependency forwarding. A bundle is accepted only as a whole,
// when the ROB, the issue queue and the free list all have room.
//
// Recovery: an architectural RAT is updated at retirement. Because physical
// registers are allocated and retired in program order, the free list keeps a
// "committed head" pointer; a flush restores the speculative RAT from the
// architectural RAT and rewinds the allocation head to the committed head,
// returning every register allocated by squashed uops in one cycle.
module rename_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic                     flush_i,

    // Decoded bundle from the fetch buffer
    input  decoded_uop_t             uops_i          [DECODE_WIDTH],

    // Space downstream
    input  logic [ROB_IDX_BITS:0]    rob_space_i,
    input  logic [$clog2(IQ_ENTRIES+1)-1:0] iq_space_i,

    // Retirement (oldest first)
    input  logic [DECODE_WIDTH-1:0]  commit_valid_i,
    input  logic [DECODE_WIDTH-1:0]  commit_has_rd_i,
    input  logic [4:0]               commit_rd_i     [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0] commit_prd_i    [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0] commit_old_prd_i[DECODE_WIDTH],

    // Dispatch
    output logic                     accept_o,
    output logic [DECODE_WIDTH-1:0]  disp_valid_o,
    output logic [DECODE_WIDTH-1:0]  disp_iq_o,       // uop needs an issue-queue slot
    output decoded_uop_t             disp_uop_o      [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0] disp_prs1_o     [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0] disp_prs2_o     [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0] disp_prd_o      [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0] disp_old_prd_o  [DECODE_WIDTH]
);

    localparam int unsigned FREE_DEPTH = PHYS_INT_REGS - 32;
    localparam int unsigned FB         = $clog2(FREE_DEPTH + 1);

    logic [PHYS_REG_BITS-1:0] spec_rat [32];
    logic [PHYS_REG_BITS-1:0] arch_rat [32];
    logic [FREE_DEPTH-1:0][PHYS_REG_BITS-1:0] free_fifo;

    function automatic logic [FREE_DEPTH-1:0][PHYS_REG_BITS-1:0] free_init();
        logic [FREE_DEPTH-1:0][PHYS_REG_BITS-1:0] r;
        for (int f = 0; f < FREE_DEPTH; f++) r[f] = PHYS_REG_BITS'(f + 32);
        return r;
    endfunction
    logic [FB-1:0]            fl_head, fl_chead, fl_tail, fl_count;

    function automatic logic [FB-1:0] fl_add(input logic [FB-1:0] p, input int unsigned n);
        int unsigned s;
        s = int'(p) + n;
        if (s >= FREE_DEPTH) s = s - FREE_DEPTH;
        return FB'(s);
    endfunction

    function automatic logic needs_iq(input uop_class_e c);
        return !(c inside {C_ECALL, C_EBREAK, C_MRET, C_SRET, C_SFENCE, C_FENCE, C_FENCEI, C_WFI, C_ILLEGAL, C_IWALK});
    endfunction

    // ---------------- combinational rename ----------------
    int unsigned n_valid, n_iq, n_alloc;

    always_comb begin
        logic [PHYS_REG_BITS-1:0] t_rat [32];
        for (int r = 0; r < 32; r++) t_rat[r] = spec_rat[r];
        n_valid = 0;
        n_iq    = 0;
        n_alloc = 0;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            disp_uop_o[i]     = uops_i[i];
            disp_iq_o[i]      = uops_i[i].valid && needs_iq(uops_i[i].cls);
            disp_prs1_o[i]    = uops_i[i].uses_rs1 ? t_rat[uops_i[i].rs1] : '0;
            disp_prs2_o[i]    = uops_i[i].uses_rs2 ? t_rat[uops_i[i].rs2] : '0;
            disp_old_prd_o[i] = t_rat[uops_i[i].rd];
            disp_prd_o[i]     = '0;
            if (uops_i[i].valid) begin
                n_valid = n_valid + 1;
                if (disp_iq_o[i]) n_iq = n_iq + 1;
                if (uops_i[i].uses_rd) begin
                    disp_prd_o[i]         = free_fifo[fl_add(fl_head, n_alloc)];
                    t_rat[uops_i[i].rd]   = disp_prd_o[i];
                    n_alloc               = n_alloc + 1;
                end
            end
        end
        accept_o = !flush_i &&
                   (n_valid <= int'(rob_space_i)) &&
                   (n_iq    <= int'(iq_space_i)) &&
                   (n_alloc <= int'(fl_count));
        for (int i = 0; i < DECODE_WIDTH; i++)
            disp_valid_o[i] = accept_o && uops_i[i].valid;
    end

    // ---------------- state ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int r = 0; r < 32; r++) begin
                spec_rat[r] <= PHYS_REG_BITS'(r);
                arch_rat[r] <= PHYS_REG_BITS'(r);
            end
            free_fifo <= free_init();
            fl_head  <= '0;
            fl_chead <= '0;
            fl_tail  <= '0;
            fl_count <= FB'(FREE_DEPTH);
        end else begin
            logic [PHYS_REG_BITS-1:0] a_rat [32];
            logic [FB-1:0]            tail, chead;
            int unsigned              freed;

            for (int r = 0; r < 32; r++) a_rat[r] = arch_rat[r];
            tail  = fl_tail;
            chead = fl_chead;
            freed = 0;
            for (int c = 0; c < DECODE_WIDTH; c++) begin
                if (commit_valid_i[c] && commit_has_rd_i[c]) begin
                    a_rat[commit_rd_i[c]] = commit_prd_i[c];
                    free_fifo[tail]      <= commit_old_prd_i[c];
                    tail  = fl_add(tail, 1);
                    chead = fl_add(chead, 1);
                    freed = freed + 1;
                end
            end
            for (int r = 0; r < 32; r++) arch_rat[r] <= a_rat[r];
            fl_tail  <= tail;
            fl_chead <= chead;

            if (flush_i) begin
                for (int r = 0; r < 32; r++) spec_rat[r] <= a_rat[r];
                fl_head  <= chead;
                fl_count <= FB'(FREE_DEPTH);
            end else begin
                if (accept_o) begin
                    for (int i = 0; i < DECODE_WIDTH; i++)
                        if (uops_i[i].valid && uops_i[i].uses_rd)
                            spec_rat[uops_i[i].rd] <= disp_prd_o[i];
                    fl_head <= fl_add(fl_head, accept_o ? n_alloc : 0);
                end
                fl_count <= FB'(int'(fl_count) - (accept_o ? n_alloc : 0) + freed);
            end
        end
    end

endmodule : rename_10wide
