// SPDX-License-Identifier: CERN-OHL-S-2.0
// Physical memory protection check for the worker: 4 entries, 4-byte grain.
//
// Checks LEN bytes from PA for one access type at one privilege. The lowest
// entry that overlaps any of the bytes decides: it must contain all of them,
// and then its R/W/X bit applies (in M mode only if the entry is locked). With
// no overlapping entry, M mode is allowed and U mode is denied.
/* verilator lint_off UNUSEDSIGNAL */   // pmpcfg bits 6:5 are reserved
module worker_pmp (
    input  logic [31:0]     cfg_i,      // pmpcfg0 bytes 0..3 (entries 0..3)
    input  logic [4*54-1:0] addr_i,     // pmpaddr0..3
    input  logic [63:0]     pa_i,
    input  logic [7:0]      len_i,      // bytes, 1..128
    input  logic            m_i,        // effective privilege is M
    input  logic [1:0]      acc_i,      // 0 fetch (X), 1 load (R), 2 store (W)
    output logic            ok_o
);
    always_comb begin
        logic        decided;
        logic [63:0] lo, hi, a, prev, m, pend;
        logic [7:0]  c;
        logic        perm;
        decided = 1'b0;
        ok_o    = m_i;
        pend    = pa_i + {56'd0, len_i};
        for (int i = 0; i < 4; i++) begin
            c    = cfg_i[i*8 +: 8];
            a    = {10'd0, addr_i[i*54 +: 54]};
            prev = (i == 0) ? 64'd0 : {10'd0, addr_i[(i-1)*54 +: 54]};
            m    = a ^ (a + 64'd1);
            case (c[4:3])
                2'd1:    begin lo = prev << 2;            hi = a << 2;                        end  // TOR
                2'd2:    begin lo = a << 2;               hi = (a << 2) + 64'd4;              end  // NA4
                2'd3:    begin lo = (a & ~m) << 2;        hi = ((a & ~m) + m + 64'd1) << 2;  end  // NAPOT
                default: begin lo = 64'd1;                hi = 64'd0;                         end  // OFF
            endcase
            perm = acc_i == 2'd0 ? c[2] : acc_i == 2'd1 ? c[0] : c[1];
            if (!decided && c[4:3] != 2'd0 && pa_i < hi && pend > lo) begin
                decided = 1'b1;
                if (!(pa_i >= lo && pend <= hi)) ok_o = 1'b0;
                else if (m_i && !c[7])           ok_o = 1'b1;
                else                             ok_o = perm;
            end
        end
    end
endmodule
/* verilator lint_on UNUSEDSIGNAL */
