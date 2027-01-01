// SPDX-License-Identifier: AGPL-3.0-or-later
// A model of the BriansArch package's PCIe endpoint, on the board-link
// interface (docs/board-link.md): EP_WORDS doublewords of memory behind its
// BAR, and a mailbox that answers every word with that word plus one.
// pcie_link.sv uses it unless the endpoint is outside (EXT_EP); the real one
// is BriansChip's rtl/chip/pcie_ep.sv.
module pcie_ep_model #(
    parameter int unsigned EP_WORDS = 4096
)(
    input  logic        clk,
    input  logic        rst_n,
    input  logic        link_up_i,
    input  logic        ep_rst_i,
    input  logic        req_valid_i,
    output logic        req_ready_o,
    input  logic [1:0]  req_type_i,        // 0 MRd, 1 MWr, 2 MSG
    input  logic [63:0] req_addr_i,
    input  logic [63:0] req_data_i,
    output logic        cpl_valid_o,
    output logic [63:0] cpl_data_o,
    output logic        msg_valid_o,
    output logic [63:0] msg_data_o
);
    localparam int unsigned EB = (EP_WORDS > 1) ? $clog2(EP_WORDS) : 1;
    logic [63:0] mem [EP_WORDS];
`ifndef SYNTHESIS
    initial for (int i = 0; i < EP_WORDS; i++) mem[i] = '0;
`endif
    wire          in_range = (req_addr_i >> 3) < 64'(EP_WORDS);
    wire [EB-1:0] idx      = req_addr_i[EB+2:3];

    assign req_ready_o = 1'b1;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cpl_valid_o <= 1'b0; cpl_data_o <= '0; msg_valid_o <= 1'b0; msg_data_o <= '0;
        end else begin
            cpl_valid_o <= 1'b0;
            msg_valid_o <= 1'b0;
            if (link_up_i && !ep_rst_i && req_valid_i) begin
                case (req_type_i)
                    2'd0: begin cpl_valid_o <= 1'b1; cpl_data_o <= in_range ? mem[idx] : 64'd0; end
                    2'd1: if (in_range) mem[idx] <= req_data_i;
                    2'd2: if (req_data_i != 64'd0) begin msg_valid_o <= 1'b1; msg_data_o <= req_data_i + 64'd1; end
                    default: ;
                endcase
            end
        end
    end
endmodule : pcie_ep_model
