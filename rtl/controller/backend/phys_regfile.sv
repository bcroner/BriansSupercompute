// Physical integer register file. Register 0 is the constant zero that x0 is
// permanently mapped to; it is never allocated and never written.
module phys_regfile
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NREAD  = 2,
    parameter int unsigned NWRITE = 1
)(
    input  logic                     clk,
    input  logic                     rst_n,
    input  logic [PHYS_REG_BITS-1:0] raddr_i [NREAD],
    output logic [XLEN-1:0]          rdata_o [NREAD],
    input  logic [NWRITE-1:0]        we_i,
    input  logic [PHYS_REG_BITS-1:0] waddr_i [NWRITE],
    input  logic [XLEN-1:0]          wdata_i [NWRITE]
);

    logic [XLEN-1:0] regs [PHYS_INT_REGS];

    always_comb
        for (int r = 0; r < NREAD; r++) rdata_o[r] = regs[raddr_i[r]];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int p = 0; p < 32; p++) regs[p] <= '0;  // x0..x31 start at zero
        end else begin
            for (int w = 0; w < NWRITE; w++)
                if (we_i[w] && waddr_i[w] != '0) regs[waddr_i[w]] <= wdata_i[w];
        end
    end

endmodule : phys_regfile
