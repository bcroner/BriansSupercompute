// Memories that stay memories: every $mem_v2 cell Yosys has inferred and that
// synth/run.sh has not mapped to flip-flops becomes one SRAM_BB, a black box
// with the same ports. The logic around it is kept (its address, enable and
// write-data logic drive the box; its read data comes out of it), and its bits
// are counted as SRAM, not as flip-flops and multiplexers.
(* techmap_celltype = "$mem_v2" *)
module _mem_to_sram_bb_ (RD_CLK, RD_EN, RD_ARST, RD_SRST, RD_ADDR, RD_DATA, WR_CLK, WR_EN, WR_ADDR, WR_DATA);
    parameter MEMID = "";
    parameter signed SIZE = 4;
    parameter signed OFFSET = 0;
    parameter signed ABITS = 2;
    parameter signed WIDTH = 8;
    parameter signed INIT = 1'bx;
    parameter signed RD_PORTS = 1;
    parameter RD_CLK_ENABLE = 1'b1;
    parameter RD_CLK_POLARITY = 1'b1;
    parameter RD_TRANSPARENCY_MASK = 1'b0;
    parameter RD_COLLISION_X_MASK = 1'b0;
    parameter RD_WIDE_CONTINUATION = 1'b0;
    parameter RD_CE_OVER_SRST = 1'b0;
    parameter RD_ARST_VALUE = 1'b0;
    parameter RD_SRST_VALUE = 1'b0;
    parameter RD_INIT_VALUE = 1'b0;
    parameter signed WR_PORTS = 1;
    parameter WR_CLK_ENABLE = 1'b1;
    parameter WR_CLK_POLARITY = 1'b1;
    parameter WR_PRIORITY_MASK = 1'b0;
    parameter WR_WIDE_CONTINUATION = 1'b0;
    input  [RD_PORTS-1:0] RD_CLK, RD_EN, RD_ARST, RD_SRST;
    input  [RD_PORTS*ABITS-1:0] RD_ADDR;
    output [RD_PORTS*WIDTH-1:0] RD_DATA;
    input  [WR_PORTS-1:0] WR_CLK;
    input  [WR_PORTS*WIDTH-1:0] WR_EN;
    input  [WR_PORTS*ABITS-1:0] WR_ADDR;
    input  [WR_PORTS*WIDTH-1:0] WR_DATA;
    SRAM_BB #(.SIZE(SIZE), .ABITS(ABITS), .WIDTH(WIDTH), .RD_PORTS(RD_PORTS), .WR_PORTS(WR_PORTS)) _TECHMAP_REPLACE_ (
        .RD_CLK(RD_CLK), .RD_EN(RD_EN), .RD_ADDR(RD_ADDR), .RD_DATA(RD_DATA),
        .WR_CLK(WR_CLK), .WR_EN(WR_EN), .WR_ADDR(WR_ADDR), .WR_DATA(WR_DATA));
endmodule

(* blackbox *)
module SRAM_BB (RD_CLK, RD_EN, RD_ADDR, RD_DATA, WR_CLK, WR_EN, WR_ADDR, WR_DATA);
    parameter signed SIZE = 4;
    parameter signed ABITS = 2;
    parameter signed WIDTH = 8;
    parameter signed RD_PORTS = 1;
    parameter signed WR_PORTS = 1;
    input  [RD_PORTS-1:0] RD_CLK, RD_EN;
    input  [RD_PORTS*ABITS-1:0] RD_ADDR;
    output [RD_PORTS*WIDTH-1:0] RD_DATA;
    input  [WR_PORTS-1:0] WR_CLK;
    input  [WR_PORTS*WIDTH-1:0] WR_EN;
    input  [WR_PORTS*ABITS-1:0] WR_ADDR;
    input  [WR_PORTS*WIDTH-1:0] WR_DATA;
endmodule
