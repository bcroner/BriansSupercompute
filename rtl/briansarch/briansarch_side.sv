// SPDX-License-Identifier: AGPL-3.0-or-later
// The BriansArch package as the host's board link sees it, with BriansChip's
// real endpoint (pcie_ep.sv, vendored) and stand-ins for the rest of the chip:
//   * MEM_BYTES of chip memory at RAM_BASE behind the endpoint's fabric port
//     (the endpoint's BAR points at RAM_BASE after reset), one access a cycle;
//   * firmware: when a host word is waiting (the endpoint's IRQ register),
//     read it, clear it and send back that word plus one.
module briansarch_side #(
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter int unsigned MEM_BYTES = 1 << 20
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        bl_link_up_i,
    input  logic        bl_ep_rst_i,
    input  logic        bl_req_valid_i,
    output logic        bl_req_ready_o,
    input  logic [1:0]  bl_req_type_i,
    input  logic [63:0] bl_req_addr_i,
    input  logic [63:0] bl_req_data_i,
    output logic        bl_cpl_valid_o,
    output logic [63:0] bl_cpl_data_o,
    output logic        bl_msg_valid_o,
    output logic [63:0] bl_msg_data_o,
    output logic [31:0] fw_answers_o          // mailbox words the firmware answered
);
    localparam int unsigned W  = MEM_BYTES / 8;
    localparam int unsigned AB = $clog2(W);

    logic        r_req, r_we, m_req, m_we, irq;
    logic [7:0]  r_addr;
    logic [63:0] r_wdata, r_rdata, m_addr, m_wdata, m_rdata;
    logic [7:0]  m_wmask;
    logic        m_gnt;

    pcie_ep #(.RAM_BASE(RAM_BASE)) u_ep (
        .clk(clk), .rst_n(rst_n),
        .bl_link_up_i(bl_link_up_i), .bl_ep_rst_i(bl_ep_rst_i), .bl_req_valid_i(bl_req_valid_i),
        .bl_req_ready_o(bl_req_ready_o), .bl_req_type_i(bl_req_type_i), .bl_req_addr_i(bl_req_addr_i),
        .bl_req_data_i(bl_req_data_i), .bl_cpl_valid_o(bl_cpl_valid_o), .bl_cpl_data_o(bl_cpl_data_o),
        .bl_msg_valid_o(bl_msg_valid_o), .bl_msg_data_o(bl_msg_data_o),
        .reg_req_i(r_req), .reg_we_i(r_we), .reg_addr_i(r_addr), .reg_wdata_i(r_wdata), .reg_rdata_o(r_rdata),
        .m_req_o(m_req), .m_we_o(m_we), .m_addr_o(m_addr), .m_wdata_o(m_wdata), .m_wmask_o(m_wmask),
        .m_gnt_i(m_gnt), .m_rdata_i(m_rdata), .irq_o(irq)
    );

    // chip memory: grant every request at once, read data in the grant cycle
    logic [63:0] mem [W];
`ifndef SYNTHESIS
    initial for (int i = 0; i < W; i++) mem[i] = '0;
`endif
    wire          m_ok  = m_addr >= RAM_BASE && m_addr < RAM_BASE + 64'(MEM_BYTES);
    wire [AB-1:0] m_idx = AB'((m_addr - RAM_BASE) >> 3);
    assign m_gnt   = m_req;
    assign m_rdata = m_ok ? mem[m_idx] : 64'd0;
    always_ff @(posedge clk)
        if (m_req && m_we && m_ok)
            for (int b = 0; b < 8; b++) if (m_wmask[b]) mem[m_idx][b*8 +: 8] <= m_wdata[b*8 +: 8];

    // firmware: enable the interrupt, then answer each host word with word + 1
    typedef enum logic [2:0] { F_EN, F_POLL, F_READ, F_CLEAR, F_ANSWER } fst_e;
    fst_e        fst;
    logic [63:0] word;
    always_comb begin
        r_req = 1'b1; r_we = 1'b0; r_addr = 8'h28; r_wdata = '0;
        case (fst)
            F_EN:     begin r_we = 1'b1; r_wdata = 64'h100; end
            F_POLL:   r_addr = 8'h28;
            F_READ:   r_addr = 8'h08;
            F_CLEAR:  begin r_we = 1'b1; r_wdata = 64'h101; end
            F_ANSWER: begin r_we = 1'b1; r_addr = 8'h10; r_wdata = word + 64'd1; end
            default: ;
        endcase
    end
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fst <= F_EN; word <= '0; fw_answers_o <= '0;
        end else case (fst)
            F_EN:     fst <= F_POLL;
            F_POLL:   if (r_rdata[0]) fst <= F_READ;
            F_READ:   begin word <= r_rdata; fst <= F_CLEAR; end
            F_CLEAR:  fst <= F_ANSWER;
            F_ANSWER: begin fst <= F_POLL; fw_answers_o <= fw_answers_o + 32'd1; end
            default:  fst <= F_EN;
        endcase
    end
    wire unused_ok = &{1'b0, irq};
endmodule : briansarch_side
