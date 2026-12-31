// A die-level cluster of NH BriansRISCV harts (spec sections 6.1 and 6.2):
// the host cluster (4 harts on the die) and the die-controller cluster (16 + 1
// harts: hart k + 1 runs mega-lane k, hart 0 coordinates) are both one of these.
//
//   * NH tiles (RV64GC, M/S/U, Sv39, write-through L1D) on one round-robin bus,
//     as in a unit: stores broadcast to every L1D, atomics done in the bus.
//   * RAM, RAM_BYTES at 0x8000_0000 (behavioral; preloaded before reset).
//   * CLINT 0x0200_0000, 16550 UART 0x1000_0000 (with console input), PLIC
//     0x0C00_0000 (source 1 the UART), finisher 0x0010_0000 and an optional
//     tohost word -- what Linux needs on top of the harts and RAM.
//   * PCIe root-complex registers at 0x2000_0000 (4 KB) on the host cluster
//     (HAS_PCIE), routed off the cluster like the die port.
//   * Die port: every address from EXT_BASE (0x40_0000_0000) up goes to the die
//     fabric (docs/die.md: HBM, unit control windows, die information),
//     uncached, one doubleword at a time, the waiting tile holding its grant.
//
// Runs bare metal or Linux (docs/die.md: the host cluster a distro, the
// die-controller cluster a StripperOS micro profile).
/* verilator lint_off UNUSEDSIGNAL */
/* verilator lint_off LATCH */
module die_cluster
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NH        = 1,
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0010_0000,
    parameter logic [63:0] EXT_BASE  = 64'h40_0000_0000,
    parameter bit          HAS_PCIE  = 1'b0,            // the host cluster: PCIe registers at PCIE_BASE
    parameter logic [63:0] PCIE_BASE = 64'h2000_0000
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        load_en_i,
    input  logic [63:0] load_addr_i,
    input  logic [63:0] load_data_i,
    input  logic [63:0] tohost_addr_i,
    output logic        exit_valid_o,
    output logic [63:0] exit_val_o,
    output logic        uart_tx_valid_o,
    output logic [7:0]  uart_tx_data_o,
    input  logic        uart_rx_valid_i,
    input  logic [7:0]  uart_rx_data_i,
    output logic        uart_rx_ready_o,
    output logic        ext_req_o,
    output logic        ext_we_o,
    output logic [63:0] ext_addr_o,
    output logic [63:0] ext_wdata_o,
    output logic [7:0]  ext_wmask_o,
    input  logic        ext_ready_i,
    input  logic [63:0] ext_rdata_i
);
    localparam int unsigned RAM_WORDS = 32'(RAM_BYTES / 8);
    localparam int unsigned MB        = $clog2(RAM_WORDS);
    localparam int unsigned CB        = (NH > 1) ? $clog2(NH) : 1;
    localparam logic [63:0] CLINT     = 64'h0200_0000;
    localparam logic [63:0] UART      = 64'h1000_0000;
    localparam logic [63:0] FINISHER  = 64'h0010_0000;
    localparam logic [63:0] PLIC      = 64'h0C00_0000;

    logic [63:0] mem [RAM_WORDS];
