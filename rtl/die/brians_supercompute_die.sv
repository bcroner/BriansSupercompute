// The BriansSupercompute die (spec section 6), parameterized by NUM_UNITS
// (256 on the die: 16 mega-lanes of 16 units; simulated at 4).
//
//   * NUM_UNITS units (rtl/unit/unit.sv), each on its own reset, released by
//     software through its control window. A unit's die port (0x40_0000_0000 up
//     in its address space) is decoded here: the die's HBM through its row's
//     mega-lane cache, its mailbox and cache operations.
//   * The mesh (rtl/mesh/megalane_mesh.sv): mega-lane caches and the HBM.
//   * Two die clusters (rtl/die/die_cluster.sv) on the mesh edge: the host
//     (HOST_HARTS, 4 on the die) and the die controllers (DCTRL_HARTS, 16 + 1).
//     Their die ports reach the HBM directly, every unit's control window and
//     the die information block.
//
// Address map (docs/die.md):
//
//   from a unit
//     0x40_0000_0000 + a      die HBM byte a, through the mega-lane cache: the shared part
//                             (a < HBM_PART_BASE) and the unit's own partition; any other
//                             unit's partition is refused (reads 0, writes nothing)
//     0x7F_0000_0000 + 0x00   MBOX_IN    (read: the word the clusters left for the unit; a
//                             cluster's write raises the unit's PLIC source 30 until
//                             the unit reads it)
//                    + 0x08   MBOX_OUT   (write: a word for the clusters)
//                    + 0x10   ML_CLEAN   (write an HBM offset: write that line back)
//                    + 0x18   ML_FLUSH   (write an HBM offset: write back and drop it)
//                    + 0x20   UNIT_ID    + 0x28 NUM_UNITS   + 0x30 ROW_UNITS (read only)
//   from the host and die-controller clusters
//     0x40_0000_0000 + a      die HBM byte a, straight to HBM (no mega-lane cache)
//     0x100_0000_0000 + (u << 32) + off    unit u's control window:
//         0x00 RUN        bit 0: 1 releases the unit from reset, 0 holds it
//         0x08 LOAD_ADDR  unit address of the next LOAD_DATA
//         0x10 LOAD_DATA  write: stores the doubleword into the unit's RAM (only
//                         while it is held in reset), LOAD_ADDR += 8
//         0x18 MBOX_TO    the unit's MBOX_IN
//         0x20 MBOX_FROM  the unit's MBOX_OUT (read only)
//         0x28 STATUS     bit 0 running, bit 1 exited (finisher), cleared by a RUN write
//         0x30 EXIT_VAL   the finisher's exit code
//         0x38 CLKDIV     bits 7:0 divisor, bit 8 gate
//         0x40 CONSOLE    read: takes the next character the unit printed (bit 8: there was
//                         one; bit 9: some were lost); write: a character for the unit's UART
//         0x48 EVENT      bit 0 exited, bit 1 MBOX_OUT written (write 1 to clear), bit 2
//                         console characters waiting; bits 0 and 1 are kept per cluster
//         0x50 EVENT_EN   which of them interrupt the asking cluster (its PLIC source 2)
//     0x200_0000_0000 + off   the same registers in every unit at once (writes only)
//     0x300_0000_0000 + 0x00 NUM_UNITS, 0x08 ROW_UNITS, 0x10 UNIT_LANES,
//                       0x18 HOST_HARTS, 0x20 DCTRL_HARTS, 0x28 HBM_PART_BASE,
//                       0x30 bytes per partition (read only),
//                       0x40-0x58 one bit per unit with an enabled event for the asking cluster
//   HBM partitions (spec 5.3): HBM bytes [HBM_PART_BASE + u * PART_BYTES, + PART_BYTES)
//   are unit u's, at 0x1_0000_0000 in its own map. The clusters reach them at
//   their place in the HBM window, through the owner's mega-lane cache, so a
//   unit and the clusters always see the same data there.
/* verilator lint_off UNUSEDSIGNAL */
module brians_supercompute_die
    import riscv_mclass_pkg::*;
#(
`ifdef DIE_UNITS
    parameter int unsigned NUM_UNITS      = `DIE_UNITS,
`else
    parameter int unsigned NUM_UNITS      = 4,
`endif
`ifdef UNIT_LANES
    parameter int unsigned UNIT_LANES     = `UNIT_LANES,
`else
    parameter int unsigned UNIT_LANES     = 2,
`endif
    parameter int unsigned ROW_UNITS      = 16,
    parameter int unsigned HOST_HARTS     = 4,
    parameter int unsigned DCTRL_HARTS    = 17,
    // RAM for the clusters: 32 MB each, enough for Linux on them (docs/die.md)
    parameter logic [63:0] HOST_RAM_BYTES = 64'h0200_0000,
    parameter logic [63:0] DCTRL_RAM_BYTES = 64'h0200_0000,
    parameter int unsigned ML_SLICE_LINES = 2048,   // 256 KB per unit, 4 MB per mega-lane
    parameter int unsigned HBM_LAT        = 24,
    // How HBM is divided (spec 5.3). The clusters' shared area is the bottom
    // HBM_SHARED_MB: the job of docs/die.md lives there, and every unit can
    // read it through its mega-lane cache. What is left is divided equally
    // between the units, so on the die (64 GB, 256 MB shared, 256 units) each
    // unit's partition is 255 MB. The die refuses a unit any partition but its own.
