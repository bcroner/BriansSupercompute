// 16550-compatible UART (register shift 0: byte registers at offsets 0-7).
//
// Enough of the 16550A for the Linux 8250 and OpenSBI drivers: RBR/THR, IER,
// IIR/FCR, LCR (with the divisor latch), MCR, LSR, MSR and SCR. Transmission
// is instant: a byte written to THR leaves on tx_valid_o in the same cycle,
// so THR is always empty. One byte of receive buffer, filled from rx_*_i.
// Interrupt (irq_o, level): received data with IER.ERBFI, or THR empty with
// IER.ETBEI; reading IIR while it reports THR-empty clears that until the
// next THR write or IER.ETBEI rising edge, as on the real part.
//
// Bus side: one access per cycle to the doubleword at `off_i` (aligned),
// with byte lanes in mask_i; reads return the whole doubleword and have
// side effects only for the lanes they cover.
/* verilator lint_off UNUSEDSIGNAL */
module uart16550 (
    input  logic        clk,
    input  logic        rst_n,

    input  logic        req_i,
    input  logic        we_i,
    input  logic [63:0] wdata_i,
    input  logic [7:0]  mask_i,
    output logic [63:0] rdata_o,

    output logic        irq_o,
    output logic        tx_valid_o,
    output logic [7:0]  tx_data_o,
    input  logic        rx_valid_i,
    input  logic [7:0]  rx_data_i,
    output logic        rx_ready_o
);

    logic [3:0] ier;
    logic [7:0] lcr, mcr, scr, dll, dlm;
    logic       fifo_en, thre_pend, rx_full;
    logic [7:0] rx_data, iir;

    wire dlab = lcr[7];

    always_comb begin
        if (ier[0] && rx_full)        iir = 8'h04;
        else if (ier[1] && thre_pend) iir = 8'h02;
        else                          iir = 8'h01;
        if (fifo_en) iir = iir | 8'hC0;
        rdata_o = { scr,                                          // 7 SCR
                    8'hB0,                                        // 6 MSR: DCD, DSR, CTS
                    {1'b0, 1'b1, 1'b1, 4'd0, rx_full},            // 5 LSR: TEMT, THRE, DR
                    mcr,                                          // 4 MCR
                    lcr,                                          // 3 LCR
                    iir,                                          // 2 IIR
                    dlab ? dlm : {4'd0, ier},                     // 1 IER / DLM
                    dlab ? dll : rx_data };                       // 0 RBR / DLL
        irq_o      = (ier[0] && rx_full) || (ier[1] && thre_pend);
        rx_ready_o = !rx_full;
        tx_valid_o = req_i && we_i && mask_i[0] && !dlab;
        tx_data_o  = wdata_i[7:0];
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ier       <= '0;
            lcr       <= '0;
            mcr       <= '0;
            scr       <= '0;
            dll       <= '0;
            dlm       <= '0;
            fifo_en   <= 1'b0;
            thre_pend <= 1'b0;
            rx_full   <= 1'b0;
            rx_data   <= '0;
        end else begin
            if (rx_valid_i && !rx_full) begin
                rx_full <= 1'b1;
                rx_data <= rx_data_i;
            end
            if (req_i && we_i) begin
                if (mask_i[0]) begin
                    if (dlab) dll <= wdata_i[7:0];
                    else      thre_pend <= 1'b1;                  // THR empties at once
                end
                if (mask_i[1]) begin
                    if (dlab) dlm <= wdata_i[15:8];
                    else begin
                        ier <= wdata_i[11:8];
                        if (wdata_i[9] && !ier[1]) thre_pend <= 1'b1;
                    end
                end
                if (mask_i[2]) begin                              // FCR
                    fifo_en <= wdata_i[16];
                    if (wdata_i[17]) rx_full <= 1'b0;             // clear receive FIFO
                end
                if (mask_i[3]) lcr <= wdata_i[31:24];
                if (mask_i[4]) mcr <= wdata_i[39:32];
                if (mask_i[7]) scr <= wdata_i[63:56];
            end else if (req_i) begin
                if (mask_i[0] && !dlab) rx_full <= 1'b0;          // RBR read
                if (mask_i[2] && iir[3:0] == 4'h2) thre_pend <= 1'b0;   // IIR read reporting THRE
            end
        end
    end

endmodule : uart16550
/* verilator lint_on UNUSEDSIGNAL */
