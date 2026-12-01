//  Copyright (C) 2026 Rodimus
//  Based on MAME sega/system1.cpp (Jarek Parchanski, Nicola Salmoria, Mirko Buffoni, BSD-3-Clause)

module sys1_sound
(
    input             clk,
    input             reset,
    input             pause,
    input             ce_cpu,
    input             ce_sn1,
    input             ce_sn2,

    output chip_pool_pkg::z80_i_t z80_1_i,
    input  chip_pool_pkg::z80_o_t z80_1_o,
    output chip_pool_pkg::sn76489_i_t [1:0] sn76489_i,
    input  chip_pool_pkg::sn76489_o_t [1:0] sn76489_o,
    output ram_pool_pkg::pram_i_t        pr_i,
    input  ram_pool_pkg::pram_o_t        pr_o,

    output     [14:0] rom_a,
    input       [7:0] rom_d,

    input       [7:0] latch,
    input             nmi,            // 1 = NMI line asserted
    input             mute,
    output            astb_n,
    input             irq_line,

    output signed [15:0] audio
);

    wire [15:0] a    = z80_1_o.a;
    wire        mreq = ~z80_1_o.mreq_n;
    wire        iorq = ~z80_1_o.iorq_n;
    wire        rd   = ~z80_1_o.rd_n;
    wire        wr   = ~z80_1_o.wr_n;
    wire        m1   = ~z80_1_o.m1_n;
    wire        rfsh = ~z80_1_o.rfsh_n;

    wire s_rom   = !a[15];
    wire s_ram   = a[15:13] == 3'b100;
    wire s_sn1   = a[15:13] == 3'b101;
    wire s_sn2   = a[15:13] == 3'b110;
    wire s_latch = a[15:13] == 3'b111;

    assign rom_a  = a[14:0];
    assign astb_n = ~(mreq && rd && !rfsh && s_latch);

    wire [7:0] ram_q = pr_o.a_q;
    assign pr_i.a_addr = {5'd0, a[10:0]}; assign pr_i.a_d = z80_1_o.dout; assign pr_i.a_we = mreq && wr && s_ram;
    assign pr_i.b_addr = 16'd0;           assign pr_i.b_d = 8'h00;        assign pr_i.b_we = 1'b0;

    assign sn76489_i[0].rst  = reset;
    assign sn76489_i[0].ce   = ce_sn1;
    assign sn76489_i[0].wr_n = z80_1_o.wr_n;
    assign sn76489_i[0].cs_n = ~(mreq && wr && s_sn1);
    assign sn76489_i[0].din  = z80_1_o.dout;
    assign sn76489_i[1].rst  = reset;
    assign sn76489_i[1].ce   = ce_sn2;
    assign sn76489_i[1].wr_n = z80_1_o.wr_n;
    assign sn76489_i[1].cs_n = ~(mreq && wr && s_sn2);
    assign sn76489_i[1].din  = z80_1_o.dout;

    wire sn_ready = sn76489_o[0].ready & sn76489_o[1].ready;

    reg irq = 1'b0;
    always @(posedge clk) begin
        if (reset) irq <= 1'b0;
        else if (irq_line) irq <= 1'b1;
        else if (iorq && m1) irq <= 1'b0;
    end

    assign z80_1_i.ce    = ce_cpu && sn_ready && !pause;
    assign z80_1_i.int_n = ~irq;
    assign z80_1_i.nmi_n = ~nmi;
    assign z80_1_i.di    = (iorq && m1) ? 8'hFF : s_rom ? rom_d : s_ram ? ram_q : s_latch ? latch : 8'hFF;

    wire        [9:0] sn1 = sn76489_o[0].sound[9:0];
    wire        [9:0] sn2 = sn76489_o[1].sound[9:0];
    wire       [16:0] mix = {7'd0, sn1} * 17'd26 + {7'd0, sn2} * 17'd38;
    wire signed [17:0] cen = $signed({1'b0, mix}) - 18'sd32640;
    assign audio = mute ? 16'sd0 : cen[15:0];

endmodule
