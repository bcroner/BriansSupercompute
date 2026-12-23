// TAGE conditional-branch direction predictor.
//
// A bimodal base table plus four tagged tables indexed with geometric global
// history lengths (8, 24, 64, 160). The longest-history table with a tag hit
// provides the prediction. History is kept twice: a speculative copy shifted
// at fetch and an architectural copy shifted at retirement. Tables are trained
// at retirement (the oldest retired branch of each cycle), where the
// architectural history equals the history the branch was predicted with, and
// a pipeline flush restores the speculative history from the architectural one.
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module tage_predictor
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    // Prediction for the conditional branch in the current fetch bundle
    input  logic [XLEN-1:0]         pred_pc,
    output logic                    pred_taken,

    // Speculative history update when a fetched conditional branch is accepted
    input  logic                    spec_valid,
    input  logic                    spec_taken,

    // Retired conditional branches, oldest first
    input  logic [DECODE_WIDTH-1:0] cm_valid,
    input  logic [XLEN-1:0]         cm_pc    [DECODE_WIDTH],
    input  logic [DECODE_WIDTH-1:0] cm_taken,

    input  logic                    flush_i
);

    localparam int unsigned BIM_ENTRIES = 1024;
    localparam int unsigned T_ENTRIES   = 512;
    localparam int unsigned TAG_BITS    = 12;
    localparam int unsigned NT          = 4;

    typedef struct packed {
        logic [TAG_BITS-1:0] tag;
        logic [2:0]          ctr;   // >= 4 predicts taken
        logic [1:0]          u;     // usefulness
    } tage_entry_t;

    logic [BIM_ENTRIES-1:0][1:0]  bim;
    logic [NT-1:0][T_ENTRIES-1:0] tvalid;
    tage_entry_t                  tbl [NT][T_ENTRIES];

    logic [GHIST_LEN-1:0] spec_ghist;
    logic [GHIST_LEN-1:0] arch_ghist;

    function automatic int unsigned hist_len(input int t);
        case (t)
            0:       return 8;
            1:       return 24;
            2:       return 64;
            default: return 160;
        endcase
    endfunction

    function automatic logic [8:0] fold9(input logic [GHIST_LEN-1:0] h, input int unsigned len);
        logic [8:0] f;
        f = '0;
        for (int i = 0; i < GHIST_LEN; i++) if (i < int'(len)) f[i % 9] = f[i % 9] ^ h[i];
        return f;
    endfunction

    function automatic logic [11:0] fold12(input logic [GHIST_LEN-1:0] h, input int unsigned len);
        logic [11:0] f;
        f = '0;
        for (int i = 0; i < GHIST_LEN; i++) if (i < int'(len)) f[i % 12] = f[i % 12] ^ h[i];
        return f;
    endfunction

    function automatic logic [8:0] t_idx(input logic [XLEN-1:0] pc, input logic [GHIST_LEN-1:0] h, input int t);
        return pc[10:2] ^ pc[19:11] ^ fold9(h, hist_len(t));
    endfunction

    function automatic logic [TAG_BITS-1:0] t_tag(input logic [XLEN-1:0] pc, input logic [GHIST_LEN-1:0] h, input int t);
        logic [11:0] f;
        f = fold12(h, hist_len(t));
        return pc[13:2] ^ {f[10:0], 1'b0} ^ f;
    endfunction

    // ---------------- prediction ----------------
    always_comb begin
        pred_taken = bim[pred_pc[11:2]][1];
        for (int t = 0; t < NT; t++) begin
            logic [8:0]          i;
            logic [TAG_BITS-1:0] g;
            i = t_idx(pred_pc, spec_ghist, t);
            g = t_tag(pred_pc, spec_ghist, t);
            if (tvalid[t][i] && tbl[t][i].tag == g) pred_taken = tbl[t][i].ctr[2];
        end
    end

    // ---------------- training (oldest retired conditional branch per cycle) ----------------
    logic                 bim_we;
    logic [9:0]           bim_idx;
    logic [1:0]           bim_val;
    logic [NT-1:0]        tw_en;
    logic [8:0]           tw_idx  [NT];
    tage_entry_t          tw_data [NT];
    logic [NT-1:0]        tv_set;
    logic [GHIST_LEN-1:0] h_next;

    always_comb begin
        logic                found;
        logic [XLEN-1:0]     pc;
        logic                tk;
        logic [8:0]          ix  [NT];
        logic [TAG_BITS-1:0] tg  [NT];
        logic                hit [NT];
        int                  prov;
        logic                prov_pred;
        logic                allocated;
        tage_entry_t         pe;

        allocated = 1'b0;
        pe        = '0;
        // architectural history after this cycle's retired branches
        h_next = arch_ghist;
        found  = 1'b0;
        pc     = '0;
        tk     = 1'b0;
        for (int c = 0; c < DECODE_WIDTH; c++) begin
            if (cm_valid[c]) begin
                if (!found) begin
                    found = 1'b1;
                    pc    = cm_pc[c];
                    tk    = cm_taken[c];
                end
                h_next = {h_next[GHIST_LEN-2:0], cm_taken[c]};
            end
        end

        bim_idx = pc[11:2];
        bim_we  = found;
        bim_val = bim[bim_idx];
        if (tk && bim_val != 2'b11)       bim_val = bim_val + 2'd1;
        else if (!tk && bim_val != 2'b00) bim_val = bim_val - 2'd1;

        prov = -1;
        for (int t = 0; t < NT; t++) begin
            ix[t]      = t_idx(pc, arch_ghist, t);
            tg[t]      = t_tag(pc, arch_ghist, t);
            hit[t]     = tvalid[t][ix[t]] && tbl[t][ix[t]].tag == tg[t];
            tw_idx[t]  = ix[t];
            tw_data[t] = tbl[t][ix[t]];
            tw_en[t]   = 1'b0;
            tv_set[t]  = 1'b0;
            if (hit[t]) prov = t;
        end
        prov_pred = (prov >= 0) ? tbl[prov][ix[prov]].ctr[2] : bim[bim_idx][1];

        if (found && prov >= 0) begin
            pe = tbl[prov][ix[prov]];
            if (tk && pe.ctr != 3'd7)       pe.ctr = pe.ctr + 3'd1;
            else if (!tk && pe.ctr != 3'd0) pe.ctr = pe.ctr - 3'd1;
            if (prov_pred == tk && pe.u != 2'd3)      pe.u = pe.u + 2'd1;
            else if (prov_pred != tk && pe.u != 2'd0) pe.u = pe.u - 2'd1;
            tw_en[prov]   = 1'b1;
            tw_data[prov] = pe;
        end

        // on a misprediction allocate in a longer-history table
        if (found && prov_pred != tk) begin
            for (int t = 0; t < NT; t++) begin
                if (t > prov && !allocated && !hit[t] &&
                    (!tvalid[t][ix[t]] || tbl[t][ix[t]].u == 2'd0)) begin
                    tw_en[t]       = 1'b1;
                    tv_set[t]      = 1'b1;
                    tw_data[t].tag = tg[t];
                    tw_data[t].ctr = tk ? 3'd4 : 3'd3;
                    tw_data[t].u   = 2'd0;
                    allocated      = 1'b1;
                end
            end
            if (!allocated)
                for (int t = 0; t < NT; t++)
                    if (t > prov && tvalid[t][ix[t]] && tbl[t][ix[t]].u != 2'd0) begin
                        tw_en[t]     = 1'b1;
                        tw_data[t].u = tbl[t][ix[t]].u - 2'd1;
                    end
        end
    end

    always_ff @(posedge clk) begin
        for (int t = 0; t < NT; t++)
            if (tw_en[t]) tbl[t][tw_idx[t]] <= tw_data[t];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            spec_ghist <= '0;
            arch_ghist <= '0;
            bim        <= {BIM_ENTRIES{2'b01}};
            tvalid     <= '0;
        end else begin
            if (bim_we) bim[bim_idx] <= bim_val;
            for (int t = 0; t < NT; t++)
                if (tv_set[t]) tvalid[t][tw_idx[t]] <= 1'b1;
            arch_ghist <= h_next;
            if (flush_i)         spec_ghist <= h_next;
            else if (spec_valid) spec_ghist <= {spec_ghist[GHIST_LEN-2:0], spec_taken};
        end
    end

endmodule : tage_predictor
/* verilator lint_on UNUSEDSIGNAL */
