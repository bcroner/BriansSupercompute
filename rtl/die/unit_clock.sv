// One unit's clock (spec 5.5): "a per-unit all-digital PLL, fed by the die
// reference, sets the unit's core clock independently; the host can change it,
// gate it, or power the unit down".
//
// Here the per-unit PLL is a divider off the die reference, so a unit runs at
// reference / (DIV + 1) when DIV > 0, and the die's own clock when DIV is 0.
// The divisor is taken from the unit's CLKDIV register, which the die only
// accepts while the unit is held in reset, so the source changes only at reset
// release; the select is latched on the low phase of the reference, as a clock
// mux cell would do. GATE stops the unit's clock wherever it stands (clock
// gating for an idle unit, README 7.3); the unit keeps its state and starts
// again cleanly when GATE goes away.
//
// In silicon this module is the per-unit PLL, its clock mux and its gate cell;
// the crossing to the die's own clock is in unit_port_cdc.sv.
module unit_clock (
    input  logic       clk,            // die reference
    input  logic       rst_n,
    input  logic       run_i,          // the unit is out of reset
    input  logic [7:0] div_i,          // reference / (div + 1)
    input  logic       gate_i,         // stop this unit's clock
    output logic       uclk_o
);
    // divider: toggles the unit clock every div_i + 1 reference cycles, held at
    // 0 while the unit is in reset so the first edge after release is clean
    logic [7:0] cnt;
    logic       div_clk;
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cnt     <= '0;
            div_clk <= 1'b0;
        end else if (!run_i) begin
            cnt     <= '0;
            div_clk <= 1'b0;
        end else if (!gate_i) begin
            if (cnt >= div_i) begin
                cnt     <= '0;
                div_clk <= ~div_clk;
            end else begin
                cnt <= cnt + 8'd1;
            end
        end
    end

    // select and gate, latched on the low phase (the clock mux and gate cells)
    logic sel_lat, gate_lat;
    always_ff @(negedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sel_lat  <= 1'b0;
            gate_lat <= 1'b1;
        end else begin
            sel_lat  <= run_i && (div_i != 8'd0);
            gate_lat <= !gate_i;
        end
    end

    assign uclk_o = sel_lat ? div_clk : (clk && gate_lat);
endmodule : unit_clock
