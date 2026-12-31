// Clock-domain crossing for a unit's die port (spec 5.5: every unit is its own
// clock domain and "the unit-to-mesh boundary uses asynchronous FIFOs, so no
// unit depends on another's clock").
//
// The port carries one transaction at a time (docs/die.md), so the crossing is
// a two-flop request/acknowledge handshake rather than a FIFO: the unit holds
// its request and payload until the answer comes back, the die side repeats the
// request into its own clock and holds the answer until the unit has taken it.
// Request and answer each cross through two flops, so neither side depends on
// the other's clock; the payload crosses as stable data qualified by the
// handshake. A deeper FIFO would be the way to pipeline several outstanding
// transactions, which this port does not do.
//
// Cost: about two unit clocks plus two die clocks per access on top of the
// mesh and HBM latency.
module unit_port_cdc (
    // unit side
    input  logic        uclk,
    input  logic        urst_n,
    input  logic        u_req_i,
    input  logic        u_we_i,
    input  logic [63:0] u_addr_i,
    input  logic [63:0] u_wdata_i,
    input  logic [7:0]  u_wmask_i,
    output logic        u_ready_o,
    output logic [63:0] u_rdata_o,
    // die side
    input  logic        clk,
    input  logic        rst_n,
    output logic        d_req_o,
    output logic        d_we_o,
    output logic [63:0] d_addr_o,
    output logic [63:0] d_wdata_o,
    output logic [7:0]  d_wmask_o,
    input  logic        d_ready_i,
    input  logic [63:0] d_rdata_i
);
    // the unit's request, into the die clock
    logic req_s1, req_s2;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin req_s1 <= 1'b0; req_s2 <= 1'b0; end
        else        begin req_s1 <= u_req_i; req_s2 <= req_s1; end
    end

    logic        pending, done;
    logic [63:0] rdata_q;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pending <= 1'b0;
            done    <= 1'b0;
            rdata_q <= '0;
        end else begin
            if (!pending && !done && req_s2)   pending <= 1'b1;
            if (pending && d_ready_i) begin
                pending <= 1'b0;
                done    <= 1'b1;
                rdata_q <= d_rdata_i;
            end
            if (done && !req_s2)               done <= 1'b0;   // the unit has taken it
        end
    end

    assign d_req_o   = pending;
    assign d_we_o    = u_we_i;
    assign d_addr_o  = u_addr_i;
    assign d_wdata_o = u_wdata_i;
    assign d_wmask_o = u_wmask_i;

    // the answer, back into the unit's clock
    logic done_s1, done_s2;
    always_ff @(posedge uclk or negedge urst_n) begin
        if (!urst_n) begin done_s1 <= 1'b0; done_s2 <= 1'b0; end
        else         begin done_s1 <= done; done_s2 <= done_s1; end
    end

    assign u_ready_o = done_s2;
    assign u_rdata_o = rdata_q;        // stable while done
endmodule : unit_port_cdc
