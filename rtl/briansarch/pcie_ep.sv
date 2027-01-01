// BriansChip's PCIe endpoint: the other end of BriansSupercompute's board link
// (spec section 9 there; the interface in docs/board-link.md).
//
// On the link side, the root complex in BriansSupercompute's host cluster
// sends memory reads and writes into this chip's BAR, and mailbox words; the
// endpoint answers reads with completions and sends mailbox words back. In
// silicon the controller and PHY are vendor IP and these signals are the
// application side of that IP.
//
// On the chip side:
//   * a fabric master port: a read or write into the BAR goes to chip memory
//     at BAR_BASE + address (one doubleword at a time; the fabric tells the
//     CPUs' caches about the write, as for any DMA master);
//   * registers for the CPUs at 0x3000_4000 (chip_periph forwards them):
//       0x00 STATUS    bit 0 link up, bit 1 held in reset by the root complex
//       0x08 MBOX_IN   the last word the host sent (read only)
//       0x10 MBOX_OUT  write: send this word to the host
//       0x18 BAR_BASE  chip address of BAR byte 0 (default RAM_BASE)
//       0x20 BAR_SIZE  bytes the BAR covers (read only)
//       0x28 IRQ       bit 0 a host word is waiting (write 1 to clear),
//                      bit 8 interrupt enable (PLIC source 3)
//       0x30 COUNT     BAR reads, writes and host words received, 16 bits each
//   * irq_o: a host word is waiting and the interrupt is enabled.
// A BAR access outside BAR_SIZE reads 0 and is not written.
module pcie_ep #(
    parameter logic [63:0] RAM_BASE = 64'h8000_0000,
    parameter logic [63:0] BAR_SIZE = 64'h1000_0000         // 256 MB
)(
    input  logic        clk,
    input  logic        rst_n,
    // the board link (from the root complex)
    input  logic        bl_link_up_i,
    input  logic        bl_ep_rst_i,
    input  logic        bl_req_valid_i,
    output logic        bl_req_ready_o,
    input  logic [1:0]  bl_req_type_i,      // 0 MRd, 1 MWr, 2 MSG
    input  logic [63:0] bl_req_addr_i,
    input  logic [63:0] bl_req_data_i,
    output logic        bl_cpl_valid_o,
    output logic [63:0] bl_cpl_data_o,
    output logic        bl_msg_valid_o,
    output logic [63:0] bl_msg_data_o,
    // registers (from chip_periph; one access per request)
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    /* verilator lint_off UNUSEDSIGNAL */   // doubleword registers: bits 2:0 are not decoded
    input  logic [7:0]  reg_addr_i,
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic [63:0] reg_wdata_i,
    output logic [63:0] reg_rdata_o,
    // fabric master port (tile bus protocol: hold until gnt, read data in the gnt cycle)
    output logic        m_req_o,
    output logic        m_we_o,
    output logic [63:0] m_addr_o,
    output logic [63:0] m_wdata_o,
    output logic [7:0]  m_wmask_o,
    input  logic        m_gnt_i,
    input  logic [63:0] m_rdata_i,
    output logic        irq_o
);
    typedef enum logic [1:0] { E_IDLE, E_RD, E_WR } est_e;
    est_e        est;
    logic [63:0] bar_base, mbox_in, a_addr, a_data;
    logic        pend, irq_en;
    logic [15:0] n_rd, n_wr, n_msg;

    wire active = bl_link_up_i && !bl_ep_rst_i;
    wire in_bar = bl_req_addr_i < BAR_SIZE && bl_req_addr_i[2:0] == 3'd0;

    // a request is taken in E_IDLE: a message or an out-of-BAR access at once,
    // a BAR access once it has been handed to the fabric
    assign bl_req_ready_o = est == E_IDLE;

    assign m_req_o   = est != E_IDLE;
    assign m_we_o    = est == E_WR;
    assign m_addr_o  = a_addr;
    assign m_wdata_o = a_data;
    assign m_wmask_o = 8'hFF;
    assign irq_o     = pend && irq_en;

    always_comb begin
        case (reg_addr_i[7:3])
            5'd0:    reg_rdata_o = {62'd0, bl_ep_rst_i, bl_link_up_i};
            5'd1:    reg_rdata_o = mbox_in;
            5'd3:    reg_rdata_o = bar_base;
            5'd4:    reg_rdata_o = BAR_SIZE;
            5'd5:    reg_rdata_o = {55'd0, irq_en, 7'd0, pend};
            5'd6:    reg_rdata_o = {16'd0, n_msg, n_wr, n_rd};
            default: reg_rdata_o = '0;
        endcase
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            est <= E_IDLE; bar_base <= RAM_BASE; mbox_in <= '0; a_addr <= '0; a_data <= '0;
            pend <= 1'b0; irq_en <= 1'b0; n_rd <= '0; n_wr <= '0; n_msg <= '0;
            bl_cpl_valid_o <= 1'b0; bl_cpl_data_o <= '0; bl_msg_valid_o <= 1'b0; bl_msg_data_o <= '0;
        end else begin
            bl_cpl_valid_o <= 1'b0;
            bl_msg_valid_o <= 1'b0;

            // the CPUs' side
            if (reg_req_i && reg_we_i) begin
                case (reg_addr_i[7:3])
                    5'd2: if (active) begin bl_msg_valid_o <= 1'b1; bl_msg_data_o <= reg_wdata_i; end
                    5'd3: bar_base <= reg_wdata_i;
                    5'd5: begin if (reg_wdata_i[0]) pend <= 1'b0; irq_en <= reg_wdata_i[8]; end
                    default: ;
                endcase
            end

            // the link's side
            if (bl_ep_rst_i) begin
                // held in reset: nothing is done, but a read still completes (with 0)
                est <= E_IDLE; mbox_in <= '0; pend <= 1'b0;
                if (bl_req_valid_i && bl_req_type_i == 2'd0) begin bl_cpl_valid_o <= 1'b1; bl_cpl_data_o <= '0; end
            end else case (est)
                E_IDLE: if (active && bl_req_valid_i) begin
                    case (bl_req_type_i)
                        2'd0: if (in_bar) begin est <= E_RD; a_addr <= bar_base + bl_req_addr_i; end
                              else begin bl_cpl_valid_o <= 1'b1; bl_cpl_data_o <= '0; end
                        2'd1: if (in_bar) begin est <= E_WR; a_addr <= bar_base + bl_req_addr_i; a_data <= bl_req_data_i; end
                        2'd2: begin mbox_in <= bl_req_data_i; pend <= 1'b1; n_msg <= n_msg + 16'd1; end
                        default: ;
                    endcase
                end
                E_RD: if (m_gnt_i) begin
                    bl_cpl_valid_o <= 1'b1; bl_cpl_data_o <= m_rdata_i; n_rd <= n_rd + 16'd1; est <= E_IDLE;
                end
                E_WR: if (m_gnt_i) begin n_wr <= n_wr + 16'd1; est <= E_IDLE; end
                default: est <= E_IDLE;
            endcase
        end
    end
endmodule : pcie_ep
