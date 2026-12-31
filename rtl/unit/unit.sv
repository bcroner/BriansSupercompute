// BriansSupercompute unit (spec section 5), at NL lanes (16 on the die).
//
//   * NL + 1 controllers: BriansRISCV tiles (core + write-through L1D), harts
//     0..NL. Hart 0 is the unit controller, hart k + 1 is lane controller k.
//     All run one SMP Linux.
//   * NL lanes of 16 workers (rtl/lane/lane.sv). Lane k's control registers
//     are at 0x2000_0000 + (k << 20) (4 KB used); its workers' hart ids are
//     NL + 1 + 16k + w.
//   * Unit RAM, 8 MB at 0x8000_0000, and the unit's HBM partition at
//     0x1_0000_0000 (128 MB on the die; the die maps it into its own HBM map
//     through the pp_* port, docs/die.md), both behavioral here and treated
//     alike: cached by the L1Ds, page tables may live in either, lanes cache
//     both. The controllers use it
//     through one round-robin bus (one transaction per cycle; every store is
//     broadcast to all L1Ds, atomics are done by the bus, as in the BriansRISCV
//     cluster). The lanes' refill ports read whole lines from it; a lane's
//     line write takes the bus for 16 cycles, one doubleword per cycle, and is
//     broadcast to the L1Ds like any store, so controllers always see what
//     lanes wrote back. Lane caches are not snooped: software cleans or
//     invalidates them through the lane's CMD register (spec 4.4).
//   * CLINT at 0x0200_0000 for the controllers; mtime also feeds every lane.
//     With MTIME_EXT (the die sets it) mtime is the die's shared timebase on
//     mtime_i, counted on the die reference rather than this unit's core clock,
//     so all 256 units and the host agree on time (spec 5.5); writes to mtime
//     are then ignored.
//   * PLIC at 0x0C00_0000: source 1 the UART, source 2 + k lane k's doorbell.
//   * 16550 UART at 0x1000_0000 (the host console in simulation), a test
//     finisher at 0x0010_0000 and an optional tohost word, as in BriansRISCV.
//   * Die port: [EXT_BASE, EXT_BASE + EXT_BYTES) = 0x40_0000_0000 - 0x7F_FFFF_FFFF
//     goes off the unit (docs/die.md): the die's HBM through the mega-lane
//     cache, the unit's mailbox. Uncached, one doubleword per access, one at a
//     time per unit; the controller waiting for it holds its grant, the others
//     use the bus meanwhile. AMOs there are not supported (they read 0, write
//     nothing). Lanes cannot reach it: controllers move data in and out.
//
// Derived from BriansRISCV's riscv_quad_cluster.sv (see rtl/controller/VENDOR.md).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off LATCH */          // block-local loop temporaries of combinational blocks
/* verilator lint_off PINCONNECTEMPTY */ // the workers' retire traces are for tb_lane
module unit
    import riscv_mclass_pkg::*;
#(
`ifdef UNIT_LANES
    parameter int unsigned NL        = `UNIT_LANES,
`else
    parameter int unsigned NL        = 2,
`endif
    parameter int unsigned MEM_LAT   = 4,                // lane line read latency, cycles
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0080_0000,   // 8 MB
    parameter logic [63:0] HBM_BASE  = 64'h1_0000_0000,
`ifdef UNIT_HBM_MB
    parameter logic [63:0] HBM_BYTES = 64'(`UNIT_HBM_MB) << 20,
