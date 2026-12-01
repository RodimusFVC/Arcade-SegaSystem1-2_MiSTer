//  Copyright (C) 2026 Rodimus
//  Based on MAME sega/system1.cpp (Jarek Parchanski, Nicola Salmoria, Mirko Buffoni, BSD-3-Clause)

module sys1_board
(
    input  logic        clk,
    input  logic        reset,
    input  logic        pause,

    input  logic  [7:0] cfg_board,
    input  logic  [7:0] cfg_crypt,
    input  logic  [7:0] cfg_opc,
    input  logic  [7:0] cfg_bank,
    input  logic  [7:0] cfg_tiles,
    input  logic  [7:0] cfg_sprbanks,
    input  logic  [7:0] cfg_io,
    input  logic [55:0] mj_rows,
    input  logic  [7:0] cfg_sndclk,
    input  logic  [7:0] cfg_scramble,   // byte 156: [0] myherok ROM line swaps
    input  logic  [7:0] gun_x,
    input  logic  [7:0] gun_y,
    input  logic        gun_trig,
    input  logic        xhair_en,

    input  logic  [7:0] in_p1,
    input  logic  [7:0] in_p2,
    input  logic  [7:0] in_sys,
    input  logic  [7:0] in_swa,
    input  logic  [7:0] in_swb,

    input  logic        crt_flip,
    input  logic  [3:0] h_adj,
    input  logic  [3:0] v_adj,

    output logic        ce_pix,
    output logic  [7:0] video_r,
    output logic  [7:0] video_g,
    output logic  [7:0] video_b,
    output logic        video_hs,
    output logic        video_vs,
    output logic        video_hblank,
    output logic        video_vblank,

    output logic signed [15:0] audio,

    output logic        sdr_req,
    output logic [16:0] sdr_waddr,
    input  logic [15:0] sdr_word,
    input  logic        sdr_busy,

    input  logic        hs_act,
    input  logic [15:0] hs_address,
    input  logic  [7:0] hs_data_in,
    output logic  [7:0] hs_data_out,
    input  logic        hs_write,

    output chip_pool_pkg::z80r_i_t          z80_0_i,
    input  chip_pool_pkg::z80r_o_t          z80_0_o,
    output logic                            z80_0_busrq_n,
    input  logic                            z80_0_busak_n,
    output chip_pool_pkg::z80r_i_t          z80_1_i,
    input  chip_pool_pkg::z80r_o_t          z80_1_o,
    output chip_pool_pkg::sn76489_i_t [1:0] sn76489_i,
    input  chip_pool_pkg::sn76489_o_t [1:0] sn76489_o,
    output chip_pool_pkg::mc8123_i_t        mc8123_0_i,
    input  chip_pool_pkg::mc8123_o_t        mc8123_0_o,
    output chip_pool_pkg::sega_decrypt_i_t  sega_decrypt_0_i,
    input  chip_pool_pkg::sega_decrypt_o_t  sega_decrypt_0_o,
    output chip_pool_pkg::z80pio_i_t        z80pio_0_i,
    input  chip_pool_pkg::z80pio_o_t        z80pio_0_o,
    output chip_pool_pkg::i8255_i_t         i8255_0_i,
    input  chip_pool_pkg::i8255_o_t         i8255_0_o,

    output chip_pool_pkg::mcs51_i_t         mcs51_0_i,
    input  chip_pool_pkg::mcs51_o_t         mcs51_0_o,

    output logic [15:0] rom0_a,
    input  logic  [7:0] rom0_d,
    output logic [16:0] rom1_a,
    input  logic  [7:0] rom1_d,
    output logic [14:0] rom2_a,
    input  logic  [7:0] rom2_d,
    output logic [11:0] rom3_a,
    input  logic  [7:0] rom3_d,
    output logic  [7:0] cp_a,
    input  logic  [7:0] cp_d [3],
    output logic [14:0] tile_a,
    input  logic  [7:0] tile_q [3],

    output ram_pool_pkg::pram_i_t [11:0] pr_i,
    input  ram_pool_pkg::pram_o_t [11:0] pr_o
);

    // the CPUs stay held 2 clocks after a pause, so their first read after a hiscore access is not stale
    reg  [1:0] pause_q = 2'b00;
    always @(posedge clk) pause_q <= {pause_q[0], pause};
    wire pause_h = pause | (|pause_q);

    reg  run = 1'b0;
    wire frame_start;
    always @(posedge clk) begin
        if (reset) run <= 1'b0;
        else if (frame_start) run <= 1'b1;
    end
    wire cpu_reset = reset | ~run;

    reg [2:0] pix_phase = 3'd0;
    always @(posedge clk) pix_phase <= pix_phase + 3'd1;
    assign ce_pix = (pix_phase == 3'd7);

    reg [5:0] sphase = 6'd0;
    always @(posedge clk) sphase <= (sphase == 6'd39) ? 6'd0 : sphase + 6'd1;
    wire ce_4m = (sphase == 6'd19) || (sphase == 6'd39);
    wire ce_2m = (sphase == 6'd39);
    reg [5:0] lphase = 6'd0;
    always @(posedge clk) lphase <= lphase + 6'd1;
    wire ce_2m5  = (lphase[4:0] == 5'd31);
    wire ce_1m25 = (lphase == 6'd63);

    reg ce_scpu, ce_sn1, ce_sn2;
    always_comb begin
        case (cfg_sndclk[1:0])
            2'd1:    begin ce_scpu = ce_2m5; ce_sn1 = ce_2m5; ce_sn2 = ce_1m25; end
            2'd2:    begin ce_scpu = ce_2m5; ce_sn1 = ce_2m5; ce_sn2 = ce_2m5;  end
            2'd3:    begin ce_scpu = ce_4m;  ce_sn1 = ce_2m;  ce_sn2 = ce_2m;   end
            default: begin ce_scpu = ce_4m;  ce_sn1 = ce_2m;  ce_sn2 = ce_4m;   end
        endcase
    end

    wire [14:0] tile_av;
    wire  [7:0] tile_d [3];
    wire        scr_mh = cfg_scramble[0];
    assign tile_a    = scr_mh ? {tile_av[14:6], tile_av[4], tile_av[5], tile_av[3:0]} : tile_av;
    assign tile_d[0] = scr_mh ? {tile_q[0][7], tile_q[0][0], tile_q[0][5:1], tile_q[0][6]} : tile_q[0];
    assign tile_d[1] = scr_mh ? {tile_q[1][7:6], tile_q[1][1], tile_q[1][4:2], tile_q[1][5], tile_q[1][0]} : tile_q[1];
    assign tile_d[2] = scr_mh ? {tile_q[2][7], tile_q[2][0], tile_q[2][5:1], tile_q[2][6]} : tile_q[2];

    wire [13:0] vram_va;
    wire  [7:0] vram_vd;
    wire  [8:0] sram_va;
    wire  [7:0] sram_vd;
    wire [10:0] pal_va;
    wire  [7:0] pal_vd;
    wire  [7:0] lut_a;
    wire        spr_col_set, mix_col_set, irq_vbl, irq_snd, fixst;
    wire  [9:0] spr_col_idx;
    wire  [5:0] mix_col_idx;
    wire  [7:0] video_mode, snd_latch;
    wire        snd_nmi, snd_mute, snd_astb_n;

    assign rom3_a = {4'h0, lut_a};

    wire        cfg_mcu = cfg_board[4];
    wire        cfg_nob = cfg_io[4];
    wire        intack;
    wire  [7:0] nob_p0_i;
    wire        nob_int0n;
    wire  [7:0] mcu_p1  = mcs51_0_o.p1;
    wire        mcu_rst = cpu_reset | ~cfg_mcu;
    reg   [3:0] c10 = 4'd0;
    always @(posedge clk) c10 <= (c10 == 4'd9) ? 4'd0 : c10 + 4'd1;
    wire        ce_8m = (c10 == 4'd9);
    wire [15:0] gun_ym  = {8'd0, gun_y} * 16'd257;
    wire  [7:0] gun_gy  = 8'hF0 - gun_ym[15:8];

    reg         intack_d = 1'b0;
    always @(posedge clk) intack_d <= intack;
    wire        t0_pin = ~(intack && !intack_d);

    wire        x_req  = mcs51_0_o.x_rd || mcs51_0_o.x_wr;
    wire        x_bus  = cfg_mcu && !cfg_nob && x_req && (mcu_p1[4:3] != 2'd3);
    reg   [3:0] bus_age = 4'd0;
    reg         x_ack = 1'b0, x_done = 1'b0;
    reg   [7:0] x_di = 8'hFF;
    wire  [7:0] x_din;
    always @(posedge clk) begin
        bus_age <= z80_0_busak_n ? 4'd0 : bus_age[3] ? bus_age : bus_age + 4'd1;
        x_ack   <= 1'b0;
        if (!x_req) x_done <= 1'b0;
        else if (!x_done && (!x_bus || bus_age[3])) begin
            x_ack  <= 1'b1;
            x_done <= 1'b1;
            x_di   <= x_bus ? x_din : 8'hFF;
        end
    end
    assign z80_0_busrq_n = ~(cfg_mcu && !cfg_nob && !mcu_rst && (mcu_p1[6] || x_bus));

    always_comb begin
        mcs51_0_i        = '0;
        mcs51_0_i.rst    = mcu_rst;
        mcs51_0_i.por    = reset;
        mcs51_0_i.osc_ce = ce_8m && !pause_h;
        mcs51_0_i.x_di   = x_di;
        mcs51_0_i.x_ack  = x_ack;
        mcs51_0_i.p0_in  = cfg_nob ? nob_p0_i : 8'hFF;
        mcs51_0_i.p1_in  = 8'hFF;
        mcs51_0_i.p2_in  = 8'hFF;
        mcs51_0_i.p3_in  = {3'b111, t0_pin, cfg_nob | video_mode[6], cfg_nob ? nob_int0n : ~video_vblank, 2'b11};
    end

    chip_pool_pkg::z80_i_t m_z80_i, s_z80_i;
    chip_pool_pkg::z80_o_t m_z80_o, s_z80_o;
    assign m_z80_o = z80_0_o;
    assign s_z80_o = z80_1_o;
    always_comb begin
        z80_0_i         = '0;
        z80_0_i.reset_n = ~cpu_reset;
        z80_0_i.ce      = m_z80_i.ce;
        z80_0_i.wait_n  = 1'b1;
        z80_0_i.int_n   = m_z80_i.int_n;
        z80_0_i.nmi_n   = m_z80_i.nmi_n;
        z80_0_i.di      = m_z80_i.di;
        z80_1_i         = '0;
        z80_1_i.reset_n = ~cpu_reset;
        z80_1_i.ce      = s_z80_i.ce;
        z80_1_i.wait_n  = 1'b1;
        z80_1_i.int_n   = s_z80_i.int_n;
        z80_1_i.nmi_n   = s_z80_i.nmi_n;
        z80_1_i.di      = s_z80_i.di;
    end

    sys1_main main
    (
        .clk(clk), .reset(cpu_reset), .pause(pause_h),
        .cfg_pio(cfg_board[0]), .cfg_sys2(cfg_board[1]), .cfg_d01swap(cfg_scramble[0]), .cfg_io_bg(cfg_io[1]), .cfg_io_mj(cfg_io[3]), .mj_rows(mj_rows),
        .cfg_gun(cfg_io[2]), .gun_gx((gun_x == 8'hFF) ? 8'hFE : gun_x), .gun_gy(gun_gy), .gun_trig(gun_trig),
        .cfg_nobo(cfg_io[6]), .cfg_nob(cfg_io[4]), .cfg_nobb(cfg_io[5]),
        .nob_p0_o(mcs51_0_o.p0), .nob_p0_wr(mcs51_0_o.p_wr[0]), .nob_p2_o(mcs51_0_o.p2), .nob_p0_i(nob_p0_i), .nob_int0n(nob_int0n), .cfg_bank(cfg_bank[1:0]), .cfg_opc(cfg_opc[1:0]),
        .cfg_crypt((cfg_crypt[7:5] == 3'd0) ? cfg_crypt[4:0] : 5'd0), .cfg_mc8123(cfg_crypt == 8'h40),
        .cfg_mcu(cfg_mcu), .mcu_ctrl(mcu_p1), .mcu_bus(~z80_0_busak_n), .x_acc(x_req), .x_wr(mcs51_0_o.x_wr), .x_addr(mcs51_0_o.x_a),
        .x_dout(mcs51_0_o.x_do), .x_din(x_din), .intack(intack),
        .z80_0_i(m_z80_i), .z80_0_o(m_z80_o),
        .mc8123_0_i(mc8123_0_i), .mc8123_0_o(mc8123_0_o), .sega_decrypt_0_i(sega_decrypt_0_i), .sega_decrypt_0_o(sega_decrypt_0_o),
        .z80pio_0_i(z80pio_0_i), .z80pio_0_o(z80pio_0_o), .i8255_0_i(i8255_0_i), .i8255_0_o(i8255_0_o),
        .pr_i(pr_i[4:0]), .pr_o(pr_o[4:0]),
        .romf_a(rom0_a), .romf_d(rom0_d), .romb_a(rom1_a), .romb_d(rom1_d),
        .in_p1(in_p1), .in_p2(in_p2), .in_sys(in_sys), .in_swa(in_swa), .in_swb(in_swb),
        .vram_va(vram_va), .vram_vd(vram_vd), .sram_va(sram_va), .sram_vd(sram_vd), .pal_va(pal_va), .pal_vd(pal_vd),
        .spr_col_set(spr_col_set), .spr_col_idx(spr_col_idx), .mix_col_set(mix_col_set), .mix_col_idx(mix_col_idx),
        .irq_vbl(irq_vbl), .fixst(fixst), .video_mode(video_mode),
        .snd_latch(snd_latch), .snd_nmi(snd_nmi), .snd_mute(snd_mute), .snd_astb_n(snd_astb_n),
        .hs_act(hs_act), .hs_address(hs_address), .hs_data_in(hs_data_in), .hs_data_out(hs_data_out), .hs_write(hs_write)
    );

    sys1_video video
    (
        .clk(clk), .reset(reset), .pix_phase(pix_phase), .ce_pix(ce_pix),
        .xhair_en(xhair_en && cfg_io[2]), .gun_x(gun_x), .gun_y(gun_y),
        .sys2(cfg_board[1]), .rowscroll(cfg_board[2]), .narrow(cfg_board[3]), .tile32k(cfg_tiles[0]), .cprom(cfg_board[5]), .spr_banks(cfg_sprbanks[3:0]), .video_mode(video_mode),
        .crt_flip(crt_flip), .h_adj(h_adj), .v_adj(v_adj),
        .vram_a(vram_va), .vram_d(vram_vd),
        .tile_a(tile_av), .tile_d0(tile_d[0]), .tile_d1(tile_d[1]), .tile_d2(tile_d[2]),
        .sram_a(sram_va), .sram_d(sram_vd), .pal_a(pal_va), .pal_d(pal_vd), .lut_a(lut_a), .lut_d(rom3_d),
        .cp_a(cp_a), .cp_r(cp_d[0]), .cp_g(cp_d[1]), .cp_b(cp_d[2]),
        .sdr_req(sdr_req), .sdr_waddr(sdr_waddr), .sdr_word(sdr_word), .sdr_busy(sdr_busy),
        .spr_col_set(spr_col_set), .spr_col_idx(spr_col_idx), .mix_col_set(mix_col_set), .mix_col_idx(mix_col_idx),
        .irq_vbl(irq_vbl), .irq_snd(irq_snd), .fixst(fixst), .frame_start(frame_start),
        .video_r(video_r), .video_g(video_g), .video_b(video_b),
        .video_hs(video_hs), .video_vs(video_vs), .video_hblank(video_hblank), .video_vblank(video_vblank),
        .pr_i(pr_i[11:6]), .pr_o(pr_o[11:6])
    );

    sys1_sound sound
    (
        .clk(clk), .reset(cpu_reset), .pause(pause_h), .ce_cpu(ce_scpu), .ce_sn1(ce_sn1), .ce_sn2(ce_sn2),
        .z80_1_i(s_z80_i), .z80_1_o(s_z80_o), .sn76489_i(sn76489_i), .sn76489_o(sn76489_o),
        .pr_i(pr_i[5]), .pr_o(pr_o[5]),
        .rom_a(rom2_a), .rom_d(rom2_d),
        .latch(snd_latch), .nmi(snd_nmi), .mute(snd_mute), .astb_n(snd_astb_n), .irq_line(irq_snd),
        .audio(audio)
    );

    wire unused = &{1'b0, cfg_scramble[7:1], cfg_io[7], cfg_io[0], cfg_sndclk[7:2], cfg_opc[7:2], cfg_bank[7:2], cfg_tiles[7:1], cfg_sprbanks[7:4], cfg_board[7:6],
                    1'b0};

endmodule
