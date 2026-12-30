// Step 5: Top-level BriansSupercompute die wrapper parameterized by NUM_UNITS (1 -> 4 -> 256).
module brians_supercompute_die #(
    parameter int unsigned NUM_UNITS = 4
)(
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic [NUM_UNITS-1:0]   unit_req_valid_i,
    input  logic [63:0]            unit_req_addr_i  [NUM_UNITS],
    input  logic                   unit_req_we_i    [NUM_UNITS],
    input  logic [63:0]            unit_req_wdata_i [NUM_UNITS],
    output logic [NUM_UNITS-1:0]   unit_rsp_valid_o,
    output logic [63:0]            unit_rsp_rdata_o [NUM_UNITS],
    output logic [63:0]            megalane_hits_o,
    output logic [63:0]            hbm_misses_o
);
    logic [NUM_UNITS-1:0] unit_req_ready;
    logic [3:0]           hbm_req_valid;
    logic [63:0]          hbm_req_addr;
    logic [3:0]           hbm_req_we;
    logic [63:0]          hbm_req_wdata;
    logic [3:0]           hbm_rsp_valid;
    logic [63:0]          hbm_rsp_rdata;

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
endmodule
