// A small asynchronous FIFO (gray-code pointers, two-flop synchronisers), for
// a unit's console: its UART is in the unit's clock, the die's registers in the
// die's (spec 5.4 "virtual console", 5.5). A write while full is dropped and
// lost_o is set until the FIFO is next reset. Both sides are reset together by
// the die's reset, not the unit's, so what a unit printed can still be read
// after it is held in reset.
module async_fifo #(
    parameter int unsigned W  = 8,
    parameter int unsigned LG = 4               // 2^LG entries
)(
    input  logic         wclk,
    input  logic         rclk,
    input  logic         rst_n,
    input  logic         push_i,
    input  logic [W-1:0] wdata_i,
    output logic         full_o,
    output logic         lost_o,
    output logic         valid_o,
    output logic [W-1:0] rdata_o,
    input  logic         pop_i
);
    logic [W-1:0] mem [1 << LG];
    logic [LG:0]  wp, wg, rp, rg;               // binary and gray pointers
    logic [LG:0]  wg_s1, wg_s2, rg_s1, rg_s2;   // the other side's, synchronised

    wire do_push = push_i && !full_o;
    wire do_pop  = pop_i && valid_o;
    wire [LG:0] wn = wp + {{LG{1'b0}}, do_push};
    wire [LG:0] rn = rp + {{LG{1'b0}}, do_pop};

    assign full_o  = wg == {~rg_s2[LG:LG-1], rg_s2[LG-2:0]};
    assign valid_o = rg != wg_s2;
    assign rdata_o = mem[rp[LG-1:0]];

    always_ff @(posedge wclk or negedge rst_n) begin
        if (!rst_n) begin
            wp <= '0; wg <= '0; rg_s1 <= '0; rg_s2 <= '0; lost_o <= 1'b0;
        end else begin
            wp    <= wn;
            wg    <= wn ^ (wn >> 1);
            rg_s1 <= rg;
            rg_s2 <= rg_s1;
            if (push_i && full_o) lost_o <= 1'b1;
        end
    end
    always_ff @(posedge wclk) if (do_push) mem[wp[LG-1:0]] <= wdata_i;

    always_ff @(posedge rclk or negedge rst_n) begin
        if (!rst_n) begin
            rp <= '0; rg <= '0; wg_s1 <= '0; wg_s2 <= '0;
        end else begin
            rp    <= rn;
            rg    <= rn ^ (rn >> 1);
            wg_s1 <= wg;
            wg_s2 <= wg_s1;
        end
    end
endmodule : async_fifo
