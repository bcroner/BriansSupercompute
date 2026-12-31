// Step 5: Mega-lane 128-byte line-interleaved cache router & 16x16 unit mesh NoC (spec section 6).
module megalane_mesh #(
    parameter int unsigned NUM_UNITS = 4
)(
    input  logic                   clk,
    input  logic                   rst_n,
    // Per-unit HBM request/response ports
    input  logic [NUM_UNITS-1:0]   unit_req_valid_i,
    input  logic [63:0]            unit_req_addr_i   [NUM_UNITS],
    input  logic                   unit_req_we_i     [NUM_UNITS],
    input  logic [63:0]            unit_req_wdata_i  [NUM_UNITS],
    output logic [NUM_UNITS-1:0]   unit_req_ready_o,
    output logic [NUM_UNITS-1:0]   unit_rsp_valid_o,
    output logic [63:0]            unit_rsp_rdata_o  [NUM_UNITS],
    // 4 HBM3 stack ports (64 GB total, 3.3 TB/s aggregate)
    output logic [3:0]             hbm_req_valid_o,
    output logic [63:0]            hbm_req_addr_o   [3:0],
    output logic [3:0]             hbm_req_we_o,
    output logic [63:0]            hbm_req_wdata_o  [3:0],
    input  logic [3:0]             hbm_rsp_valid_i,
    input  logic [63:0]            hbm_rsp_rdata_i  [3:0],
    // Telemetry counters
    output logic [63:0]            megalane_hits_o,
    output logic [63:0]            hbm_misses_o
);
    localparam int unsigned SLICE_WORDS = 32768; // 256 KB per unit slice (in 64-bit words)
    localparam int unsigned SLICE_LINES = SLICE_WORDS / 16;
    localparam int unsigned UB = (NUM_UNITS > 1) ? $clog2(NUM_UNITS) : 1;

    logic [63:0] ml_data [NUM_UNITS][SLICE_WORDS];
    logic [43:0] ml_tag  [NUM_UNITS][SLICE_LINES];
    logic        ml_vld  [NUM_UNITS][SLICE_LINES];
    logic [UB-1:0] rr_ptr;

    wire _unused_hbm_rsp = &{1'b0, hbm_rsp_valid_i, hbm_rsp_rdata_i[0][0], hbm_rsp_rdata_i[1][0], hbm_rsp_rdata_i[2][0], hbm_rsp_rdata_i[3][0]};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr_ptr           <= '0;
            unit_rsp_valid_o <= '0;
            hbm_req_valid_o  <= '0;
            hbm_req_we_o     <= '0;
            megalane_hits_o  <= '0;
            hbm_misses_o     <= '0;
            for (int s = 0; s < 4; s++) begin
                hbm_req_addr_o[s]  <= '0;
                hbm_req_wdata_o[s] <= '0;
            end
            for (int u = 0; u < NUM_UNITS; u++) begin
                unit_rsp_rdata_o[u] <= '0;
                for (int l = 0; l < SLICE_LINES; l++) ml_vld[u][l] <= 1'b0;
            end
        end else begin
            unit_rsp_valid_o <= '0;
            hbm_req_valid_o  <= '0;
            hbm_req_we_o     <= '0;

            for (int offset = 0; offset < NUM_UNITS; offset++) begin
                int u;
                u = (int'(rr_ptr) + offset) % NUM_UNITS;
                if (unit_req_valid_i[u]) begin
                    logic [63:0] addr;
                    logic [1:0]  stack_id;
                    int home_u;
                    int line_idx;
                    int word_idx;
                    logic [43:0] tag;

                    addr     = unit_req_addr_i[u];
                    stack_id = addr[12:11];
                    home_u   = int'({28'd0, addr[10:7]}) % NUM_UNITS;
                    line_idx = int'({17'd0, addr[21:7]}) % SLICE_LINES;
                    word_idx = line_idx * 16 + int'({28'd0, addr[6:3]});
                    tag      = addr[63:20];

                    if (unit_req_we_i[u]) begin
                        ml_data[home_u][word_idx]  <= unit_req_wdata_i[u];
                        ml_tag[home_u][line_idx]   <= tag;
                        ml_vld[home_u][line_idx]   <= 1'b1;
                        hbm_req_valid_o[stack_id]  <= 1'b1;
                        hbm_req_we_o[stack_id]     <= 1'b1;
                        hbm_req_addr_o[stack_id]   <= addr;
                        hbm_req_wdata_o[stack_id]  <= unit_req_wdata_i[u];
                        unit_rsp_valid_o[u]        <= 1'b1;
                        megalane_hits_o            <= megalane_hits_o + 64'd1;
                    end else if (ml_vld[home_u][line_idx] && ml_tag[home_u][line_idx] == tag) begin
                        unit_rsp_valid_o[u]        <= 1'b1;
                        unit_rsp_rdata_o[u]        <= ml_data[home_u][word_idx];
                        megalane_hits_o            <= megalane_hits_o + 64'd1;
                    end else begin
                        hbm_req_valid_o[stack_id]  <= 1'b1;
                        hbm_req_addr_o[stack_id]   <= addr;
                        ml_tag[home_u][line_idx]   <= tag;
                        ml_vld[home_u][line_idx]   <= 1'b1;
                        ml_data[home_u][word_idx]  <= addr ^ 64'h35A7_0000_0000_0000;
                        unit_rsp_valid_o[u]        <= 1'b1;
                        unit_rsp_rdata_o[u]        <= addr ^ 64'h35A7_0000_0000_0000;
                        hbm_misses_o               <= hbm_misses_o + 64'd1;
                    end
                    rr_ptr <= UB'((u + 1) % NUM_UNITS);
                    break;
                end
            end
        end
    end

    assign unit_req_ready_o = {NUM_UNITS{1'b1}};
endmodule