`ifdef DIE_HBM_MB
    parameter int unsigned HBM_TOTAL_MB   = `DIE_HBM_MB,
`else
    parameter int unsigned HBM_TOTAL_MB   = 16,     // the die's HBM capacity (65,536 on the die)
`endif
    parameter int unsigned HBM_SHARED_MB  = 4,      // the clusters' shared area (256 on the die)
    // Where a unit's Linux keeps the memory of its partition. 1, the die: in HBM,
    // through its mega-lane cache, one doubleword per access. 0 is for simulation
    // only: each unit holds a private copy of that much memory inside itself, so
    // its Linux boots in a tenth of the cycles (docs/unit.md). The partition in
    // HBM is still there and still reached through the die port's HBM window,
    // which is where the unit's network rings are, so the network runs the same
    // either way (make die-net-linux).
`ifdef DIE_UNIT_HBM_LOCAL
    parameter bit          UNIT_HBM_VIA_DIE = 1'b0,
`else
    parameter bit          UNIT_HBM_VIA_DIE = 1'b1,
`endif
    // The board link's endpoint (spec 9): 0 = the model inside pcie_link, for
    // this die on its own; 1 = the other package, on the pcie_lnk_* pins.
    parameter bit          PCIE_EXT_EP    = 1'b0,
    parameter logic [31:0] PCIE_EP_REG_BASE = 32'h1000_0000
)(
    input  logic                  clk,
    input  logic                  rst_n,
    // testbench preloads (before reset is released)
    input  logic [NUM_UNITS-1:0]  unit_load_en_i,
    input  logic                  host_load_en_i,
    input  logic                  dctrl_load_en_i,
    input  logic                  hbm_load_en_i,
    input  logic [63:0]           load_addr_i,
    input  logic [63:0]           load_data_i,
    input  logic [63:0]           host_tohost_addr_i,
    // the host's exit and consoles
    output logic                  host_exit_valid_o,
    output logic [63:0]           host_exit_val_o,
    output logic                  host_uart_valid_o,
    output logic [7:0]            host_uart_data_o,
    input  logic                  host_uart_rx_valid_i,       // console input
    input  logic [7:0]            host_uart_rx_data_i,
    output logic                  host_uart_rx_ready_o,
    output logic                  dctrl_uart_valid_o,
    output logic [7:0]            dctrl_uart_data_o,
    input  logic                  dctrl_uart_rx_valid_i,       // console input
    input  logic [7:0]            dctrl_uart_rx_data_i,
    output logic                  dctrl_uart_rx_ready_o,
    output logic [NUM_UNITS-1:0]  unit_uart_valid_o,
    output logic [7:0]            unit_uart_data_o [NUM_UNITS],
    output logic [NUM_UNITS-1:0]  unit_running_o,
    output logic [NUM_UNITS-1:0]  unit_exited_o,
    // the board link's pins, to the BriansArch package's endpoint (PCIE_EXT_EP)
    output logic                  pcie_lnk_req_o,
    output logic                  pcie_lnk_we_o,
    output logic [31:0]           pcie_lnk_addr_o,
    output logic [63:0]           pcie_lnk_wdata_o,
    output logic [7:0]            pcie_lnk_wmask_o,
    input  logic                  pcie_lnk_ready_i,
    input  logic [63:0]           pcie_lnk_rdata_i,
    output logic                  pcie_lnk_up_o,
    // telemetry
    output logic [63:0]           ml_hits_o,
    output logic [63:0]           ml_misses_o,
    output logic [63:0]           ml_writebacks_o,
    output logic [63:0]           hbm_reads_o,
    output logic [63:0]           hbm_writes_o,
    output logic [63:0]           hbm_oob_o,
    output logic [63:0]           part_denied_o      // unit accesses refused for reaching another unit's partition
);
    localparam logic [63:0] HBM_WIN   = 64'h40_0000_0000;
    localparam logic [63:0] HBM_SIZE  = 64'h10_0000_0000;   // 64 GB
    localparam logic [63:0] UREG_WIN  = 64'h7F_0000_0000;
    localparam logic [63:0] UCTL_WIN  = 64'h100_0000_0000;
    localparam logic [63:0] BCAST_WIN = 64'h200_0000_0000;
    localparam logic [63:0] INFO_WIN  = 64'h300_0000_0000;
    localparam logic [1:0]  OP_RD = 2'd0, OP_WR = 2'd1, OP_CLEAN = 2'd2, OP_FLUSH = 2'd3;
    localparam int unsigned RW = (NUM_UNITS < ROW_UNITS) ? NUM_UNITS : ROW_UNITS;
    localparam logic [63:0] HBM_PART_BASE = 64'(HBM_SHARED_MB) << 20;
    localparam logic [63:0] PART_BYTES    = ((64'(HBM_TOTAL_MB) - 64'(HBM_SHARED_MB)) << 20) / 64'(NUM_UNITS);
    localparam logic [63:0] PART_END      = HBM_PART_BASE + 64'(NUM_UNITS) * PART_BYTES;
    localparam int unsigned UB         = (NUM_UNITS > 1) ? $clog2(NUM_UNITS) : 1;

`ifndef SYNTHESIS
    initial begin
        if (HBM_SHARED_MB >= HBM_TOTAL_MB)
            $error("HBM_SHARED_MB (%0d) leaves nothing for the units' partitions of HBM_TOTAL_MB (%0d)",
                   HBM_SHARED_MB, HBM_TOTAL_MB);
        if (PART_BYTES == 64'd0)
            $error("%0d units do not fit in the %0d MB of HBM left after the shared area",
                   NUM_UNITS, HBM_TOTAL_MB - HBM_SHARED_MB);
        if (PART_BYTES[6:0] != 7'd0)
            $error("a partition (%0d bytes) must be whole 128-byte lines", PART_BYTES);
    end
`endif

    // ---------------- per-unit control state ----------------
    logic [NUM_UNITS-1:0] run, exited, ld_en;
    logic [63:0]          ld_addr   [NUM_UNITS];
    logic [63:0]          ld_data   [NUM_UNITS];
    logic [63:0]          mbox_to   [NUM_UNITS];
    logic [63:0]          mbox_from [NUM_UNITS];
    logic [NUM_UNITS-1:0] mbox_pend;               // MBOX_TO written, not yet read by the unit: its interrupt
    logic [63:0]          exit_val  [NUM_UNITS];
    logic [NUM_UNITS-1:0] u_exit_valid;
    logic [63:0]          u_exit_val [NUM_UNITS];
    logic [7:0]           clkdiv    [NUM_UNITS];      // this unit's clock is the reference / (clkdiv + 1)
    logic [NUM_UNITS-1:0] clkgate;                    // its clock is stopped
    logic [NUM_UNITS-1:0] uclk;                       // its core clock (spec 5.5)

    // The die's timebase: counted on the reference, so every unit's mtime and
    // the clusters' agree whatever their core clocks do (spec 5.5).
    logic [63:0] die_mtime;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) die_mtime <= '0;
        else        die_mtime <= die_mtime + 64'd1;
    end
    assign unit_running_o = run;
    assign unit_exited_o  = exited;

    // ---------------- unit die ports ----------------
    logic [NUM_UNITS-1:0] ux_req, ux_we, ux_ready;
    logic [63:0]          ux_addr  [NUM_UNITS];
    logic [63:0]          ux_wdata [NUM_UNITS];
    logic [7:0]           ux_wmask [NUM_UNITS];
    logic [63:0]          ux_rdata [NUM_UNITS];

    // mesh unit ports
    logic [NUM_UNITS-1:0] m_req, m_rsp;
    logic [1:0]           m_op    [NUM_UNITS];
    logic [35:0]          m_addr  [NUM_UNITS];
    logic [63:0]          m_rdata [NUM_UNITS];

    // unit-side register accesses answer one cycle later
    logic [NUM_UNITS-1:0] ur_rsp;
    logic [63:0]          ur_rdata [NUM_UNITS];

    function automatic logic in_part(input logic [63:0] off, input int unsigned u);   // unit u's partition
        return off >= HBM_PART_BASE + 64'(u) * PART_BYTES && off < HBM_PART_BASE + (64'(u) + 64'd1) * PART_BYTES;
    endfunction

    // Which HBM offsets unit u may touch: the shared part and its own partition
    // (spec 5.3: hardware-enforced partitions). Anything else in the HBM window,
    // or an ML_CLEAN / ML_FLUSH of such an offset, is answered by the unit's
    // registers instead: it reads 0 and writes nothing, and is counted.
    function automatic logic hbm_allowed(input logic [63:0] off, input int unsigned u);
        return off < HBM_PART_BASE || in_part(off, u);
    endfunction
    function automatic logic ux_is_win(input logic [63:0] a);
        return a >= HBM_WIN && a < HBM_WIN + HBM_SIZE;
    endfunction
    function automatic logic ux_is_mop(input logic [63:0] a, input logic we);     // ML_CLEAN, ML_FLUSH
        return we && (a == UREG_WIN + 64'h10 || a == UREG_WIN + 64'h18);
    endfunction

    // The partition engine: a cluster access to a unit's partition goes in on that
    // unit's own mesh port, in between the unit's accesses, so it uses the same
    // mega-lane cache line as the unit does. It is on the die's clock: the unit
    // may be running, held in reset or have its clock gated.
    logic                 pa_busy, pa_own, pa_ack, pa_cs, pa_we;
    logic [UB-1:0]        pa_u;
    logic [35:0]          pa_addr;
    logic [63:0]          pa_wdata, pa_rdata, part_denied;
    logic [7:0]           pa_wmask;
    logic [NUM_UNITS-1:0] ux_mesh, ux_deny, pa_at;     // the unit's access is for the mesh / refused; the engine has its port
    logic [63:0]          m_wdata [NUM_UNITS];
    logic [7:0]           m_wmask [NUM_UNITS];

    always_comb begin
        for (int u = 0; u < NUM_UNITS; u++) begin
            logic [63:0] a, off;
            logic        ok;
            a           = ux_addr[u];
            off         = ux_is_win(a) ? a - HBM_WIN : ux_wdata[u];
            ok          = hbm_allowed(off, u);
            ux_mesh[u]  = (ux_is_win(a) || ux_is_mop(a, ux_we[u])) && ok;
            ux_deny[u]  = (ux_is_win(a) || ux_is_mop(a, ux_we[u])) && !ok;
            pa_at[u]    = pa_own && 32'(pa_u) == u;
            m_req[u]    = pa_at[u] || (ux_req[u] && ux_mesh[u]);
            m_op[u]     = pa_at[u] ? (pa_we ? OP_WR : OP_RD) :
                          (a == UREG_WIN + 64'h10) ? OP_CLEAN : (a == UREG_WIN + 64'h18) ? OP_FLUSH :
                          ux_we[u] ? OP_WR : OP_RD;
            m_addr[u]   = pa_at[u] ? pa_addr  : off[35:0];
            m_wdata[u]  = pa_at[u] ? pa_wdata : ux_wdata[u];
            m_wmask[u]  = pa_at[u] ? pa_wmask : ux_wmask[u];
            ux_ready[u] = ux_mesh[u] ? (m_rsp[u] && !pa_at[u]) : ur_rsp[u];
            ux_rdata[u] = ux_mesh[u] ? m_rdata[u] : ur_rdata[u];
        end
    end

    // ---------------- cluster die ports ----------------
    logic [1:0]  cx_req, cx_we, cx_ready;
    logic [63:0] cx_addr  [2];
    logic [63:0] cx_wdata [2];
    logic [7:0]  cx_wmask [2];
    logic [63:0] cx_rdata [2];
    // mesh edge ports: 0 the host cluster, 1 the die-controller cluster, 2 the
    // PCIe DMA engine (spec section 9)
    localparam int unsigned NEDGE = 3;
    logic [NEDGE-1:0] e_req, e_rsp;
    logic [1:0]       e_op    [NEDGE];
    logic [35:0]      e_addr  [NEDGE];
    logic [63:0]      e_wdata [NEDGE];
    logic [7:0]       e_wmask [NEDGE];
    logic [63:0]      e_rdata [NEDGE];

    // ---------------- the link to the BriansArch package ----------------
    localparam logic [63:0] PCIE_WIN = 64'h2000_0000;      // in the host cluster's map
    logic        pcie_reg_req, pcie_reg_ready;
    logic [63:0] pcie_reg_rdata;
    logic        pcie_link_up, pcie_dma_we;
    logic [63:0] pcie_dma_words;
    logic [1:0]  cr_rsp;
    logic [63:0] cr_rdata [2];

    function automatic logic cx_in_win(input logic [63:0] a);       // anywhere in the HBM window
        return a >= HBM_WIN && a < HBM_WIN + HBM_SIZE;
    endfunction
    function automatic logic cx_is_part(input logic [63:0] a);      // a unit's partition
        return a >= HBM_WIN + HBM_PART_BASE && a < HBM_WIN + PART_END;
    endfunction
    function automatic logic cx_is_hbm(input logic [63:0] a);       // HBM through the mesh edge
        return cx_in_win(a) && !cx_is_part(a);
    endfunction

    function automatic logic cx_is_pcie(input logic [63:0] a);
        return a >= PCIE_WIN && a < PCIE_WIN + 64'h1000;
    endfunction

    always_comb begin
        for (int ci = 0; ci < 2; ci++) begin
            e_req[ci]    = cx_req[ci] && cx_is_hbm(cx_addr[ci]);
            e_op[ci]     = cx_we[ci] ? OP_WR : OP_RD;
            e_addr[ci]   = 36'(cx_addr[ci] - HBM_WIN);
            e_wdata[ci]  = cx_wdata[ci];
            e_wmask[ci]  = cx_wmask[ci];
            cx_ready[ci] = cx_is_part(cx_addr[ci]) ? (pa_ack && pa_cs == 1'(ci)) :
                           cx_is_hbm(cx_addr[ci]) ? e_rsp[ci] :
                           (ci == 0 && cx_is_pcie(cx_addr[ci])) ? pcie_reg_ready : cr_rsp[ci];
            cx_rdata[ci] = cx_is_part(cx_addr[ci]) ? pa_rdata :
                           cx_is_hbm(cx_addr[ci]) ? e_rdata[ci] :
                           (ci == 0 && cx_is_pcie(cx_addr[ci])) ? pcie_reg_rdata : cr_rdata[ci];
        end
        // only the host cluster reaches the root complex
        pcie_reg_req = cx_req[0] && cx_is_pcie(cx_addr[0]);
    end

    logic pcie_irq;
    pcie_link #(.EXT_EP(PCIE_EXT_EP), .EP_REG_BASE(PCIE_EP_REG_BASE)) u_pcie (
        .lnk_req_o   (pcie_lnk_req_o),
        .lnk_we_o    (pcie_lnk_we_o),
        .lnk_addr_o  (pcie_lnk_addr_o),
        .lnk_wdata_o (pcie_lnk_wdata_o),
        .lnk_wmask_o (pcie_lnk_wmask_o),
        .lnk_ready_i (pcie_lnk_ready_i),
        .lnk_rdata_i (pcie_lnk_rdata_i),
        .lnk_up_o    (pcie_lnk_up_o),
        .clk         (clk),
        .rst_n       (rst_n),
        .reg_req_i   (pcie_reg_req),
        .reg_we_i    (cx_we[0]),
        .reg_addr_i  (cx_addr[0][11:0]),
        .reg_wdata_i (cx_wdata[0]),
        .reg_ready_o (pcie_reg_ready),
        .reg_rdata_o (pcie_reg_rdata),
        .hbm_req_o   (e_req[2]),
        .hbm_we_o    (pcie_dma_we),
        .hbm_addr_o  (e_addr[2]),
        .hbm_wdata_o (e_wdata[2]),
        .hbm_wmask_o (e_wmask[2]),
        .hbm_rsp_i   (e_rsp[2]),
        .hbm_rdata_i (e_rdata[2]),
        .irq_o       (pcie_irq),
        .link_up_o   (pcie_link_up),
        .dma_words_o (pcie_dma_words)
    );
    assign e_op[2] = pcie_dma_we ? OP_WR : OP_RD;

    // ---------------- the partition engine ----------------
    // One cluster access at a time; the clusters alternate. It takes the unit's
    // mesh port only when the unit has no mesh access of its own under way.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pa_busy <= 1'b0; pa_own <= 1'b0; pa_ack <= 1'b0; pa_cs <= 1'b0; pa_u <= '0;
            pa_addr <= '0; pa_wdata <= '0; pa_wmask <= '0; pa_we <= 1'b0; pa_rdata <= '0;
            part_denied <= '0;
        end else begin
            logic [63:0] den;
            pa_ack <= 1'b0;
            if (!pa_busy && !pa_ack) begin
                logic found;
                found = 1'b0;
                for (int i = 1; i <= 2; i++) begin
                    logic k;
                    k = pa_cs + 1'(i);                             // the other cluster first
                    if (!found && cx_req[k] && cx_is_part(cx_addr[k])) begin
                        found    = 1'b1;
                        pa_busy  <= 1'b1;
                        pa_cs    <= k;
                        for (int u = 0; u < NUM_UNITS; u++) if (in_part(cx_addr[k] - HBM_WIN, u)) pa_u <= UB'(u);
                        pa_addr  <= 36'(cx_addr[k] - HBM_WIN);
                        pa_we    <= cx_we[k];
                        pa_wdata <= cx_wdata[k];
                        pa_wmask <= cx_wmask[k];
                    end
                end
            end else if (pa_busy && !pa_own) begin
                if (!(ux_req[pa_u] && ux_mesh[pa_u])) pa_own <= 1'b1;
            end else if (pa_own && m_rsp[pa_u]) begin
                pa_busy  <= 1'b0;
                pa_own   <= 1'b0;
                pa_ack   <= 1'b1;
                pa_rdata <= m_rdata[pa_u];
            end
            den = '0;
            for (int u = 0; u < NUM_UNITS; u++) if (ux_req[u] && ux_deny[u] && ur_rsp[u]) den = den + 64'd1;
            part_denied <= part_denied + den;
        end
    end
    assign part_denied_o = part_denied;

    // ---------------- control registers ----------------
    // One cluster register access per cycle (round robin) and every unit's own
    // register access, all answering the cycle after.
    logic        cr_rr;
    logic        cw_sel;            // a cluster register access this cycle
    logic        cw_cs;             // from cluster cw_cs
    logic        cw_we, cw_uctl, cw_bc;
    logic [7:0]  cw_unit;
    logic [31:0] cw_off;
    logic [63:0] cw_addr, cw_wd;

    always_comb begin
        cw_sel = 1'b0;
        cw_cs  = 1'b0;
        for (int i = 0; i < 2; i++) begin
            logic k;
            k = 1'(cr_rr + 1'(i));
            if (!cw_sel && cx_req[k] && !cx_in_win(cx_addr[k]) && !(k == 0 && cx_is_pcie(cx_addr[k])) && !cr_rsp[k]) begin cw_sel = 1'b1; cw_cs = k; end
        end
        cw_addr = cx_addr[cw_cs];
        cw_wd   = cx_wdata[cw_cs];
        cw_we   = cw_sel && cx_we[cw_cs];
        cw_uctl = cw_addr >= UCTL_WIN && cw_addr < BCAST_WIN + 64'h1_0000_0000;
        cw_bc   = cw_addr >= BCAST_WIN;
        cw_unit = cw_addr[39:32];
        cw_off  = cw_addr[31:0];
    end

    // events, per cluster (0 the host, 1 the die controllers), and the consoles
    logic [1:0]           evt     [2][NUM_UNITS];      // exited, MBOX_OUT written
    logic [2:0]           evt_en  [2][NUM_UNITS];
    logic [255:0]         evt_any [2];                 // units with an enabled event
    logic [1:0]           evt_irq;
    logic [NUM_UNITS-1:0] con_valid, con_lost, con_pop, con_push;
    logic [7:0]           con_data [NUM_UNITS];
    always_comb begin
        for (int k = 0; k < 2; k++) begin
            evt_any[k] = '0;
            for (int u = 0; u < NUM_UNITS; u++)
                evt_any[k][u] = |({con_valid[u], evt[k][u]} & evt_en[k][u]);
            evt_irq[k] = |evt_any[k];
        end
    end

    function automatic logic [63:0] uctl_read(input logic k, input int unsigned u, input logic [31:0] off);
        case (off)
            32'h00: return {63'd0, run[u]};
            32'h08: return ld_addr[u];
            32'h18: return mbox_to[u];
            32'h20: return mbox_from[u];
            32'h28: return {62'd0, exited[u], run[u]};
            32'h30: return exit_val[u];
            32'h38: return {55'd0, clkgate[u], clkdiv[u]};
            32'h40: return {54'd0, con_lost[u], con_valid[u], con_data[u]};
            32'h48: return {61'd0, con_valid[u], evt[k][u]};
            32'h50: return {61'd0, evt_en[k][u]};
            default: return 64'd0;
        endcase
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cr_rsp      <= '0;
            cr_rr       <= 1'b0;
            cr_rdata[0] <= '0;
            cr_rdata[1] <= '0;
        end else begin
            cr_rsp <= '0;
            if (cw_sel) begin
                cr_rr          <= ~cw_cs;
                cr_rsp[cw_cs]  <= 1'b1;
                cr_rdata[cw_cs] <= '0;
                if (!cw_we && cw_uctl && !cw_bc && 32'(cw_unit) < NUM_UNITS) begin
                    cr_rdata[cw_cs] <= uctl_read(cw_cs, 32'(cw_unit), cw_off);
                end else if (!cw_we && cw_addr >= INFO_WIN && cw_addr < INFO_WIN + 64'h1000) begin
                    case (cw_addr[11:0])
                        12'h000: cr_rdata[cw_cs] <= 64'(NUM_UNITS);
                        12'h008: cr_rdata[cw_cs] <= 64'(RW);
                        12'h010: cr_rdata[cw_cs] <= 64'(UNIT_LANES);
                        12'h018: cr_rdata[cw_cs] <= 64'(HOST_HARTS);
                        12'h020: cr_rdata[cw_cs] <= 64'(DCTRL_HARTS);
                        12'h028: cr_rdata[cw_cs] <= HBM_PART_BASE;
                        12'h030: cr_rdata[cw_cs] <= PART_BYTES;
                        12'h040, 12'h048, 12'h050, 12'h058:
                                 cr_rdata[cw_cs] <= evt_any[cw_cs][{cw_addr[4:3], 6'd0} +: 64];
                        default: cr_rdata[cw_cs] <= '0;
                    endcase
                end
            end
        end
    end

    // each unit's registers
    genvar gu;
    generate
        for (gu = 0; gu < NUM_UNITS; gu++) begin : gen_uregs
            wire mine = cw_we && cw_uctl && (cw_bc || 32'(cw_unit) == gu);
            wire mine_rd = cw_sel && !cw_we && cw_uctl && !cw_bc && 32'(cw_unit) == gu;
            assign con_pop[gu]  = mine_rd && cw_off == 32'h40;
            assign con_push[gu] = mine && cw_off == 32'h40;
            wire uacc = ux_req[gu] && !ux_mesh[gu] && !ur_rsp[gu];
            wire [63:0] uoff = ux_addr[gu] - UREG_WIN;
            always_ff @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    run[gu]       <= 1'b0;
                    exited[gu]    <= 1'b0;
                    ld_en[gu]     <= 1'b0;
                    ld_addr[gu]   <= '0;
                    ld_data[gu]   <= '0;
                    mbox_to[gu]   <= '0;
                    mbox_from[gu] <= '0;
                    mbox_pend[gu] <= 1'b0;
                    clkdiv[gu]    <= 8'd0;
                    clkgate[gu]   <= 1'b1;               // every unit starts with its clock stopped (README 7.3)
                    exit_val[gu]  <= '0;
                    for (int k = 0; k < 2; k++) begin evt[k][gu] <= '0; evt_en[k][gu] <= '0; end
                    ur_rsp[gu]    <= 1'b0;
                    ur_rdata[gu]  <= '0;
                end else begin
                    ld_en[gu]  <= 1'b0;
                    ur_rsp[gu] <= 1'b0;
                    if (mine) begin
                        case (cw_off)
                            32'h00: begin run[gu] <= cw_wd[0]; exited[gu] <= 1'b0; end
                            32'h08: ld_addr[gu] <= cw_wd;
                            32'h10: if (!run[gu]) begin
                                        ld_en[gu]   <= 1'b1;
                                        ld_data[gu] <= cw_wd;
                                        ld_addr[gu] <= ld_addr[gu] + 64'd8;
                                    end
                            32'h18: mbox_to[gu] <= cw_wd;
                            32'h48: evt[cw_cs][gu]    <= evt[cw_cs][gu] & ~cw_wd[1:0];
                            32'h50: evt_en[cw_cs][gu] <= cw_wd[2:0];
                            32'h38: if (!run[gu]) begin               // CLKDIV: only while held in reset
                                        clkdiv[gu]  <= cw_wd[7:0];
                                        clkgate[gu] <= cw_wd[8];
                                    end else begin
                                        clkgate[gu] <= cw_wd[8];      // gating is allowed any time
                                    end
                            default: ;
                        endcase
                    end
                    if (!run[gu]) mbox_pend[gu] <= 1'b0;       // nothing is pending for a unit in reset
                    if (u_exit_valid[gu] && run[gu]) begin
                        exited[gu]   <= 1'b1;
                        exit_val[gu] <= u_exit_val[gu];
                        for (int k = 0; k < 2; k++) evt[k][gu][0] <= 1'b1;
                    end
                    if (uacc) begin
                        ur_rsp[gu] <= 1'b1;
                        if (ux_we[gu]) begin
                            if (uoff == 64'h08) begin
                                mbox_from[gu] <= ux_wdata[gu];
                                for (int k = 0; k < 2; k++) evt[k][gu][1] <= 1'b1;
                            end
                            ur_rdata[gu] <= '0;
                        end else begin
                            if (uoff == 64'h00) mbox_pend[gu] <= 1'b0;     // the unit has it
                            case (uoff)
                                64'h00:  ur_rdata[gu] <= mbox_to[gu];
                                64'h08:  ur_rdata[gu] <= mbox_from[gu];
                                64'h20:  ur_rdata[gu] <= 64'(gu);
                                64'h28:  ur_rdata[gu] <= 64'(NUM_UNITS);
                                64'h30:  ur_rdata[gu] <= 64'(RW);
                                // where this unit's HBM partition is in die HBM,
                                // so its software can flush a line of it out
                                64'h38:  ur_rdata[gu] <= HBM_PART_BASE + 64'(gu) * PART_BYTES;
                                64'h40:  ur_rdata[gu] <= HBM_PART_BASE;
                                64'h48:  ur_rdata[gu] <= PART_BYTES;
                                default: ur_rdata[gu] <= '0;
                            endcase
                        end
                    end
                    // a cluster's word for the unit: its interrupt, until the unit reads
                    // MBOX_IN (last, so a word written as the unit reads the one before it
                    // still interrupts)
                    if (mine && cw_off == 32'h18 && run[gu]) mbox_pend[gu] <= 1'b1;
                end
            end
        end
    endgenerate

    // ---------------- units ----------------
    genvar u;
    generate
        for (u = 0; u < NUM_UNITS; u++) begin : gen_unit
            logic                     exit_src_unused, lw_valid_unused;
            logic                     rx_valid, rx_ready, rx_full_unused, rx_lost_unused, con_full_unused;
            logic [7:0]               rx_data;
            logic [63:0]              lw_addr_unused, lw_data_unused;
            logic [7:0]               lw_mask_unused;
            logic [UNIT_LANES-1:0]    lane_irq_unused;
            logic [16*UNIT_LANES-1:0] worker_sleep_unused, worker_retire_unused;
            logic [UNIT_LANES:0]      core_stall_unused;
            logic [DECODE_WIDTH-1:0]  commit_valid_unused [UNIT_LANES+1];
            logic [63:0]              minstret_unused     [UNIT_LANES+1];
            logic                     urst_n;
            logic                     uload_en;
            logic [63:0]              uload_addr, uload_data;

            assign urst_n     = rst_n && run[u];
            assign uload_en   = unit_load_en_i[u] || ld_en[u];
            assign uload_addr = unit_load_en_i[u] ? load_addr_i : ld_addr[u] - 64'd8;
            assign uload_data = unit_load_en_i[u] ? load_data_i : ld_data[u];

            // this unit's core clock (spec 5.5): the die reference while it is
            // held in reset, so the clusters can load its RAM at full rate,
            // then reference / (CLKDIV + 1) once it is released
            unit_clock u_clk (
                .clk    (clk),
                .rst_n  (rst_n),
                .run_i  (run[u]),
                .div_i  (clkdiv[u]),
                .gate_i (clkgate[u]),
                .uclk_o (uclk[u])
            );

            // the unit's own side of the die port, in its own clock
            logic        ex_req, ex_we, ex_ready, ex_lane_unused;
            logic [15:0] ex_dbg_unused;
            logic [63:0] ex_addr, ex_wdata, ex_rdata;
            logic [7:0]  ex_wmask;

            unit_port_cdc u_cdc (
                .uclk     (uclk[u]),
                .urst_n   (urst_n),
                .u_req_i  (ex_req),
                .u_we_i   (ex_we),
                .u_addr_i (ex_addr),
                .u_wdata_i(ex_wdata),
                .u_wmask_i(ex_wmask),
                .u_ready_o(ex_ready),
                .u_rdata_o(ex_rdata),
                .clk      (clk),
                .rst_n    (rst_n),
                .d_req_o  (ux_req[u]),
                .d_we_o   (ux_we[u]),
                .d_addr_o (ux_addr[u]),
                .d_wdata_o(ux_wdata[u]),
                .d_wmask_o(ux_wmask[u]),
                .d_ready_i(ux_ready[u]),
                .d_rdata_i(ux_rdata[u])
            );

            // the unit's console, both ways, between its UART and the die's registers
            async_fifo #(.W(8), .LG(8)) u_con_tx (
                .wclk(uclk[u]), .rclk(clk), .rst_n(rst_n),
                .push_i(unit_uart_valid_o[u]), .wdata_i(unit_uart_data_o[u]),
                .full_o(con_full_unused), .lost_o(con_lost[u]),
                .valid_o(con_valid[u]), .rdata_o(con_data[u]), .pop_i(con_pop[u])
            );
            async_fifo #(.W(8), .LG(4)) u_con_rx (
                .wclk(clk), .rclk(uclk[u]), .rst_n(rst_n),
                .push_i(con_push[u]), .wdata_i(cw_wd[7:0]),
                .full_o(rx_full_unused), .lost_o(rx_lost_unused),
                .valid_o(rx_valid), .rdata_o(rx_data), .pop_i(rx_ready && urst_n)
            );

            unit #(
                .NL          (UNIT_LANES),
                .HBM_BYTES   (PART_BYTES),
                .MTIME_EXT   (1'b1),
                // the partition is the die's HBM, through this row's mega-lane cache
                .HBM_VIA_DIE   (UNIT_HBM_VIA_DIE),
                .HBM_PART_BASE (HBM_PART_BASE)
            ) u_unit (
                .clk             (uclk[u]),
                .unit_id_i       (16'(u)),
                .rst_n           (urst_n),
                .mtime_i         (die_mtime),
                .load_en_i       (uload_en),
                .load_addr_i     (uload_addr),
                .load_data_i     (uload_data),
                .tohost_addr_i   (64'd0),
                .exit_valid_o    (u_exit_valid[u]),
                .exit_src_o      (exit_src_unused),
                .exit_val_o      (u_exit_val[u]),
                .uart_tx_valid_o (unit_uart_valid_o[u]),
                .uart_tx_data_o  (unit_uart_data_o[u]),
                .uart_rx_valid_i (rx_valid),
                .uart_rx_data_i  (rx_data),
                .uart_rx_ready_o (rx_ready),
                .lw_valid_o      (lw_valid_unused),
                .lw_addr_o       (lw_addr_unused),
                .lw_data_o       (lw_data_unused),
                .lw_mask_o       (lw_mask_unused),
                .lane_irq_o      (lane_irq_unused),
                .worker_sleep_o  (worker_sleep_unused),
                .worker_retire_o (worker_retire_unused),
                .core_stall_o    (core_stall_unused),
                .commit_valid_o  (commit_valid_unused),
                .minstret_o      (minstret_unused),
                .ext_req_o       (ex_req),
                .ext_we_o        (ex_we),
                .ext_addr_o      (ex_addr),
                .ext_wdata_o     (ex_wdata),
                .ext_wmask_o     (ex_wmask),
                .ext_ready_i     (ex_ready),
                .ext_rdata_i     (ex_rdata),
                .ext_lane_o      (ex_lane_unused),
                .ext_irq_i       (mbox_pend[u]),
                .dbg_die_o       (ex_dbg_unused)
            );
        end
    endgenerate

    // ---------------- mesh and HBM ----------------
    megalane_mesh #(
        .NUM_UNITS  (NUM_UNITS),
        .ROW_UNITS  (ROW_UNITS),
        .NEDGE      (NEDGE),
        .SLICE_LINES(ML_SLICE_LINES),
        .HBM_LAT    (HBM_LAT),
        .HBM_SIM_MB (HBM_TOTAL_MB)
    ) u_mesh (
        .clk            (clk),
        .rst_n          (rst_n),
        .u_req_i        (m_req),
        .u_op_i         (m_op),
        .u_addr_i       (m_addr),
        .u_wdata_i      (m_wdata),
        .u_wmask_i      (m_wmask),
        .u_rsp_o        (m_rsp),
        .u_rdata_o      (m_rdata),
        .e_req_i        (e_req),
        .e_op_i         (e_op),
        .e_addr_i       (e_addr),
        .e_wdata_i      (e_wdata),
        .e_wmask_i      (e_wmask),
        .e_rsp_o        (e_rsp),
        .e_rdata_o      (e_rdata),
        .hbm_load_en_i  (hbm_load_en_i),
        .hbm_load_addr_i(load_addr_i[35:0]),
        .hbm_load_data_i(load_data_i),
        .ml_hits_o      (ml_hits_o),
        .ml_misses_o    (ml_misses_o),
        .ml_writebacks_o(ml_writebacks_o),
        .hbm_reads_o    (hbm_reads_o),
        .hbm_writes_o   (hbm_writes_o),
        .hbm_oob_o      (hbm_oob_o)
    );

    // ---------------- host and die-controller clusters ----------------
    logic        dctrl_exit_unused;
    logic [63:0] dctrl_exit_val_unused;

    die_cluster #(.NH(HOST_HARTS), .RAM_BYTES(HOST_RAM_BYTES), .HAS_PCIE(1'b1), .PCIE_BASE(PCIE_WIN)) u_host (
        .clk(clk), .rst_n(rst_n),
        .load_en_i(host_load_en_i), .load_addr_i(load_addr_i), .load_data_i(load_data_i),
        .tohost_addr_i(host_tohost_addr_i),
        .unit_irq_i(evt_irq[0]), .pcie_irq_i(pcie_irq),
        .exit_valid_o(host_exit_valid_o), .exit_val_o(host_exit_val_o),
        .uart_tx_valid_o(host_uart_valid_o), .uart_tx_data_o(host_uart_data_o),
        .uart_rx_valid_i(host_uart_rx_valid_i), .uart_rx_data_i(host_uart_rx_data_i),
        .uart_rx_ready_o(host_uart_rx_ready_o),
        .ext_req_o(cx_req[0]), .ext_we_o(cx_we[0]), .ext_addr_o(cx_addr[0]), .ext_wdata_o(cx_wdata[0]),
        .ext_wmask_o(cx_wmask[0]), .ext_ready_i(cx_ready[0]), .ext_rdata_i(cx_rdata[0])
    );

    die_cluster #(.NH(DCTRL_HARTS), .RAM_BYTES(DCTRL_RAM_BYTES)) u_dctrl (
        .clk(clk), .rst_n(rst_n),
        .load_en_i(dctrl_load_en_i), .load_addr_i(load_addr_i), .load_data_i(load_data_i),
        .tohost_addr_i(64'd0),
        .unit_irq_i(evt_irq[1]), .pcie_irq_i(1'b0),
        .exit_valid_o(dctrl_exit_unused), .exit_val_o(dctrl_exit_val_unused),
        .uart_tx_valid_o(dctrl_uart_valid_o), .uart_tx_data_o(dctrl_uart_data_o),
        .uart_rx_valid_i(dctrl_uart_rx_valid_i), .uart_rx_data_i(dctrl_uart_rx_data_i),
        .uart_rx_ready_o(dctrl_uart_rx_ready_o),
        .ext_req_o(cx_req[1]), .ext_we_o(cx_we[1]), .ext_addr_o(cx_addr[1]), .ext_wdata_o(cx_wdata[1]),
        .ext_wmask_o(cx_wmask[1]), .ext_ready_i(cx_ready[1]), .ext_rdata_i(cx_rdata[1])
    );
endmodule : brians_supercompute_die
/* verilator lint_on UNUSEDSIGNAL */
