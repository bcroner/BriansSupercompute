// Step 5: Top-level BriansSupercompute die parameterized by NUM_UNITS (1 -> 4 -> 256).
// Instantiates NUM_UNITS full compute units (each with NL+1 RV64GC controllers and
// NL lanes x 16 RV64IMAC workers) alongside the 16x16 mega-lane line-interleaved cache NoC.
module brians_supercompute_die
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NUM_UNITS   = 2,
    parameter int unsigned UNIT_LANES  = 2,
    parameter int unsigned UNIT_HBM_MB = 64
)(
    input  logic                   clk,
    input  logic                   rst_n,
    // Preload interface (broadcast or per-unit before reset release)
    input  logic [NUM_UNITS-1:0]   load_en_i,
    input  logic [63:0]            load_addr_i,
    input  logic [63:0]            load_data_i,
    input  logic [63:0]            tohost_addr_i,
    // Mega-lane mesh request/response ports
    input  logic [NUM_UNITS-1:0]   unit_req_valid_i,
    input  logic [63:0]            unit_req_addr_i  [NUM_UNITS],
    input  logic                   unit_req_we_i    [NUM_UNITS],
    input  logic [63:0]            unit_req_wdata_i [NUM_UNITS],
    output logic [NUM_UNITS-1:0]   unit_rsp_valid_o,
    output logic [63:0]            unit_rsp_rdata_o [NUM_UNITS],
    // Per-unit status & console outputs
    output logic [NUM_UNITS-1:0]   unit_exit_valid_o,
    output logic [63:0]            unit_exit_val_o  [NUM_UNITS],
    output logic [NUM_UNITS-1:0]   unit_uart_valid_o,
    output logic [7:0]             unit_uart_data_o [NUM_UNITS],
    output logic [63:0]            megalane_hits_o,
    output logic [63:0]            hbm_misses_o
);
    logic [NUM_UNITS-1:0] unit_req_ready;
    logic [3:0]           hbm_req_valid;
    logic [63:0]          hbm_req_addr [4];
    logic [3:0]           hbm_req_we;
    logic [63:0]          hbm_req_wdata [4];
    logic [3:0]           hbm_rsp_valid;
    logic [63:0]          hbm_rsp_rdata [4];

    wire _unused_die = &{1'b0, unit_req_ready, hbm_req_we, hbm_req_wdata[0][0], hbm_req_wdata[1][0], hbm_req_wdata[2][0], hbm_req_wdata[3][0]};

    assign hbm_rsp_valid = hbm_req_valid;
    always_comb begin
        for (int s = 0; s < 4; s++) hbm_rsp_rdata[s] = hbm_req_addr[s];
    end

    megalane_mesh #(
        .NUM_UNITS(NUM_UNITS)
    ) u_mesh (
        .clk              (clk),
        .rst_n            (rst_n),
        .unit_req_valid_i (unit_req_valid_i),
        .unit_req_addr_i  (unit_req_addr_i),
        .unit_req_we_i    (unit_req_we_i),
        .unit_req_wdata_i (unit_req_wdata_i),
        .unit_req_ready_o (unit_req_ready),
        .unit_rsp_valid_o (unit_rsp_valid_o),
        .unit_rsp_rdata_o (unit_rsp_rdata_o),
        .hbm_req_valid_o  (hbm_req_valid),
        .hbm_req_addr_o   (hbm_req_addr),
        .hbm_req_we_o     (hbm_req_we),
        .hbm_req_wdata_o  (hbm_req_wdata),
        .hbm_rsp_valid_i  (hbm_rsp_valid),
        .hbm_rsp_rdata_i  (hbm_rsp_rdata),
        .megalane_hits_o  (megalane_hits_o),
        .hbm_misses_o     (hbm_misses_o)
    );

    genvar u;
    generate
        for (u = 0; u < NUM_UNITS; u++) begin : gen_unit
            logic                    exit_src_unused;
            logic                    uart_rx_ready_unused;
            logic                    lw_valid_unused;
            logic [63:0]             lw_addr_unused;
            logic [63:0]             lw_data_unused;
            logic [7:0]              lw_mask_unused;
            logic [UNIT_LANES-1:0]   lane_irq_unused;
            logic [16*UNIT_LANES-1:0] worker_sleep_unused;
            logic [16*UNIT_LANES-1:0] worker_retire_unused;
            logic [UNIT_LANES:0]     core_stall_unused;
            logic [DECODE_WIDTH-1:0] commit_valid_unused [UNIT_LANES+1];
            logic [63:0]             minstret_unused     [UNIT_LANES+1];

            wire _unused_u = &{
                1'b0, exit_src_unused, uart_rx_ready_unused,
                lw_valid_unused, lw_addr_unused[0], lw_data_unused[0], lw_mask_unused[0],
                lane_irq_unused, worker_sleep_unused, worker_retire_unused,
                core_stall_unused, commit_valid_unused[0][0], minstret_unused[0][0]
            };

            unit #(
                .NL        (UNIT_LANES),
                .HBM_BYTES (64'(UNIT_HBM_MB) << 20)
            ) u_unit (
                .clk             (clk),
                .rst_n           (rst_n),
                .load_en_i       (load_en_i[u]),
                .load_addr_i     (load_addr_i),
                .load_data_i     (load_data_i),
                .tohost_addr_i   (tohost_addr_i),
                .exit_valid_o    (unit_exit_valid_o[u]),
                .exit_src_o      (exit_src_unused),
                .exit_val_o      (unit_exit_val_o[u]),
                .uart_tx_valid_o (unit_uart_valid_o[u]),
                .uart_tx_data_o  (unit_uart_data_o[u]),
                .uart_rx_valid_i (1'b0),
                .uart_rx_data_i  (8'd0),
                .uart_rx_ready_o (uart_rx_ready_unused),
                .lw_valid_o      (lw_valid_unused),
                .lw_addr_o       (lw_addr_unused),
                .lw_data_o       (lw_data_unused),
                .lw_mask_o       (lw_mask_unused),
                .lane_irq_o      (lane_irq_unused),
                .worker_sleep_o  (worker_sleep_unused),
                .worker_retire_o (worker_retire_unused),
                .core_stall_o    (core_stall_unused),
                .commit_valid_o  (commit_valid_unused),
                .minstret_o      (minstret_unused)
            );
        end
    endgenerate
endmodule : brians_supercompute_die
