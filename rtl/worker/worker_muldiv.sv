// SPDX-License-Identifier: CERN-OHL-S-2.0
// Iterative multiply/divide for the worker (M extension).
//
// Multiply: 4 bits of the multiplier per cycle (16 cycles) on magnitudes, sign
// applied at the end. Divide: restoring, 1 bit per cycle (64 cycles) on
// magnitudes; division by zero gives quotient all ones and remainder = dividend
// (signed overflow falls out of the magnitude algorithm). 32-bit (W) forms run
// on sign- or zero-extended operands and sign-extend the low 32 result bits.
//
// start_i is accepted when idle; done_o pulses for one cycle with result_o.
// kill_i abandons an operation in flight.
module worker_muldiv (
    input  logic        clk,
    input  logic        rst_n,
    input  logic        start_i,
    input  logic        kill_i,
    input  logic [2:0]  f3_i,       // funct3 of MUL/MULH/MULHSU/MULHU/DIV/DIVU/REM/REMU
    input  logic        w_i,        // 32-bit form
    input  logic [63:0] a_i,
    input  logic [63:0] b_i,
    output logic        busy_o,
    output logic        done_o,
    output logic [63:0] result_o
);
    typedef enum logic [1:0] { IDLE, MUL, DIV, DONE } state_e;
    state_e        st;
    logic [127:0]  acc;             // product, or {remainder, quotient}
    logic [63:0]   mcand, divisor, mplier;
    logic [6:0]    cnt;
    logic          neg, hi, rem, w, by_zero;
    logic [63:0]   a_orig;

    // operand preparation
    logic [63:0] a_x, b_x, a_mag, b_mag;
    logic        a_neg, b_neg, is_div, sgn_a, sgn_b;
    always_comb begin
        is_div = f3_i[2];
        // signedness of each operand
        sgn_a = is_div ? !f3_i[0] : (f3_i[1:0] != 2'd3);          // MUL, MULH, MULHSU, DIV, REM: a signed
        sgn_b = is_div ? !f3_i[0] : (f3_i[1:0] == 2'd0 || f3_i[1:0] == 2'd1);
        a_x = w_i ? (sgn_a ? {{32{a_i[31]}}, a_i[31:0]} : {32'd0, a_i[31:0]}) : a_i;
        b_x = w_i ? (sgn_b ? {{32{b_i[31]}}, b_i[31:0]} : {32'd0, b_i[31:0]}) : b_i;
        a_neg = sgn_a && a_x[63];
        b_neg = sgn_b && b_x[63];
        a_mag = a_neg ? -a_x : a_x;
        b_mag = b_neg ? -b_x : b_x;
    end

    logic [127:0] fin;
    logic [63:0]  res64;
    always_comb begin
        fin = neg ? -acc : acc;
        if (st == DONE && by_zero)
            res64 = rem ? a_orig : 64'hFFFF_FFFF_FFFF_FFFF;
        else if (st == DONE && rem)
            res64 = (neg ? -acc[127:64] : acc[127:64]);
        else if (hi)
            res64 = fin[127:64];
        else
            res64 = fin[63:0];
        result_o = w ? {{32{res64[31]}}, res64[31:0]} : res64;
    end
    assign busy_o = st != IDLE;
    assign done_o = st == DONE;

    logic [64:0] trial;
    assign trial = {acc[127:64], acc[63]} - {1'b0, divisor};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            st <= IDLE; acc <= '0; mcand <= '0; divisor <= '0; mplier <= '0; cnt <= '0;
            neg <= 1'b0; hi <= 1'b0; rem <= 1'b0; w <= 1'b0; by_zero <= 1'b0; a_orig <= '0;
        end else if (kill_i) begin
            st <= IDLE;
        end else begin
            case (st)
                IDLE: if (start_i) begin
                    w <= w_i;
                    a_orig <= a_x;
                    if (!is_div) begin
                        st <= MUL; acc <= '0; mcand <= a_mag; mplier <= b_mag; cnt <= 7'd16;
                        neg <= a_neg ^ b_neg; hi <= f3_i[1:0] != 2'd0; rem <= 1'b0; by_zero <= 1'b0;
                    end else begin
                        st <= DIV; acc <= {64'd0, a_mag}; divisor <= b_mag; cnt <= 7'd64;
                        rem <= f3_i[1]; hi <= 1'b0; by_zero <= b_x == 64'd0;
                        // quotient sign: a^b; remainder sign: a
                        neg <= f3_i[1] ? a_neg : (a_neg ^ b_neg);
                    end
                end
                MUL: begin
                    // acc += mcand * mplier[3:0] << (4 * (16 - cnt))
                    acc <= acc + (({64'd0, mcand} * {124'd0, mplier[3:0]}) << (9'd64 - {cnt, 2'b00}));
                    mplier <= mplier >> 4;
                    cnt <= cnt - 7'd1;
                    if (cnt == 7'd1) st <= DONE;
                end
                DIV: begin
                    // shift {rem, quo} left; subtract divisor if it fits
                    if (!trial[64]) acc <= {trial[63:0], acc[62:0], 1'b1};
                    else            acc <= {acc[126:0], 1'b0};
                    cnt <= cnt - 7'd1;
                    if (cnt == 7'd1) st <= DONE;
                end
                DONE: st <= IDLE;
                default: st <= IDLE;
            endcase
        end
    end
endmodule
