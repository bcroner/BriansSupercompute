// BriansSupercompute unit (spec section 5), at NL lanes (16 on the die).
//
//   * NL + 1 controllers: BriansRISCV tiles (core, L1I, write-through L1D), harts
//     0..NL. Hart 0 is the unit controller, hart k + 1 is lane controller k.
//     All run one SMP Linux.
//   * NL lanes of 16 workers (rtl/lane/lane.sv). Lane k's control registers
//     are at 0x2000_0000 + (k << 20) (4 KB used); its workers' hart ids are
//     NL + 1 + 16k + w.
//   * Unit RAM, 8 MB at 0x8000_0000, and the unit's HBM partition at
//     0x1_0000_0000 (255 MB on the die), both behavioral here and treated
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
    parameter bit          MTIME_EXT = 1'b0,           // take mtime from the die reference (spec 5.5)
    // The unit's HBM partition (spec 5.3): with HBM_VIA_DIE it is not memory in
    // this unit but a window on the die's HBM, reached over the die port
    // through the row's mega-lane cache, at HBM_PART_BASE + unit_id_i *
    // HBM_BYTES. The window is HBM_BYTES wide, so a unit cannot address
    // another's partition: that is the hardware enforcement of spec 5.3.
    // The unit's number comes in on a port, not as a parameter, so all 256
    // units of a die are one parameterization and Verilator's hierarchical
    // build (make die-full) elaborates the unit once rather than 256 times.
`ifdef UNIT_HBM_VIA_DIE
    parameter bit          HBM_VIA_DIE = 1'b1,
`else
    parameter bit          HBM_VIA_DIE = 1'b0,
`endif
    parameter logic [63:0] HBM_PART_BASE = 64'd0
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // which unit this is, for its HBM partition (spec 5.3)
    input  logic [15:0]             unit_id_i,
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
    // this die-port access belongs to a lane's line, not to a controller
    output logic                    ext_lane_o,
    // The die's interrupt to this unit: a word is waiting in MBOX_IN (level, in
    // the die's clock; synchronized here). PLIC source 30. The unit's network
    // (docs/die.md) is kicked this way, so its Linux need not poll.
    input  logic                    ext_irq_i,
    // die-port state, for testbenches: {x_beat, x_amo, x_we, lx_done, lx_pending, p_die, pst, xst}
    output logic [15:0]             dbg_die_o
);
`ifdef UNIT_HIER_BLOCK
    /*verilator hier_block*/        // make die-full: the unit is verilated once, not 256 times
