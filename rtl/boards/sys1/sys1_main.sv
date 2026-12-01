//  Copyright (C) 2026 Rodimus
//  Based on MAME sega/system1.cpp (Jarek Parchanski, Nicola Salmoria, Mirko Buffoni, BSD-3-Clause)

module sys1_main
(
    input             clk,
    input             reset,
    input             pause,

    input             cfg_pio,
    input             cfg_sys2,
    input             cfg_d01swap,
    input             cfg_io_bg,
    input             cfg_io_mj,
    input             cfg_gun,
    input       [7:0] gun_gx,
    input       [7:0] gun_gy,
    input             gun_trig,
    input             cfg_nobo,
    input             cfg_nob,
    input             cfg_nobb,
    input       [7:0] nob_p0_o,
    input             nob_p0_wr,
    input       [7:0] nob_p2_o,
    output reg  [7:0] nob_p0_i = 8'hFF,
    output reg        nob_int0n = 1'b1,
    input      [55:0] mj_rows,
    input       [1:0] cfg_bank,
    input       [1:0] cfg_opc,
    input       [4:0] cfg_crypt,      // Sega 315-xxxx / 317-xxxx chip, 0 = none (sega_decrypt.sv)
    input             cfg_mc8123,

    input             cfg_mcu,
    input       [7:0] mcu_ctrl,
    input             mcu_bus,
    input             x_acc,
    input             x_wr,
    input      [15:0] x_addr,
    input       [7:0] x_dout,
    output      [7:0] x_din,
    output            intack,

    output chip_pool_pkg::z80_i_t z80_0_i,
    input  chip_pool_pkg::z80_o_t z80_0_o,
    output chip_pool_pkg::mc8123_i_t       mc8123_0_i,
    input  chip_pool_pkg::mc8123_o_t       mc8123_0_o,
    output chip_pool_pkg::sega_decrypt_i_t sega_decrypt_0_i,
    input  chip_pool_pkg::sega_decrypt_o_t sega_decrypt_0_o,
    output chip_pool_pkg::z80pio_i_t       z80pio_0_i,
    input  chip_pool_pkg::z80pio_o_t       z80pio_0_o,
    output chip_pool_pkg::i8255_i_t        i8255_0_i,
    input  chip_pool_pkg::i8255_o_t        i8255_0_o,
    output ram_pool_pkg::pram_i_t    [4:0] pr_i,
    input  ram_pool_pkg::pram_o_t    [4:0] pr_o,

    output     [15:0] romf_a,         // {half, A14-A0}: region 0x00000-0x07FFF (+0x20000)
    input       [7:0] romf_d,
    output     [16:0] romb_a,         // {half, region offset 0x10000-0x1FFFF or 0x8000-0xFFFF}
    input       [7:0] romb_d,

    input       [7:0] in_p1,
    input       [7:0] in_p2,
    input       [7:0] in_sys,
    input       [7:0] in_swa,
    input       [7:0] in_swb,

    input      [13:0] vram_va,
    output      [7:0] vram_vd,
    input       [8:0] sram_va,
    output      [7:0] sram_vd,
    input      [10:0] pal_va,
    output      [7:0] pal_vd,
    input             spr_col_set,
    input       [9:0] spr_col_idx,
    input             mix_col_set,
    input       [5:0] mix_col_idx,
    input             irq_vbl,
    input             fixst,
    output reg  [7:0] video_mode = 8'h00,

    output      [7:0] snd_latch,
    output            snd_nmi,
    output            snd_mute,
    input             snd_astb_n,

    input             hs_act,         // hiscore.v owns the bus (CPUs paused): its address / data / write drive the decode
    input      [15:0] hs_address,
    input       [7:0] hs_data_in,
    output      [7:0] hs_data_out,
    input             hs_write
);

    wire  [1:0] x_mode = mcu_ctrl[4:3];
    wire        mb     = cfg_mcu && mcu_bus && !hs_act;
    wire [15:0] a      = hs_act ? hs_address : mb ? x_addr : z80_0_o.a;
    wire  [7:0] dout   = hs_act ? hs_data_in : mb ? x_dout : z80_0_o.dout;
    wire        mreq   = hs_act ? 1'b1 : mb ? (x_acc && x_mode == 2'd0) : ~z80_0_o.mreq_n;
    wire        iorq   = hs_act ? 1'b0 : mb ? (x_acc && x_mode == 2'd2) : ~z80_0_o.iorq_n;
    wire        rd     = hs_act ? !hs_write : mb ? (x_acc && !x_wr) : ~z80_0_o.rd_n;
    wire        wr     = hs_act ? hs_write : mb ? (x_acc && x_wr) : ~z80_0_o.wr_n;
    wire        m1     = hs_act ? 1'b0 : mb ? 1'b0 : ~z80_0_o.m1_n;
    wire        rfsh   = hs_act ? 1'b0 : mb ? 1'b0 : ~z80_0_o.rfsh_n;
    assign      intack = ~z80_0_o.iorq_n && ~z80_0_o.m1_n;

    // VRAM waits in whole CPU cycles on a FIXST grid: an exact halt-until-FIXST loses Pitfall II's title logo
    reg  [4:0] cdiv = 5'd0;
    reg        vram_ok = 1'b0, vram_wt = 1'b0;
    reg  [5:0] fx = 6'd32;
    reg  [5:0] vwait = 6'd0;
    wire [4:0] lim      = m1 ? 5'd23 : 5'd19;
    wire       cyc_end  = (cdiv >= lim);
    wire       vram_acc = mreq && !rfsh && (a[15:12] == 4'hE) && (rd || wr);
    wire [5:0] until10  = 6'd32 - {1'b0, fx[5:1]};
    wire [5:0] until5   = until10 + 6'd5;
    wire [1:0] wcyc     = (until5 >= 6'd30) ? 2'd3 : (until5 >= 6'd20) ? 2'd2 : (until5 >= 6'd10) ? 2'd1 : 2'd0;
    wire       stall    = vram_acc && !vram_ok;
    wire       ce       = cyc_end && !stall && !pause;

    always @(posedge clk) begin
        if (reset) fx <= 6'd32;
        else if (!pause) fx <= fx + 6'd1;
        if (ce) cdiv <= 5'd0;
        else if (!cyc_end && !stall && !pause) cdiv <= cdiv + 5'd1;
        if (!vram_acc) begin vram_ok <= 1'b0; vram_wt <= 1'b0; end
        else if (!vram_ok) begin
            if (!vram_wt) begin
                if (wcyc == 2'd0) vram_ok <= 1'b1;
                else begin vwait <= {wcyc, 4'd0} + {1'b0, wcyc, 2'd0} - 6'd2; vram_wt <= 1'b1; end
            end
            else if (vwait == 6'd0) vram_ok <= 1'b1;
            else vwait <= vwait - 6'd1;
        end
    end
    wire unused_fixst = fixst;

    wire mem_rd = mreq && rd && !rfsh;
    wire mem_wr = mreq && wr;
    wire io_rd  = iorq && rd && !m1;
    wire io_wr  = iorq && wr && !m1;

    reg  mem_wr_d = 1'b0, io_wr_d = 1'b0;
    always @(posedge clk) begin mem_wr_d <= mem_wr; io_wr_d <= io_wr; end
    wire mem_wp = mem_wr && !mem_wr_d;
    wire io_wp  = io_wr && !io_wr_d;

    wire s_ram  = a[15:12] == (cfg_nobo ? 4'hF : 4'hC);
    wire s_spr  = a[15:11] == 5'b11010;
    wire s_pal  = a[15:11] == 5'b11011;
    wire s_vram = a[15:12] == 4'hE;
    wire s_mixc = a[15:10] == (cfg_nobo ? 6'b110000 : 6'b111100);
    wire s_mixr = a[15:10] == (cfg_nobo ? 6'b110001 : 6'b111101);
    wire s_sprc = a[15:10] == (cfg_nobo ? 6'b110010 : 6'b111110);
    wire s_sprr = a[15:10] == (cfg_nobo ? 6'b110011 : 6'b111111);

    reg  [1:0] bank = 2'd0;
    wire       opf    = m1 && mreq;
    wire       ohalf  = opf && (cfg_opc == 2'd2);
    wire       oboot  = opf && (cfg_opc == 2'd1) && !a[15];
    assign romf_a = {ohalf, a[14:0]};
    assign romb_a = (mb && x_mode == 2'd1) ? {1'b0, x_addr} : oboot ? {1'b0, a[15:0]} : {ohalf, bank, a[13:0]};
    wire [7:0] rom_rd  = (!a[15] && !oboot) ? romf_d : romb_d;
    wire [7:0] rom_raw = (cfg_d01swap && a[15:14] != 2'b11) ? {rom_rd[7:2], rom_rd[0], rom_rd[1]} : rom_rd;

    wire [7:0] rom_pre = mc8123_0_o.dout;
    assign mc8123_0_i.en    = cfg_mc8123 && a[15:14] != 2'b11;
    assign mc8123_0_i.m1    = opf;
    assign mc8123_0_i.a     = a;
    assign mc8123_0_i.din   = rom_raw;
    assign mc8123_0_i.key_d = 8'h00;
    assign mc8123_0_i.vin   = 1'b1;

    wire [7:0] rom_d = sega_decrypt_0_o.dout;
    assign sega_decrypt_0_i.chip = cfg_crypt;
    assign sega_decrypt_0_i.op   = opf;
    assign sega_decrypt_0_i.a    = a;
    assign sega_decrypt_0_i.din  = rom_pre;

    wire [7:0] ram_q, spr_q, pal_q, vram_q, scol_q;

    assign pr_i[0].a_addr = {4'd0, a[11:0]};       assign pr_i[0].a_d = dout;  assign pr_i[0].a_we = mem_wr && s_ram;
    assign pr_i[0].b_addr = 16'd0;                 assign pr_i[0].b_d = 8'h00; assign pr_i[0].b_we = 1'b0;
    assign ram_q = pr_o[0].a_q;
    // hiscore read data: the RAM q of the region its address selected one clock earlier (hiscore.v reads 1 clock late)
    reg  [3:0] hs_sel = 4'd0;
    always @(posedge clk) hs_sel <= {s_vram, s_pal, s_spr, s_ram};
    assign hs_data_out = hs_sel[0] ? ram_q : hs_sel[1] ? spr_q : hs_sel[2] ? pal_q : hs_sel[3] ? vram_q : 8'hFF;

    assign pr_i[1].a_addr = {5'd0, a[10:0]};       assign pr_i[1].a_d = dout;  assign pr_i[1].a_we = mem_wr && s_spr;
    assign pr_i[1].b_addr = {7'd0, sram_va};       assign pr_i[1].b_d = 8'h00; assign pr_i[1].b_we = 1'b0;
    assign spr_q = pr_o[1].a_q;                    assign sram_vd = pr_o[1].b_q;

    assign pr_i[2].a_addr = {5'd0, a[10:0]};       assign pr_i[2].a_d = dout;  assign pr_i[2].a_we = mem_wr && s_pal;
    assign pr_i[2].b_addr = {5'd0, pal_va};        assign pr_i[2].b_d = 8'h00; assign pr_i[2].b_we = 1'b0;
    assign pal_q = pr_o[2].a_q;                    assign pal_vd = pr_o[2].b_q;

    wire [7:0] ppi_pc;
    wire [1:0] vbank = cfg_sys2 ? ppi_pc[2:1] : 2'd0;
    assign pr_i[3].a_addr = {2'd0, vbank, a[11:0]}; assign pr_i[3].a_d = dout;  assign pr_i[3].a_we = mem_wr && s_vram;
    assign pr_i[3].b_addr = {2'd0, vram_va};        assign pr_i[3].b_d = 8'h00; assign pr_i[3].b_we = 1'b0;
    assign vram_q = pr_o[3].a_q;                    assign vram_vd = pr_o[3].b_q;

    assign pr_i[4].a_addr = {6'd0, a[9:0]};         assign pr_i[4].a_d = 8'h00; assign pr_i[4].a_we = mem_wp && s_sprc;
    assign pr_i[4].b_addr = {6'd0, spr_col_idx};    assign pr_i[4].b_d = 8'h01; assign pr_i[4].b_we = spr_col_set;
    assign scol_q = pr_o[4].a_q;

    reg [63:0] mix_col = 64'd0;
    reg        mix_sum = 1'b0, spr_sum = 1'b0;
    always @(posedge clk) begin
        if (reset) begin
            mix_col <= 64'd0; mix_sum <= 1'b0; spr_sum <= 1'b0;
        end
        else begin
            if (mix_col_set) begin mix_col[mix_col_idx] <= 1'b1; mix_sum <= 1'b1; end
            if (spr_col_set) spr_sum <= 1'b1;
            if (mem_wp && s_mixc) mix_col[a[5:0]] <= 1'b0;
            if (mem_wp && s_mixr) mix_sum <= 1'b0;
            if (mem_wp && s_sprr) spr_sum <= 1'b0;
        end
    end

    wire       s_pio = (a[4:2] == 3'b110);
    wire [7:0] pio_dout = z80pio_0_o.dout, pio_pa = z80pio_0_o.pa_out, pio_pb = z80pio_0_o.pb_out;
    wire       pio_pb_upd = z80pio_0_o.pb_upd, pio_ardy = z80pio_0_o.ardy;
    assign z80pio_0_i.reset  = reset;
    assign z80pio_0_i.cs     = cfg_pio && s_pio;
    assign z80pio_0_i.wr     = io_wp;
    assign z80pio_0_i.ba_sel = a[0];
    assign z80pio_0_i.cd_sel = a[1];
    assign z80pio_0_i.din    = dout;
    assign z80pio_0_i.pa_in  = 8'hFF;
    assign z80pio_0_i.pb_in  = 8'hFF;
    assign z80pio_0_i.astb_n = snd_astb_n;

    wire       s_ppi = (a[4:2] == 3'b101);
    wire [7:0] ppi_dout, ppi_pa, ppi_pb;
    reg  [7:0] ppi_pb_d = 8'h00;

    assign ppi_dout = i8255_0_o.dout; assign ppi_pa = i8255_0_o.pa_out; assign ppi_pb = i8255_0_o.pb_out;
    assign ppi_pc   = i8255_0_o.pc_out;
    assign i8255_0_i.reset   = reset;
    assign i8255_0_i.cs      = !cfg_pio && s_ppi;
    assign i8255_0_i.rd      = io_rd;
    assign i8255_0_i.wr      = io_wp;
    assign i8255_0_i.a       = a[1:0];
    assign i8255_0_i.din     = dout;
    assign i8255_0_i.pa_in   = 8'hFF;
    assign i8255_0_i.pb_in   = 8'hFF;
    assign i8255_0_i.pc_in   = {1'b1, snd_astb_n, 6'h3F};
    assign i8255_0_i.stb_a_n = 1'b1;
    assign i8255_0_i.ack_a_n = snd_astb_n;
    assign i8255_0_i.pc2_n   = 1'b1;

    assign snd_latch = cfg_pio ? pio_pa : ppi_pa;
    assign snd_nmi   = cfg_pio ? pio_ardy : ~ppi_pc[7];
    assign snd_mute  = !cfg_pio && (ppi_pc[0] ^ cfg_sys2);

    wire [7:0] vm_new = cfg_pio ? pio_pb : ppi_pb;
    wire       vm_upd = cfg_pio ? pio_pb_upd : (ppi_pb != ppi_pb_d);

    always @(posedge clk) begin
        ppi_pb_d <= ppi_pb;
        if (reset) begin
            video_mode <= 8'h00; bank <= 2'd0;
        end
        else if (vm_upd) begin
            video_mode <= vm_new;
            case (cfg_bank)
                2'd1:    bank <= {vm_new[6], vm_new[2]};
                2'd2:    bank <= vm_new[3:2];
                default: bank <= 2'd0;
            endcase
        end
    end

    reg  [7:0] nob_main = 8'h00, nob_p2_d = 8'hFF, nobb_step = 8'h00;
    reg  [7:0] op_pc = 8'hFF;
    reg        op_pc_hi0 = 1'b0;
    always @(posedge clk) begin
        nob_p2_d <= nob_p2_o;
        if (opf) begin op_pc <= a[7:0]; op_pc_hi0 <= (a[15:8] == 8'h00); end
        if (reset) begin
            nob_main <= 8'h00; nob_p0_i <= 8'hFF; nob_int0n <= 1'b1; nobb_step <= 8'h00;
        end
        else begin
            if (nob_p0_wr) nob_p0_i <= nob_p0_o;
            if (nob_p2_d[0] && !nob_p2_o[0]) nob_p0_i <= nob_main;
            if (nob_p2_d[1] && !nob_p2_o[1]) nob_main <= nob_p0_i;
            if (nob_p2_d[2] && !nob_p2_o[2]) nob_int0n <= 1'b1;
            if (cfg_nob && io_wp && a[4:0] == 5'h18) begin nob_main <= dout; nob_int0n <= 1'b0; end
            if (cfg_nobb && io_wp && a[4:0] == 5'h04) nobb_step <= dout;
        end
    end
    wire nob_jp0 = cfg_nob && !m1 && a == 16'h0001 && op_pc_hi0 && op_pc <= 8'h03;

    reg [7:0] gun_out = 8'h00;
    reg       gun_latch = 1'b0, gun_trig_d = 1'b0;
    always @(posedge clk) begin
        gun_trig_d <= gun_trig;
        if (reset) begin gun_out <= 8'h00; gun_latch <= 1'b0; end
        else begin
            if (gun_trig && !gun_trig_d && gun_out[0]) gun_latch <= 1'b1;
            if (cfg_gun && io_wp && a[4:1] == 4'b1000) begin gun_out <= dout; if (!dout[0]) gun_latch <= 1'b0; end
        end
    end

    reg [2:0] mj_row = 3'd0;
    reg       vm1_d = 1'b0;
    always @(posedge clk) begin
        vm1_d <= video_mode[1];
        if (reset) mj_row <= 3'd0;
        else if (video_mode[1] && !vm1_d) mj_row <= (mj_row == 3'd6) ? 3'd0 : mj_row + 3'd1;
    end

    reg [7:0] io_d;
    always_comb begin
        case (a[4:2])
            3'd0:    io_d = cfg_io_mj ? mj_rows[{mj_row, 3'b000} +: 8] :
                            (cfg_nobb && a[1:0] == 2'd2) ? 8'h00 : (cfg_nobb && a[1:0] == 2'd3) ? nobb_step : in_p1;
            3'd1:    io_d = cfg_io_mj ? ~(8'd1 << mj_row) : in_p2;
            3'd2:    io_d = in_sys;
            3'd3:    io_d = cfg_io_bg ? (a[0] ? in_swa : 8'hFF) : (a[0] ? in_swb : in_swa);
            3'd4:    io_d = !cfg_gun ? in_swb : a[1] ? {1'b1, ~gun_latch, 6'h3F} : gun_out;
            3'd5:    io_d = cfg_pio ? 8'hFF : ppi_dout;
            3'd6:    io_d = cfg_gun ? 8'h68 : cfg_pio ? pio_dout : (cfg_nob && a[1:0] == 2'd0) ? nob_main : 8'hFF;
            3'd7:    io_d = cfg_gun ? (a[0] ? gun_gy : gun_gx) : (a[1:0] != 2'd0) ? 8'hFF : cfg_nob ? mcu_ctrl : cfg_nobb ? 8'h80 : 8'hFF;
            default: io_d = 8'hFF;
        endcase
    end

    reg [7:0] mem_d;
    always_comb begin
        if (nob_jp0) mem_d = 8'h80;
        else if (a[15] == 1'b0 || a[15:14] == 2'b10) mem_d = rom_d;
        else if (s_ram)  mem_d = ram_q;
        else if (s_spr)  mem_d = spr_q;
        else if (s_pal)  mem_d = pal_q;
        else if (s_vram) mem_d = vram_q;
        else if (s_mixc) mem_d = {mix_sum, 6'h3F, mix_col[a[5:0]]};
        else if (s_sprc) mem_d = {spr_sum, 6'h3F, scol_q[0]};
        else             mem_d = 8'hFF;
    end

    reg irq = 1'b0;
    always @(posedge clk) begin
        if (reset) irq <= 1'b0;
        else if (irq_vbl) irq <= 1'b1;
        else if (iorq && m1) irq <= 1'b0;
    end

    assign z80_0_i.ce    = ce;
    assign z80_0_i.int_n = ~(irq | (cfg_mcu && !cfg_nob && !mcu_ctrl[0]));
    assign x_din         = (x_mode == 2'd1) ? romb_d : (x_mode == 2'd2) ? io_d : mem_d;
    assign z80_0_i.nmi_n = 1'b1;
    assign z80_0_i.di    = (iorq && m1) ? 8'hFF : io_rd ? io_d : mem_d;

    wire unused = &{1'b0, mem_rd};

endmodule