`ifndef SYNTHESIS
    initial for (int i = 0; i < RAM_WORDS; i++) mem[i] = '0;
`endif

    function automatic logic in_ram(input logic [63:0] a);
        return a >= RAM_BASE && a < RAM_BASE + RAM_BYTES;
    endfunction
    function automatic logic [MB-1:0] widx(input logic [63:0] a);
        logic [63:0] off;
        off = a - RAM_BASE;
        return off[MB+2:3];
    endfunction
    // Everything from EXT_BASE up leaves the cluster, and on the host cluster so
    // does the 4 KB of PCIe root-complex registers (spec section 9; the die
    // routes them to rtl/die/pcie_link.sv).
    function automatic logic in_ext(input logic [63:0] a);
        return (a >= EXT_BASE) || (HAS_PCIE && a >= PCIE_BASE && a < PCIE_BASE + 64'h1000);
    endfunction

    // ---------------- tiles ----------------
    logic [XLEN-1:0] imem_addr  [NH];
    logic [31:0]     imem_rdata [NH][DECODE_WIDTH+1];
    logic [XLEN-1:0] imem2_addr  [NH];
    logic [31:0]     imem2_rdata [NH];
    logic [NH-1:0]   t_req, t_we, t_line, t_gnt, t_amo;
    logic [4:0]      t_amo_f5 [NH];
    logic [NH-1:0]   resv_valid;
    logic [57:0]     resv_line [NH];
    logic [63:0]     t_addr  [NH];
    logic [63:0]     t_wdata [NH];
    logic [7:0]      t_wmask [NH];
    logic [63:0]     bus_rdata;
    logic [511:0]    bus_rline;
    logic            snoop_valid;
    logic [63:0]     snoop_addr, snoop_wdata;
    logic [7:0]      snoop_wmask;
    logic [NH-1:0]   msip;
    logic [63:0]     mtimecmp [NH];
    logic [63:0]     mtime;
    logic            uart_irq;
    logic [63:0]     uart_rdata, plic_rdata;
    logic [NH-1:0]   meip, seip;
    logic [CB-1:0]   rr, g;
    logic            any;
    logic [63:0]     ga;

    genvar gt;
    generate
        for (gt = 0; gt < NH; gt++) begin : gen_tile
            logic                    stall_unused;
            logic [DECODE_WIDTH-1:0] cv_unused;
            logic [63:0]             mi_unused;
            riscv_soc_tile #(
                .CORE_HART_ID(8'(gt)),
                .RAM_BASE    (RAM_BASE),
                .RAM_BYTES   (RAM_BYTES),
                .MEM2_BASE   (64'h1_0000_0000),
                .MEM2_BYTES  (64'h0)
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
                .irq_mtip_i    (mtime >= mtimecmp[gt]),
                .irq_meip_i    (meip[gt]),
                .irq_seip_i    (seip[gt]),
                .mtime_i       (mtime),
                .core_stall_o  (stall_unused),
                .commit_valid_o(cv_unused),
                .minstret_o    (mi_unused)
            );
        end
    endgenerate

    always_comb begin
        for (int i = 0; i < NH; i++) begin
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

    // ---------------- bus arbitration, with the die port (as in rtl/unit/unit.sv) ----------------
    typedef enum logic [1:0] { X_IDLE, X_WAIT, X_DONE } xst_t;
    xst_t          xst;
    logic [CB-1:0] x_core;
    logic [63:0]   x_addr, x_wdata, x_rdata;
    logic          x_we;
    logic [7:0]    x_wmask;
    logic          x_start, x_done_gnt;

    always_comb begin
        any        = 1'b0;
        g          = rr;
        x_start    = 1'b0;
        x_done_gnt = 1'b0;
        if (xst == X_DONE && t_req[x_core] && t_addr[x_core] == x_addr && t_we[x_core] == x_we) begin
            any        = 1'b1;
            g          = x_core;
            x_done_gnt = 1'b1;
        end else begin
            for (int i = 0; i < NH; i++) begin
                int unsigned k;
                logic        ext;
                k   = (int'(rr) + i) % NH;
                ext = in_ext(t_addr[k]) && !t_amo[k];
                if (!any && !x_start && t_req[k] && !(ext && xst != X_IDLE)) begin
                    if (ext) begin x_start = 1'b1; g = CB'(k); end
                    else     begin any     = 1'b1; g = CB'(k); end
                end
            end
        end
        t_gnt = '0;
        if (any) t_gnt[g] = 1'b1;
    end
    assign ga = t_addr[g];

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            xst <= X_IDLE; x_core <= '0; x_addr <= '0; x_wdata <= '0; x_wmask <= '0; x_we <= 1'b0; x_rdata <= '0;
        end else begin
            case (xst)
                X_IDLE: if (x_start) begin
                    xst <= X_WAIT; x_core <= g; x_addr <= t_addr[g]; x_we <= t_we[g];
                    x_wdata <= t_wdata[g]; x_wmask <= t_wmask[g];
                end
                X_WAIT: if (ext_ready_i) begin xst <= X_DONE; x_rdata <= ext_rdata_i; end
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

    // ---------------- devices ----------------
    function automatic logic [63:0] mmio_read(input logic [63:0] a);
        logic [63:0] off, r;
        r   = '0;
        off = a - CLINT;
        if (a >= CLINT && a < CLINT + 64'h1_0000) begin
            if (off < 64'h4000) begin
                for (int h = 0; h < NH; h++) if (64'(h) / 64'd2 == (off >> 3)) r[(h % 2) * 32] = msip[h];
            end else if (off == 64'hBFF8) begin
                r = mtime;
            end else if (off < 64'hBFF8) begin
                for (int h = 0; h < NH; h++) if (64'(h) == ((off - 64'h4000) >> 3)) r = mtimecmp[h];
            end
        end else if (a >= UART && a < UART + 64'h100 && a[7:3] == 5'd0) begin
            r = uart_rdata;
        end else if (a >= PLIC && a < PLIC + 64'h400_0000) begin
            r = plic_rdata;
        end
        return r;
    endfunction

    wire uart_sel = any && !t_line[g] && ga >= UART && ga < UART + 64'h8;
    wire plic_sel = any && !t_line[g] && ga >= PLIC && ga < PLIC + 64'h400_0000;

    logic [31:1] plic_src;
    always_comb begin
        plic_src    = '0;
        plic_src[1] = uart_irq;                 // the console, as in a unit
    end

    plic #(.NSRC(31), .NHART(NH)) u_plic (
        .clk(clk), .rst_n(rst_n), .req_i(plic_sel), .we_i(t_we[g]), .off_i(ga[25:0]),
        .wdata_i(t_wdata[g]), .mask_i(t_wmask[g]), .rdata_o(plic_rdata),
        .src_i(plic_src), .meip_o(meip), .seip_o(seip)
    );

    uart16550 u_uart (
        .clk(clk), .rst_n(rst_n), .req_i(uart_sel), .we_i(t_we[g]), .wdata_i(t_wdata[g]), .mask_i(t_wmask[g]),
        .rdata_o(uart_rdata), .irq_o(uart_irq), .tx_valid_o(uart_tx_valid_o), .tx_data_o(uart_tx_data_o),
        .rx_valid_i(uart_rx_valid_i), .rx_data_i(uart_rx_data_i), .rx_ready_o(uart_rx_ready_o)
    );

    // ---------------- atomics ----------------
    logic        amo_wr, sc_fail;
    logic [63:0] amo_wd;
    function automatic logic [63:0] amo_op(input logic [4:0] f5, input logic w,
                                           input logic [63:0] old, input logic [63:0] src);
        logic [63:0] a, b;
        a = w ? {{32{old[31]}}, old[31:0]} : old;
        b = w ? {{32{src[31]}}, src[31:0]} : src;
        case (f5)
            5'b00001: return b;
            5'b00000: return a + b;
            5'b00100: return a ^ b;
            5'b01100: return a & b;
            5'b01000: return a | b;
            5'b10000: return ($signed(a) < $signed(b)) ? a : b;
            5'b10100: return ($signed(a) < $signed(b)) ? b : a;
            5'b11000: return (a < b) ? a : b;
            default:  return (a < b) ? b : a;
        endcase
    endfunction

    always_comb begin
        logic        w;
        logic [5:0]  sh;
        logic [63:0] old, src, nv;
        w       = (t_wmask[g] != 8'hFF);
        sh      = {w & t_wmask[g][4], 5'd0};
        old     = (in_ram(ga) ? mem[widx(ga)] : 64'd0) >> sh;
        src     = t_wdata[g] >> sh;
        sc_fail = !(resv_valid[g] && resv_line[g] == ga[63:6]);
        amo_wr  = 1'b0;
        nv      = '0;
        if (any && t_amo[g] && in_ram(ga)) begin
            if (t_amo_f5[g] == AMO_SC) begin amo_wr = !sc_fail; nv = src; end
            else if (t_amo_f5[g] != AMO_LR) begin amo_wr = 1'b1; nv = amo_op(t_amo_f5[g], w, old, src); end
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
        snoop_valid = any && (t_we[g] || amo_wr) && in_ram(ga);
        snoop_addr  = ga;
        snoop_wdata = t_amo[g] ? amo_wd : t_wdata[g];
        snoop_wmask = t_wmask[g];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr <= '0; mtime <= '0; msip <= '0; exit_valid_o <= 1'b0; exit_val_o <= '0; resv_valid <= '0;
            for (int h = 0; h < NH; h++) begin mtimecmp[h] <= '1; resv_line[h] <= '0; end
        end else begin
            if (any && (t_we[g] || amo_wr) && in_ram(ga))
                for (int h = 0; h < NH; h++)
                    if (h != int'(g) && resv_line[h] == ga[63:6]) resv_valid[h] <= 1'b0;
            if (any && t_amo[g]) begin
                if (t_amo_f5[g] == AMO_LR) begin resv_valid[g] <= in_ram(ga); resv_line[g] <= ga[63:6]; end
                else if (t_amo_f5[g] == AMO_SC) resv_valid[g] <= 1'b0;
            end
            mtime        <= mtime + 64'd1;
            exit_valid_o <= 1'b0;
            if (any) rr <= CB'((int'(g) + 1) % NH);
            if (any && t_we[g]) begin
                logic [63:0] wd, off;
                logic [7:0]  wm;
                wd  = t_wdata[g];
                wm  = t_wmask[g];
                off = ga - CLINT;
                if (in_ram(ga)) begin
                    if (tohost_addr_i != 64'd0 && ga == tohost_addr_i && wm[0] && wd[31:0] != 32'd0) begin
                        exit_valid_o <= 1'b1;
                        exit_val_o   <= wd;
                    end
                end else if (ga >= CLINT && ga < CLINT + 64'h1_0000) begin
                    if (off < 64'h4000) begin
                        for (int h = 0; h < NH; h++)
                            if (64'(h) / 64'd2 == (off >> 3) && wm[(h % 2) * 4]) msip[h] <= wd[(h % 2) * 32];
                    end else if (off < 64'hBFF8) begin
                        for (int h = 0; h < NH; h++)
                            if (64'(h) == ((off - 64'h4000) >> 3))
                                for (int b = 0; b < 8; b++) if (wm[b]) mtimecmp[h][b*8 +: 8] <= wd[b*8 +: 8];
                    end
                end else if (ga == FINISHER && wm[0]) begin
                    if (wd[15:0] == 16'h5555 || wd[15:0] == 16'h3333) begin
                        exit_valid_o <= 1'b1;
                        exit_val_o   <= (wd[15:0] == 16'h5555) ? 64'd0 : {48'd0, wd[31:16]};
                    end
                end
            end
        end
    end

    wire [MB-1:0] wr_idx = widx(ga);
    wire [MB-1:0] ld_idx = widx(load_addr_i);
    always_ff @(posedge clk) begin
        if (load_en_i) begin
            if (in_ram(load_addr_i)) mem[ld_idx] <= load_data_i;
        end else if (any && (t_we[g] || amo_wr) && in_ram(ga)) begin
            for (int b = 0; b < 8; b++)
                if (t_wmask[g][b]) mem[wr_idx][b*8 +: 8] <= (t_amo[g] ? amo_wd[b*8 +: 8] : t_wdata[g][b*8 +: 8]);
        end
    end
endmodule : die_cluster
/* verilator lint_on UNUSEDSIGNAL */
/* verilator lint_on LATCH */