`endif
    localparam int unsigned NUM_CORES = NL + 1;
    localparam int unsigned RAM_WORDS = 32'(RAM_BYTES / 8);
    // with HBM_VIA_DIE the partition is on the die, so this unit holds only its RAM
    localparam logic [63:0] HBM_LOCAL = HBM_VIA_DIE ? 64'd0 : HBM_BYTES;
    localparam int unsigned MEM_WORDS = RAM_WORDS + 32'(HBM_LOCAL / 8);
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
        return (a >= RAM_BASE && a < RAM_BASE + RAM_BYTES) ||
               (!HBM_VIA_DIE && a >= HBM_BASE && a < HBM_BASE + HBM_BYTES);
    endfunction

    // this unit's HBM partition, when it lives on the die (spec 5.3)
    function automatic logic in_hbm_win(input logic [63:0] a);
        return HBM_VIA_DIE && a >= HBM_BASE && a < HBM_BASE + HBM_BYTES;
    endfunction

    // where a window address lands on the die port: this unit's partition only
    function automatic logic [63:0] hbm_die_addr(input logic [63:0] a);
        return EXT_BASE + HBM_PART_BASE + (64'(unit_id_i) * HBM_BYTES) + (a - HBM_BASE);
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
        return (a >= EXT_BASE && a < EXT_BASE + EXT_BYTES) || in_hbm_win(a);
    endfunction

    function automatic logic lane_sel(input logic [63:0] a, input int unsigned k);
        return a >= LANES + (64'(k) << 20) && a < LANES + (64'(k) << 20) + 64'h1000;
    endfunction

    // ---------------- tiles ----------------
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
    logic                 xw_valid, xw_lane;        // a write of the partition on the die completed (xw_lane: a lane's)
    logic [63:0]          xw_addr;                  // its address in this unit's map
    logic [63:0]          ga;                       // its address

    genvar gt;
    generate
        for (gt = 0; gt < NUM_CORES; gt++) begin : gen_tile
            riscv_soc_tile #(
                .CORE_HART_ID(8'(gt)),
                .RAM_BASE    (RAM_BASE),
                .RAM_BYTES   (RAM_BYTES),
                .MEM2_BASE   (HBM_BASE),
                .MEM2_BYTES  (HBM_BYTES),       // page tables and code may live in the partition
                .MEM2_DCACHE (!HBM_VIA_DIE)     // on the die the mega-lane caches its data
            ) u_tile (
                .clk           (clk),
                .rst_n         (rst_n),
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
                .inval_valid_i (xw_valid),
                .inval_addr_i  (xw_addr),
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
    logic          p_die;                      // the line is in the die's HBM partition (spec 5.3)
    logic          lx_start, lx_done;          // the lane's line transfer on the die port
    logic [1023:0] x_line;                     // the line the die port read

    // the lane write's doubleword this cycle
    logic [63:0]   lw_a, lw_d;
    logic [7:0]    lw_m;
    logic          lw_v;
    always_comb begin
        lw_a = {l_addr[p_lane][63:7], p_w, 3'd0};
        lw_d = l_wdata[p_lane][64 * p_w +: 64];
        lw_m = l_wmask[p_lane][8 * p_w +: 8];
        // a line bound for the die's HBM partition leaves on the die port, so it
        // is not written into this unit's memory and is not broadcast to the L1Ds
        lw_v = pst == P_WRITE && p_ok && !p_die && lw_m != 8'd0;
        for (int w = 0; w < 16; w++) begin
            logic [63:0] la;
            la = {l_addr[p_lane][63:7], 7'd0} + 64'(8 * w);
            // a line of the die's partition comes back from the die port; the
            // controllers do not cache that range, so no snoop is needed for it
            l_rline[w*64 +: 64] = p_die       ? x_line[w*64 +: 64] :
                                  in_ram(la)  ? mem[widx(la)]      : 64'd0;
        end
        l_ready = '0; l_err = '0;
        if (pst == P_READ && !p_die && p_cnt == 8'd0) begin l_ready[p_lane] = 1'b1; l_err[p_lane] = !p_ok; end
        if (pst == P_WRITE && !p_die && (p_w == 4'd15 || !p_ok)) begin l_ready[p_lane] = 1'b1; l_err[p_lane] = !p_ok; end
        if (p_die && lx_done) l_ready[p_lane] = 1'b1;
    end
    assign lw_valid_o = lw_v;
    assign lw_addr_o  = lw_a;
    assign lw_data_o  = lw_d;
    assign lw_mask_o  = lw_m;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pst <= P_IDLE; p_lane <= '0; p_rr <= '0; p_cnt <= '0; p_w <= '0; p_ok <= 1'b0; p_die <= 1'b0;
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
                            p_ok   <= in_ram(l_addr[k]) || in_hbm_win(l_addr[k]);
                            p_die  <= in_hbm_win(l_addr[k]);
                            p_cnt  <= 8'(MEM_LAT);
                            p_w    <= 4'd0;
                            pst    <= l_we[k] ? P_WRITE : P_READ;
                        end
                    end
                end
                P_READ: begin
                    if (p_die) begin
                        if (lx_done) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
                    end else if (p_cnt == 8'd0) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
                    else p_cnt <= p_cnt - 8'd1;
                end
                P_WRITE: begin
                    if (p_die) begin
                        if (lx_done) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
                    end else if (p_w == 4'd15 || !p_ok) begin pst <= P_IDLE; p_rr <= LB'((int'(p_lane) + 1) % NL); end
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

    // X_WAIT is the access itself; an atomic in this unit's HBM partition reads
    // first and writes the result back in X_AMO_WR (the partition is this unit's
    // alone, so a read-modify-write over the die port is atomic for it);
    // X_LINE is a lane's 128-byte line, sixteen doublewords; X_FILL is a 64-byte
    // instruction-cache line of the partition, eight.
    typedef enum logic [2:0] { X_IDLE, X_WAIT, X_DONE, X_AMO_WR, X_LINE, X_FILL } xst_t;
    xst_t          xst;
    logic [CB-1:0] x_core;
    logic [63:0]   x_addr, x_uaddr, x_wdata, x_rdata, x_amo_new;
    logic          x_we, x_amo, x_amo_wr, x_line_we, x_fill;
    logic [511:0]  x_fline;                     // the instruction line read
    logic [63:0]   x_lua;                       // the lane line's address in this unit's map
    logic          x_same;                      // the waiting tile still asks for what was fetched
    logic [4:0]    x_f5;
    logic [7:0]    x_wmask;
    logic [4:0]    x_beat;
    logic [63:0]   x_laddr;
    logic          lx_pending;
    logic          x_start;                     // the round robin picked a die-port access this cycle
    logic          x_done_gnt;                  // the waiting tile is granted this cycle

    // the value an atomic writes back, from the value it read
    function automatic logic [63:0] amo_apply(input logic [4:0] f5, input logic [7:0] m,
                                              input logic [63:0] prev, input logic [63:0] wd);
        logic        word_op;
        logic [5:0]  shamt;
        word_op = (m != 8'hFF);
        shamt   = {word_op & m[4], 5'd0};
        return amo_op(f5, word_op, prev >> shamt, wd >> shamt) << shamt;
    endfunction

    always_comb begin
        x_same     = t_req[x_core] && t_addr[x_core] == x_uaddr && t_line[x_core] == x_fill;
        any        = 1'b0;
        g          = rr;
        x_start    = 1'b0;
        x_done_gnt = 1'b0;
        // a lane writing a line to the die's HBM partition does not use the bus
        if (pst != P_WRITE || p_die) begin
            // the waiting tile is the one still asking for that address (x_addr
            // is the die-port address, which differs for the HBM window)
            if (xst == X_DONE && x_same) begin
                any        = 1'b1;
                g          = x_core;
                x_done_gnt = 1'b1;
            end else begin
                for (int i = 0; i < NUM_CORES; i++) begin
                    int unsigned k;
                    logic        ext;
                    k   = (int'(rr) + i) % NUM_CORES;
                    // atomics are supported on this unit's HBM partition, not
                    // on the rest of the die port
                    // (docs/die.md); an instruction line only from the partition
                    ext = in_ext(t_addr[k]) && ((!t_amo[k] && !t_line[k]) || in_hbm_win(t_addr[k]));
                    if (!any && !x_start && t_req[k] && !(ext && (xst != X_IDLE || lx_pending))) begin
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
            x_uaddr <= '0;
            x_wdata <= '0;
            x_wmask <= '0;
            x_we    <= 1'b0;
            x_rdata <= '0;
            x_amo   <= 1'b0;
            x_amo_wr <= 1'b0;
            x_amo_new <= '0;
            x_f5    <= '0;
            x_beat  <= '0;
            x_laddr <= '0;
            x_line_we <= 1'b0;
            x_line  <= '0;
            x_fill  <= 1'b0;
            x_fline <= '0;
            x_lua   <= '0;
            lx_pending <= 1'b0;
            lx_done <= 1'b0;
        end else begin
            lx_done <= 1'b0;
            if (lx_start) lx_pending <= 1'b1;
            case (xst)
                X_IDLE: if (lx_pending) begin               // a lane's line, first
                    xst        <= X_LINE;
                    lx_pending <= 1'b0;
                    x_beat     <= 5'd0;
                    x_line_we  <= l_we[p_lane];
                    x_laddr    <= hbm_die_addr({l_addr[p_lane][63:7], 7'd0});
                    x_lua      <= {l_addr[p_lane][63:7], 7'd0};
                end else if (x_start) begin
                    x_core  <= g;
                    x_uaddr <= t_addr[g];
                    x_addr  <= in_hbm_win(t_addr[g]) ? hbm_die_addr(t_addr[g]) : t_addr[g];
                    x_amo   <= t_amo[g];
                    x_f5    <= t_amo_f5[g];
                    x_wdata <= t_wdata[g];
                    x_wmask <= t_wmask[g];
                    x_fill  <= t_line[g];
                    x_beat  <= 5'd0;
                    if (t_line[g]) begin
                        xst  <= X_FILL;
                        x_we <= 1'b0;
                    end else if (t_amo[g]) begin
                        // LR reads; SC writes if the reservation still holds; the
                        // rest read, then write in X_AMO_WR
                        x_we     <= 1'b0;
                        x_amo_wr <= t_amo_f5[g] != AMO_LR;
                        if (t_amo_f5[g] == AMO_SC) begin
                            if (resv_valid[g] && resv_line[g] == t_addr[g][63:6]) begin
                                xst      <= X_WAIT;         // write it straight out
                                x_we     <= 1'b1;
                                x_amo_wr <= 1'b0;
                            end else begin
                                xst      <= X_DONE;         // failed: nothing goes out
                                x_rdata  <= 64'd1;
                                x_amo_wr <= 1'b0;
                            end
                        end else begin
                            xst <= X_WAIT;
                        end
                    end else begin
                        xst  <= X_WAIT;
                        x_we <= t_we[g];
                    end
                end
                X_WAIT: if (ext_ready_i) begin
                    if (x_amo && x_amo_wr) begin
                        x_rdata   <= ext_rdata_i;           // the value the atomic returns
                        x_amo_new <= amo_apply(x_f5, x_wmask, ext_rdata_i, x_wdata);
                        xst       <= X_AMO_WR;
                    end else begin
                        xst     <= X_DONE;
                        x_rdata <= ext_rdata_i;
                    end
                end
                X_AMO_WR: if (ext_ready_i) xst <= X_DONE;
                // the tile takes the answer; if it no longer asks (it cannot for
                // a load or store at its ROB head) the answer is dropped
                X_DONE: if (x_done_gnt || !x_same)
                    xst <= X_IDLE;
                X_LINE: if (ext_ready_i) begin
                    if (!x_line_we) x_line[{x_beat[3:0], 6'd0} +: 64] <= ext_rdata_i;
                    if (x_beat == 5'd15) begin
                        xst     <= X_IDLE;
                        lx_done <= 1'b1;
                    end else begin
                        x_beat <= x_beat + 5'd1;
                    end
                end
                X_FILL: if (ext_ready_i) begin
                    x_fline[{x_beat[2:0], 6'd0} +: 64] <= ext_rdata_i;
                    x_beat <= x_beat + 5'd1;
                    if (x_beat == 5'd7) xst <= X_DONE;
                end
                default: xst <= X_IDLE;
            endcase
        end
    end

    // A write of the partition as it completes on the die port: the L1Is drop the
    // line, and other harts' LR reservations on it are lost.
    always_comb begin
        xw_lane  = xst == X_LINE;
        xw_addr  = xw_lane ? x_lua + 64'({x_beat, 3'd0}) : x_uaddr;
        xw_valid = ext_req_o && ext_we_o && ext_ready_i && (xw_lane || in_hbm_win(x_uaddr));
    end

    // a lane's line transfer starts when the lane port has picked one in the
    // die's HBM partition and the die port is free
    assign lx_start = p_die && (pst == P_READ || pst == P_WRITE) && !lx_pending && !lx_done && xst == X_IDLE;

    assign ext_lane_o = xst == X_LINE;
    assign dbg_die_o  = {x_beat[3:0], x_amo, x_we, lx_done, lx_pending, p_die, 1'b0, pst[1:0], 1'b0, xst[2:0]};

    always_comb begin
        ext_req_o   = (xst == X_WAIT) || (xst == X_AMO_WR) || (xst == X_LINE) || (xst == X_FILL);
        ext_we_o    = (xst == X_AMO_WR) ? 1'b1 : (xst == X_LINE) ? x_line_we : x_we;
        ext_addr_o  = (xst == X_LINE) ? x_laddr + 64'({x_beat, 3'd0}) :
                      (xst == X_FILL) ? x_addr  + 64'({x_beat, 3'd0}) : x_addr;
        ext_wdata_o = (xst == X_AMO_WR) ? x_amo_new :
                      (xst == X_LINE)   ? l_wdata[p_lane][{x_beat[3:0], 6'd0} +: 64] : x_wdata;
        ext_wmask_o = (xst == X_LINE) ? (x_line_we ? l_wmask[p_lane][{x_beat[3:0], 3'd0} +: 8] : 8'd0)
                                      : x_wmask;
    end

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

    logic [1:0]  ext_irq_s;                       // from the die's clock into this unit's
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) ext_irq_s <= '0;
        else        ext_irq_s <= {ext_irq_s[0], ext_irq_i};
    end

    logic [31:1] plic_src;
    always_comb begin
        plic_src     = '0;
        plic_src[1]  = uart_irq;
        for (int k = 0; k < NL && k < 28; k++) plic_src[2 + k] = l_irq[k];
        plic_src[30] = ext_irq_s[1];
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
            bus_rline[w*64 +: 64] = x_done_gnt ? x_fline[w*64 +: 64] : in_ram(la) ? mem[widx(la)] : 64'd0;
        end
        if (lw_v) begin
            // a lane writes back: every L1D sees it like a store
            snoop_valid = 1'b1;
            snoop_addr  = lw_a;
            snoop_wdata = lw_d;
            snoop_wmask = lw_m;
        end else begin
            snoop_valid = any && (t_we[g] || amo_wr) && in_ram(ga);
            snoop_addr  = ga;
            snoop_wdata = t_amo[g] ? amo_wd : t_wdata[g];
            snoop_wmask = t_wmask[g];
        end
    end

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
            if (xw_valid)
                for (int h = 0; h < NUM_CORES; h++)
                    if ((xw_lane || h != int'(x_core)) && resv_line[h] == xw_addr[63:6]) resv_valid[h] <= 1'b0;
            if (any && t_amo[g]) begin
                if (t_amo_f5[g] == AMO_LR) begin
                    resv_valid[g] <= in_ram(ga) || in_hbm_win(ga);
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
    always_ff @(posedge clk) begin
        if (load_en_i) begin
            if (in_ram(load_addr_i)) mem[ld_idx] <= load_data_i;
        end else if (lw_v) begin
            for (int b = 0; b < 8; b++)
                if (lw_m[b]) mem[lw_idx][b*8 +: 8] <= lw_d[b*8 +: 8];
        end else if (any && (t_we[g] || amo_wr) && in_ram(ga)) begin
            for (int b = 0; b < 8; b++)
                if (t_wmask[g][b]) mem[wr_idx][b*8 +: 8] <= (t_amo[g] ? amo_wd[b*8 +: 8] : t_wdata[g][b*8 +: 8]);
        end
    end

endmodule : unit
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on PINCONNECTEMPTY */
/* verilator lint_on LATCH */
