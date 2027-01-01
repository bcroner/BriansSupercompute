// The board link to the BriansArch package (spec section 9: "PCIe Gen6 x16
// between them", with BriansSupercompute as the board boot master and
// BriansArch appearing to it as a PCIe device).
//
// What is here:
//   * the root complex's register block, in the host cluster's address space at
//     0x2000_0000 (docs/die.md), with link training, a mailbox, a window into
//     the endpoint's memory and a DMA engine;
//   * a model of the link itself: every doubleword that crosses costs LINK_LAT
//     cycles. Gen6 x16 is about 128 GB/s each way, so at a 1 GHz reference a
//     doubleword is far less than a cycle; LINK_LAT stands for the controller
//     and PHY latency, not for bandwidth;
//   * the board-link interface to the endpoint (docs/board-link.md): memory
//     reads and writes into the endpoint's BAR, and mailbox messages each way;
//   * the endpoint: pcie_ep_model.sv (memory and a mailbox that answers each
//     word plus one), or, with EXT_EP, an endpoint outside on the bl_* ports
//     (BriansChip's rtl/chip/pcie_ep.sv).
//
// In silicon the controller and PHY are vendor IP (rtl/controller/VENDOR.md)
// and the endpoint is the other package. The DMA engine moves data between the
// endpoint and die HBM through the master port, which the die gives an edge
// port of the mesh, so it goes to HBM the same way the clusters' traffic does.
//
// Registers (offsets in the 4 KB window):
//   0x00 CTRL      bit 0 link enable, bit 1 endpoint reset
//   0x08 STATUS    bit 0 link up, bit 1 DMA busy, bit 2 DMA done (write 1 to clear),
//                  bits 15:8 lanes, bits 23:16 generation
//   0x10 MBOX_OUT  a word for the endpoint
//   0x18 MBOX_IN   the word the endpoint left (read only)
//   0x20 WIN_ADDR  endpoint byte address for WIN_DATA
//   0x28 WIN_DATA  one doubleword of endpoint memory, through the link;
//                  WIN_ADDR advances by 8 after each access
//   0x30 DMA_EP    endpoint byte address
//   0x38 DMA_HBM   die HBM byte offset
//   0x40 DMA_LEN   bytes, a multiple of 8
//   0x48 DMA_GO    write 1: endpoint -> HBM, 2: HBM -> endpoint
module pcie_link #(
    parameter int unsigned LINK_LAT  = 4,       // controller + PHY latency per doubleword, cycles
    parameter int unsigned TRAIN_LAT = 64,      // cycles from link enable to link up
    parameter int unsigned EP_WORDS  = 4096,    // the endpoint model's memory, doublewords
    parameter int unsigned GEN       = 6,
    parameter int unsigned LANES     = 16,
    parameter bit          EXT_EP    = 1'b0      // the endpoint is outside, on the bl_* ports
)(
    input  logic        clk,
    input  logic        rst_n,
    // register port (one access at a time, held until ready)
    input  logic        reg_req_i,
    input  logic        reg_we_i,
    input  logic [11:0] reg_addr_i,
    input  logic [63:0] reg_wdata_i,
    output logic        reg_ready_o,
    output logic [63:0] reg_rdata_o,
    // master port into die HBM (the DMA engine), an edge port of the mesh
    output logic        hbm_req_o,
    output logic        hbm_we_o,
    output logic [35:0] hbm_addr_o,
    output logic [63:0] hbm_wdata_o,
    output logic [7:0]  hbm_wmask_o,
    input  logic        hbm_rsp_i,
    input  logic [63:0] hbm_rdata_i,
    // the board link to an outside endpoint (EXT_EP; docs/board-link.md)
    output logic        bl_link_up_o,
    output logic        bl_ep_rst_o,
    output logic        bl_req_valid_o,
    input  logic        bl_req_ready_i,
    output logic [1:0]  bl_req_type_o,      // 0 MRd, 1 MWr, 2 MSG
    output logic [63:0] bl_req_addr_o,
    output logic [63:0] bl_req_data_o,
    input  logic        bl_cpl_valid_i,
    input  logic [63:0] bl_cpl_data_i,
    input  logic        bl_msg_valid_i,
    input  logic [63:0] bl_msg_data_i,
    // telemetry
    output logic        link_up_o,
    output logic [63:0] dma_words_o
);
    // ---------------- the endpoint, on the board link ----------------
    logic        req_valid, req_ready, cpl_valid, msg_valid;
    logic [1:0]  req_type;
    logic [63:0] req_addr, req_data, cpl_data, msg_data;
    logic        m_ready, m_cpl, m_msg;
    logic [63:0] m_cpl_data, m_msg_data;

    pcie_ep_model #(.EP_WORDS(EP_WORDS)) u_ep (
        .clk(clk), .rst_n(rst_n), .link_up_i(link_up), .ep_rst_i(ep_rst),
        .req_valid_i(req_valid && !EXT_EP), .req_ready_o(m_ready), .req_type_i(req_type),
        .req_addr_i(req_addr), .req_data_i(req_data),
        .cpl_valid_o(m_cpl), .cpl_data_o(m_cpl_data), .msg_valid_o(m_msg), .msg_data_o(m_msg_data)
    );
    assign bl_link_up_o   = link_up;
    assign bl_ep_rst_o    = ep_rst;
    assign bl_req_valid_o = req_valid && EXT_EP;
    assign bl_req_type_o  = req_type;
    assign bl_req_addr_o  = req_addr;
    assign bl_req_data_o  = req_data;
    assign req_ready = EXT_EP ? bl_req_ready_i : m_ready;
    assign cpl_valid = EXT_EP ? bl_cpl_valid_i : m_cpl;
    assign cpl_data  = EXT_EP ? bl_cpl_data_i  : m_cpl_data;
    assign msg_valid = EXT_EP ? bl_msg_valid_i : m_msg;
    assign msg_data  = EXT_EP ? bl_msg_data_i  : m_msg_data;
    logic [63:0] ep_mbox_in, ep_mbox_out;     // the word sent to the endpoint, the word it sent back
    logic        msg_pending;

    // ---------------- registers ----------------
    logic        link_en, ep_rst;
    logic        link_up;
    logic [31:0] train_cnt;
    logic [63:0] win_addr, dma_ep, dma_hbm, dma_len;
    logic        dma_busy, dma_done, dma_to_hbm;
    logic [63:0] dma_left, dma_words;

    assign link_up_o   = link_up;
    assign dma_words_o = dma_words;

    // ---------------- the link: LINK_LAT cycles per doubleword ----------------
    typedef enum logic [2:0] { L_IDLE, L_WIN, L_DMA_RD, L_DMA_HBM_WR, L_DMA_HBM_RD, L_DMA_EP_WR, L_MSG } lst_e;
    lst_e        lst;
    logic [31:0] lat_cnt;
    logic [63:0] beat;                      // the doubleword in flight

    // a register access waits while the link is busy with it
    logic        win_pending, win_we;
    logic [63:0] win_wdata;
    logic        win_ok;                    // the window access has finished

    logic        sent;                      // the read is out on the link, waiting for its completion
    wire         lat_done = lat_cnt >= 32'(LINK_LAT);

    // what the link carries in each state, once the latency has passed
    always_comb begin
        req_valid = 1'b0; req_type = 2'd0; req_addr = '0; req_data = '0;
        case (lst)
            L_WIN:       begin req_valid = lat_done && !sent; req_type = win_we ? 2'd1 : 2'd0;
                               req_addr = win_addr; req_data = win_wdata; end
            L_DMA_RD:    begin req_valid = lat_done && !sent; req_type = 2'd0; req_addr = dma_ep; end
            L_DMA_EP_WR: begin req_valid = lat_done; req_type = 2'd1; req_addr = dma_ep; req_data = beat; end
            L_MSG:       begin req_valid = lat_done; req_type = 2'd2; req_data = ep_mbox_in; end
            default: ;
        endcase
    end

    // The answer depends on the address only, never on reg_req_i: the cluster
    // holds its request until ready, so a ready that looked at the request
    // would be a combinational loop through the cluster.
    always_comb begin
        reg_ready_o = 1'b1;
        reg_rdata_o = '0;
        case (reg_addr_i)
            12'h000: reg_rdata_o = {62'd0, ep_rst, link_en};
            12'h008: reg_rdata_o = {40'd0, 8'(GEN), 8'(LANES), 5'd0, dma_done, dma_busy, link_up};
            12'h010: reg_rdata_o = ep_mbox_in;
            12'h018: reg_rdata_o = ep_mbox_out;
            12'h020: reg_rdata_o = win_addr;
            12'h028: begin reg_ready_o = win_ok; reg_rdata_o = beat; end   // waits for the link
            12'h030: reg_rdata_o = dma_ep;
            12'h038: reg_rdata_o = dma_hbm;
            12'h040: reg_rdata_o = dma_len;
            12'h048: reg_rdata_o = {62'd0, dma_done, dma_busy};
            default: ;
        endcase
    end

    assign hbm_req_o   = (lst == L_DMA_HBM_WR) || (lst == L_DMA_HBM_RD);
    assign hbm_we_o    = lst == L_DMA_HBM_WR;
    assign hbm_addr_o  = dma_hbm[35:0];
    assign hbm_wdata_o = beat;
    assign hbm_wmask_o = 8'hFF;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            link_en <= 1'b0; ep_rst <= 1'b0; link_up <= 1'b0; train_cnt <= '0;
            win_addr <= '0; dma_ep <= '0; dma_hbm <= '0; dma_len <= '0;
            dma_busy <= 1'b0; dma_done <= 1'b0; dma_to_hbm <= 1'b0; dma_left <= '0; dma_words <= '0;
            lst <= L_IDLE; lat_cnt <= '0; beat <= '0;
            win_pending <= 1'b0; win_we <= 1'b0; win_wdata <= '0; win_ok <= 1'b0;
            ep_mbox_in <= '0; ep_mbox_out <= '0; msg_pending <= 1'b0; sent <= 1'b0;
        end else begin
            // link training
            if (!link_en) begin
                link_up   <= 1'b0;
                train_cnt <= '0;
            end else if (!link_up) begin
                if (train_cnt >= 32'(TRAIN_LAT)) link_up <= 1'b1;
                else                             train_cnt <= train_cnt + 32'd1;
            end

            // the endpoint's mailbox word (a message on the link)
            if (ep_rst) ep_mbox_out <= '0;
            else if (msg_valid) ep_mbox_out <= msg_data;

            // register writes
            if (reg_req_i && reg_we_i && reg_ready_o) begin
                case (reg_addr_i)
                    12'h000: begin link_en <= reg_wdata_i[0]; ep_rst <= reg_wdata_i[1]; end
                    12'h008: if (reg_wdata_i[2]) dma_done <= 1'b0;
                    12'h010: begin ep_mbox_in <= reg_wdata_i; msg_pending <= 1'b1; end
                    12'h020: win_addr <= reg_wdata_i;
                    12'h030: dma_ep  <= reg_wdata_i;
                    12'h038: dma_hbm <= reg_wdata_i;
                    12'h040: dma_len <= reg_wdata_i;
                    12'h048: if (link_up && !dma_busy && dma_len != 64'd0 && reg_wdata_i[1:0] != 2'd0) begin
                                 dma_busy   <= 1'b1;
                                 dma_done   <= 1'b0;
                                 dma_to_hbm <= reg_wdata_i[0];      // 1: endpoint -> HBM, 2: HBM -> endpoint
                                 dma_left   <= dma_len;
                             end
                    default: ;
                endcase
            end

            // the window into endpoint memory, one doubleword at a time
            if (!win_pending && !win_ok && reg_req_i && reg_addr_i == 12'h028 && link_up && lst == L_IDLE) begin
                win_pending <= 1'b1;
                win_we      <= reg_we_i;
                win_wdata   <= reg_wdata_i;
                lst         <= L_WIN;
                lat_cnt     <= '0;
            end
            if (win_ok && !reg_req_i) begin                       // the host has taken it
                win_ok   <= 1'b0;
                win_addr <= win_addr + 64'd8;
            end

            case (lst)
                L_IDLE: if (msg_pending && link_up && !win_pending) begin
                    lst <= L_MSG; lat_cnt <= '0; msg_pending <= 1'b0;
                end else if (dma_busy && link_up && dma_left != 64'd0 && !win_pending) begin
                    lst     <= dma_to_hbm ? L_DMA_RD : L_DMA_HBM_RD;
                    lat_cnt <= '0;
                end else if (dma_busy && dma_left == 64'd0) begin
                    dma_busy <= 1'b0;
                    dma_done <= 1'b1;
                end

                L_MSG: if (!lat_done) lat_cnt <= lat_cnt + 32'd1;
                       else if (req_ready) lst <= L_IDLE;

                // the window: a write is done when the endpoint takes it, a read when it completes
                L_WIN: if (!lat_done) lat_cnt <= lat_cnt + 32'd1;
                       else if (win_we) begin
                           if (req_ready) begin
                               beat <= win_wdata; win_pending <= 1'b0; win_ok <= 1'b1; lst <= L_IDLE;
                           end
                       end else begin
                           if (req_valid && req_ready) sent <= 1'b1;
                           if (cpl_valid && (sent || (req_valid && req_ready))) begin
                               beat <= cpl_data; sent <= 1'b0; win_pending <= 1'b0; win_ok <= 1'b1; lst <= L_IDLE;
                           end
                       end

                // endpoint -> HBM
                L_DMA_RD: if (!lat_done) lat_cnt <= lat_cnt + 32'd1;
                          else begin
                              if (req_valid && req_ready) sent <= 1'b1;
                              if (cpl_valid && (sent || (req_valid && req_ready))) begin
                                  beat <= cpl_data; sent <= 1'b0; lst <= L_DMA_HBM_WR; lat_cnt <= '0;
                              end
                          end
                L_DMA_HBM_WR: if (hbm_rsp_i) begin
                    dma_ep    <= dma_ep + 64'd8;
                    dma_hbm   <= dma_hbm + 64'd8;
                    dma_left  <= dma_left - 64'd8;
                    dma_words <= dma_words + 64'd1;
                    lst       <= L_IDLE;
                end

                // HBM -> endpoint
                L_DMA_HBM_RD: if (hbm_rsp_i) begin
                    beat    <= hbm_rdata_i;
                    lst     <= L_DMA_EP_WR;
                    lat_cnt <= '0;
                end
                L_DMA_EP_WR: if (!lat_done) lat_cnt <= lat_cnt + 32'd1;
                             else if (req_ready) begin
                                 dma_ep    <= dma_ep + 64'd8;
                                 dma_hbm   <= dma_hbm + 64'd8;
                                 dma_left  <= dma_left - 64'd8;
                                 dma_words <= dma_words + 64'd1;
                                 lst       <= L_IDLE;
                             end

                default: lst <= L_IDLE;
            endcase
        end
    end
endmodule : pcie_link
