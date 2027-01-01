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
//   * a model of the endpoint: EP_WORDS doublewords of memory and a mailbox,
//     standing for the BriansArch package when this die is simulated alone;
//   * with EXT_EP, the link's pins instead of that model: every endpoint
//     access goes out on lnk_*, one doubleword at a time, the request held
//     until lnk_ready_i -- the port BriansChip's endpoint answers
//     (rtl/chip/pcie_ep.sv there). The mailbox registers then cross the link
//     too: MBOX_OUT is the endpoint's HOST_MBOX and MBOX_IN its EP_MBOX, at
//     EP_REG_BASE, just above its BAR. tb/tb_board.cpp runs the two packages'
//     RTL against each other this way.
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
//   0x50 IRQ_EN    bit 0: interrupt the host while STATUS.DMA done is set (its PLIC source 3)
module pcie_link #(
    parameter int unsigned LINK_LAT  = 4,       // controller + PHY latency per doubleword, cycles
    parameter int unsigned TRAIN_LAT = 64,      // cycles from link enable to link up
    parameter int unsigned EP_WORDS  = 4096,    // the endpoint model's memory, doublewords
    parameter int unsigned GEN       = 6,
    parameter int unsigned LANES     = 16,
    parameter bit          EXT_EP    = 1'b0,    // 1: the endpoint is on the lnk_* pins, not the model
    parameter logic [31:0] EP_REG_BASE = 32'h1000_0000   // the endpoint's registers: just above its BAR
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
    // the link's pins (EXT_EP): to the other package's endpoint
    output logic        lnk_req_o,
    output logic        lnk_we_o,
    output logic [31:0] lnk_addr_o,
    output logic [63:0] lnk_wdata_o,
    output logic [7:0]  lnk_wmask_o,
    input  logic        lnk_ready_i,
    input  logic [63:0] lnk_rdata_i,
    output logic        lnk_up_o,
    output logic        irq_o,
    // telemetry
    output logic        link_up_o,
    output logic [63:0] dma_words_o
);
    localparam int unsigned EB = (EP_WORDS > 1) ? $clog2(EP_WORDS) : 1;

    // ---------------- endpoint model ----------------
    logic [63:0] ep_mem [EP_WORDS];
