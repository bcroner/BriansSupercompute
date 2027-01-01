// SPDX-License-Identifier: CERN-OHL-S-2.0
// BriansSupercompute lane (README section 4): 16 workers and one shared,
// line-interleaved 32 KB cache.
//
// Cache: 16 slices (one beside each worker) x 16 sets x one 128-byte line,
// direct-mapped. For a byte address a:
//     line = a >> 7,  home slice = line[3:0],  set = line[7:4],  tag = a >> 15
// so each line has exactly one place in the lane and the lane needs no
// coherence protocol inside itself. Lines are write-back; one refill port
// (one whole line per transfer, with a byte mask for writes) connects the lane
// to unit memory.
//
// Requesters: each worker's instruction port and data port, and the lane's
// command engine. A request reaches its home slice at once from the worker
// beside it and after REMOTE_DELAY cycles from any other worker (the
// crossbar). Each slice performs at most one access per cycle, round robin
// among the requests that have arrived; that cycle is when the access takes
// effect. The answer reaches the worker in the next cycle, whatever its
// distance (so accesses complete in the order they take effect).
//
// A miss blocks its slice: the victim is written back if dirty, the line is
// read, and the requester that missed is served next. Atomics, LR and SC
// execute at the home slice; a reservation (one per worker, on an 8-byte
// granule) is cleared by any worker's write to that granule. Pinned lines are
// never evicted; an access that maps to a pinned set with a different line
// goes to unit memory uncached. Cache-block operations from workers act on
// the line if it is present: clean writes back, flush writes back and
// invalidates, inval invalidates (pinned lines are cleaned but stay).
//
// Worker-visible devices (uncached, 0x0200_0000 - 0x0200_FFFF):
//     0x0200_0000 + 4w   MSWI: worker w's software interrupt (bit 0)
//     0x0200_4000 + 8w   MTIMECMP: worker w's timer compare
//     0x0200_BFF8        MTIME (read-only, the unit timebase)
//     0x0200_C000 + 8w   DOORBELL: a write records the value and interrupts
//                        the lane controller (the worker's way to ask for help)
// Other addresses outside the cached ranges answer with an access fault.
//
// Lane controller registers (ctl_*, offsets in the lane's window):
//     0x000 RUN        bit w: worker w runs (0 holds it in reset)
//     0x008 RESET_PC   where workers start
//     0x010 STATUS     bits 15:0 workers asleep in WFI; bit 16 command engine busy
//     0x018 DOORBELL   bits 15:0 pending doorbells (write 1 to clear)
//     0x020 MEIP       bit w: external interrupt to worker w
//     0x028 CMD        start a command: 1 prefetch the line at CMD_ADDR, 2 clean
//                      all, 3 flush all (unpinned), 4 invalidate all (unpinned,
//                      no write-back)
//     0x030 CMD_ADDR
//     0x040-0x058 PIN  256 pin bits, slot = slice * 16 + set
//     0x100 + 8w       DOORBELL value of worker w (read-only)
//     0x200 + 8w       MTIMECMP of worker w
//     0x300 + 8w       MSIP of worker w (bit 0)
// ctl_irq_o: some doorbell is pending.
// Lint: indices are computed in int and narrowed by the select (WIDTH*); block-local
// temporaries of the combinational blocks are assigned before use on every path that
// reads them (Verilator reports them as LATCH); address and index temporaries carry
// bits a given path does not use (UNUSEDSIGNAL).
/* verilator lint_off WIDTHTRUNC */
/* verilator lint_off WIDTHEXPAND */
/* verilator lint_off LATCH */
/* verilator lint_off UNUSEDSIGNAL */
module lane #(
    parameter int unsigned NW           = 16,
    parameter logic [63:0] HART_BASE    = 64'd0,
    parameter int unsigned REMOTE_DELAY = 2,
    parameter logic [63:0] RAM_BASE     = 64'h8000_0000,   // unit RAM
    parameter logic [63:0] RAM_BYTES    = 64'h80_0000,     // 8 MB
    parameter logic [63:0] HBM_BASE     = 64'h1_0000_0000, // this unit's HBM partition
    parameter logic [63:0] HBM_BYTES    = 64'h1000_0000    // 256 MB
)(
    input  logic             clk,
    input  logic             rst_n,
    input  logic [63:0]      mtime_i,
    // refill port to unit memory: one line per transfer, held until ready
    output logic             mem_req_o,
    output logic             mem_we_o,
    output logic [63:0]      mem_addr_o,       // 128-byte aligned
    output logic [1023:0]    mem_wdata_o,
    output logic [127:0]     mem_wmask_o,
    input  logic             mem_ready_i,
    input  logic [1023:0]    mem_rdata_i,
    input  logic             mem_err_i,
    // lane controller register port (answers in the same cycle)
    input  logic             ctl_req_i,
    input  logic             ctl_we_i,
    input  logic [11:0]      ctl_addr_i,
    input  logic [63:0]      ctl_wdata_i,
    output logic [63:0]      ctl_rdata_o,
    output logic             ctl_irq_o,
    // workers' retire traces (for verification)
    output logic [NW-1:0]    rvfi_valid_o,
    output logic [63:0]      rvfi_pc_o        [NW],
    output logic [31:0]      rvfi_insn_o      [NW],
    output logic [NW-1:0]    rvfi_trap_o,
    output logic [NW-1:0]    rvfi_irq_o,
    output logic [63:0]      rvfi_cause_o     [NW],
    output logic [63:0]      rvfi_tval_o      [NW],
    output logic [4:0]       rvfi_rd_o        [NW],
    output logic [63:0]      rvfi_rd_wdata_o  [NW],
    output logic [63:0]      rvfi_mem_addr_o  [NW],
    output logic [7:0]       rvfi_mem_wmask_o [NW],
    output logic [63:0]      rvfi_mem_wdata_o [NW],
    output logic [NW-1:0]    rvfi_mem_amo_o,
    output logic [NW-1:0]    sleep_o
);
    localparam int unsigned NR = 2 * NW + 1;      // requesters: ibus 0..NW-1, dbus NW..2NW-1, engine 2NW
    localparam int unsigned RB = $clog2(NR);
    localparam int unsigned ENG = 2 * NW;

    // =====================================================================
    // Workers
    // =====================================================================
    logic [NW-1:0]  run;
    logic [63:0]    reset_pc;
    logic [NW-1:0]  w_ireq, w_dreq, w_dwe, w_amo, w_cbo;
    logic [63:0]    w_iaddr [NW];
    logic [63:0]    w_daddr [NW];
    logic [63:0]    w_dwdata [NW];
    logic [7:0]     w_dwmask [NW];
    logic [4:0]     w_f5 [NW];
    logic [1:0]     w_cbo_op [NW];
    logic           w_iready [NW];      // per worker: no loop (a worker's request ignores ready)
    logic [NW-1:0]  w_ierr, w_dready, w_derr;
    logic [31:0]    w_irdata [NW];
    logic [63:0]    w_drdata [NW];
    logic [NW-1:0]  w_msip, w_meip;
    logic [63:0]    mtimecmp [NW];

    genvar gw;
    generate
        for (gw = 0; gw < NW; gw++) begin : g_w
            worker_core #(.HARTID(HART_BASE + 64'(gw))) u_core (
                .clk(clk), .rst_n(rst_n && run[gw]), .reset_pc_i(reset_pc),
                .ibus_req_o(w_ireq[gw]), .ibus_addr_o(w_iaddr[gw]), .ibus_ready_i(w_iready[gw]),
                .ibus_rdata_i(w_irdata[gw]), .ibus_err_i(w_ierr[gw]),
                .dbus_req_o(w_dreq[gw]), .dbus_we_o(w_dwe[gw]), .dbus_addr_o(w_daddr[gw]),
                .dbus_wdata_o(w_dwdata[gw]), .dbus_wmask_o(w_dwmask[gw]), .dbus_amo_o(w_amo[gw]),
                .dbus_amo_f5_o(w_f5[gw]), .dbus_cbo_o(w_cbo[gw]), .dbus_cbo_op_o(w_cbo_op[gw]),
                .dbus_ready_i(w_dready[gw]), .dbus_rdata_i(w_drdata[gw]), .dbus_err_i(w_derr[gw]),
                .msip_i(w_msip[gw]), .mtip_i(mtime_i >= mtimecmp[gw]), .meip_i(w_meip[gw]), .mtime_i(mtime_i),
                .sleep_o(sleep_o[gw]),
                .rvfi_valid_o(rvfi_valid_o[gw]), .rvfi_pc_o(rvfi_pc_o[gw]), .rvfi_insn_o(rvfi_insn_o[gw]),
                .rvfi_trap_o(rvfi_trap_o[gw]), .rvfi_irq_o(rvfi_irq_o[gw]), .rvfi_cause_o(rvfi_cause_o[gw]),
                .rvfi_tval_o(rvfi_tval_o[gw]), .rvfi_rd_o(rvfi_rd_o[gw]), .rvfi_rd_wdata_o(rvfi_rd_wdata_o[gw]),
                .rvfi_mem_addr_o(rvfi_mem_addr_o[gw]), .rvfi_mem_wmask_o(rvfi_mem_wmask_o[gw]),
                .rvfi_mem_wdata_o(rvfi_mem_wdata_o[gw]), .rvfi_mem_amo_o(rvfi_mem_amo_o[gw])
            );
        end
    endgenerate

    // =====================================================================
    // Requests, normalized
    // =====================================================================
    typedef enum logic [2:0] { OP_FETCH, OP_READ, OP_WRITE, OP_AMO, OP_CBO, OP_PREFETCH, OP_SLOT } op_e;
    logic [NR-1:0] rq_v;
    op_e           rq_op   [NR];
    logic [63:0]   rq_addr [NR];          // byte address (fetch: word, data: doubleword aligned)
    logic [63:0]   rq_wdata[NR];
    logic [7:0]    rq_wmask[NR];
    logic [4:0]    rq_f5   [NR];
    logic [1:0]    rq_cbo  [NR];          // CBO op; for OP_SLOT: 1 clean, 2 flush, 0 invalidate
    logic [7:0]    rq_slot [NR];          // OP_SLOT: slice * 16 + set
    logic [NR-1:0] rq_cached, rq_dev;
    logic [3:0]    rq_home [NR];
    int unsigned   rq_src  [NR];          // the worker the request comes from (engine: none)

    // command engine signals (defined below)
    logic          eng_v;
    op_e           eng_op;
    logic [63:0]   eng_addr;
    logic [1:0]    eng_slot_op;
    logic [7:0]    eng_slot;

    always_comb begin
        for (int wk = 0; wk < NW; wk++) begin
            rq_v[wk] = w_ireq[wk];          rq_op[wk] = OP_FETCH;  rq_addr[wk] = {w_iaddr[wk][63:2], 2'b00};
            rq_wdata[wk] = '0; rq_wmask[wk] = '0; rq_f5[wk] = '0; rq_cbo[wk] = '0; rq_slot[wk] = '0; rq_src[wk] = wk;
            rq_v[NW+wk] = w_dreq[wk];
            rq_op[NW+wk] = w_cbo[wk] ? OP_CBO : w_amo[wk] ? OP_AMO : w_dwe[wk] ? OP_WRITE : OP_READ;
            rq_addr[NW+wk] = {w_daddr[wk][63:3], 3'b000};
            rq_wdata[NW+wk] = w_dwdata[wk]; rq_wmask[NW+wk] = w_dwmask[wk]; rq_f5[NW+wk] = w_f5[wk];
            rq_cbo[NW+wk] = w_cbo_op[wk]; rq_slot[NW+wk] = '0; rq_src[NW+wk] = wk;
        end
        rq_v[ENG] = eng_v; rq_op[ENG] = eng_op; rq_addr[ENG] = eng_addr; rq_wdata[ENG] = '0; rq_wmask[ENG] = '0;
        rq_f5[ENG] = '0; rq_cbo[ENG] = eng_slot_op; rq_slot[ENG] = eng_slot; rq_src[ENG] = 0;
        for (int r = 0; r < NR; r++) begin
            logic [63:0] a;
            a = rq_addr[r];
            rq_cached[r] = (a >= RAM_BASE && a - RAM_BASE < RAM_BYTES) || (a >= HBM_BASE && a - HBM_BASE < HBM_BYTES);
            rq_dev[r]    = !rq_cached[r] && rq_op[r] != OP_SLOT;       // devices, or a bad address
            rq_home[r]   = (rq_op[r] == OP_SLOT) ? rq_slot[r][7:4] : a[10:7];
            if (rq_op[r] == OP_SLOT) rq_cached[r] = 1'b1;
        end
    end

    // travel through the crossbar: a request is eligible once it has been
    // presented, unchanged, for its distance in cycles
    logic [NR-1:0] inflight, eligible;
    logic [1:0]    travel  [NR];
    logic [63:0]   last_a  [NR];
    always_comb begin
        for (int r = 0; r < NR; r++) begin
            logic [1:0] hops;
            hops = (r == ENG || rq_dev[r] || rq_home[r] == 4'(rq_src[r])) ? 2'd0 : 2'(REMOTE_DELAY);
            eligible[r] = rq_v[r] && !inflight[r] && travel[r] >= hops && last_a[r] == rq_addr[r];
            if (hops == 2'd0) eligible[r] = rq_v[r] && !inflight[r];
        end
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int r = 0; r < NR; r++) begin travel[r] <= '0; last_a[r] <= '0; end
        end else begin
            for (int r = 0; r < NR; r++) begin
                last_a[r] <= rq_addr[r];
                if (!rq_v[r] || inflight[r] || last_a[r] != rq_addr[r]) travel[r] <= '0;
                else if (travel[r] != 2'd3) travel[r] <= travel[r] + 2'd1;
            end
        end
    end

    // device unit results (computed below)
    logic [NR-1:0] dev_perf_v, dev_perf_err;
    logic [63:0]   dev_perf_data;

    // =====================================================================
    // Responses: registered, one cycle after the access takes effect
    // =====================================================================
    logic [NR-1:0] perf_v;                 // performed this cycle (from a slice or the device unit)
    logic [63:0]   perf_data [NR];
    logic [NR-1:0] perf_err;
    logic [NR-1:0] resp_v, resp_err;
    logic [63:0]   resp_data [NR];
    logic [63:0]   resp_addr [NR];
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            resp_v <= '0; resp_err <= '0; inflight <= '0;
            for (int r = 0; r < NR; r++) begin resp_data[r] <= '0; resp_addr[r] <= '0; end
        end else begin
            for (int r = 0; r < NR; r++) begin
                resp_v[r] <= perf_v[r];
                if (perf_v[r]) begin
                    resp_data[r] <= perf_data[r]; resp_err[r] <= perf_err[r]; resp_addr[r] <= rq_addr[r];
                end
                inflight[r] <= perf_v[r];          // one cycle: the answer is delivered next cycle
            end
        end
    end
    always_comb begin
        for (int w = 0; w < NW; w++) begin
            w_ierr[w]   = resp_err[w];
            w_irdata[w] = resp_addr[w][2] ? resp_data[w][63:32] : resp_data[w][31:0];
            w_dready[w] = resp_v[NW+w];
            w_derr[w]   = resp_err[NW+w];
            w_drdata[w] = resp_data[NW+w];
        end
    end

    // an instruction answer counts only if the worker still asks for that word
    for (genvar gi = 0; gi < NW; gi++) begin : g_iready
        assign w_iready[gi] = resp_v[gi] && w_ireq[gi] && resp_addr[gi] == rq_addr[gi];
    end

    // =====================================================================
    // Reservations (LR/SC), one per worker
    // =====================================================================
    logic [NW-1:0] resv_v;
    logic [63:0]   resv_a [NW];
    // writes performed this cycle, per slice (cleared reservations) and reservation updates
    logic [15:0]   wr_v;
    logic [63:0]   wr_a [16];
    logic [15:0]   lr_v, sc_v;
    int unsigned   lr_w [16];
    int unsigned   sc_w [16];
    logic [63:0]   lr_a [16];
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            resv_v <= '0;
            for (int w = 0; w < NW; w++) resv_a[w] <= '0;
        end else begin
            for (int s = 0; s < 16; s++) begin
                if (wr_v[s])
                    for (int w = 0; w < NW; w++)
                        if (resv_v[w] && resv_a[w][63:3] == wr_a[s][63:3]) resv_v[w] <= 1'b0;
                if (sc_v[s]) resv_v[sc_w[s]] <= 1'b0;
                if (lr_v[s]) begin resv_v[lr_w[s]] <= 1'b1; resv_a[lr_w[s]] <= lr_a[s]; end
            end
            for (int w = 0; w < NW; w++) if (!run[w]) resv_v[w] <= 1'b0;
        end
    end

    // =====================================================================
    // Slices
    // =====================================================================
    typedef enum logic [2:0] { S_IDLE, S_WB, S_FILL, S_UNC_RD, S_UNC_WR, S_MWB } sst_e;
    sst_e          sst    [16];
    // the lines and their tags are in lane_line_ram, one per slice, read at
    // the set of the request the slice is serving
    logic [3:0]    s_set  [16];
    logic [1023:0] s_line [16];
    logic [48:0]   s_tag  [16];
    logic [15:0]   lvalid [16], ldirty [16];
    logic [255:0]  pin;
    logic [RB-1:0] rr     [16];
    logic [RB-1:0] owner  [16];           // the requester whose miss is being served
    logic          has_owner [16];
    logic [1023:0] unc_line [16];
    logic [63:0]   miss_a   [16];       // address of the miss being written back for
    // refill port requests from slices
    logic          pq [16];
    logic          pq_we   [16];
    logic [63:0]   pq_addr [16];
    logic [1023:0] pq_wdata[16];
    logic [127:0]  pq_wmask[16];
    logic [3:0]    port_owner;
    logic          port_busy;

    function automatic logic [63:0] amo_new(input logic [4:0] f5, input logic w, input logic [63:0] old, input logic [63:0] src);
        logic [63:0] a, b;
        a = w ? {{32{old[31]}}, old[31:0]} : old;
        b = w ? {{32{src[31]}}, src[31:0]} : src;
        case (f5)
            5'd1:  return b;
            5'd0:  return a + b;
            5'd4:  return a ^ b;
            5'd12: return a & b;
            5'd8:  return a | b;
            5'd16: return ($signed(a) < $signed(b)) ? a : b;
            5'd20: return ($signed(a) < $signed(b)) ? b : a;
            5'd24: return (w ? a[31:0] < b[31:0] : a < b) ? a : b;
            default: return (w ? a[31:0] < b[31:0] : a < b) ? b : a;
        endcase
    endfunction

    function automatic logic [63:0] merge64(input logic [63:0] old, input logic [63:0] nv, input logic [7:0] m);
        logic [63:0] r;
        for (int i = 0; i < 8; i++) r[i*8 +: 8] = m[i] ? nv[i*8 +: 8] : old[i*8 +: 8];
        return r;
    endfunction

    // per-slice combinational view of the request it serves this cycle
    logic [15:0]   s_go;                  // serves a request this cycle
    logic [RB-1:0] s_req  [16];
    logic [15:0]   owner_here;
    always_comb begin
        for (int s = 0; s < 16; s++)
            owner_here[s] = has_owner[s] && rq_v[owner[s]] && rq_cached[owner[s]] && rq_home[owner[s]] == 4'(s);
    end
    always_comb begin
        for (int s = 0; s < 16; s++) begin
            s_go[s] = 1'b0; s_req[s] = '0;
            if (sst[s] == S_IDLE) begin
                if (owner_here[s]) begin
                    // the requester whose miss was just served goes first (no livelock on a set)
                    if (eligible[owner[s]]) begin s_go[s] = 1'b1; s_req[s] = owner[s]; end
                end else begin
                    for (int k = NR - 1; k >= 0; k--) begin
                        int unsigned r;
                        r = (int'(rr[s]) + 1 + k) % NR;
                        if (eligible[r] && rq_cached[r] && rq_home[r] == 4'(s)) begin s_go[s] = 1'b1; s_req[s] = RB'(r); end
                    end
                end
            end
        end
    end

    // the access each slice performs, and what it leaves for the clock edge
    logic [15:0]   s_hit, s_perf, s_miss_unc, s_miss_fill, s_miss_wb, s_cbo_wb;
    logic [63:0]   s_word_new [16];
    logic [15:0]   s_word_we;
    logic [63:0]   s_rdata [16];
    always_comb begin
        perf_v = '0; perf_err = '0;
        for (int r = 0; r < NR; r++) perf_data[r] = '0;
        wr_v = '0; lr_v = '0; sc_v = '0;
        for (int s = 0; s < 16; s++) begin
            wr_a[s] = '0; lr_a[s] = '0; lr_w[s] = 0; sc_w[s] = 0;
            s_hit[s] = 0; s_perf[s] = 0; s_miss_unc[s] = 0; s_miss_fill[s] = 0; s_miss_wb[s] = 0; s_cbo_wb[s] = 0;
            s_word_new[s] = '0; s_word_we[s] = 0; s_rdata[s] = '0;
            if (s_go[s]) begin
                int unsigned r;
                logic [63:0] a, word;
                logic [3:0]  set;
                logic        w32;
                logic [63:0] ea;
                r = s_req[s];
                a = rq_addr[r];
                set = (rq_op[r] == OP_SLOT) ? rq_slot[r][3:0] : a[14:11];
                s_hit[s] = lvalid[s][set] && s_tag[s] == a[63:15];
                word = s_line[s][a[6:3]*64 +: 64];
                w32 = rq_wmask[r] != 8'hFF;
                ea = {a[63:3], (rq_wmask[r] == 8'hF0) ? 3'd4 : 3'd0};
                case (rq_op[r])
                    OP_SLOT: begin
                        // engine: clean / flush / invalidate one slot
                        if (lvalid[s][set] && ldirty[s][set] && rq_cbo[r] != 2'd0) s_cbo_wb[s] = 1;   // write back first
                        else s_perf[s] = 1;
                    end
                    OP_CBO: begin
                        if (s_hit[s] && ldirty[s][set] && rq_cbo[r] != 2'd0) s_cbo_wb[s] = 1;
                        else s_perf[s] = 1;
                    end
                    default: begin
                        if (s_hit[s]) begin
                            s_perf[s] = 1;
                            s_rdata[s] = word;
                            case (rq_op[r])
                                OP_WRITE: begin s_word_new[s] = merge64(word, rq_wdata[r], rq_wmask[r]); s_word_we[s] = 1; end
                                OP_AMO: begin
                                    int unsigned w;
                                    logic [63:0] old, nv;
                                    w = rq_src[r];
                                    old = w32 ? (word >> (rq_wmask[r] == 8'hF0 ? 32 : 0)) : word;
                                    if (rq_f5[r] == 5'd2) begin                       // LR
                                        lr_v[s] = 1; lr_w[s] = w; lr_a[s] = ea;
                                    end else if (rq_f5[r] == 5'd3) begin              // SC
                                        sc_v[s] = 1; sc_w[s] = w;
                                        if (resv_v[w] && resv_a[w] == ea) begin
                                            s_word_new[s] = merge64(word, rq_wdata[r], rq_wmask[r]); s_word_we[s] = 1;
                                            s_rdata[s] = 64'd0;
                                        end else s_rdata[s] = (rq_wmask[r] == 8'hF0) ? 64'h1_0000_0000 : 64'd1;
                                    end else begin
                                        nv = amo_new(rq_f5[r], w32, old,
                                                     rq_wdata[r] >> (rq_wmask[r] == 8'hF0 ? 32 : 0));
                                        s_word_new[s] = merge64(word, rq_wmask[r] == 8'hF0 ? {nv[31:0], 32'd0} : nv, rq_wmask[r]);
                                        s_word_we[s] = 1;
                                    end
                                end
                                default: ;
                            endcase
                        end else if (rq_op[r] == OP_PREFETCH && pin[{4'(s), set}] && lvalid[s][set]) begin
                            s_perf[s] = 1;                                                 // pinned set: don't prefetch
                        end else if (pin[{4'(s), set}] && lvalid[s][set]) s_miss_unc[s] = 1;
                        else if (lvalid[s][set] && ldirty[s][set]) s_miss_wb[s] = 1;
                        else s_miss_fill[s] = 1;
                    end
                endcase
                if (s_perf[s]) begin
                    perf_v[r] = 1;
                    perf_data[r] = s_rdata[s];
                end
                if (s_word_we[s]) begin wr_v[s] = 1; wr_a[s] = ea; end
            end
            // a refill that failed answers its owner with an access fault
            if (sst[s] == S_FILL && pq[s] && port_owner == 4'(s) && mem_ready_i && mem_err_i) begin
                perf_v[owner[s]] = 1; perf_err[owner[s]] = 1;
            end
            // completion of an uncached access
            if (sst[s] == S_UNC_RD && pq[s] && port_owner == 4'(s) && mem_ready_i) begin
                int unsigned r;
                logic [63:0] a, word;
                r = owner[s];
                a = rq_addr[r];
                word = mem_rdata_i[a[6:3]*64 +: 64];
                // a fetch may have moved to another line meanwhile: then it is not answered (it asks again)
                if (a[63:7] == pq_addr[s][63:7] &&
                    (mem_err_i || rq_op[r] == OP_READ || rq_op[r] == OP_FETCH || rq_op[r] == OP_CBO || rq_op[r] == OP_PREFETCH ||
                    (rq_op[r] == OP_AMO && rq_f5[r] == 5'd2))) begin
                    perf_v[r] = 1; perf_err[r] = mem_err_i; perf_data[r] = word;
                    if (rq_op[r] == OP_AMO && !mem_err_i) begin lr_v[s] = 1; lr_w[s] = rq_src[r]; lr_a[s] = {a[63:3], (rq_wmask[r] == 8'hF0) ? 3'd4 : 3'd0}; end
                end
            end
            if (sst[s] == S_UNC_WR && pq[s] && port_owner == 4'(s) && mem_ready_i) begin
                int unsigned r;
                logic [63:0] a, ea;
                r = owner[s];
                a = rq_addr[r];
                ea = {a[63:3], (rq_wmask[r] == 8'hF0) ? 3'd4 : 3'd0};
                perf_v[r] = 1; perf_err[r] = mem_err_i;
                perf_data[r] = unc_line[s][a[6:3]*64 +: 64];     // the old word (AMO) or the SC result
                if (!mem_err_i && pq_wmask[s] != '0) begin wr_v[s] = 1; wr_a[s] = ea; end
                if (rq_op[r] == OP_AMO && rq_f5[r] == 5'd3) begin sc_v[s] = 1; sc_w[s] = rq_src[r]; end
            end
        end
        // device unit and bad addresses (handled below) add to perf_*
        perf_v   = perf_v | dev_perf_v;
        perf_err = perf_err | dev_perf_err;
        for (int r = 0; r < NR; r++) if (dev_perf_v[r]) perf_data[r] = dev_perf_data;
    end

    // =====================================================================
    // Device unit: one access per cycle
    // =====================================================================
    logic [RB-1:0] dev_rr;
    logic [NW-1:0] msip_r, meip_r, db_pend;
    logic [63:0]   db_val [NW];
    logic          dev_go;
    logic [RB-1:0] dev_r;
    always_comb begin
        dev_go = 1'b0; dev_r = '0;
        for (int k = NR - 1; k >= 0; k--) begin
            int unsigned r;
            r = (int'(dev_rr) + 1 + k) % NR;
            if (eligible[r] && rq_dev[r]) begin dev_go = 1'b1; dev_r = RB'(r); end
        end
        dev_perf_v = '0; dev_perf_err = '0; dev_perf_data = '0;
        if (dev_go) begin
            logic [63:0] a;
            a = rq_addr[dev_r];
            dev_perf_v[dev_r] = 1'b1;
            if (rq_op[dev_r] == OP_AMO || rq_op[dev_r] == OP_CBO || rq_op[dev_r] == OP_FETCH ||
                !(a >= 64'h0200_0000 && a < 64'h0201_0000)) begin
                dev_perf_err[dev_r] = 1'b1;
            end else begin
                logic [15:0] off;
                off = a[15:0];
                if (off < 16'h4000) begin
                    int unsigned w0;
                    w0 = int'(off[15:3]) * 2;
                    if (w0 < NW)     dev_perf_data[0]  = msip_r[w0];
                    if (w0 + 1 < NW) dev_perf_data[32] = msip_r[w0 + 1];
                end else if (off < 16'hBFF8) begin
                    if (off < 16'h4000 + 16'(8 * NW)) dev_perf_data = mtimecmp[(off - 16'h4000) >> 3];
                end else if (off == 16'hBFF8) begin
                    dev_perf_data = mtime_i;
                end else if (off >= 16'hC000 && off < 16'hC000 + 16'(8 * NW)) begin
                    dev_perf_data = db_val[(off - 16'hC000) >> 3];
                end
            end
        end
    end

    // =====================================================================
    // Command engine
    // =====================================================================
    typedef enum logic [1:0] { E_IDLE, E_RUN } est_e;
    est_e        est;
    logic [3:0]  cmd;
    logic [63:0] cmd_addr;
    logic [8:0]  eng_k;                   // slot counter
    always_comb begin
        eng_v = est == E_RUN && !inflight[ENG] && !resp_v[ENG];
        eng_op = (cmd == 4'd1) ? OP_PREFETCH : OP_SLOT;
        eng_addr = (cmd == 4'd1) ? {cmd_addr[63:7], 7'd0} :
                   {49'd0, eng_k[3:0], eng_k[7:4], 7'd0};          // OP_SLOT: only the slot matters
        eng_slot = eng_k[7:0];
        eng_slot_op = (cmd == 4'd2) ? 2'd1 : (cmd == 4'd3) ? 2'd2 : 2'd0;
    end

    // =====================================================================
    // Refill port arbitration
    // =====================================================================
    always_comb begin
        mem_req_o = port_busy && pq[port_owner];
        mem_we_o = pq_we[port_owner];
        mem_addr_o = pq_addr[port_owner];
        mem_wdata_o = pq_wdata[port_owner];
        mem_wmask_o = pq_wmask[port_owner];
    end

    // =====================================================================
    // Controller register reads
    // =====================================================================
    always_comb begin
        ctl_rdata_o = '0;
        case (ctl_addr_i)
            12'h000: ctl_rdata_o = {{(64-NW){1'b0}}, run};
            12'h008: ctl_rdata_o = reset_pc;
            12'h010: ctl_rdata_o = {47'd0, est != E_IDLE, {(16-NW){1'b0}}, sleep_o};
            12'h018: ctl_rdata_o = {{(64-NW){1'b0}}, db_pend};
            12'h020: ctl_rdata_o = {{(64-NW){1'b0}}, meip_r};
            12'h028: ctl_rdata_o = {60'd0, cmd};
            12'h030: ctl_rdata_o = cmd_addr;
            12'h040: ctl_rdata_o = pin[63:0];
            12'h048: ctl_rdata_o = pin[127:64];
            12'h050: ctl_rdata_o = pin[191:128];
            12'h058: ctl_rdata_o = pin[255:192];
            default: begin
                if (ctl_addr_i >= 12'h100 && ctl_addr_i < 12'h100 + 12'(8 * NW)) ctl_rdata_o = db_val[(ctl_addr_i - 12'h100) >> 3];
                if (ctl_addr_i >= 12'h200 && ctl_addr_i < 12'h200 + 12'(8 * NW)) ctl_rdata_o = mtimecmp[(ctl_addr_i - 12'h200) >> 3];
                if (ctl_addr_i >= 12'h300 && ctl_addr_i < 12'h300 + 12'(8 * NW)) ctl_rdata_o = {63'd0, msip_r[(ctl_addr_i - 12'h300) >> 3]};
            end
        endcase
    end
    assign ctl_irq_o = |db_pend;
    assign w_msip = msip_r;
    assign w_meip = meip_r;

    // =====================================================================
    // State updates
    // =====================================================================
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            run <= '0; reset_pc <= RAM_BASE; msip_r <= '0; meip_r <= '0; db_pend <= '0;
            for (int w = 0; w < NW; w++) begin mtimecmp[w] <= '1; db_val[w] <= '0; end
            pin <= '0; est <= E_IDLE; cmd <= '0; cmd_addr <= '0; eng_k <= '0;
            dev_rr <= '0; port_busy <= 1'b0; port_owner <= '0;
        end else begin
            // ---------------- controller writes ----------------
            if (ctl_req_i && ctl_we_i) begin
                case (ctl_addr_i)
                    12'h000: run <= ctl_wdata_i[NW-1:0];
                    12'h008: reset_pc <= ctl_wdata_i;
                    12'h018: db_pend <= db_pend & ~ctl_wdata_i[NW-1:0];
                    12'h020: meip_r <= ctl_wdata_i[NW-1:0];
                    12'h028: if (est == E_IDLE && ctl_wdata_i[3:0] >= 4'd1 && ctl_wdata_i[3:0] <= 4'd4) begin
                                 cmd <= ctl_wdata_i[3:0]; est <= E_RUN; eng_k <= '0;
                             end
                    12'h030: cmd_addr <= ctl_wdata_i;
                    12'h040: pin[63:0]    <= ctl_wdata_i;
                    12'h048: pin[127:64]  <= ctl_wdata_i;
                    12'h050: pin[191:128] <= ctl_wdata_i;
                    12'h058: pin[255:192] <= ctl_wdata_i;
                    default: begin
                        if (ctl_addr_i >= 12'h200 && ctl_addr_i < 12'h200 + 12'(8 * NW)) mtimecmp[(ctl_addr_i - 12'h200) >> 3] <= ctl_wdata_i;
                        if (ctl_addr_i >= 12'h300 && ctl_addr_i < 12'h300 + 12'(8 * NW)) msip_r[(ctl_addr_i - 12'h300) >> 3] <= ctl_wdata_i[0];
                    end
                endcase
            end

            // ---------------- device unit ----------------
            if (dev_go) begin
                dev_rr <= dev_r;
                if (rq_op[dev_r] == OP_WRITE && !dev_perf_err[dev_r]) begin
                    logic [15:0] off;
                    logic [63:0] d;
                    off = rq_addr[dev_r][15:0];
                    d = rq_wdata[dev_r];
                    if (off < 16'h4000) begin
                        int unsigned w0;
                        w0 = int'(off[15:3]) * 2;
                        if (w0 < NW && rq_wmask[dev_r][0])         msip_r[w0] <= d[0];
                        if (w0 + 1 < NW && rq_wmask[dev_r][4])     msip_r[w0 + 1] <= d[32];
                    end else if (off < 16'h4000 + 16'(8 * NW)) begin
                        mtimecmp[(off - 16'h4000) >> 3] <= merge64(mtimecmp[(off - 16'h4000) >> 3], d, rq_wmask[dev_r]);
                    end else if (off >= 16'hC000 && off < 16'hC000 + 16'(8 * NW)) begin
                        db_val[(off - 16'hC000) >> 3]  <= merge64(db_val[(off - 16'hC000) >> 3], d, rq_wmask[dev_r]);
                        db_pend[(off - 16'hC000) >> 3] <= 1'b1;
                    end
                end
            end

            // ---------------- refill port ----------------
            if (!port_busy) begin
                for (int k = 15; k >= 0; k--) begin
                    int unsigned s;
                    s = (int'(port_owner) + 1 + k) % 16;
                    if (pq[s]) begin port_busy <= 1'b1; port_owner <= 4'(s); end
                end
            end else if (mem_ready_i) begin
                port_busy <= 1'b0;
            end

            // ---------------- command engine ----------------
            if (est == E_RUN && resp_v[ENG]) begin
                if (cmd == 4'd1 || eng_k == 9'd255) begin est <= E_IDLE; cmd <= '0; end
                else eng_k <= eng_k + 9'd1;
            end
        end
    end

    // per-slice state
    genvar gs;
    generate
        for (gs = 0; gs < 16; gs++) begin : g_slice
            // The slice's lines. Read at the set of the request being served;
            // written one doubleword at a time by a hit, a whole line by a refill.
            always_comb begin
                s_set[gs] = (rq_op[s_req[gs]] == OP_SLOT) ? rq_slot[s_req[gs]][3:0] : rq_addr[s_req[gs]][14:11];
            end
            lane_line_ram u_ram (
                .clk(clk), .rst_n(rst_n),
                .rset_i   (s_set[gs]),
                .rline_o  (s_line[gs]),
                .rtag_o   (s_tag[gs]),
                .ww_en_i  (sst[gs] == S_IDLE && s_go[gs] && s_perf[gs] && s_word_we[gs]),
                .ww_set_i (s_set[gs]),
                .ww_idx_i (rq_addr[s_req[gs]][6:3]),
                .ww_data_i(s_word_new[gs]),
                .wl_en_i  (sst[gs] == S_FILL && port_busy && port_owner == 4'(gs) && pq[gs] && mem_ready_i && !mem_err_i),
                .wl_set_i (pq_addr[gs][14:11]),
                .wl_data_i(mem_rdata_i),
                .wl_tag_i (pq_addr[gs][63:15])
            );
            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    sst[gs] <= S_IDLE; lvalid[gs] <= '0; ldirty[gs] <= '0; rr[gs] <= '0; owner[gs] <= '0;
                    pq[gs] <= 1'b0; pq_we[gs] <= 1'b0; pq_addr[gs] <= '0; pq_wdata[gs] <= '0; pq_wmask[gs] <= '0;
                    unc_line[gs] <= '0; has_owner[gs] <= 1'b0; miss_a[gs] <= '0;
                end else begin
                    logic port_done;
                    port_done = port_busy && port_owner == 4'(gs) && pq[gs] && mem_ready_i;
                    case (sst[gs])
                        S_IDLE: if (s_go[gs]) begin
                            int unsigned r;
                            logic [63:0] a;
                            logic [3:0]  set;
                            r = s_req[gs];
                            a = rq_addr[r];
                            set = (rq_op[r] == OP_SLOT) ? rq_slot[r][3:0] : a[14:11];
                            if (s_perf[gs]) begin
                                rr[gs] <= s_req[gs];
                                has_owner[gs] <= 1'b0;
                                if (s_word_we[gs]) ldirty[gs][set] <= 1'b1;   // the word itself: u_ram below
                                if (rq_op[r] == OP_CBO && s_hit[gs] && rq_cbo[r] != 2'd1 && !pin[{4'(gs), set}])
                                    lvalid[gs][set] <= 1'b0;                       // flush / inval
                                if (rq_op[r] == OP_SLOT && rq_cbo[r] != 2'd1 && !pin[{4'(gs), set}])
                                    lvalid[gs][set] <= 1'b0;                       // engine flush / inval (clean keeps)
                            end else if (s_cbo_wb[gs]) begin
                                // write the line back, then perform the operation on the clean line
                                sst[gs] <= S_MWB; owner[gs] <= s_req[gs]; has_owner[gs] <= 1'b1;
                                pq[gs] <= 1'b1; pq_we[gs] <= 1'b1; pq_addr[gs] <= {s_tag[gs], set, 4'(gs), 7'd0};
                                pq_wdata[gs] <= s_line[gs]; pq_wmask[gs] <= '1;
                            end else if (s_miss_unc[gs]) begin
                                sst[gs] <= S_UNC_RD; owner[gs] <= s_req[gs]; has_owner[gs] <= 1'b1;
                                pq[gs] <= 1'b1; pq_we[gs] <= 1'b0; pq_addr[gs] <= {a[63:7], 7'd0}; pq_wmask[gs] <= '0;
                            end else if (s_miss_wb[gs]) begin
                                sst[gs] <= S_WB; owner[gs] <= s_req[gs]; has_owner[gs] <= 1'b1; miss_a[gs] <= a;
                                pq[gs] <= 1'b1; pq_we[gs] <= 1'b1; pq_addr[gs] <= {s_tag[gs], set, 4'(gs), 7'd0};
                                pq_wdata[gs] <= s_line[gs]; pq_wmask[gs] <= '1;
                            end else if (s_miss_fill[gs]) begin
                                sst[gs] <= S_FILL; owner[gs] <= s_req[gs]; has_owner[gs] <= 1'b1;
                                pq[gs] <= 1'b1; pq_we[gs] <= 1'b0; pq_addr[gs] <= {a[63:7], 7'd0}; pq_wmask[gs] <= '0;
                            end
                        end
                        S_MWB: if (port_done) begin
                            logic [3:0] set;
                            set = pq_addr[gs][14:11];
                            pq[gs] <= 1'b0;
                            ldirty[gs][set] <= 1'b0;
                            sst[gs] <= S_IDLE;                     // the owner is served next (now clean)
                        end
                        S_WB: if (port_done) begin
                            logic [63:0] a;
                            a = miss_a[gs];                        // latched: a fetch address may have moved since
                            pq_we[gs] <= 1'b0; pq_addr[gs] <= {a[63:7], 7'd0}; pq_wmask[gs] <= '0;
                            ldirty[gs][a[14:11]] <= 1'b0;
                            lvalid[gs][a[14:11]] <= 1'b0;
                            sst[gs] <= S_FILL;                     // pq stays set: read the new line
                        end
                        S_FILL: if (port_done) begin
                            logic [63:0] a;
                            a = pq_addr[gs];
                            pq[gs] <= 1'b0;
                            if (!mem_err_i) begin                  // the line and its tag: u_ram below
                                lvalid[gs][a[14:11]] <= 1'b1;
                                ldirty[gs][a[14:11]] <= 1'b0;
                            end
                            sst[gs] <= S_IDLE;                     // the owner is served next (a hit, or a refill error below)
                            if (mem_err_i) has_owner[gs] <= 1'b0;
                        end
                        S_UNC_RD: if (port_done) begin
                            int unsigned r;
                            logic [63:0] a, word, ea, nv;
                            logic w32, write;
                            r = owner[gs];
                            a = rq_addr[r];
                            word = mem_rdata_i[a[6:3]*64 +: 64];
                            w32 = rq_wmask[r] != 8'hFF;
                            ea = {a[63:3], (rq_wmask[r] == 8'hF0) ? 3'd4 : 3'd0};
                            write = 1'b0; nv = '0;
                            unc_line[gs] <= mem_rdata_i;
                            if (!mem_err_i && rq_op[r] == OP_WRITE) begin
                                write = 1'b1; nv = rq_wdata[r];
                            end else if (!mem_err_i && rq_op[r] == OP_AMO && rq_f5[r] == 5'd3) begin
                                if (resv_v[rq_src[r]] && resv_a[rq_src[r]] == ea) begin
                                    write = 1'b1; nv = rq_wdata[r];
                                    unc_line[gs][a[6:3]*64 +: 64] <= 64'd0;
                                end else begin
                                    unc_line[gs][a[6:3]*64 +: 64] <= (rq_wmask[r] == 8'hF0) ? 64'h1_0000_0000 : 64'd1;
                                    // a failed SC writes nothing: finish through the write state with an empty mask
                                end
                            end else if (!mem_err_i && rq_op[r] == OP_AMO && rq_f5[r] != 5'd2) begin
                                logic [63:0] o, x;
                                o = w32 ? (word >> (rq_wmask[r] == 8'hF0 ? 32 : 0)) : word;
                                x = amo_new(rq_f5[r], w32, o, rq_wdata[r] >> (rq_wmask[r] == 8'hF0 ? 32 : 0));
                                write = 1'b1; nv = rq_wmask[r] == 8'hF0 ? {x[31:0], 32'd0} : x;
                            end
                            if (!mem_err_i && rq_op[r] == OP_AMO && rq_f5[r] == 5'd3 && !(resv_v[rq_src[r]] && resv_a[rq_src[r]] == ea)) begin
                                sst[gs] <= S_UNC_WR; pq_we[gs] <= 1'b1; pq_wmask[gs] <= '0;           // no bytes written
                            end else if (write) begin
                                sst[gs] <= S_UNC_WR; pq_we[gs] <= 1'b1;
                                pq_wdata[gs] <= {16{nv}};
                                pq_wmask[gs] <= 128'(rq_wmask[r]) << (a[6:3] * 8);
                            end else begin
                                pq[gs] <= 1'b0; sst[gs] <= S_IDLE; has_owner[gs] <= 1'b0;   // answered above
                            end
                        end
                        S_UNC_WR: if (port_done) begin
                            pq[gs] <= 1'b0; sst[gs] <= S_IDLE; has_owner[gs] <= 1'b0;   // answered above
                        end
                        default: sst[gs] <= S_IDLE;
                    endcase
                    if (sst[gs] == S_IDLE && has_owner[gs] && !owner_here[gs] && !s_go[gs]) has_owner[gs] <= 1'b0;   // the owner moved on

                end
            end
        end
    endgenerate

endmodule
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on LATCH */
/* verilator lint_on WIDTHEXPAND */
/* verilator lint_on WIDTHTRUNC */
