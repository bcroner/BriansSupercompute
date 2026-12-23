// Platform-level interrupt controller, register-compatible with the SiFive
// PLIC ("sifive,plic-1.0.0" / "riscv,plic0") that Linux and OpenSBI drive.
//
//   0x00_0000 + 4*id        source priority (0-7; 0 = never interrupts)
//   0x00_1000               pending bits, ids 0-31
//   0x00_2000 + 0x80*ctx    enable bits, ids 0-31
//   0x20_0000 + 0x1000*ctx  priority threshold
//   0x20_0004 + 0x1000*ctx  claim (read) / complete (write)
//
// Sources 1..NSRC are level-triggered. Two contexts per hart: 2h is the hart's
// M mode (meip_o[h]), 2h+1 its S mode (seip_o[h]). A source becomes pending
// while its line is high and it is not being serviced; a claim returns the
// highest-priority pending enabled source above the context's threshold
// (lowest id on ties), clears its pending bit, and holds it until completed.
//
// Bus side: as uart16550 (one doubleword access per cycle with byte lanes).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off WIDTHTRUNC */
module plic #(
    parameter int unsigned NSRC  = 31,
    parameter int unsigned NHART = 4
)(
    input  logic             clk,
    input  logic             rst_n,

    input  logic             req_i,
    input  logic             we_i,
    input  logic [25:0]      off_i,      // doubleword-aligned offset in the 64 MB window
    input  logic [63:0]      wdata_i,
    input  logic [7:0]       mask_i,
    output logic [63:0]      rdata_o,

    input  logic [NSRC:1]    src_i,
    output logic [NHART-1:0] meip_o,
    output logic [NHART-1:0] seip_o
);

    localparam int unsigned NCTX = 2 * NHART;

    logic [2:0]  prio [NSRC+1];
    logic [31:0] pend, busy;
    logic [31:0] en   [NCTX];
    logic [2:0]  thr  [NCTX];
    logic [5:0]  claim_id [NCTX];

    // best claimable source per context
    always_comb begin
        for (int c = 0; c < NCTX; c++) begin
            logic [2:0] best;
            best        = '0;
            claim_id[c] = '0;
            for (int id = 1; id <= NSRC; id++)
                if (pend[id] && en[c][id] && prio[id] > thr[c] && prio[id] > best) begin
                    best        = prio[id];
                    claim_id[c] = 6'(id);
                end
        end
        for (int h = 0; h < NHART; h++) begin
            meip_o[h] = claim_id[2*h]     != '0;
            seip_o[h] = claim_id[2*h + 1] != '0;
        end
    end

    function automatic logic [31:0] rd32(input logic [25:0] o);
        if (o < 26'h1000)                                  return (o[11:2] <= 10'(NSRC)) ? 32'(prio[o[11:2]]) : 32'd0;
        if (o == 26'h1000)                                 return pend;
        if (o >= 26'h2000 && o < 26'h2000 + 26'(26'h80 * NCTX) && o[6:0] == '0)
                                                           return en[(o - 26'h2000) >> 7];
        if (o >= 26'h20_0000 && o < 26'h20_0000 + 26'(26'h1000 * NCTX)) begin
            if (o[11:0] == 12'h000) return 32'(thr[(o - 26'h20_0000) >> 12]);
            if (o[11:0] == 12'h004) return 32'(claim_id[(o - 26'h20_0000) >> 12]);
        end
        return 32'd0;
    endfunction

    assign rdata_o = {rd32(off_i + 26'd4), rd32(off_i)};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pend <= '0;
            busy <= '0;
            for (int id = 0; id <= NSRC; id++) prio[id] <= '0;
            for (int c = 0; c < NCTX; c++) begin
                en[c]  <= '0;
                thr[c] <= '0;
            end
        end else begin
            logic [31:0] p, b;
            p = pend;
            b = busy;
            for (int id = 1; id <= NSRC; id++)                 // gateways
                if (src_i[id] && !b[id]) p[id] = 1'b1;
            if (req_i) begin
                for (int half = 0; half < 2; half++) begin
                    logic [25:0] o;
                    logic [31:0] d;
                    logic        hit;
                    o   = off_i + 26'(4 * half);
                    d   = wdata_i[32*half +: 32];
                    hit = mask_i[4*half];
                    if (o >= 26'h20_0000 && o < 26'h20_0000 + 26'(26'h1000 * NCTX) && o[11:0] == 12'h004 && hit) begin
                        logic [5:0] cid;
                        cid = claim_id[(o - 26'h20_0000) >> 12];
                        if (!we_i && cid != '0) begin          // claim
                            p[cid] = 1'b0;
                            b[cid] = 1'b1;
                        end
                        if (we_i && d[5:0] != '0 && d[5:0] <= 6'(NSRC)) b[d[5:0]] = 1'b0;   // complete
                    end
                    if (we_i && hit) begin
                        if (o < 26'h1000 && o[11:2] != '0 && o[11:2] <= 10'(NSRC)) prio[o[11:2]] <= d[2:0];
                        if (o >= 26'h2000 && o < 26'h2000 + 26'(26'h80 * NCTX) && o[6:0] == '0)
                            en[(o - 26'h2000) >> 7] <= d & {{(31-NSRC){1'b0}}, {NSRC{1'b1}}, 1'b0};
                        if (o >= 26'h20_0000 && o < 26'h20_0000 + 26'(26'h1000 * NCTX) && o[11:0] == 12'h000)
                            thr[(o - 26'h20_0000) >> 12] <= d[2:0];
                    end
                end
            end
            pend <= p;
            busy <= b;
        end
    end

endmodule : plic
/* verilator lint_on WIDTHTRUNC */
/* verilator lint_on UNUSEDSIGNAL */
