// SPDX-License-Identifier: AGPL-3.0-or-later
// The host cluster with its board link and nothing else of the die around it,
// for running the host's Linux PCIe driver (sw/die/linux/drivers) in
// simulation in hours rather than days:
//
//   * die_cluster with HAS_PCIE (the host cluster: NH harts, RAM at 0x8000_0000);
//   * pcie_link (rtl/die/pcie_link.sv): the root complex at 0x2000_0000, the
//     link, and its endpoint model, or with EXT_EP BriansChip's own endpoint
//     (rtl/briansarch: pcie_ep.sv and a stand-in for the chip around it);
//   * a behavioral stand-in for die HBM, HBM_BYTES at 0x40_0000_0000 in the
//     host's map (docs/die.md), shared by the host's die port and the root
//     complex's DMA engine, so a driver can check what DMA moved.
//
// Every other die-port address reads 0 and ignores writes, as in tb_cluster.
/* verilator lint_off UNUSEDSIGNAL */
module host_board #(
    parameter int unsigned NH        = 4,
    parameter logic [63:0] RAM_BYTES = 64'h0200_0000,
    parameter int unsigned HBM_BYTES = 1 << 20,
    parameter bit          EXT_EP    = 1'b0     // the endpoint is BriansChip's (rtl/briansarch), not the model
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
    output logic        link_up_o,
    output logic [63:0] dma_words_o,
    output logic [63:0] hbm_ops_o,           // die-port accesses to the HBM stand-in
    output logic [31:0] fw_answers_o         // EXT_EP: mailbox words the chip's firmware answered
);
    localparam logic [63:0] PCIE_WIN = 64'h2000_0000;
    localparam logic [63:0] HBM_WIN  = 64'h40_0000_0000;
    localparam int unsigned HW       = HBM_BYTES / 8;
    localparam int unsigned HB       = $clog2(HW);

    logic        x_req, x_we, x_ready;
    logic [63:0] x_addr, x_wdata, x_rdata;
    logic [7:0]  x_wmask;

    die_cluster #(.NH(NH), .RAM_BYTES(RAM_BYTES), .HAS_PCIE(1'b1), .PCIE_BASE(PCIE_WIN)) u_host (
        .clk(clk), .rst_n(rst_n),
        .load_en_i(load_en_i), .load_addr_i(load_addr_i), .load_data_i(load_data_i),
        .tohost_addr_i(tohost_addr_i), .exit_valid_o(exit_valid_o), .exit_val_o(exit_val_o),
        .uart_tx_valid_o(uart_tx_valid_o), .uart_tx_data_o(uart_tx_data_o),
        .uart_rx_valid_i(uart_rx_valid_i), .uart_rx_data_i(uart_rx_data_i), .uart_rx_ready_o(uart_rx_ready_o),
        .ext_req_o(x_req), .ext_we_o(x_we), .ext_addr_o(x_addr), .ext_wdata_o(x_wdata),
        .ext_wmask_o(x_wmask), .ext_ready_i(x_ready), .ext_rdata_i(x_rdata)
    );

    // ---------------- HBM stand-in ----------------
    logic [63:0] hbm [HW];