`else
    parameter logic [63:0] HBM_BYTES = 64'h1000_0000,   // 256 MB
`endif
    parameter logic [63:0] EXT_BASE  = 64'h40_0000_0000,
    parameter logic [63:0] EXT_BYTES = 64'h40_0000_0000,
    parameter bit          MTIME_EXT = 1'b0            // take mtime from the die reference (spec 5.5)
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // the die's shared timebase, counted on the die reference, not this unit's
    // core clock, so every unit and the host agree on time (spec 5.5)
    input  logic [63:0]             mtime_i,
    // preload (testbench), before reset is released
    input  logic                    load_en_i,
    input  logic [63:0]             load_addr_i,
    input  logic [63:0]             load_data_i,
    input  logic [63:0]             tohost_addr_i,
    output logic                    exit_valid_o,
    output logic                    exit_src_o,      // 0 finisher, 1 tohost
    output logic [63:0]             exit_val_o,
    output logic                    uart_tx_valid_o,
    output logic [7:0]              uart_tx_data_o,
    input  logic                    uart_rx_valid_i,
    input  logic [7:0]              uart_rx_data_i,
    output logic                    uart_rx_ready_o,
    // a lane line write performing one doubleword this cycle (for the testbench's model memory)
    output logic                    lw_valid_o,
    output logic [63:0]             lw_addr_o,
    output logic [63:0]             lw_data_o,
    output logic [7:0]              lw_mask_o,
    output logic [NL-1:0]           lane_irq_o,
    output logic [16*NL-1:0]        worker_sleep_o,
    output logic [16*NL-1:0]        worker_retire_o,
    output logic [NL:0]             core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o  [NL+1],
    output logic [63:0]             minstret_o      [NL+1],
    // die port: held until ext_ready_i; ext_rdata_i is valid with it
    output logic                    ext_req_o,
    output logic                    ext_we_o,
    output logic [63:0]             ext_addr_o,
    output logic [63:0]             ext_wdata_o,
    output logic [7:0]              ext_wmask_o,
    input  logic                    ext_ready_i,
    input  logic [63:0]             ext_rdata_i,
    // the HBM partition seen from the die (docs/die.md): the host and die
    // controllers read and write it at its place in the die's HBM map. One
    // doubleword at a time, byte offset into the partition; held until
    // pp_ready_o. Works whether or not the unit is held in reset; a write is
    // broadcast to the L1Ds like a store, so a running unit sees it.
    input  logic                    pp_req_i,
    input  logic                    pp_we_i,
    input  logic [63:0]             pp_addr_i,
    input  logic [63:0]             pp_wdata_i,
    input  logic [7:0]              pp_wmask_i,
    output logic                    pp_ready_o,
    output logic [63:0]             pp_rdata_o
);
`ifdef UNIT_HIER_BLOCK
    /*verilator hier_block*/        // make die-full: the unit is verilated once, not 256 times
`endif
    localparam int unsigned NUM_CORES = NL + 1;
    localparam int unsigned RAM_WORDS = 32'(RAM_BYTES / 8);
    localparam int unsigned MEM_WORDS = RAM_WORDS + 32'(HBM_BYTES / 8);
    localparam int unsigned MB        = $clog2(MEM_WORDS);
    localparam logic [63:0] CLINT     = 64'h0200_0000;
    localparam logic [63:0] UART      = 64'h1000_0000;
    localparam logic [63:0] PLIC      = 64'h0C00_0000;
    localparam logic [63:0] FINISHER  = 64'h0010_0000;
    localparam logic [63:0] LANES     = 64'h2000_0000;
    localparam int unsigned CB        = (NUM_CORES > 1) ? $clog2(NUM_CORES) : 1;
    localparam int unsigned LB        = (NL > 1) ? $clog2(NL) : 1;

    logic [63:0] mem [MEM_WORDS];

