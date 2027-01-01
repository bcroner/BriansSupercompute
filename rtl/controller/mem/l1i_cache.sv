// A controller's L1 instruction cache (spec 5.1): direct-mapped, 64-byte lines,
// 8 KB. Vendored from BriansChip (rtl/cpu/l1i_cache.sv; rtl/controller/VENDOR.md),
// with a fetch request valid so nothing is refilled from an address that
// translation or PMP does not allow.
//
// Fetch side (combinational): the words from the word-aligned fetch_addr_i
// to the end of its line, at most DECODE_WIDTH + 1 of them (words_o says how
// many), with ready_o = hit. A second lookup, addr2_i, supplies one word for
// the upper half of an instruction that continues into the next line or page
// (ready2_o = hit), when the core asks for it (req2_i). On a miss the line is
// requested on the tile bus (held until granted) and installed when it
// arrives; fetch waits. The main lookup's miss goes first. Every address is
// cacheable; the bus answers a line outside memory with zeros.
//
// Coherence: a store snoop or a line invalidation to a cached line removes
// it, and a refill that such a write touches while in flight is not installed.
// So code written by any controller or lane of the unit is fetched fresh
// afterwards.
/* verilator lint_off UNUSEDSIGNAL */   // low address bits of the line-granular inputs
module l1i_cache
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned LINES = 128          // 8 KB
)(
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic                    fetch_req_i,
    input  logic [XLEN-1:0]         fetch_addr_i,
    output logic [31:0]             rdata_o  [DECODE_WIDTH+1],
    output logic                    ready_o,
    output logic [$clog2(DECODE_WIDTH+2)-1:0] words_o,
    input  logic [XLEN-1:0]         addr2_i,
    input  logic                    req2_i,
    output logic [31:0]             rdata2_o,
    output logic                    ready2_o,

    output logic                    bus_req_o,
    output logic [63:0]             bus_addr_o,
    input  logic                    bus_gnt_i,
    input  logic [511:0]            bus_rline_i,

    input  logic                    snoop_valid_i,
    input  logic [63:0]             snoop_addr_i,
    input  logic                    inval_valid_i,
    input  logic [63:0]             inval_addr_i
);
    localparam int unsigned IB = $clog2(LINES);
    localparam int unsigned TB = 64 - 6 - IB;
    localparam int unsigned CW = $clog2(DECODE_WIDTH + 2);

    logic [LINES-1:0] valid;
    logic [TB-1:0]    tag  [LINES];
    logic [511:0]     data [LINES];

    wire [IB-1:0] idx  = fetch_addr_i[6 +: IB];
    wire [TB-1:0] atg  = fetch_addr_i[63 -: TB];
    wire          hit  = valid[idx] && tag[idx] == atg;
    wire [IB-1:0] idx2 = addr2_i[6 +: IB];
    wire          hit2 = valid[idx2] && tag[idx2] == addr2_i[63 -: TB];

    always_comb begin
        int unsigned w0, left;
        w0      = 32'(fetch_addr_i[5:2]);       // first 32-bit word in the line
        left    = 16 - w0;
        words_o = CW'(left < DECODE_WIDTH + 1 ? left : DECODE_WIDTH + 1);
        for (int i = 0; i < int'(DECODE_WIDTH) + 1; i++)
            rdata_o[i] = (w0 + 32'(i) < 16) ? data[idx][(w0 + 32'(i)) * 32 +: 32] : 32'h0000_0013;
        rdata2_o = data[idx2][32'(addr2_i[5:2]) * 32 +: 32];
    end
    assign ready_o  = hit;
    assign ready2_o = hit2;

    // refill in flight
    logic        pend, poison;
    logic [63:0] p_addr;
    wire  [63:0] miss_addr = !hit ? {fetch_addr_i[63:6], 6'd0} : {addr2_i[63:6], 6'd0};
    wire         miss      = fetch_req_i && (!hit || (req2_i && !hit2));
    assign bus_req_o  = pend || miss;
    assign bus_addr_o = pend ? p_addr : miss_addr;
    wire touch = (snoop_valid_i && snoop_addr_i[63:6] == bus_addr_o[63:6]) ||
                 (inval_valid_i && inval_addr_i[63:6] == bus_addr_o[63:6]);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid  <= '0;
            pend   <= 1'b0;
            poison <= 1'b0;
            p_addr <= '0;
        end else begin
            if (bus_req_o && bus_gnt_i) begin
                pend   <= 1'b0;
                poison <= 1'b0;
                if (!(pend && poison) && !touch) begin
                    valid[bus_addr_o[6 +: IB]] <= 1'b1;
                    tag[bus_addr_o[6 +: IB]]   <= bus_addr_o[63 -: TB];
                    data[bus_addr_o[6 +: IB]]  <= bus_rline_i;
                end
            end else if (bus_req_o) begin
                if (!pend) begin
                    pend   <= 1'b1;
                    p_addr <= miss_addr;
                end
                if (touch) poison <= 1'b1;
            end
            if (snoop_valid_i && valid[snoop_addr_i[6 +: IB]] && tag[snoop_addr_i[6 +: IB]] == snoop_addr_i[63 -: TB])
                valid[snoop_addr_i[6 +: IB]] <= 1'b0;
            if (inval_valid_i && valid[inval_addr_i[6 +: IB]] && tag[inval_addr_i[6 +: IB]] == inval_addr_i[63 -: TB])
                valid[inval_addr_i[6 +: IB]] <= 1'b0;
        end
    end
endmodule : l1i_cache
/* verilator lint_on UNUSEDSIGNAL */