`ifndef SYNTHESIS
    initial for (int i = 0; i < EP_WORDS; i++) ep_mem[i] = '0;
`endif
    logic [63:0] ep_mbox_in, ep_mbox_out;

    // ---------------- registers ----------------
    logic        link_en, ep_rst;
    logic        link_up;
    logic [31:0] train_cnt;
    logic [63:0] win_addr, dma_ep, dma_hbm, dma_len;
    logic        dma_busy, dma_done, dma_to_hbm, irq_en;
    logic [63:0] dma_left, dma_words;

    assign link_up_o   = link_up;
    assign irq_o       = irq_en && dma_done;
    assign dma_words_o = dma_words;

    // ---------------- the link: LINK_LAT cycles per doubleword ----------------
    typedef enum logic [2:0] { L_IDLE, L_WIN, L_DMA_RD, L_DMA_HBM_WR, L_DMA_HBM_RD, L_DMA_EP_WR } lst_e;
    lst_e        lst;
    logic [31:0] lat_cnt;
    logic [63:0] beat;                      // the doubleword in flight

    // a register access waits while the link is busy with it
    logic        win_pending, win_we;
    logic [63:0] win_wdata;
    logic        win_ok;                    // the window access has finished
    logic [11:0] win_reg;                   // which register asked for it

    // The registers whose accesses cross the link: the window always, and with
    // a real endpoint the mailbox too.
    function automatic logic is_link_reg(input logic [11:0] a);
        return a == 12'h028 || (EXT_EP && (a == 12'h010 || a == 12'h018));
    endfunction

    // One endpoint access: after the link latency the model answers at once, a
    // real endpoint when it raises lnk_ready_i.
    logic        in_ep, lat_done, ep_we, ep_done;
    logic [63:0] ep_addr, ep_wdata, ep_rdata;
    always_comb begin
        in_ep    = (lst == L_WIN) || (lst == L_DMA_RD) || (lst == L_DMA_EP_WR);
        lat_done = lat_cnt >= 32'(LINK_LAT);
        ep_we    = (lst == L_WIN) ? win_we : (lst == L_DMA_EP_WR);
        ep_wdata = (lst == L_WIN) ? win_wdata : beat;
        ep_addr  = dma_ep;
        if (lst == L_WIN) begin
            case (win_reg)
                12'h010: ep_addr = 64'(EP_REG_BASE);
                12'h018: ep_addr = 64'(EP_REG_BASE) + 64'd8;
                default: ep_addr = win_addr;
            endcase
        end
        lnk_req_o   = EXT_EP && in_ep && lat_done;
        lnk_we_o    = ep_we;
        lnk_addr_o  = ep_addr[31:0];
        lnk_wdata_o = ep_wdata;
        lnk_wmask_o = 8'hFF;
        ep_done     = EXT_EP ? (lnk_req_o && lnk_ready_i) : lat_done;
        ep_rdata    = EXT_EP ? lnk_rdata_i
                             : (ep_in_range(ep_addr) ? ep_mem[ep_addr[EB+2:3]] : 64'd0);
    end
    assign lnk_up_o = link_up;
`ifndef SYNTHESIS
    // the endpoint needs a cycle with the request low between two accesses
    initial if (EXT_EP && LINK_LAT < 2) $error("pcie_link: EXT_EP needs LINK_LAT >= 2");
`endif

    function automatic logic ep_in_range(input logic [63:0] a);
        return (a >> 3) < 64'(EP_WORDS);
    endfunction

    // The answer depends on the address only, never on reg_req_i: the cluster
    // holds its request until ready, so a ready that looked at the request
    // would be a combinational loop through the cluster.
    always_comb begin
        reg_ready_o = 1'b1;
        reg_rdata_o = '0;
        case (reg_addr_i)
            12'h000: reg_rdata_o = {62'd0, ep_rst, link_en};
            12'h008: reg_rdata_o = {40'd0, 8'(GEN), 8'(LANES), 5'd0, dma_done, dma_busy, link_up};
            12'h010: if (EXT_EP) begin reg_ready_o = win_ok; reg_rdata_o = beat; end
                     else reg_rdata_o = ep_mbox_in;
            12'h018: if (EXT_EP) begin reg_ready_o = win_ok; reg_rdata_o = beat; end
                     else reg_rdata_o = ep_mbox_out;
            12'h020: reg_rdata_o = win_addr;
            12'h028: begin reg_ready_o = win_ok; reg_rdata_o = beat; end   // waits for the link
            12'h030: reg_rdata_o = dma_ep;
            12'h038: reg_rdata_o = dma_hbm;
            12'h040: reg_rdata_o = dma_len;
            12'h048: reg_rdata_o = {62'd0, dma_done, dma_busy};
            12'h050: reg_rdata_o = {63'd0, irq_en};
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
            irq_en <= 1'b0;
            link_en <= 1'b0; ep_rst <= 1'b0; link_up <= 1'b0; train_cnt <= '0;
            win_addr <= '0; dma_ep <= '0; dma_hbm <= '0; dma_len <= '0;
            dma_busy <= 1'b0; dma_done <= 1'b0; dma_to_hbm <= 1'b0; dma_left <= '0; dma_words <= '0;
            lst <= L_IDLE; lat_cnt <= '0; beat <= '0;
            win_pending <= 1'b0; win_we <= 1'b0; win_wdata <= '0; win_ok <= 1'b0; win_reg <= '0;
            ep_mbox_in <= '0; ep_mbox_out <= '0;
        end else begin
            // link training
            if (!link_en) begin
                link_up   <= 1'b0;
                train_cnt <= '0;
            end else if (!link_up) begin
                if (train_cnt >= 32'(TRAIN_LAT)) link_up <= 1'b1;
                else                             train_cnt <= train_cnt + 32'd1;
            end

            // the endpoint answers the mailbox: it adds one to whatever it is
            // given, which is enough for the testbench to see the round trip
            // (the model only: a real endpoint's software answers for itself)
            if (ep_rst || EXT_EP) ep_mbox_out <= '0;
            else if (link_up && ep_mbox_in != 64'd0) ep_mbox_out <= ep_mbox_in + 64'd1;

            // register writes
            if (reg_req_i && reg_we_i && reg_ready_o) begin
                case (reg_addr_i)
                    12'h000: begin link_en <= reg_wdata_i[0]; ep_rst <= reg_wdata_i[1]; end
                    12'h008: if (reg_wdata_i[2]) dma_done <= 1'b0;
                    12'h010: ep_mbox_in <= reg_wdata_i;
                    12'h020: win_addr <= reg_wdata_i;
                    12'h030: dma_ep  <= reg_wdata_i;
                    12'h038: dma_hbm <= reg_wdata_i;
                    12'h040: dma_len <= reg_wdata_i;
                    12'h050: irq_en  <= reg_wdata_i[0];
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
            // and, with a real endpoint, the mailbox. With the link down there is
            // nothing to reach: the access reads zero rather than waiting for ever.
            if (!win_pending && !win_ok && reg_req_i && is_link_reg(reg_addr_i)) begin
                if (!link_up) begin
                    beat    <= '0;
                    win_ok  <= 1'b1;
                    win_reg <= 12'h000;
                end else if (lst == L_IDLE) begin
                    win_pending <= 1'b1;
                    win_we      <= reg_we_i;
                    win_wdata   <= reg_wdata_i;
                    win_reg     <= reg_addr_i;
                    lst         <= L_WIN;
                    lat_cnt     <= '0;
                end
            end
            if (win_ok && !reg_req_i) begin                       // the host has taken it
                win_ok <= 1'b0;
                if (win_reg == 12'h028) win_addr <= win_addr + 64'd8;
            end

            case (lst)
                L_IDLE: if (dma_busy && link_up && dma_left != 64'd0 && !win_pending) begin
                    lst     <= dma_to_hbm ? L_DMA_RD : L_DMA_HBM_RD;
                    lat_cnt <= '0;
                end else if (dma_busy && dma_left == 64'd0) begin
                    dma_busy <= 1'b0;
                    dma_done <= 1'b1;
                end

                L_WIN: if (ep_done) begin                         // the link latency, then the endpoint
                    if (win_we) begin
                        if (!EXT_EP && ep_in_range(ep_addr)) ep_mem[ep_addr[EB+2:3]] <= win_wdata;
                        beat <= win_wdata;
                    end else begin
                        beat <= ep_rdata;
                    end
                    win_pending <= 1'b0;
                    win_ok      <= 1'b1;
                    lst         <= L_IDLE;
                end else if (!lat_done) lat_cnt <= lat_cnt + 32'd1;

                // endpoint -> HBM
                L_DMA_RD: if (ep_done) begin
                    beat    <= ep_rdata;
                    lst     <= L_DMA_HBM_WR;
                    lat_cnt <= '0;
                end else if (!lat_done) lat_cnt <= lat_cnt + 32'd1;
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
                L_DMA_EP_WR: if (ep_done) begin
                    if (!EXT_EP && ep_in_range(dma_ep)) ep_mem[dma_ep[EB+2:3]] <= beat;
                    dma_ep    <= dma_ep + 64'd8;
                    dma_hbm   <= dma_hbm + 64'd8;
                    dma_left  <= dma_left - 64'd8;
                    dma_words <= dma_words + 64'd1;
                    lst       <= L_IDLE;
                end else if (!lat_done) lat_cnt <= lat_cnt + 32'd1;

                default: lst <= L_IDLE;
            endcase
        end
    end
endmodule : pcie_link