`ifndef SYNTHESIS
    initial for (int i = 0; i < MEM_WORDS; i++) mem[i] = '0;
`endif

    // "RAM" below means memory: the 8 MB unit RAM or the HBM partition (both behavioral
    // here; the die's shared HBM is on the die port)
    function automatic logic in_ram(input logic [63:0] a);
        return (a >= RAM_BASE && a < RAM_BASE + RAM_BYTES) || (a >= HBM_BASE && a < HBM_BASE + HBM_BYTES);
    endfunction

    function automatic logic [MB-1:0] widx(input logic [63:0] a);
        logic [63:0] off;
        if (a >= HBM_BASE) begin
            off = a - HBM_BASE;
            return MB'(RAM_WORDS) + off[MB+2:3];
        end
        off = a - RAM_BASE;
        return off[MB+2:3];
    endfunction

    function automatic logic in_ext(input logic [63:0] a);
        return a >= EXT_BASE && a < EXT_BASE + EXT_BYTES;
    endfunction

    function automatic logic lane_sel(input logic [63:0] a, input int unsigned k);
        return a >= LANES + (64'(k) << 20) && a < LANES + (64'(k) << 20) + 64'h1000;
    endfunction

    // ---------------- tiles ----------------
    logic [XLEN-1:0]      imem_addr  [NUM_CORES];
    logic [31:0]          imem_rdata [NUM_CORES][DECODE_WIDTH+1];
    logic [XLEN-1:0]      imem2_addr  [NUM_CORES];
    logic [31:0]          imem2_rdata [NUM_CORES];
    logic [NUM_CORES-1:0] t_req, t_we, t_line, t_gnt, t_amo;
    logic [4:0]           t_amo_f5 [NUM_CORES];
    logic [NUM_CORES-1:0] resv_valid;
    logic [57:0]          resv_line [NUM_CORES];
    logic [63:0]          t_addr  [NUM_CORES];
    logic [63:0]          t_wdata [NUM_CORES];
    logic [7:0]           t_wmask [NUM_CORES];
    logic [63:0]          bus_rdata;
    logic [511:0]         bus_rline;
    logic                 snoop_valid;
    logic [63:0]          snoop_addr, snoop_wdata;
    logic [7:0]           snoop_wmask;
    logic [NUM_CORES-1:0] msip;
    logic [63:0]          mtimecmp [NUM_CORES];
    logic [63:0]          mtime;                    // this unit's own counter, used when MTIME_EXT is 0
    logic [63:0]          mtime_eff;
    assign mtime_eff = MTIME_EXT ? mtime_i : mtime;
    logic [NUM_CORES-1:0] meip, seip;
    logic                 uart_irq;
    logic [63:0]          uart_rdata, plic_rdata;
    logic [CB-1:0]        rr, g;                    // bus round robin, granted tile
    logic                 any;                      // a tile is granted
    logic [63:0]          ga;                       // its address
    logic [63:0]          pp_a;                     // the partition port's unit address
    logic                 pp_in, pp_busy, pp_wr;

    genvar gt;
    generate
        for (gt = 0; gt < NUM_CORES; gt++) begin : gen_tile
            riscv_soc_tile #(
                .CORE_HART_ID(8'(gt)),
                .RAM_BASE    (RAM_BASE),
                .RAM_BYTES   (RAM_BYTES),
                .MEM2_BASE   (HBM_BASE),
                .MEM2_BYTES  (HBM_BYTES)
            ) u_tile (
                .clk           (clk),
                .rst_n         (rst_n),
                .imem_addr_o   (imem_addr[gt]),
                .imem_rdata_i  (imem_rdata[gt]),
                .imem2_addr_o  (imem2_addr[gt]),
                .imem2_rdata_i (imem2_rdata[gt]),
                .bus_req_o     (t_req[gt]),
                .bus_we_o      (t_we[gt]),
                .bus_line_o    (t_line[gt]),
                .bus_amo_o     (t_amo[gt]),
                .bus_amo_f5_o  (t_amo_f5[gt]),
                .bus_addr_o    (t_addr[gt]),
                .bus_wdata_o   (t_wdata[gt]),
                .bus_wmask_o   (t_wmask[gt]),
                .bus_gnt_i     (t_gnt[gt]),
                .bus_rdata_i   (bus_rdata),
                .bus_rline_i   (bus_rline),
                .snoop_valid_i (snoop_valid),
                .snoop_addr_i  (snoop_addr),
                .snoop_wdata_i (snoop_wdata),
                .snoop_wmask_i (snoop_wmask),
                .irq_msip_i    (msip[gt]),
                .irq_mtip_i    (mtime_eff >= mtimecmp[gt]),
                .irq_meip_i    (meip[gt]),
                .irq_seip_i    (seip[gt]),
                .mtime_i       (mtime_eff),
                .core_stall_o  (core_stall_o[gt]),
                .commit_valid_o(commit_valid_o[gt]),
                .minstret_o    (minstret_o[gt])
            );
        end
    endgenerate

    // ---------------- instruction fetch ports ----------------
    always_comb begin
        for (int i = 0; i < NUM_CORES; i++) begin
            logic [63:0] a2, d2;
            for (int j = 0; j < DECODE_WIDTH + 1; j++) begin
                logic [63:0] a, d;
                a = imem_addr[i] + 64'(4 * j);
                d = in_ram(a) ? mem[widx(a)] : 64'd0;
                imem_rdata[i][j] = a[2] ? d[63:32] : d[31:0];
            end
            a2 = imem2_addr[i];
            d2 = in_ram(a2) ? mem[widx(a2)] : 64'd0;
            imem2_rdata[i] = a2[2] ? d2[63:32] : d2[31:0];
        end
    end

    // ---------------- lanes ----------------
    typedef enum logic [1:0] { P_IDLE, P_READ, P_WRITE } pst_t;
    logic [NL-1:0]   l_req, l_we, l_ready, l_err, l_irq;
    logic [63:0]     l_addr  [NL];
    logic [1023:0]   l_wdata [NL];
    logic [127:0]    l_wmask [NL];
    logic [1023:0]   l_rline;                 // the line being read, to every lane
    logic [NL-1:0]   c_req;
    pst_t            pst;
    logic [63:0]     c_rdata [NL];

    genvar gl;
    generate
        for (gl = 0; gl < NL; gl++) begin : gen_lane
            logic [15:0] sleep, rv;
            lane #(.NW(16), .HART_BASE(64'(NL) + 64'd1 + 64'(16 * gl)), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES),
                   .HBM_BASE(HBM_BASE), .HBM_BYTES(HBM_BYTES)) u_lane (
                .clk(clk), .rst_n(rst_n), .mtime_i(mtime_eff),
                .mem_req_o(l_req[gl]), .mem_we_o(l_we[gl]), .mem_addr_o(l_addr[gl]),
                .mem_wdata_o(l_wdata[gl]), .mem_wmask_o(l_wmask[gl]),
                .mem_ready_i(l_ready[gl]), .mem_rdata_i(l_rline), .mem_err_i(l_err[gl]),
                .ctl_req_i(c_req[gl]), .ctl_we_i(t_we[g]), .ctl_addr_i(ga[11:0]), .ctl_wdata_i(t_wdata[g]),
                .ctl_rdata_o(c_rdata[gl]), .ctl_irq_o(l_irq[gl]),
                .rvfi_valid_o(rv), .rvfi_pc_o(), .rvfi_insn_o(), .rvfi_trap_o(), .rvfi_irq_o(),
                .rvfi_cause_o(), .rvfi_tval_o(), .rvfi_rd_o(), .rvfi_rd_wdata_o(),
                .rvfi_mem_addr_o(), .rvfi_mem_wmask_o(), .rvfi_mem_wdata_o(), .rvfi_mem_amo_o(),
                .sleep_o(sleep)
            );
            assign worker_sleep_o[16*gl +: 16]  = sleep;
            assign worker_retire_o[16*gl +: 16] = rv;
        end
    endgenerate
    assign lane_irq_o = l_irq;

    // Lane memory port: one lane transfer at a time, round robin.
    //   read:  MEM_LAT cycles, then the line (read in the answering cycle)
    //   write: one doubleword per cycle on the bus (16 cycles), then ready

    logic [LB-1:0] p_lane, p_rr;
    logic [7:0]    p_cnt;
    logic [3:0]    p_w;
    logic          p_ok;                       // the line is in RAM

    // the lane write's doubleword this cycle
    logic [63:0]   lw_a, lw_d;
    logic [7:0]    lw_m;
    logic          lw_v;
    always_comb begin
        lw_a = {l_addr[p_lane][63:7], p_w, 3'd0};
        lw_d = l_wdata[p_lane][64 * p_w +: 64];
        lw_m = l_wmask[p_lane][8 * p_w +: 8];
        lw_v = pst == P_WRITE && p_ok && lw_m != 8'd0;
        for (int w = 0; w < 16; w++) begin
            logic [63:0] la;
            la = {l_addr[p_lane][63:7], 7'd0} + 64'(8 * w);
            l_rline[w*64 +: 64] = in_ram(la) ? mem[widx(la)] : 64'd0;
        end
        l_ready = '0; l_err = '0;
        if (pst == P_READ && p_cnt == 8'd0) begin l_ready[p_lane] = 1'b1; l_err[p_lane] = !p_ok; end
        if (pst == P_WRITE && (p_w == 4'd15 || !p_ok)) begin l_ready[p_lane] = 1'b1; l_err[p_lane] = !p_ok; end
    end
    assign lw_valid_o = lw_v;
    assign lw_addr_o  = lw_a;
    assign lw_data_o  = lw_d;
    assign lw_mask_o  = lw_m;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pst <= P_IDLE; p_lane <= '0; p_rr <= '0; p_cnt <= '0; p_w <= '0; p_ok <= 1'b0;
        end else begin
            case (pst)
                P_IDLE: begin
                    logic found;
                    found = 1'b0;
                    for (int i = 0; i < NL; i++) begin
                        int unsigned k;
                        k = (int'(p_rr) + i) % NL;
                        if (!found && l_req[k]) begin
                            found = 1'b1;
                            p_lane <= LB'(k);
                            p_ok   <= in_ram(l_addr[k]);
                            p_cnt  <= 8'(MEM_LAT);
                            p_w    <= 4'd0;
                            pst    <= l_we[k] ? P_WRITE : P_READ;
                        end
                    end
                end
                P_READ: begin
                    if (p_cnt == 8'd0) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
                    else p_cnt <= p_cnt - 8'd1;
                end
                P_WRITE: begin
                    if (p_w == 4'd15 || !p_ok) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
                    else p_w <= p_w + 4'd1;
                end
                default: pst <= P_IDLE;
            endcase
        end
    end

    // ---------------- bus arbitration (none while a lane line is written) ----------------
    //
    // A die-port access: when the round robin picks it, it is sent out instead
    // of granted (X_WAIT); the bus serves the other tiles meanwhile, except
    // other die-port accesses. When the answer is back (X_DONE) the waiting tile
    // is granted first, with the answer on bus_rdata.

    typedef enum logic [1:0] { X_IDLE, X_WAIT, X_DONE } xst_t;
    xst_t          xst;
    logic [CB-1:0] x_core;
    logic [63:0]   x_addr, x_wdata, x_rdata;
    logic          x_we;
    logic [7:0]    x_wmask;
    logic          x_start;                     // the round robin picked a die-port access this cycle
    logic          x_done_gnt;                  // the waiting tile is granted this cycle

    always_comb begin
        any        = 1'b0;
        g          = rr;
        x_start    = 1'b0;
        x_done_gnt = 1'b0;
        if (pst != P_WRITE) begin
            if (xst == X_DONE && t_req[x_core] && t_addr[x_core] == x_addr && t_we[x_core] == x_we) begin
                any        = 1'b1;
                g          = x_core;
                x_done_gnt = 1'b1;
            end else begin
                for (int i = 0; i < NUM_CORES; i++) begin
                    int unsigned k;
                    logic        ext;
                    k   = (int'(rr) + i) % NUM_CORES;
                    ext = in_ext(t_addr[k]) && !t_amo[k];
                    if (!any && !x_start && t_req[k] && !(ext && xst != X_IDLE)) begin
                        if (ext) begin
                            x_start = 1'b1;
                            g       = CB'(k);
                        end else begin
                            any = 1'b1;
                            g   = CB'(k);
                        end
                    end
                end
            end
        end
        t_gnt = '0;
        if (any) t_gnt[g] = 1'b1;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            xst     <= X_IDLE;
            x_core  <= '0;
            x_addr  <= '0;
            x_wdata <= '0;
            x_wmask <= '0;
            x_we    <= 1'b0;
            x_rdata <= '0;
        end else begin
            case (xst)
                X_IDLE: if (x_start) begin
                    xst     <= X_WAIT;
                    x_core  <= g;
                    x_addr  <= t_addr[g];
                    x_we    <= t_we[g];
                    x_wdata <= t_wdata[g];
                    x_wmask <= t_wmask[g];
                end
                X_WAIT: if (ext_ready_i) begin
                    xst     <= X_DONE;
                    x_rdata <= ext_rdata_i;
                end
                // the tile takes the answer; if it no longer asks (it cannot for
                // a load or store at its ROB head) the answer is dropped
                X_DONE: if (x_done_gnt || !(t_req[x_core] && t_addr[x_core] == x_addr && t_we[x_core] == x_we))
                    xst <= X_IDLE;
                default: xst <= X_IDLE;
            endcase
        end
    end

    assign ext_req_o   = xst == X_WAIT;
    assign ext_we_o    = x_we;
    assign ext_addr_o  = x_addr;
    assign ext_wdata_o = x_wdata;
    assign ext_wmask_o = x_wmask;

    assign ga = t_addr[g];

    always_comb begin
        for (int k = 0; k < NL; k++) c_req[k] = any && !t_line[g] && !t_amo[g] && lane_sel(ga, k);
    end

    function automatic logic [63:0] mmio_read(input logic [63:0] a);
        logic [63:0] off;
        logic [63:0] r;
        r   = '0;
        off = a - CLINT;
        if (a >= CLINT && a < CLINT + 64'h1_0000) begin
            if (off < 64'h4000) begin
                for (int h = 0; h < NUM_CORES; h++)
                    if (64'(h) / 64'd2 == (off >> 3)) r[(h % 2) * 32] = msip[h];
            end else if (off == 64'hBFF8) begin
                r = mtime_eff;
            end else if (off < 64'hBFF8) begin
                for (int h = 0; h < NUM_CORES; h++)
                    if (64'(h) == ((off - 64'h4000) >> 3)) r = mtimecmp[h];
            end
        end else if (a >= UART && a < UART + 64'h100 && a[7:3] == 5'd0) begin
            r = uart_rdata;
        end else if (a >= PLIC && a < PLIC + 64'h400_0000) begin
            r = plic_rdata;
        end else begin
            for (int k = 0; k < NL; k++) if (lane_sel(a, k)) r = c_rdata[k];
        end
        return r;
    endfunction

    // ---------------- UART and PLIC ----------------
    wire uart_sel = any && !t_line[g] && ga >= UART && ga < UART + 64'h8;
    wire plic_sel = any && !t_line[g] && ga >= PLIC && ga < PLIC + 64'h400_0000;

    uart16550 u_uart (
        .clk       (clk),
        .rst_n     (rst_n),
        .req_i     (uart_sel),
        .we_i      (t_we[g]),
        .wdata_i   (t_wdata[g]),
        .mask_i    (t_wmask[g]),
        .rdata_o   (uart_rdata),
        .irq_o     (uart_irq),
        .tx_valid_o(uart_tx_valid_o),
        .tx_data_o (uart_tx_data_o),
        .rx_valid_i(uart_rx_valid_i),
        .rx_data_i (uart_rx_data_i),
        .rx_ready_o(uart_rx_ready_o)
    );

    logic [31:1] plic_src;
    always_comb begin
        plic_src    = '0;
        plic_src[1] = uart_irq;
        for (int k = 0; k < NL && k < 30; k++) plic_src[2 + k] = l_irq[k];
    end

    plic #(.NSRC(31), .NHART(NUM_CORES)) u_plic (
        .clk    (clk),
        .rst_n  (rst_n),
        .req_i  (plic_sel),
        .we_i   (t_we[g]),
        .off_i  (ga[25:0]),
        .wdata_i(t_wdata[g]),
        .mask_i (t_wmask[g]),
        .rdata_o(plic_rdata),
        .src_i  (plic_src),
        .meip_o (meip),
        .seip_o (seip)
    );

    // ---------------- atomics ----------------
    logic        amo_wr;      // the granted atomic writes RAM
    logic [63:0] amo_wd;      // its write data, byte lanes positioned like a store
    logic        sc_fail;

    function automatic logic [63:0] amo_op(input logic [4:0] f5, input logic w,
                                           input logic [63:0] old, input logic [63:0] src);
        logic [63:0] a, b;
        a = w ? {{32{old[31]}}, old[31:0]} : old;
        b = w ? {{32{src[31]}}, src[31:0]} : src;
        case (f5)
            5'b00001: return b;                                        // AMOSWAP
            5'b00000: return a + b;                                    // AMOADD
            5'b00100: return a ^ b;                                    // AMOXOR
            5'b01100: return a & b;                                    // AMOAND
            5'b01000: return a | b;                                    // AMOOR
            5'b10000: return ($signed(a) < $signed(b)) ? a : b;        // AMOMIN
            5'b10100: return ($signed(a) < $signed(b)) ? b : a;        // AMOMAX
            5'b11000: return (a < b) ? a : b;                          // AMOMINU
            default:  return (a < b) ? b : a;                          // AMOMAXU
        endcase
    endfunction

    always_comb begin
        logic        w;
        logic [5:0]  sh;
        logic [63:0] old, src, nv;
        w       = (t_wmask[g] != 8'hFF);              // .W: four byte lanes
        sh      = {w & t_wmask[g][4], 5'd0};   // bus addresses are doubleword aligned
        old     = (in_ram(ga) ? mem[widx(ga)] : 64'd0) >> sh;
        src     = t_wdata[g] >> sh;
        sc_fail = !(resv_valid[g] && resv_line[g] == ga[63:6]);
        amo_wr  = 1'b0;
        nv      = '0;
        if (any && t_amo[g] && in_ram(ga)) begin
            if (t_amo_f5[g] == AMO_SC) begin
                amo_wr = !sc_fail;
                nv     = src;
            end else if (t_amo_f5[g] != AMO_LR) begin
                amo_wr = 1'b1;
                nv     = amo_op(t_amo_f5[g], w, old, src);
            end
        end
        amo_wd = nv << sh;
    end

    always_comb begin
        bus_rdata = in_ram(ga) ? mem[widx(ga)] : in_ext(ga) ? (x_done_gnt ? x_rdata : 64'd0) : mmio_read(ga);
        if (t_amo[g] && t_amo_f5[g] == AMO_SC)
            bus_rdata = {63'd0, sc_fail} << {(t_wmask[g] != 8'hFF) & t_wmask[g][4], 5'd0};
        for (int w = 0; w < 8; w++) begin
            logic [63:0] la;
            la = {ga[63:6], 6'd0} + 64'(8 * w);
            bus_rline[w*64 +: 64] = in_ram(la) ? mem[widx(la)] : 64'd0;
        end
        if (lw_v) begin
            // a lane writes back: every L1D sees it like a store
            snoop_valid = 1'b1;
            snoop_addr  = lw_a;
            snoop_wdata = lw_d;
            snoop_wmask = lw_m;
        end else if (pp_wr) begin
            // the die writes the partition: every L1D sees it like a store
            snoop_valid = 1'b1;
            snoop_addr  = pp_a;
            snoop_wdata = pp_wdata_i;
            snoop_wmask = pp_wmask_i;
        end else begin
            snoop_valid = any && (t_we[g] || amo_wr) && in_ram(ga);
            snoop_addr  = ga;
            snoop_wdata = t_amo[g] ? amo_wd : t_wdata[g];
            snoop_wmask = t_wmask[g];
        end
    end

    // ---------------- the partition port (from the die) ----------------
    // It waits for a cycle in which nothing else writes unit memory, then
    // reads or writes one doubleword. Past the partition's end: reads 0,
    // writes nothing.
    assign pp_a       = {HBM_BASE + {pp_addr_i[63:3], 3'd0}};
    assign pp_in      = pp_addr_i < HBM_BYTES;
    assign pp_busy    = load_en_i || lw_v || (any && (t_we[g] || amo_wr) && in_ram(ga));
    assign pp_ready_o = pp_req_i && !pp_busy;
    assign pp_wr      = pp_ready_o && pp_we_i && pp_in;
    assign pp_rdata_o = pp_in ? mem[widx(pp_a)] : 64'd0;

    // ---------------- writes, devices, timer ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr              <= '0;
            mtime           <= '0;
            msip            <= '0;
            exit_valid_o    <= 1'b0;
            exit_src_o      <= 1'b0;
            exit_val_o      <= '0;
            for (int h = 0; h < NUM_CORES; h++) mtimecmp[h] <= '1;
            resv_valid      <= '0;
            for (int h = 0; h < NUM_CORES; h++) resv_line[h] <= '0;
        end else begin
            // LR reservations: set by LR, dropped by the hart's own SC, and by
            // any other hart's (or a lane's) write to the reserved line
            if (any && (t_we[g] || amo_wr) && in_ram(ga))
                for (int h = 0; h < NUM_CORES; h++)
                    if (h != int'(g) && resv_line[h] == ga[63:6]) resv_valid[h] <= 1'b0;
            if (lw_v)
                for (int h = 0; h < NUM_CORES; h++)
                    if (resv_line[h] == lw_a[63:6]) resv_valid[h] <= 1'b0;
            if (pp_wr)
                for (int h = 0; h < NUM_CORES; h++)
                    if (resv_line[h] == pp_a[63:6]) resv_valid[h] <= 1'b0;
            if (any && t_amo[g]) begin
                if (t_amo_f5[g] == AMO_LR) begin
                    resv_valid[g] <= in_ram(ga);
                    resv_line[g]  <= ga[63:6];
                end else if (t_amo_f5[g] == AMO_SC) begin
                    resv_valid[g] <= 1'b0;
                end
            end
            mtime           <= mtime + 64'd1;
            exit_valid_o    <= 1'b0;
            if (any) rr <= CB'((int'(g) + 1) % NUM_CORES);

            if (any && t_we[g]) begin
                logic [63:0] wd, off;
                logic [7:0]  wm;
                wd  = t_wdata[g];
                wm  = t_wmask[g];
                off = ga - CLINT;
                if (in_ram(ga)) begin
                    if (tohost_addr_i != 64'd0 && ga == tohost_addr_i && wm[0] && wd[31:0] != 32'd0) begin
                        exit_valid_o <= 1'b1;
                        exit_src_o   <= 1'b1;
                        exit_val_o   <= {32'd0, wd[31:0]};
                    end
                end else if (ga >= CLINT && ga < CLINT + 64'h1_0000) begin
                    if (off < 64'h4000) begin
                        for (int h = 0; h < NUM_CORES; h++)
                            if (64'(h) / 64'd2 == (off >> 3) && wm[(h % 2) * 4]) msip[h] <= wd[(h % 2) * 32];
                    end else if (off < 64'hBFF8) begin
                        for (int h = 0; h < NUM_CORES; h++)
                            if (64'(h) == ((off - 64'h4000) >> 3))
                                for (int b = 0; b < 8; b++)
                                    if (wm[b]) mtimecmp[h][b*8 +: 8] <= wd[b*8 +: 8];
                    end
                end else if (ga == FINISHER && wm[0]) begin
                    if (wd[15:0] == 16'h5555 || wd[15:0] == 16'h3333) begin
                        exit_valid_o <= 1'b1;
                        exit_src_o   <= 1'b0;
                        exit_val_o   <= (wd[15:0] == 16'h5555) ? 64'd0 : {48'd0, wd[31:16]};
                    end
                end
            end
        end
    end

    // RAM writes (no reset: the image is preloaded before reset is released).
    wire [MB-1:0] wr_idx = widx(ga);
    wire [MB-1:0] ld_idx = widx(load_addr_i);
    wire [MB-1:0] lw_idx = widx(lw_a);
    wire [MB-1:0] pp_idx = widx(pp_a);
    always_ff @(posedge clk) begin
        if (load_en_i) begin
            if (in_ram(load_addr_i)) mem[ld_idx] <= load_data_i;
        end else if (lw_v) begin
            for (int b = 0; b < 8; b++)
                if (lw_m[b]) mem[lw_idx][b*8 +: 8] <= lw_d[b*8 +: 8];
        end else if (any && (t_we[g] || amo_wr) && in_ram(ga)) begin
            for (int b = 0; b < 8; b++)
                if (t_wmask[g][b]) mem[wr_idx][b*8 +: 8] <= (t_amo[g] ? amo_wd[b*8 +: 8] : t_wdata[g][b*8 +: 8]);
        end else if (pp_wr) begin
            for (int b = 0; b < 8; b++)
                if (pp_wmask_i[b]) mem[pp_idx][b*8 +: 8] <= pp_wdata_i[b*8 +: 8];
        end
    end

endmodule : unit
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on LATCH */
