// SPDX-License-Identifier: CERN-OHL-S-2.0
// One slice of the lane's cache (README section 4): 16 lines of 128 bytes and
// their tags, 2 KB of the lane's 32 KB. This is the part of the lane that is a
// memory: in silicon an SRAM (or register-file) macro, in simulation the
// arrays below, and in synthesis a black box whose bits are counted as SRAM
// (synth/, docs/synthesis.md).
//
// One read port, combinational, a whole line and its tag. Two ways to write,
// never in the same cycle (the slice is idle for the first and filling for
// the second): one doubleword of a line, or a whole line with its tag.
// Reset clears the arrays so that simulation starts from a known state; the
// lane does not depend on it (a line is only read once its valid bit is set).
module lane_line_ram (
    input  logic          clk,
    input  logic          rst_n,
    input  logic [3:0]    rset_i,
    output logic [1023:0] rline_o,
    output logic [48:0]   rtag_o,
    input  logic          ww_en_i,       // one doubleword
    input  logic [3:0]    ww_set_i,
    input  logic [3:0]    ww_idx_i,
    input  logic [63:0]   ww_data_i,
    input  logic          wl_en_i,       // a whole line and its tag
    input  logic [3:0]    wl_set_i,
    input  logic [1023:0] wl_data_i,
    input  logic [48:0]   wl_tag_i
);
    logic [1023:0] data [16];
    logic [48:0]   tag  [16];

    assign rline_o = data[rset_i];
    assign rtag_o  = tag[rset_i];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int k = 0; k < 16; k++) begin data[k] <= '0; tag[k] <= '0; end
        end else begin
            if (ww_en_i) data[ww_set_i][ww_idx_i*64 +: 64] <= ww_data_i;
            if (wl_en_i) begin data[wl_set_i] <= wl_data_i; tag[wl_set_i] <= wl_tag_i; end
        end
    end
endmodule
