// Per-core L1 data cache: direct-mapped, 64-byte lines, write-through with no
// write-allocate. Coherence is kept by write-update snooping: every store
// performed on the cluster bus (by any core) is broadcast and merged into any
// L1 line holding that address, in the same cycle memory is written. Addresses
// outside RAM (MMIO) bypass the cache.
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module l1d_cache
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned     LINES     = 128,
    parameter logic [63:0]     RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0]     RAM_BYTES = 64'h0080_0000,
    parameter logic [63:0]     MEM2_BASE = 64'h1_0000_0000,
    parameter logic [63:0]     MEM2_BYTES = 64'h0
)(
    input  logic          clk,
    input  logic          rst_n,

    // Core side
    input  logic          req_i,
    input  logic          we_i,
    input  logic [63:0]   addr_i,
    input  logic [1:0]    size_i,
    input  logic [63:0]   wdata_i,
    input  logic          amo_i,        // LR, SC or AMO: always performed by the cluster bus
    input  logic [4:0]    amo_f5_i,
    output logic          ready_o,
    output logic [63:0]   rdata_o,      // aligned doubleword containing addr_i

    // Cluster bus
    output logic          bus_req_o,
    output logic          bus_we_o,
    output logic          bus_line_o,   // read a whole 64-byte line
    output logic          bus_amo_o,    // atomic read-modify-write (old value on bus_rdata_i)
    output logic [4:0]    bus_amo_f5_o,
    output logic [63:0]   bus_addr_o,
    output logic [63:0]   bus_wdata_o,  // byte lanes already positioned
    output logic [7:0]    bus_wmask_o,
    input  logic          bus_gnt_i,
    input  logic [63:0]   bus_rdata_i,
    input  logic [511:0]  bus_rline_i,

    // Store snoop broadcast
    input  logic          snoop_valid_i,
    input  logic [63:0]   snoop_addr_i,
    input  logic [63:0]   snoop_wdata_i,
    input  logic [7:0]    snoop_wmask_i
);

    localparam int unsigned IB = $clog2(LINES);
    localparam int unsigned TB = 64 - 6 - IB;

    logic [LINES-1:0] valid;
    logic [TB-1:0] tag   [LINES];
    logic [511:0]  data  [LINES];

    wire [IB-1:0] idx       = addr_i[6 +: IB];
    wire [TB-1:0] atag      = addr_i[63 -: TB];
    wire          cacheable = ((addr_i >= RAM_BASE) && (addr_i < RAM_BASE + RAM_BYTES)) ||
                              ((addr_i >= MEM2_BASE) && (addr_i < MEM2_BASE + MEM2_BYTES));
    wire          hit       = cacheable && valid[idx] && tag[idx] == atag;

    logic [7:0] mask;
    always_comb begin
        case (size_i)
            2'd0:    mask = 8'h01;
            2'd1:    mask = 8'h03;
            2'd2:    mask = 8'h0F;
            default: mask = 8'hFF;
        endcase
        mask = mask << addr_i[2:0];
    end

    always_comb begin
        bus_req_o   = 1'b0;
        bus_we_o    = we_i;
        bus_line_o  = 1'b0;
        bus_amo_o   = 1'b0;
        bus_amo_f5_o = amo_f5_i;
        bus_addr_o  = {addr_i[63:3], 3'b000};
        bus_wdata_o = wdata_i << {addr_i[2:0], 3'b000};
        bus_wmask_o = mask;
        ready_o     = 1'b0;
        rdata_o     = data[idx][addr_i[5:3]*64 +: 64];
        if (req_i) begin
            if (amo_i) begin
                bus_req_o = 1'b1;           // the bus updates every L1 copy through the snoop
                bus_amo_o = 1'b1;
                ready_o   = bus_gnt_i;
                rdata_o   = bus_rdata_i;
            end else if (we_i) begin
                bus_req_o = 1'b1;
                ready_o   = bus_gnt_i;
            end else if (hit) begin
                ready_o = 1'b1;
            end else if (cacheable) begin
                bus_req_o  = 1'b1;          // refill; the load retries next cycle
                bus_line_o = 1'b1;
                bus_addr_o = {addr_i[63:6], 6'd0};
            end else begin
                bus_req_o = 1'b1;           // uncached MMIO read
                ready_o   = bus_gnt_i;
                rdata_o   = bus_rdata_i;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid <= '0;
        end else begin
            if (req_i && !amo_i && !we_i && !hit && cacheable && bus_gnt_i) begin
                valid[idx] <= 1'b1;
                tag[idx]   <= atag;
                data[idx]  <= bus_rline_i;
            end
            if (snoop_valid_i) begin
                logic [IB-1:0] si;
                si = snoop_addr_i[6 +: IB];
                if (valid[si] && tag[si] == snoop_addr_i[63 -: TB])
                    for (int b = 0; b < 8; b++)
                        if (snoop_wmask_i[b])
                            data[si][snoop_addr_i[5:3]*64 + b*8 +: 8] <= snoop_wdata_i[b*8 +: 8];
            end
        end
    end

endmodule : l1d_cache
/* verilator lint_on UNUSEDSIGNAL */
