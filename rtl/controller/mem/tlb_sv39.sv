// Sv39 translation lookaside buffer, shared by instruction fetch and the ROB
// head. Fully associative, NUM_ENTRIES entries, round-robin replacement, 4 KB,
// 2 MB and 1 GB pages. No ASIDs (satp.ASID is read-only zero), so SFENCE.VMA
// and satp writes flush every entry. Entries are filled only by the page-table
// walker in the ROB, and only from leaf PTEs that passed the walker's checks.
//
// Each port returns the physical page number for the 4 KB page that contains
// the looked-up address (superpage offsets already merged in) and the leaf
// PTE's flag bits {D, A, G, U, X, W, R, V}. Permission checks are done by the
// user with riscv_mclass_pkg::pte_allows.
/* verilator lint_off UNUSEDSIGNAL */
module tlb_sv39 #(
    parameter int unsigned NUM_ENTRIES = 16
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        flush_i,

    // fetch port
    input  logic [63:0] a_va_i,
    output logic        a_hit_o,
    output logic [43:0] a_ppn_o,
    output logic [7:0]  a_perm_o,

    // fetch port for pc + 2 (a 32-bit instruction that crosses a page)
    input  logic [63:0] c_va_i,
    output logic        c_hit_o,
    output logic [43:0] c_ppn_o,
    output logic [7:0]  c_perm_o,

    // ROB-head port
    input  logic [63:0] b_va_i,
    output logic        b_hit_o,
    output logic [43:0] b_ppn_o,
    output logic [7:0]  b_perm_o,

    // fill from the page-table walker
    input  logic        fill_i,
    input  logic [63:0] fill_va_i,
    input  logic [1:0]  fill_lvl_i,     // 0: 4 KB, 1: 2 MB, 2: 1 GB
    input  logic [43:0] fill_ppn_i,     // the leaf PTE's PPN
    input  logic [7:0]  fill_perm_i
);

    localparam int unsigned IB = (NUM_ENTRIES > 1) ? $clog2(NUM_ENTRIES) : 1;

    logic [NUM_ENTRIES-1:0] valid;
    logic [26:0]            vpn  [NUM_ENTRIES];
    logic [1:0]             lvl  [NUM_ENTRIES];
    logic [43:0]            ppn  [NUM_ENTRIES];
    logic [7:0]             perm [NUM_ENTRIES];
    logic [IB-1:0]          victim;

    function automatic logic match(input int unsigned e, input logic [63:0] va);
        logic m2, m1, m0;
        m2 = vpn[e][26:18] == va[38:30];
        m1 = vpn[e][17:9]  == va[29:21];
        m0 = vpn[e][8:0]   == va[20:12];
        return valid[e] && m2 && (lvl[e] == 2'd2 || (m1 && (lvl[e] == 2'd1 || m0)));
    endfunction

    function automatic logic [43:0] page(input int unsigned e, input logic [63:0] va);
        case (lvl[e])
            2'd2:    return {ppn[e][43:18], va[29:12]};
            2'd1:    return {ppn[e][43:9], va[20:12]};
            default: return ppn[e];
        endcase
    endfunction

    always_comb begin
        a_hit_o  = 1'b0;
        a_ppn_o  = '0;
        a_perm_o = '0;
        b_hit_o  = 1'b0;
        b_ppn_o  = '0;
        b_perm_o = '0;
        c_hit_o  = 1'b0;
        c_ppn_o  = '0;
        c_perm_o = '0;
        for (int unsigned e = 0; e < NUM_ENTRIES; e++) begin
            if (!a_hit_o && match(e, a_va_i)) begin
                a_hit_o  = 1'b1;
                a_ppn_o  = page(e, a_va_i);
                a_perm_o = perm[e];
            end
            if (!c_hit_o && match(e, c_va_i)) begin
                c_hit_o  = 1'b1;
                c_ppn_o  = page(e, c_va_i);
                c_perm_o = perm[e];
            end
            if (!b_hit_o && match(e, b_va_i)) begin
                b_hit_o  = 1'b1;
                b_ppn_o  = page(e, b_va_i);
                b_perm_o = perm[e];
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid  <= '0;
            victim <= '0;
            for (int e = 0; e < NUM_ENTRIES; e++) begin
                vpn[e]  <= '0;
                lvl[e]  <= '0;
                ppn[e]  <= '0;
                perm[e] <= '0;
            end
        end else if (flush_i) begin
            valid <= '0;
        end else if (fill_i) begin
            valid[victim] <= 1'b1;
            vpn[victim]   <= fill_va_i[38:12];
            lvl[victim]   <= fill_lvl_i;
            ppn[victim]   <= fill_ppn_i;
            perm[victim]  <= fill_perm_i;
            victim        <= (int'(victim) == NUM_ENTRIES - 1) ? '0 : victim + IB'(1);
        end
    end

endmodule : tlb_sv39
/* verilator lint_on UNUSEDSIGNAL */
