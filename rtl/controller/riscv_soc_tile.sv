// One controller tile: a BriansRISCV M-Class core, its 8 KB L1 instruction cache
// and its 8 KB L1 data cache (spec 5.1), sharing one bus port. The arrangement
// is BriansChip's (rtl/cpu/riscv_soc_tile.sv; rtl/controller/VENDOR.md).
//
// Bus protocol (tile -> unit or cluster): a requester holds bus_req_o and its
// fields steady until bus_gnt_i; read data (bus_rdata_i for a word,
// bus_rline_i for a 64-byte line) is valid in the bus_gnt_i cycle. Memory may
// take any number of cycles. The two caches take turns; the one granted the
// bus keeps it until its transaction completes.
//
// MEM2 is a second memory region besides RAM: page tables may live there. The
// L1D caches it only if MEM2_DCACHE is set (a unit whose HBM partition is on
// the die leaves the data caching to the mega-lane, docs/die.md); the L1I always.
module riscv_soc_tile
    import riscv_mclass_pkg::*;
#(
    parameter logic [7:0]  CORE_HART_ID = 8'd0,
    parameter logic [63:0] RAM_BASE     = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES    = 64'h0080_0000,
    parameter logic [63:0] MEM2_BASE    = 64'h1_0000_0000,   // the unit's HBM partition
    parameter logic [63:0] MEM2_BYTES   = 64'h0,
    parameter bit          MEM2_DCACHE  = 1'b1,
    parameter int unsigned ILINES       = 128,
    parameter int unsigned DLINES       = 128
)(
    input  logic                    clk,
    input  logic                    rst_n,
    // Bus port
    output logic                    bus_req_o,
    output logic                    bus_we_o,
    output logic                    bus_line_o,
    output logic                    bus_amo_o,       // atomic (performed by the cluster)
    output logic [4:0]              bus_amo_f5_o,
    output logic [63:0]             bus_addr_o,
    output logic [63:0]             bus_wdata_o,
    output logic [7:0]              bus_wmask_o,
    input  logic                    bus_gnt_i,
    input  logic [63:0]             bus_rdata_i,
    input  logic [511:0]            bus_rline_i,
    // Store snoop broadcast, and writes only the L1I must see (the partition on the die)
    input  logic                    snoop_valid_i,
    input  logic [63:0]             snoop_addr_i,
    input  logic [63:0]             snoop_wdata_i,
    input  logic [7:0]              snoop_wmask_i,
    input  logic                    inval_valid_i,
    input  logic [63:0]             inval_addr_i,
    // Interrupts
    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i,
    input  logic [63:0]             mtime_i,
    // Telemetry
    output logic                    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic [63:0]             minstret_o
);
    logic [XLEN-1:0] imem_addr;
    logic [31:0]     imem_rdata [DECODE_WIDTH+1];
    logic            imem_req, imem_ready, imem2_req, imem2_ready;
    logic [$clog2(DECODE_WIDTH+2)-1:0] imem_words;
    logic [XLEN-1:0] imem2_addr;
    logic [31:0]     imem2_rdata;
    logic            dreq, dwe, dready, damo;
    logic [4:0]      damo_f5;
    logic [XLEN-1:0] daddr, dwdata, drdata;
    logic [1:0]      dsize;
    logic            branch_flush;
    logic [XLEN-1:0] recover_pc;

    riscv_mclass_top #(.RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES), .MEM2_BASE(MEM2_BASE), .MEM2_BYTES(MEM2_BYTES)) u_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .hart_id_i     (64'(CORE_HART_ID)),
        .imem_addr_o   (imem_addr),
        .imem_req_o    (imem_req),
        .imem_rdata_i  (imem_rdata),
        .imem_ready_i  (imem_ready),
        .imem_words_i  (imem_words),
        .imem2_addr_o  (imem2_addr),
        .imem2_rdata_i (imem2_rdata),
        .imem2_req_o   (imem2_req),
        .imem2_ready_i (imem2_ready),
        .dreq_o        (dreq),
        .dwe_o         (dwe),
        .daddr_o       (daddr),
        .dsize_o       (dsize),
        .dwdata_o      (dwdata),
        .damo_o        (damo),
        .damo_f5_o     (damo_f5),
        .dready_i      (dready),
        .drdata_i      (drdata),
        .irq_msip_i    (irq_msip_i),
        .irq_mtip_i    (irq_mtip_i),
        .irq_meip_i    (irq_meip_i),
        .irq_seip_i    (irq_seip_i),
        .mtime_i       (mtime_i),
        .core_stall_o  (core_stall_o),
        .commit_valid_o(commit_valid_o),
        .branch_flush_o(branch_flush),
        .recover_pc_o  (recover_pc),
        .minstret_o    (minstret_o)
    );

    logic        i_req, i_gnt;
    logic [63:0] i_addr;
    l1i_cache #(.LINES(ILINES)) u_l1i (
        .clk          (clk),
        .rst_n        (rst_n),
        .fetch_req_i  (imem_req),
        .fetch_addr_i (imem_addr),
        .rdata_o      (imem_rdata),
        .ready_o      (imem_ready),
        .words_o      (imem_words),
        .addr2_i      (imem2_addr),
        .req2_i       (imem2_req),
        .rdata2_o     (imem2_rdata),
        .ready2_o     (imem2_ready),
        .bus_req_o    (i_req),
        .bus_addr_o   (i_addr),
        .bus_gnt_i    (i_gnt),
        .bus_rline_i  (bus_rline_i),
        .snoop_valid_i(snoop_valid_i),
        .snoop_addr_i (snoop_addr_i),
        .inval_valid_i(inval_valid_i),
        .inval_addr_i (inval_addr_i)
    );

    logic        d_req, d_we, d_line, d_gnt, d_amo;
    logic [4:0]  d_amo_f5;
    logic [63:0] d_addr, d_wdata;
    logic [7:0]  d_wmask;
    l1d_cache #(.LINES(DLINES), .RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES), .MEM2_BASE(MEM2_BASE),
                .MEM2_BYTES(MEM2_DCACHE ? MEM2_BYTES : 64'h0)) u_l1d (
        .clk          (clk),
        .rst_n        (rst_n),
        .req_i        (dreq),
        .we_i         (dwe),
        .addr_i       (daddr),
        .size_i       (dsize),
        .wdata_i      (dwdata),
        .amo_i        (damo),
        .amo_f5_i     (damo_f5),
        .ready_o      (dready),
        .rdata_o      (drdata),
        .bus_req_o    (d_req),
        .bus_we_o     (d_we),
        .bus_line_o   (d_line),
        .bus_amo_o    (d_amo),
        .bus_amo_f5_o (d_amo_f5),
        .bus_addr_o   (d_addr),
        .bus_wdata_o  (d_wdata),
        .bus_wmask_o  (d_wmask),
        .bus_gnt_i    (d_gnt),
        .bus_rdata_i  (bus_rdata_i),
        .bus_rline_i  (bus_rline_i),
        .snoop_valid_i(snoop_valid_i),
        .snoop_addr_i (snoop_addr_i),
        .snoop_wdata_i(snoop_wdata_i),
        .snoop_wmask_i(snoop_wmask_i)
    );

    // Arbiter: the owner keeps the bus until its grant; otherwise the data
    // cache goes first unless the instruction cache was refused last time.
    logic busy, own_i, last_i;
    wire  pick_i = busy ? own_i : (i_req && (!d_req || !last_i));
    always_comb begin
        bus_req_o   = pick_i ? i_req : d_req;
        bus_we_o    = pick_i ? 1'b0 : d_we;
        bus_line_o  = pick_i ? 1'b1 : d_line;
        bus_amo_o   = !pick_i && d_amo;
        bus_amo_f5_o = d_amo_f5;
        bus_addr_o  = pick_i ? i_addr : d_addr;
        bus_wdata_o = d_wdata;
        bus_wmask_o = pick_i ? 8'h00 : d_wmask;
        i_gnt       = pick_i && bus_gnt_i;
        d_gnt       = !pick_i && bus_gnt_i;
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy   <= 1'b0;
            own_i  <= 1'b0;
            last_i <= 1'b0;
        end else if (bus_req_o && bus_gnt_i) begin
            busy   <= 1'b0;
            last_i <= pick_i;
        end else if (bus_req_o) begin
            busy  <= 1'b1;
            own_i <= pick_i;
        end else begin
            busy  <= 1'b0;                 // the owner withdrew: let the other one in
        end
    end

    // Telemetry only
    wire unused_ok = &{1'b0, branch_flush, recover_pc};

endmodule : riscv_soc_tile
