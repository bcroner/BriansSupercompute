// One SoC tile: an M-Class core and its L1 data cache.
module riscv_soc_tile
    import riscv_mclass_pkg::*;
#(
    parameter logic [7:0]  CORE_HART_ID = 8'd0,
    parameter logic [63:0] RAM_BASE     = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES    = 64'h0080_0000,
    parameter logic [63:0] MEM2_BASE    = 64'h1_0000_0000,   // a second memory region (unit: HBM partition)
    parameter logic [63:0] MEM2_BYTES   = 64'h0
)(
    input  logic                    clk,
    input  logic                    rst_n,

    // Instruction fetch port
    output logic [XLEN-1:0]         imem_addr_o,
    input  logic [31:0]             imem_rdata_i   [DECODE_WIDTH+1],
    output logic [XLEN-1:0]         imem2_addr_o,
    input  logic [31:0]             imem2_rdata_i,

    // Cluster bus
    output logic                    bus_req_o,
    output logic                    bus_we_o,
    output logic                    bus_line_o,
    output logic                    bus_amo_o,
    output logic [4:0]              bus_amo_f5_o,
    output logic [63:0]             bus_addr_o,
    output logic [63:0]             bus_wdata_o,
    output logic [7:0]              bus_wmask_o,
    input  logic                    bus_gnt_i,
    input  logic [63:0]             bus_rdata_i,
    input  logic [511:0]            bus_rline_i,

    input  logic                    snoop_valid_i,
    input  logic [63:0]             snoop_addr_i,
    input  logic [63:0]             snoop_wdata_i,
    input  logic [7:0]              snoop_wmask_i,

    input  logic                    irq_msip_i,
    input  logic                    irq_mtip_i,
    input  logic                    irq_meip_i,
    input  logic                    irq_seip_i,
    input  logic [63:0]             mtime_i,

    output logic                    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic [63:0]             minstret_o
);

    logic            dreq, dwe, dready, damo;
    logic [4:0]      damo_f5;
    logic [XLEN-1:0] daddr, dwdata, drdata;
    logic [1:0]      dsize;
    logic            branch_flush, imem2_req;
    logic [XLEN-1:0] recover_pc;

    riscv_mclass_top #(.RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES), .MEM2_BASE(MEM2_BASE), .MEM2_BYTES(MEM2_BYTES)) u_core (
        .clk           (clk),
        .rst_n         (rst_n),
        .hart_id_i     (64'(CORE_HART_ID)),
        .imem_addr_o   (imem_addr_o),
        .imem_rdata_i  (imem_rdata_i),
        .imem_ready_i  (1'b1),                         // flat memory: always present
        .imem_words_i  ($clog2(DECODE_WIDTH+2)'(DECODE_WIDTH + 1)),
        .imem2_addr_o  (imem2_addr_o),
        .imem2_rdata_i (imem2_rdata_i),
        .imem2_req_o   (imem2_req),
        .imem2_ready_i (1'b1),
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

    l1d_cache #(.RAM_BASE(RAM_BASE), .RAM_BYTES(RAM_BYTES), .MEM2_BASE(MEM2_BASE), .MEM2_BYTES(MEM2_BYTES)) u_l1d (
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
        .bus_req_o    (bus_req_o),
        .bus_we_o     (bus_we_o),
        .bus_line_o   (bus_line_o),
        .bus_amo_o    (bus_amo_o),
        .bus_amo_f5_o (bus_amo_f5_o),
        .bus_addr_o   (bus_addr_o),
        .bus_wdata_o  (bus_wdata_o),
        .bus_wmask_o  (bus_wmask_o),
        .bus_gnt_i    (bus_gnt_i),
        .bus_rdata_i  (bus_rdata_i),
        .bus_rline_i  (bus_rline_i),
        .snoop_valid_i(snoop_valid_i),
        .snoop_addr_i (snoop_addr_i),
        .snoop_wdata_i(snoop_wdata_i),
        .snoop_wmask_i(snoop_wmask_i)
    );

    // Telemetry only
    wire unused_ok = &{1'b0, branch_flush, recover_pc, imem2_req};

endmodule : riscv_soc_tile
