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
// A unit can be put back in reset with an access under way (the die controllers
// do it to every unit still searching once a witness is in, spec 7.4). The mesh
// cannot take a request back, so the die side keeps its own copy of the payload
// and finishes the access as it was asked, then drops the answer.
//
// Cost: about four unit clocks plus four die clocks per access on top of the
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
    // ---------------- unit side ----------------
    // A four-phase handshake: the unit's request is latched here with its
    // payload, the answer is taken for exactly one unit clock, and the next
    // request waits until the die side has seen the request drop. Passing
    // u_req_i straight across instead would let the unit start its next access
    // while the old answer was still on its way back through the
    // synchronisers, and take that stale answer for the new access.
    typedef enum logic [1:0] { U_IDLE, U_REQ, U_ACK, U_REC } ust_e;
    ust_e        ust;
    logic        ureq, we_q;
    logic [63:0] addr_q, wdata_q;
    logic [7:0]  wmask_q;
    logic        done_s1, done_s2;
    logic        done;

    always_ff @(posedge uclk or negedge urst_n) begin
        if (!urst_n) begin
            ust     <= U_IDLE;
            ureq    <= 1'b0;
            we_q    <= 1'b0;
            addr_q  <= '0;
            wdata_q <= '0;
            wmask_q <= '0;
            done_s1 <= 1'b0;
            done_s2 <= 1'b0;
        end else begin
            done_s1 <= done;
            done_s2 <= done_s1;
            case (ust)
                U_IDLE: if (u_req_i) begin
                    ureq    <= 1'b1;
                    we_q    <= u_we_i;
                    addr_q  <= u_addr_i;
                    wdata_q <= u_wdata_i;
                    wmask_q <= u_wmask_i;
                    ust     <= U_REQ;
                end
                U_REQ: if (done_s2) ust <= U_ACK;       // the answer is here
                U_ACK: begin                            // u_ready_o, one unit clock
                    ureq <= 1'b0;
                    ust  <= U_REC;
                end
                U_REC: if (!done_s2) ust <= U_IDLE;     // the die side has let go
                default: ust <= U_IDLE;
            endcase
        end
    end

    assign u_ready_o = ust == U_ACK;
    assign u_rdata_o = rdata_q;        // held by the die side until the request drops

    // ---------------- die side ----------------
    logic req_s1, req_s2;
    logic        pending, dropped;      // the access is out; the unit let go of it before the answer
    logic        dwe_q;
    logic [63:0] daddr_q, dwdata_q;
    logic [7:0]  dwmask_q;
    logic [63:0] rdata_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            req_s1  <= 1'b0;
            req_s2  <= 1'b0;
            pending <= 1'b0;
            dropped <= 1'b0;
            done    <= 1'b0;
            rdata_q <= '0;
            dwe_q <= 1'b0; daddr_q <= '0; dwdata_q <= '0; dwmask_q <= '0;
        end else begin
            req_s1 <= ureq;
            req_s2 <= req_s1;
            if (!pending && !done && req_s2) begin
                pending  <= 1'b1;
                dropped  <= 1'b0;
                dwe_q    <= we_q;
                daddr_q  <= addr_q;
                dwdata_q <= wdata_q;
                dwmask_q <= wmask_q;
            end
            if (pending && !req_s2) dropped <= 1'b1;
            if (pending && d_ready_i) begin
                pending <= 1'b0;
                done    <= !dropped && req_s2;
                rdata_q <= d_rdata_i;
            end
            if (done && !req_s2)             done <= 1'b0;
        end
    end

    assign d_req_o   = pending;
    assign d_we_o    = dwe_q;
    assign d_addr_o  = daddr_q;
    assign d_wdata_o = dwdata_q;
    assign d_wmask_o = dwmask_q;

endmodule : unit_port_cdc
