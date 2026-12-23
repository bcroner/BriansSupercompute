// Fetch stage: parses up to DECODE_WIDTH instructions per cycle out of the
// instruction words at pc. Instructions are 16 or 32 bits (C extension) and
// 2-byte aligned; compressed ones are expanded here, so the rest of the core
// sees 32-bit instructions plus their length. The bundle ends at the first
// control transfer, which is predicted (TAGE for conditional branches, exact
// targets for jumps, a return-address stack for returns), and is held in the
// fetch buffer until the rename stage accepts it.
//
// Bundles never cross a 4 KB page, except that the first instruction may be
// a 32-bit one whose upper half is in the next page: that half comes from the
// second instruction port (imem2), translated separately. When translation or
// PMP does not allow pc (or that upper half), fetch sends a single C_IWALK
// marker carrying the address that failed and waits for the ROB to redirect.
//
// The instruction memory may be a cache: imem_ready_i says the words at
// imem_addr_o are present and imem_words_i how many (1..DECODE_WIDTH+1, e.g.
// up to the end of a cache line); instructions beyond them wait for the next
// bundle. The upper half of a first instruction that lies past them comes
// from imem2 (imem2_req_o asks for it, imem2_ready_i says it is present).
// When a word that is needed is not present, fetch waits.
/* verilator lint_off UNUSEDSIGNAL */
module fetch_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic                    flush_i,
    input  logic [XLEN-1:0]         redirect_pc_i,
    input  logic                    accept_i,        // rename consumed the fetch buffer

    // Translation (done outside): pc and pc + 2
    output logic [XLEN-1:0]         fetch_va_o,
    output logic [XLEN-1:0]         fetch_va2_o,
    input  logic [XLEN-1:0]         fetch_pa_i,
    input  logic [XLEN-1:0]         fetch_pa2_i,
    input  logic                    fetch_ok_i,      // translation and PMP allow the parcel at pc
    input  logic                    fetch_ok2_i,     // ... and the parcel at pc + 2
    input  logic                    fetch_one_i,     // PMP allows only the first instruction

    // Instruction memory: DECODE_WIDTH + 1 words from imem_addr_o (word aligned),
    // and one word at imem2_addr_o for a 32-bit instruction that crosses a page
    output logic [XLEN-1:0]         imem_addr_o,
    input  logic [31:0]             imem_rdata_i    [DECODE_WIDTH+1],
    input  logic                    imem_ready_i,
    input  logic [$clog2(DECODE_WIDTH+2)-1:0] imem_words_i,
    output logic [XLEN-1:0]         imem2_addr_o,
    input  logic [31:0]             imem2_rdata_i,
    output logic                    imem2_req_o,
    input  logic                    imem2_ready_i,
    output logic                    first_is32_o,    // the instruction at pc is 32 bits

    // Branch predictor
    output logic [XLEN-1:0]         bp_pc_o,
    input  logic                    bp_taken_i,
    output logic                    bp_spec_valid_o,
    output logic                    bp_spec_taken_o,

    // Fetch buffer
    output logic [DECODE_WIDTH-1:0] fb_valid_o,
    output logic [XLEN-1:0]         fb_pc_o         [DECODE_WIDTH],
    output logic [31:0]             fb_inst_o       [DECODE_WIDTH],
    output logic [DECODE_WIDTH-1:0] fb_isc_o,
    output logic [15:0]             fb_craw_o       [DECODE_WIDTH],
    output logic [DECODE_WIDTH-1:0] fb_pred_taken_o,
    output logic [XLEN-1:0]         fb_pred_npc_o   [DECODE_WIDTH],
    output logic                    fb_iwalk_o,      // slot 0 is a C_IWALK marker
    output logic [XLEN-1:0]         fb_iwalk_va_o    // the address it must walk
);

    localparam int unsigned RAS_DEPTH = 8;
    localparam int unsigned NH        = 2 * (DECODE_WIDTH + 1);   // halfwords available

    logic [XLEN-1:0] pc;
    logic [XLEN-1:0] ras [RAS_DEPTH];
    logic [2:0]      ras_sp;
    logic            iw_stall;     // a marker was sent; wait for the redirect

    function automatic logic is_link(input logic [4:0] r);
        return r == 5'd1 || r == 5'd5;
    endfunction

    // ---------------- parse: slots, their pc, length and expanded instruction ----------------
    logic [DECODE_WIDTH-1:0] s_ok;          // slot holds an instruction of this bundle
    logic [XLEN-1:0]         s_pc   [DECODE_WIDTH];
    logic [31:0]             s_inst [DECODE_WIDTH];
    logic [DECODE_WIDTH-1:0] s_isc;
    logic [15:0]             s_raw  [DECODE_WIDTH];
    logic [XLEN-1:0]         s_end;         // pc after the last parsed slot
    logic [15:0]             hw [NH];

    assign fetch_va_o   = pc;
    assign fetch_va2_o  = pc + 64'd2;
    assign imem_addr_o  = {fetch_pa_i[63:2], 2'b00};
    assign imem2_addr_o = {fetch_pa2_i[63:2], 2'b00};

    always_comb begin
        int unsigned p;      // halfword index of the next slot
        logic        stop;
        for (int k = 0; k < DECODE_WIDTH + 1; k++) begin
            hw[2*k]     = imem_rdata_i[k][15:0];
            hw[2*k + 1] = imem_rdata_i[k][31:16];
        end
        p    = {31'd0, fetch_pa_i[1]};
        stop = 1'b0;
        s_end = pc;
        first_is32_o = hw[p][1:0] == 2'b11;
        // the first instruction's upper half comes from imem2 when it crosses
        // a page or lies past the words the instruction memory supplied
        imem2_req_o  = first_is32_o && (pc[11:1] == 11'h7FF || p + 1 >= 2 * int'(imem_words_i));
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic [15:0]     lo, up;
            logic [XLEN-1:0] ipc;
            logic            is32;
            logic [31:0]     off;
            off  = p - 32'(fetch_pa_i[1]);
            ipc  = pc + {31'd0, off, 1'b0};
            lo   = hw[p];
            is32 = lo[1:0] == 2'b11;
            up   = (i == 0 && imem2_req_o) ? imem2_rdata_i[15:0] : hw[p + 1];
            s_ok[i]   = 1'b0;
            s_pc[i]   = ipc;
            s_isc[i]  = !is32;
            s_raw[i]  = lo;
            s_inst[i] = is32 ? {up, lo} : c_expand(lo);
            if (!stop && i != 0 &&
                (ipc[63:12] != pc[63:12] ||                         // next page
                 (is32 && ipc[11:1] == 11'h7FF) ||                  // would cross into it
                 p + (is32 ? 1 : 0) >= 2 * int'(imem_words_i) ||    // past the supplied words
                 fetch_one_i)) stop = 1'b1;
            if (!stop) begin
                s_ok[i] = 1'b1;
                p       = p + (is32 ? 2 : 1);
                s_end   = ipc + (is32 ? 64'd4 : 64'd2);
            end
        end
    end

    // PC of the first control transfer (predictor lookup)
    always_comb begin
        logic found;
        found   = 1'b0;
        bp_pc_o = pc;
        for (int i = 0; i < DECODE_WIDTH; i++)
            if (!found && s_ok[i] && s_inst[i][6:0] inside {7'b1100011, 7'b1101111, 7'b1100111}) begin
                found   = 1'b1;
                bp_pc_o = s_pc[i];
            end
    end

    // ---------------- bundle formation ----------------
    logic [DECODE_WIDTH-1:0] b_valid;
    logic [DECODE_WIDTH-1:0] b_taken;
    logic [XLEN-1:0]         b_npc [DECODE_WIDTH];
    logic [XLEN-1:0]         next_pc;
    logic                    ctl_found;
    logic                    ctl_is_branch;
    logic                    ras_push, ras_pop;
    logic [XLEN-1:0]         ras_push_val;
    logic                    first_ok;

    assign first_ok = fetch_ok_i && (!first_is32_o || fetch_ok2_i);

    // a needed instruction word is not present yet (cache miss): fetch nothing
    logic imem_wait;
    assign imem_wait = fetch_ok_i && (!imem_ready_i || (imem2_req_o && fetch_ok2_i && !imem2_ready_i));

    always_comb begin
        b_valid       = '0;
        b_taken       = '0;
        next_pc       = s_end;
        ctl_found     = 1'b0;
        ctl_is_branch = 1'b0;
        ras_push      = 1'b0;
        ras_pop       = 1'b0;
        ras_push_val  = '0;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic [31:0]     ins;
            logic [XLEN-1:0] ipc, seq;
            ins      = s_inst[i];
            ipc      = s_pc[i];
            seq      = ipc + (s_isc[i] ? 64'd2 : 64'd4);
            b_npc[i] = seq;
            if (!ctl_found && s_ok[i]) begin
                b_valid[i] = 1'b1;
                case (ins[6:0])
                    7'b1100011: begin  // conditional branch
                        ctl_found     = 1'b1;
                        ctl_is_branch = 1'b1;
                        b_taken[i]    = bp_taken_i;
                        if (bp_taken_i)
                            b_npc[i] = ipc + {{52{ins[31]}}, ins[7], ins[30:25], ins[11:8], 1'b0};
                    end
                    7'b1101111: begin  // JAL
                        ctl_found  = 1'b1;
                        b_taken[i] = 1'b1;
                        b_npc[i]   = ipc + {{44{ins[31]}}, ins[19:12], ins[20], ins[30:21], 1'b0};
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = seq;
                        end
                    end
                    7'b1100111: begin  // JALR
                        ctl_found = 1'b1;
                        if (is_link(ins[19:15]) && !(is_link(ins[11:7]) && ins[11:7] == ins[19:15])) begin
                            ras_pop    = 1'b1;
                            b_taken[i] = 1'b1;
                            b_npc[i]   = ras[ras_sp];
                        end
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = seq;
                        end
                    end
                    default: ;
                endcase
                if (ctl_found) next_pc = b_npc[i];
            end
        end
        if (iw_stall || imem_wait) begin
            b_valid       = '0;
            next_pc       = pc;
            ctl_is_branch = 1'b0;
            ras_push      = 1'b0;
            ras_pop       = 1'b0;
        end else if (!first_ok) begin
            b_valid       = '0;
            b_valid[0]    = 1'b1;     // the C_IWALK marker
            b_taken       = '0;
            next_pc       = pc;
            ctl_is_branch = 1'b0;
            ras_push      = 1'b0;
            ras_pop       = 1'b0;
        end
    end

    logic load;
    assign load            = !(|fb_valid_o) || accept_i;
    assign bp_spec_valid_o = load && !flush_i && ctl_is_branch;
    assign bp_spec_taken_o = bp_taken_i;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc              <= RESET_PC;
            ras_sp          <= '0;
            fb_valid_o      <= '0;
            fb_pred_taken_o <= '0;
            fb_isc_o        <= '0;
            fb_iwalk_o      <= 1'b0;
            fb_iwalk_va_o   <= '0;
            iw_stall        <= 1'b0;
            for (int i = 0; i < RAS_DEPTH; i++) ras[i] <= '0;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= '0;
                fb_inst_o[i]     <= '0;
                fb_craw_o[i]     <= '0;
                fb_pred_npc_o[i] <= '0;
            end
        end else if (flush_i) begin
            pc         <= redirect_pc_i;
            fb_valid_o <= '0;
            fb_iwalk_o <= 1'b0;
            iw_stall   <= 1'b0;
        end else if (load) begin
            logic [2:0] sp;
            logic       mk;
            mk               = !iw_stall && !imem_wait && !first_ok;
            pc              <= next_pc;
            fb_valid_o      <= b_valid;
            fb_pred_taken_o <= b_taken;
            fb_isc_o        <= mk ? '0 : s_isc;
            fb_iwalk_o      <= mk;
            fb_iwalk_va_o   <= fetch_ok_i ? pc + 64'd2 : pc;
            if (mk) iw_stall <= 1'b1;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= s_pc[i];
                fb_inst_o[i]     <= mk ? 32'd0 : s_inst[i];
                fb_craw_o[i]     <= s_raw[i];
                fb_pred_npc_o[i] <= b_npc[i];
            end
            sp = ras_sp;
            if (ras_pop) sp = sp - 3'd1;
            if (ras_push) begin
                sp      = sp + 3'd1;
                ras[sp] <= ras_push_val;
            end
            ras_sp <= sp;
        end
    end

endmodule : fetch_10wide
/* verilator lint_on UNUSEDSIGNAL */
