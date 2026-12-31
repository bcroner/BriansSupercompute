// Behavioral HBM3 for the die (spec section 6.2): 4 stacks behind NPORT line ports.
//
//   * A port moves one 128-byte line per transfer, with a 128-bit byte mask for
//     writes. It holds its request until ready_o pulses; on a read, rdata_o is
//     valid in that cycle (and stays until the port's next transfer).
//   * Line l lives in stack l[1:0] (address bits 8:7), so consecutive lines
//     spread over the 4 stacks. Each stack serves one transfer at a time,
//     round robin over the ports that want it, LAT cycles each.
//   * The die's HBM space is 64 GB; simulation backs the low SIM_MB of it and
//     PSIM_MB from PART_BASE up (the units' partitions). A transfer anywhere
//     else reads zeros, writes nothing and counts in oob_o.
//
// Timing is a latency model (no banks, refresh or row buffers). Bandwidth is
// one line per stack per LAT cycles, which is far below the real 3.3 TB/s;
// this die is meant to work out of lane caches and unit RAM (spec 6.2).
/* verilator lint_off UNUSEDSIGNAL */  // loop temporaries
module hbm3 #(
    parameter int unsigned NPORT  = 2,
    parameter int unsigned LAT    = 24,
    parameter int unsigned SIM_MB = 16,
    parameter logic [35:0] PART_BASE = 36'h8_0000_0000,
    parameter int unsigned PSIM_MB   = 1
)(
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic [NPORT-1:0]     req_i,
    input  logic [NPORT-1:0]     we_i,
    input  logic [35:0]          addr_i  [NPORT],   // byte address in the 64 GB space (line aligned)
    input  logic [1023:0]        wdata_i [NPORT],
    input  logic [127:0]         wmask_i [NPORT],
    output logic [NPORT-1:0]     ready_o,
    output logic [1023:0]        rdata_o [NPORT],
    // testbench preload, one doubleword per cycle
    input  logic                 load_en_i,
    input  logic [35:0]          load_addr_i,
    input  logic [63:0]          load_data_i,
    output logic [63:0]          reads_o,
    output logic [63:0]          writes_o,
    output logic [63:0]          oob_o
);
    localparam int unsigned SLINES = SIM_MB << 13;     // 128-byte lines backed at the bottom
    localparam int unsigned PLINES = PSIM_MB << 13;    // ... and from PART_BASE
    localparam int unsigned LINES  = SLINES + PLINES;
    localparam int unsigned LB    = $clog2(LINES);
    localparam int unsigned PB    = (NPORT > 1) ? $clog2(NPORT) : 1;
    localparam int unsigned CB    = $clog2(LAT + 1);

    logic [1023:0] mem [LINES];
`ifndef SYNTHESIS
    initial for (int i = 0; i < LINES; i++) mem[i] = '0;
`endif

    function automatic logic in_sim(input logic [35:0] a);
        return (a >> 7) < 36'(SLINES) || (a >= PART_BASE && ((a - PART_BASE) >> 7) < 36'(PLINES));
    endfunction
    function automatic logic [LB-1:0] lidx(input logic [35:0] a);
        return (a >= PART_BASE) ? LB'(36'(SLINES) + ((a - PART_BASE) >> 7)) : LB'(a >> 7);
    endfunction

    logic [3:0]    busy;
    logic [PB-1:0] port [4];
    logic [PB-1:0] rr   [4];
    logic [CB-1:0] cnt  [4];
    logic [NPORT-1:0] taken;                // a port is being served by some stack

    always_comb begin
        taken = '0;
        for (int s = 0; s < 4; s++) if (busy[s]) taken[port[s]] = 1'b1;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy     <= '0;
            ready_o  <= '0;
            reads_o  <= '0;
            writes_o <= '0;
            oob_o    <= '0;
            for (int s = 0; s < 4; s++) begin port[s] <= '0; rr[s] <= '0; cnt[s] <= '0; end
            for (int p = 0; p < NPORT; p++) rdata_o[p] <= '0;
        end else begin
            logic [NPORT-1:0] claim;
            claim   = taken;
            ready_o <= '0;
            for (int s = 0; s < 4; s++) begin
                if (!busy[s]) begin
                    logic found;
                    found = 1'b0;
                    for (int i = 0; i < NPORT; i++) begin
                        int unsigned k;
                        k = (int'(rr[s]) + i) % NPORT;
                        // ready_o[k] is still high for a port finishing this cycle: let it drop its request first
                        if (!found && req_i[k] && !claim[k] && !ready_o[k] && addr_i[k][8:7] == 2'(s)) begin
                            found    = 1'b1;
                            claim[k] = 1'b1;
                            busy[s] <= 1'b1;
                            port[s] <= PB'(k);
                            cnt[s]  <= CB'(LAT);
                        end
                    end
                end else if (cnt[s] != '0) begin
                    cnt[s] <= cnt[s] - 1'b1;
                end else begin
                    logic [35:0] a;
                    a = {addr_i[port[s]][35:7], 7'd0};
                    busy[s]          <= 1'b0;
                    rr[s]            <= PB'((int'(port[s]) + 1) % NPORT);
                    ready_o[port[s]] <= 1'b1;
                    if (!in_sim(a)) oob_o <= oob_o + 64'd1;
                    if (we_i[port[s]]) begin
                        writes_o <= writes_o + 64'd1;
                    end else begin
                        reads_o <= reads_o + 64'd1;
                        rdata_o[port[s]] <= in_sim(a) ? mem[lidx(a)] : '0;
                    end
                end
            end
        end
    end

    // memory writes: the stacks finishing a write this cycle, and the preload
    logic          wr_en [4];
    logic [LB-1:0] wr_ln [4];
    logic [1023:0] wr_d  [4];
    always_comb begin
        for (int s = 0; s < 4; s++) begin
            logic [35:0]   a;
            logic [1023:0] d;
            a = {addr_i[port[s]][35:7], 7'd0};
            d = mem[lidx(a)];
            for (int b = 0; b < 128; b++)
                if (wmask_i[port[s]][b]) d[8*b +: 8] = wdata_i[port[s]][8*b +: 8];
            wr_en[s] = busy[s] && cnt[s] == '0 && we_i[port[s]] && in_sim(a);
            wr_ln[s] = lidx(a);
            wr_d[s]  = d;
        end
    end
    always_ff @(posedge clk) begin
        if (load_en_i && in_sim(load_addr_i))
            mem[lidx(load_addr_i)][64 * load_addr_i[6:3] +: 64] <= load_data_i;
        if (wr_en[0]) mem[wr_ln[0]] <= wr_d[0];
        if (wr_en[1]) mem[wr_ln[1]] <= wr_d[1];
        if (wr_en[2]) mem[wr_ln[2]] <= wr_d[2];
        if (wr_en[3]) mem[wr_ln[3]] <= wr_d[3];
    end
endmodule : hbm3
/* verilator lint_on UNUSEDSIGNAL */