`ifndef SYNTHESIS
    initial for (int i = 0; i < HW; i++) hbm[i] = '0;
`endif

    // ---------------- root complex ----------------
    logic        reg_req, reg_ready;
    logic [63:0] reg_rdata;
    logic        d_req, d_we, d_rsp;
    logic [35:0] d_addr;
    logic [63:0] d_wdata, d_rdata;
    logic [7:0]  d_wmask;

    wire in_pcie = x_addr >= PCIE_WIN && x_addr < PCIE_WIN + 64'h1000;
    wire in_hbm  = x_addr >= HBM_WIN && x_addr < HBM_WIN + 64'(HBM_BYTES);
    wire [HB-1:0] x_idx = HB'((x_addr - HBM_WIN) >> 3);
    assign reg_req = x_req && in_pcie;

    logic        bl_link_up, bl_ep_rst, bl_req_valid, bl_req_ready, bl_cpl_valid, bl_msg_valid;
    logic [1:0]  bl_req_type;
    logic [63:0] bl_req_addr, bl_req_data, bl_cpl_data, bl_msg_data;
    pcie_link #(.EXT_EP(EXT_EP)) u_pcie (
        .clk(clk), .rst_n(rst_n),
        .reg_req_i(reg_req), .reg_we_i(x_we), .reg_addr_i(x_addr[11:0]), .reg_wdata_i(x_wdata),
        .reg_ready_o(reg_ready), .reg_rdata_o(reg_rdata),
        .hbm_req_o(d_req), .hbm_we_o(d_we), .hbm_addr_o(d_addr), .hbm_wdata_o(d_wdata),
        .hbm_wmask_o(d_wmask), .hbm_rsp_i(d_rsp), .hbm_rdata_i(d_rdata),
        .bl_link_up_o(bl_link_up), .bl_ep_rst_o(bl_ep_rst), .bl_req_valid_o(bl_req_valid), .bl_req_ready_i(bl_req_ready),
        .bl_req_type_o(bl_req_type), .bl_req_addr_o(bl_req_addr), .bl_req_data_o(bl_req_data),
        .bl_cpl_valid_i(bl_cpl_valid), .bl_cpl_data_i(bl_cpl_data), .bl_msg_valid_i(bl_msg_valid), .bl_msg_data_i(bl_msg_data),
        .link_up_o(link_up_o), .dma_words_o(dma_words_o)
    );
    generate
        if (EXT_EP) begin : g_chip
            briansarch_side u_chip (
                .clk(clk), .rst_n(rst_n),
                .bl_link_up_i(bl_link_up), .bl_ep_rst_i(bl_ep_rst), .bl_req_valid_i(bl_req_valid),
                .bl_req_ready_o(bl_req_ready), .bl_req_type_i(bl_req_type), .bl_req_addr_i(bl_req_addr),
                .bl_req_data_i(bl_req_data), .bl_cpl_valid_o(bl_cpl_valid), .bl_cpl_data_o(bl_cpl_data),
                .bl_msg_valid_o(bl_msg_valid), .bl_msg_data_o(bl_msg_data), .fw_answers_o(fw_answers_o)
            );
        end else begin : g_model
            assign bl_req_ready = 1'b0; assign bl_cpl_valid = 1'b0; assign bl_cpl_data = '0;
            assign bl_msg_valid = 1'b0; assign bl_msg_data = '0; assign fw_answers_o = '0;
        end
    endgenerate

    // the host's die port: the root complex answers its window; HBM answers at once
    always_comb begin
        x_ready = 1'b0;
        x_rdata = '0;
        if (x_req) begin
            if (in_pcie) begin x_ready = reg_ready; x_rdata = reg_rdata; end
            else if (in_hbm) begin x_ready = 1'b1; x_rdata = hbm[x_idx]; end
            else x_ready = 1'b1;
        end
    end

    // the DMA engine's port: one doubleword, answered the cycle after it asks
    wire [HB-1:0] d_idx = HB'(d_addr >> 3);
    wire d_ok = (64'(d_addr) >> 3) < 64'(HW);
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            d_rsp <= 1'b0; d_rdata <= '0; hbm_ops_o <= '0;
        end else begin
            d_rsp <= d_req && !d_rsp;
            if (d_req && !d_rsp) begin
                d_rdata <= d_ok ? hbm[d_idx] : 64'd0;
                if (d_we && d_ok)
                    for (int b = 0; b < 8; b++) if (d_wmask[b]) hbm[d_idx][b*8 +: 8] <= d_wdata[b*8 +: 8];
            end
            if (x_req && x_ready && in_hbm) begin
                hbm_ops_o <= hbm_ops_o + 64'd1;
                if (x_we) for (int b = 0; b < 8; b++) if (x_wmask[b]) hbm[x_idx][b*8 +: 8] <= x_wdata[b*8 +: 8];
            end
        end
    end
endmodule : host_board
/* verilator lint_on UNUSEDSIGNAL */
