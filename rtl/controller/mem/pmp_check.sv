// Physical memory protection check (16 entries, 4-byte granularity).
//
// Checks the LEN bytes starting at physical address PA for one access type at
// one privilege. The lowest-numbered entry that overlaps any of the bytes
// decides: it must contain all of them, and then its R/W/X bits apply (in M
// mode only if the entry is locked). With no overlapping entry, M mode is
// allowed and S/U mode is denied, since PMP entries are implemented.
//
// cfg_i holds pmpcfg0 (entries 0-7) and pmpcfg2 (entries 8-15); addr_i holds
// pmpaddr0..15 (54 bits each, entry 0 lowest).
/* verilator lint_off UNUSEDSIGNAL */
module pmp_check
    import riscv_mclass_pkg::*;
(
    input  logic [127:0]    cfg_i,
    input  logic [16*54-1:0] addr_i,
    input  logic [63:0]     pa_i,
    input  logic [12:0]     len_i,      // bytes, 1..4096
    input  logic [1:0]      priv_i,     // effective privilege
    input  logic [1:0]      acc_i,      // ACC_FETCH / ACC_LOAD / ACC_STORE
    output logic            ok_o
);

    always_comb begin
        logic        decided;
        logic [63:0] lo, hi, a, prev, m, pend;
        logic [7:0]  c;
        decided = 1'b0;
        ok_o    = (priv_i == 2'd3);
        pend    = pa_i + 64'(len_i);
        for (int i = 0; i < 16; i++) begin
            c    = cfg_i[i*8 +: 8];
            a    = {10'd0, addr_i[i*54 +: 54]};
            prev = (i == 0) ? 64'd0 : {10'd0, addr_i[(i-1)*54 +: 54]};
            m    = a ^ (a + 64'd1);              // NAPOT: trailing ones plus the first zero
            case (c[4:3])
                2'd1:    begin lo = prev << 2;       hi = a << 2;                end  // TOR
                2'd2:    begin lo = a << 2;          hi = (a << 2) + 64'd4;      end  // NA4
                2'd3:    begin lo = (a & ~m) << 2;   hi = ((a & ~m) + m + 64'd1) << 2; end  // NAPOT
                default: begin lo = 64'd1;           hi = 64'd0;                 end  // OFF
            endcase
            if (!decided && c[4:3] != 2'd0 && pa_i < hi && pend > lo) begin
                decided = 1'b1;
                if (pa_i < lo || pend > hi)                 ok_o = 1'b0;   // partial match
                else if (priv_i == 2'd3 && !c[7])           ok_o = 1'b1;   // M mode, unlocked
                else case (acc_i)
                    ACC_FETCH: ok_o = c[2];
                    ACC_LOAD:  ok_o = c[0];
                    default:   ok_o = c[1];
                endcase
            end
        end
    end

endmodule : pmp_check
/* verilator lint_on UNUSEDSIGNAL */
