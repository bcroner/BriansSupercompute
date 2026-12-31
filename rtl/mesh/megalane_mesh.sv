// Mega-lanes and the unit mesh (spec section 6.1-6.2).
//
// The NUM_UNITS units sit on a grid of rows of ROW_UNITS (16 x 16 on the die);
// unit u is at row u / ROW_UNITS, column u % ROW_UNITS. Each row is a mega-lane.
//
// Mega-lane cache: one slice of SLICE_LINES 128-byte lines beside every unit
// (2048 lines = 256 KB on the die, 4 MB per row). It caches the die's HBM for
// the units of its row and is line-interleaved like a lane:
//
//     line = a >> 7;  home = line % ROW_UNITS;  set = (line / ROW_UNITS) % SLICE_LINES
//
// so every line has exactly one home in the row. Slices are direct mapped,
// write-back and write-allocate. There is no coherence between rows, nor with
// the edge ports below: software cleans (writes back) or flushes (writes back
// and invalidates) a line with the CLEAN and FLUSH operations, as between lanes.
//
// Ports, all word-granular, each holding its request until rsp_o pulses:
//   * one per unit: RD / WR (8-byte word, byte mask) / CLEAN / FLUSH on the
//     unit's row cache;
//   * NEDGE edge ports (the host cluster and the die-controller cluster), on the
//     mesh edge: RD / WR go straight to HBM, past the row caches; CLEAN and
//     FLUSH answer at once.
//
// Timing is a hop model of XY routing, not a router microarchitecture: a unit
// request travels |col - home col| hops to its home slice and back (HOP_LAT each),
// plus SLICE_LAT for the slice; a row's miss or write-back crosses row + 1 column
// hops to the HBM ports on the bottom edge. Each row serves one request at a
// time (its row links), so rows work in parallel and units in a row queue
// round robin. The edge ports sit row hops away from HBM like row 0.
/* verilator lint_off UNUSEDSIGNAL */  // byte offsets of word addresses, loop temporaries
module megalane_mesh #(
    parameter int unsigned NUM_UNITS   = 4,
    parameter int unsigned ROW_UNITS   = 16,
    parameter int unsigned NEDGE       = 2,
    parameter int unsigned SLICE_LINES = 2048,
    parameter int unsigned HOP_LAT     = 1,
    parameter int unsigned SLICE_LAT   = 2,
    parameter int unsigned HBM_LAT     = 24,
    parameter int unsigned HBM_SIM_MB  = 16,
    parameter logic [35:0] HBM_PART_BASE = 36'h8_0000_0000,   // simulation backs PSIM_MB from here too
    parameter int unsigned HBM_PSIM_MB = 1
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // unit ports
    input  logic [NUM_UNITS-1:0]    u_req_i,
    input  logic [1:0]              u_op_i    [NUM_UNITS],
    input  logic [35:0]             u_addr_i  [NUM_UNITS],
    input  logic [63:0]             u_wdata_i [NUM_UNITS],
    input  logic [7:0]              u_wmask_i [NUM_UNITS],
    output logic [NUM_UNITS-1:0]    u_rsp_o,
    output logic [63:0]             u_rdata_o [NUM_UNITS],
    // edge ports
    input  logic [NEDGE-1:0]        e_req_i,
    input  logic [1:0]              e_op_i    [NEDGE],
    input  logic [35:0]             e_addr_i  [NEDGE],
    input  logic [63:0]             e_wdata_i [NEDGE],
    input  logic [7:0]              e_wmask_i [NEDGE],
    output logic [NEDGE-1:0]        e_rsp_o,
    output logic [63:0]             e_rdata_o [NEDGE],
    // HBM preload (testbench)
    input  logic                    hbm_load_en_i,
    input  logic [35:0]             hbm_load_addr_i,
    input  logic [63:0]             hbm_load_data_i,
    // telemetry
    output logic [63:0]             ml_hits_o,
    output logic [63:0]             ml_misses_o,
    output logic [63:0]             ml_writebacks_o,
    output logic [63:0]             hbm_reads_o,
    output logic [63:0]             hbm_writes_o,
    output logic [63:0]             hbm_oob_o
);
    localparam logic [1:0] OP_RD = 2'd0, OP_WR = 2'd1, OP_FLUSH = 2'd3;   // 2'd2 is CLEAN

    localparam int unsigned RW    = (NUM_UNITS < ROW_UNITS) ? NUM_UNITS : ROW_UNITS;   // units per row
    localparam int unsigned ROWS  = (NUM_UNITS + RW - 1) / RW;
    localparam int unsigned HB    = (RW > 1) ? $clog2(RW) : 0;          // home bits
    localparam int unsigned SB    = $clog2(SLICE_LINES);               // set bits
    localparam int unsigned TB    = 29 - HB - SB;                      // tag bits (36-bit address, 29-bit line)
    localparam int unsigned RUB   = (RW > 1) ? $clog2(RW) : 1;
    localparam int unsigned NPORT = ROWS + NEDGE;
    localparam int unsigned CNTB  = 8;

    // synthesis-time checks
    if ((RW & (RW - 1)) != 0) begin : g_chk_rw
        $error("ROW_UNITS (and NUM_UNITS below it) must be a power of two");
    end
    if (NUM_UNITS % RW != 0) begin : g_chk_rows
        $error("NUM_UNITS must be a multiple of ROW_UNITS");
    end
    if ((SLICE_LINES & (SLICE_LINES - 1)) != 0) begin : g_chk_lines
        $error("SLICE_LINES must be a power of two");
    end

    // ---------------- HBM ----------------
    logic [NPORT-1:0] h_req, h_we, h_ready;
    logic [35:0]      h_addr  [NPORT];
    logic [1023:0]    h_wdata [NPORT];
    logic [127:0]     h_wmask [NPORT];
    logic [1023:0]    h_rdata [NPORT];

    hbm3 #(.NPORT(NPORT), .LAT(HBM_LAT), .SIM_MB(HBM_SIM_MB), .PART_BASE(HBM_PART_BASE), .PSIM_MB(HBM_PSIM_MB)) u_hbm (
        .clk(clk), .rst_n(rst_n),
        .req_i(h_req), .we_i(h_we), .addr_i(h_addr), .wdata_i(h_wdata), .wmask_i(h_wmask),
        .ready_o(h_ready), .rdata_o(h_rdata),
        .load_en_i(hbm_load_en_i), .load_addr_i(hbm_load_addr_i), .load_data_i(hbm_load_data_i),
        .reads_o(hbm_reads_o), .writes_o(hbm_writes_o), .oob_o(hbm_oob_o)
    );

    function automatic int unsigned absdiff(input int unsigned a, input int unsigned b);
        return (a > b) ? a - b : b - a;
    endfunction

    // ---------------- one controller per row, with the row's slices ----------------
    typedef enum logic [2:0] { R_IDLE, R_GO, R_WB, R_FILL, R_BACK } rst_t;

    logic [63:0] hits_r [ROWS];
    logic [63:0] miss_r [ROWS];
    logic [63:0] wb_r   [ROWS];

    genvar gr;
    generate
        for (gr = 0; gr < ROWS; gr++) begin : gen_row
            localparam int unsigned BASE = gr * RW;
            localparam int unsigned COLH = (gr + 1) * HOP_LAT;   // column hops to the HBM edge

            logic [1023:0]   c_data  [RW][SLICE_LINES];
            logic [TB-1:0]   c_tag   [RW][SLICE_LINES];
            logic [RW-1:0][SLICE_LINES-1:0] c_vld, c_dirty;

            rst_t            st;
            logic [RUB-1:0]  cur, rr;
            logic [CNTB-1:0] cnt;
            logic            fill, hreq;
            logic [63:0]     rdata;
            logic [RW-1:0]   rsp_q;
            logic [63:0]     rdq [RW];
            logic [63:0]     hits, miss, wbs;

            // the request being served, decoded
            logic [35:0]     a;
            logic [1:0]      op;
            logic [63:0]     wd;
            logic [7:0]      wm;
            logic [28:0]     line, vline;
            logic [RUB-1:0]  home;
            logic [SB-1:0]   set;
            logic [TB-1:0]   tag;
            logic            hit;
            always_comb begin
                a     = u_addr_i[BASE + int'(cur)];
                op    = u_op_i[BASE + int'(cur)];
                wd    = u_wdata_i[BASE + int'(cur)];
                wm    = u_wmask_i[BASE + int'(cur)];
                line  = a[35:7];
                home  = RUB'(line & 29'(RW - 1));
                set   = SB'(line >> HB);
                tag   = TB'(line >> (HB + SB));
                hit   = c_vld[home][set] && c_tag[home][set] == tag;
                vline = (29'(c_tag[home][set]) << (HB + SB)) | (29'(set) << HB) | 29'(home);
            end

            // HBM port gr: the victim's write-back, or the fill
            assign h_req[gr]   = hreq;
            assign h_we[gr]    = st == R_WB;
            assign h_addr[gr]  = (st == R_WB) ? {vline, 7'd0} : {line, 7'd0};
            assign h_wdata[gr] = c_data[home][set];
            assign h_wmask[gr] = '1;

            for (genvar gc = 0; gc < RW; gc++) begin : gen_rsp
                assign u_rsp_o[BASE + gc]   = rsp_q[gc];
                assign u_rdata_o[BASE + gc] = rdq[gc];
            end
            assign hits_r[gr] = hits;
            assign miss_r[gr] = miss;
            assign wb_r[gr]   = wbs;

            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    st    <= R_IDLE;
                    cur   <= '0;
                    rr    <= '0;
                    cnt   <= '0;
                    fill  <= 1'b0;
                    hreq  <= 1'b0;
                    rdata <= '0;
                    rsp_q <= '0;
                    hits  <= '0;
                    miss  <= '0;
                    wbs   <= '0;
                    for (int c = 0; c < RW; c++) begin
                        c_vld[c]   <= '0;
                        c_dirty[c] <= '0;
                        rdq[c]     <= '0;
                    end
                end else begin
                    rsp_q <= '0;
                    case (st)
                        R_IDLE: begin
                            logic found;
                            found = 1'b0;
                            for (int i = 0; i < RW; i++) begin
                                int unsigned k, h;
                                k = (int'(rr) + i) % RW;
                                h = int'({3'd0, u_addr_i[BASE + k][35:7] & 29'(RW - 1)});
                                // a unit whose response goes out this cycle drops its request next cycle
                                if (!found && u_req_i[BASE + k] && !rsp_q[k]) begin
                                    found = 1'b1;
                                    cur  <= RUB'(k);
                                    cnt  <= CNTB'(absdiff(k, h) * HOP_LAT + SLICE_LAT);
                                    st   <= R_GO;
                                end
                            end
                        end
                        R_GO: begin
                            if (cnt != '0) begin
                                cnt <= cnt - 1'b1;
                            end else if (op == OP_RD || op == OP_WR) begin
                                if (hit) begin
                                    hits <= hits + 64'd1;
                                    if (op == OP_RD) begin
                                        rdata <= c_data[home][set][64 * a[6:3] +: 64];
                                    end else begin
                                        for (int b = 0; b < 8; b++)
                                            if (wm[b]) c_data[home][set][64 * a[6:3] + 8 * b +: 8] <= wd[8*b +: 8];
                                        c_dirty[home][set] <= 1'b1;
                                    end
                                    cnt <= CNTB'(absdiff(int'(cur), int'(home)) * HOP_LAT);
                                    st  <= R_BACK;
                                end else begin
                                    miss <= miss + 64'd1;
                                    fill <= 1'b1;
                                    cnt  <= CNTB'(COLH);
                                    st   <= (c_vld[home][set] && c_dirty[home][set]) ? R_WB : R_FILL;
                                end
                            end else if (hit && c_dirty[home][set]) begin
                                // CLEAN / FLUSH of a dirty line: write it back first
                                fill <= 1'b0;
                                cnt  <= CNTB'(COLH);
                                st   <= R_WB;
                            end else begin
                                if (hit && op == OP_FLUSH) c_vld[home][set] <= 1'b0;
                                cnt <= CNTB'(absdiff(int'(cur), int'(home)) * HOP_LAT);
                                st  <= R_BACK;
                            end
                        end
                        R_WB: begin
                            if (!hreq) begin
                                if (cnt != '0) cnt <= cnt - 1'b1;
                                else           hreq <= 1'b1;
                            end else if (h_ready[gr]) begin
                                hreq               <= 1'b0;
                                wbs                <= wbs + 64'd1;
                                c_dirty[home][set] <= 1'b0;
                                if (fill) begin
                                    st <= R_FILL;                  // already at the HBM edge
                                end else begin
                                    if (op == OP_FLUSH) c_vld[home][set] <= 1'b0;
                                    cnt <= CNTB'(COLH + absdiff(int'(cur), int'(home)) * HOP_LAT);
                                    st  <= R_BACK;
                                end
                            end
                        end
                        R_FILL: begin
                            if (!hreq) begin
                                if (cnt != '0) cnt <= cnt - 1'b1;
                                else           hreq <= 1'b1;
                            end else if (h_ready[gr]) begin
                                logic [1023:0] ld;
                                ld = h_rdata[gr];
                                if (op == OP_WR)
                                    for (int b = 0; b < 8; b++)
                                        if (wm[b]) ld[64 * a[6:3] + 8 * b +: 8] = wd[8*b +: 8];
                                hreq               <= 1'b0;
                                fill               <= 1'b0;
                                c_tag[home][set]   <= tag;
                                c_vld[home][set]   <= 1'b1;
                                c_dirty[home][set] <= op == OP_WR;
                                c_data[home][set]  <= ld;
                                rdata              <= ld[64 * a[6:3] +: 64];
                                cnt                <= CNTB'(COLH + absdiff(int'(cur), int'(home)) * HOP_LAT);
                                st                 <= R_BACK;
                            end
                        end
                        R_BACK: begin
                            if (cnt != '0) begin
                                cnt <= cnt - 1'b1;
                            end else begin
                                rsp_q[cur] <= 1'b1;
                                rdq[cur]   <= rdata;
                                rr         <= RUB'((int'(cur) + 1) % RW);
                                st         <= R_IDLE;
                            end
                        end
                        default: st <= R_IDLE;
                    endcase
                end
            end
        end
    endgenerate

    // ---------------- edge ports: straight to HBM ----------------
    typedef enum logic [1:0] { E_IDLE, E_GO, E_HBM, E_BACK } est_t;

    genvar ge;
    generate
        for (ge = 0; ge < NEDGE; ge++) begin : gen_edge
            localparam int unsigned P = ROWS + ge;
            est_t            st;
            logic [CNTB-1:0] cnt;
            logic            rsp;
            logic [63:0]     rd;

            assign h_req[P]      = st == E_HBM;
            assign h_we[P]       = e_op_i[ge] == OP_WR;
            assign h_addr[P]     = {e_addr_i[ge][35:7], 7'd0};
            assign h_wdata[P]    = {16{e_wdata_i[ge]}};
            assign h_wmask[P]    = 128'(e_wmask_i[ge]) << (8 * e_addr_i[ge][6:3]);
            assign e_rsp_o[ge]   = rsp;
            assign e_rdata_o[ge] = rd;

            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    st  <= E_IDLE;
                    cnt <= '0;
                    rsp <= 1'b0;
                    rd  <= '0;
                end else begin
                    rsp <= 1'b0;
                    case (st)
                        E_IDLE: if (e_req_i[ge] && !rsp) begin
                            if (e_op_i[ge] == OP_RD || e_op_i[ge] == OP_WR) begin
                                cnt <= CNTB'(HOP_LAT);
                                st  <= E_GO;
                            end else begin
                                rsp <= 1'b1;                       // no cache on the edge path
                            end
                        end
                        E_GO:  if (cnt != '0) cnt <= cnt - 1'b1; else st <= E_HBM;
                        E_HBM: if (h_ready[P]) begin
                            rd  <= h_rdata[P][64 * e_addr_i[ge][6:3] +: 64];
                            cnt <= CNTB'(HOP_LAT);
                            st  <= E_BACK;
                        end
                        E_BACK: if (cnt != '0) cnt <= cnt - 1'b1; else begin
                            rsp <= 1'b1;
                            st  <= E_IDLE;
                        end
                        default: st <= E_IDLE;
                    endcase
                end
            end
        end
    endgenerate

    // ---------------- telemetry ----------------
    always_comb begin
        ml_hits_o = '0; ml_misses_o = '0; ml_writebacks_o = '0;
        for (int r = 0; r < ROWS; r++) begin
            ml_hits_o       = ml_hits_o + hits_r[r];
            ml_misses_o     = ml_misses_o + miss_r[r];
            ml_writebacks_o = ml_writebacks_o + wb_r[r];
        end
    end
endmodule : megalane_mesh
/* verilator lint_on UNUSEDSIGNAL */
