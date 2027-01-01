// The host cluster with the board link attached, wired the way the die wires
// them (rtl/die/brians_supercompute_die.sv): the cluster's accesses to
// 0x2000_0000 go to the root complex, everything else from EXT_BASE up is the
// die fabric, and the link's DMA engine has its own port to HBM.
//
// This is the top module for booting the host cluster's Linux with its PCIe
// driver (sw/die/linux/pcie_rc) without the rest of the die, which would be
// tens of hours of simulation: the same two blocks, the same wiring.
module cluster_with_pcie #(
    parameter int unsigned NH        = 1,
    parameter logic [63:0] RAM_BYTES = 64'h0200_0000,
    parameter logic [63:0] PCIE_BASE = 64'h2000_0000,
    parameter bit          EXT_EP    = 1'b0,     // 1: the endpoint is the other package, on lnk_*
    parameter logic [31:0] EP_REG_BASE = 32'h1000_0000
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
    // the fabric side of the cluster, for the testbench to answer
    output logic        ext_req_o,
    output logic        ext_we_o,
    output logic [63:0] ext_addr_o,
    output logic [63:0] ext_wdata_o,
    output logic [7:0]  ext_wmask_o,
    input  logic        ext_ready_i,
    input  logic [63:0] ext_rdata_i,
    // the link's DMA engine, which on the die has an edge port of the mesh
    output logic        dma_req_o,
    output logic        dma_we_o,
    output logic [35:0] dma_addr_o,
    output logic [63:0] dma_wdata_o,
    input  logic        dma_rsp_i,
    input  logic [63:0] dma_rdata_i,
    output logic        link_up_o,
    // the link's pins, to the other package's endpoint (EXT_EP)
    output logic        lnk_req_o,
    output logic        lnk_we_o,
    output logic [31:0] lnk_addr_o,
    output logic [63:0] lnk_wdata_o,
    output logic [7:0]  lnk_wmask_o,
    input  logic        lnk_ready_i,
    input  logic [63:0] lnk_rdata_i,
    output logic        lnk_up_o
);
    logic        cx_req, cx_we, cx_ready;
    logic [63:0] cx_addr, cx_wdata, cx_rdata;
    logic [7:0]  cx_wmask;

    function automatic logic is_pcie(input logic [63:0] a);
        return a >= PCIE_BASE && a < PCIE_BASE + 64'h1000;
    endfunction

    logic        pcie_req, pcie_ready, pcie_irq;
    logic [63:0] pcie_rdata;
    logic [7:0]  dma_wmask_unused;
    logic [63:0] dma_words_unused;

    always_comb begin
        pcie_req   = cx_req && is_pcie(cx_addr);
        // the fabric sees everything that is not the root complex
        ext_req_o   = cx_req && !is_pcie(cx_addr);
        ext_we_o    = cx_we;
        ext_addr_o  = cx_addr;
        ext_wdata_o = cx_wdata;
        ext_wmask_o = cx_wmask;
        cx_ready    = is_pcie(cx_addr) ? pcie_ready : ext_ready_i;
        cx_rdata    = is_pcie(cx_addr) ? pcie_rdata : ext_rdata_i;
    end

    die_cluster #(.NH(NH), .RAM_BYTES(RAM_BYTES), .HAS_PCIE(1'b1), .PCIE_BASE(PCIE_BASE)) u_cluster (
        .clk(clk), .rst_n(rst_n),
        .load_en_i(load_en_i), .load_addr_i(load_addr_i), .load_data_i(load_data_i),
        .tohost_addr_i(tohost_addr_i),
        .unit_irq_i(1'b0), .pcie_irq_i(pcie_irq),
        .exit_valid_o(exit_valid_o), .exit_val_o(exit_val_o),
        .uart_tx_valid_o(uart_tx_valid_o), .uart_tx_data_o(uart_tx_data_o),
        .uart_rx_valid_i(uart_rx_valid_i), .uart_rx_data_i(uart_rx_data_i),
        .uart_rx_ready_o(uart_rx_ready_o),
        .ext_req_o(cx_req), .ext_we_o(cx_we), .ext_addr_o(cx_addr), .ext_wdata_o(cx_wdata),
        .ext_wmask_o(cx_wmask), .ext_ready_i(cx_ready), .ext_rdata_i(cx_rdata)
    );

    pcie_link #(.EXT_EP(EXT_EP), .EP_REG_BASE(EP_REG_BASE)) u_pcie (
        .clk(clk), .rst_n(rst_n),
        .lnk_req_o(lnk_req_o), .lnk_we_o(lnk_we_o), .lnk_addr_o(lnk_addr_o), .lnk_wdata_o(lnk_wdata_o),
        .lnk_wmask_o(lnk_wmask_o), .lnk_ready_i(lnk_ready_i), .lnk_rdata_i(lnk_rdata_i), .lnk_up_o(lnk_up_o),
        .reg_req_i(pcie_req), .reg_we_i(cx_we), .reg_addr_i(cx_addr[11:0]), .reg_wdata_i(cx_wdata),
        .reg_ready_o(pcie_ready), .reg_rdata_o(pcie_rdata),
        .hbm_req_o(dma_req_o), .hbm_we_o(dma_we_o), .hbm_addr_o(dma_addr_o),
        .hbm_wdata_o(dma_wdata_o), .hbm_wmask_o(dma_wmask_unused),
        .hbm_rsp_i(dma_rsp_i), .hbm_rdata_i(dma_rdata_i),
        .irq_o(pcie_irq), .link_up_o(link_up_o), .dma_words_o(dma_words_unused)
    );
endmodule : cluster_with_pcie
