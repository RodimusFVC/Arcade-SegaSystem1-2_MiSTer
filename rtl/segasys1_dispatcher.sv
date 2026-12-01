//  Copyright (C) 2026 Rodimus

module segasys1_dispatcher
(
    input             clk,
    input             reset,
    input             pause,

    input       [7:0] cfg_board,
    input       [7:0] cfg_crypt,
    input       [7:0] cfg_opc,
    input       [7:0] cfg_bank,
    input       [7:0] cfg_tiles,
    input       [7:0] cfg_sprbanks,
    input       [7:0] cfg_io,
    input      [55:0] mj_rows,
    input       [7:0] cfg_sndclk,
    input       [7:0] cfg_scramble,
    input       [7:0] gun_x,
    input       [7:0] gun_y,
    input             gun_trig,
    input             xhair_en,

    input       [7:0] in_p1,
    input       [7:0] in_p2,
    input       [7:0] in_sys,
    input       [7:0] in_swa,
    input       [7:0] in_swb,

    input      [24:0] ioctl_addr,
    input       [7:0] ioctl_dout,
    input             ioctl_wr0,

    input             crt_flip,
    input       [3:0] h_adj,
    input       [3:0] v_adj,

    output            ce_pix,
    output      [7:0] video_r,
    output      [7:0] video_g,
    output      [7:0] video_b,
    output            video_hs,
    output            video_vs,
    output            video_hblank,
    output            video_vblank,

    output signed [15:0] audio,

    output logic        rom_req,
    output logic [24:0] rom_addr,
    input  logic [63:0] rom_q,
    input  logic        rom_rdy,

    input             hs_act,
    input      [15:0] hs_address,
    input       [7:0] hs_data_in,
    output      [7:0] hs_data_out,
    input             hs_write
);

/////////////////////////////  Shared CPU / sound chip pool  /////////////////////////////

// z80_0: main CPU, users: sys1 (every set; BUSRQ = the 8751's bus request)
chip_pool_pkg::z80r_i_t z80_0_i;
chip_pool_pkg::z80r_o_t z80_0_o;
logic z80_0_busrq_n, z80_0_busak_n;

t80sv_T80s #(.Mode(0), .T2Write(1), .IOWait(1)) z80_0
(
    .RESET_n(z80_0_i.reset_n), .CLK(clk), .CEN(z80_0_i.ce), .WAIT_n(1'b1), .INT_n(z80_0_i.int_n), .NMI_n(z80_0_i.nmi_n),
    .BUSRQ_n(z80_0_busrq_n),
    .M1_n(z80_0_o.m1_n), .MREQ_n(z80_0_o.mreq_n), .IORQ_n(z80_0_o.iorq_n), .RD_n(z80_0_o.rd_n), .WR_n(z80_0_o.wr_n),
    .RFSH_n(z80_0_o.rfsh_n), .HALT_n(), .BUSAK_n(z80_0_busak_n), .A(z80_0_o.a), .DI(z80_0_i.di), .DO(z80_0_o.dout)
);

// z80_1: sound CPU, users: sys1 (every set)
chip_pool_pkg::z80r_i_t z80_1_i;
chip_pool_pkg::z80r_o_t z80_1_o;

t80sv_T80s #(.Mode(0), .T2Write(1), .IOWait(1)) z80_1
(
    .RESET_n(z80_1_i.reset_n), .CLK(clk), .CEN(z80_1_i.ce), .WAIT_n(1'b1), .INT_n(z80_1_i.int_n), .NMI_n(z80_1_i.nmi_n),
    .BUSRQ_n(1'b1),
    .M1_n(z80_1_o.m1_n), .MREQ_n(z80_1_o.mreq_n), .IORQ_n(z80_1_o.iorq_n), .RD_n(z80_1_o.rd_n), .WR_n(z80_1_o.wr_n),
    .RFSH_n(z80_1_o.rfsh_n), .HALT_n(), .BUSAK_n(), .A(z80_1_o.a), .DI(z80_1_i.di), .DO(z80_1_o.dout)
);

// sn76489_0 / sn76489_1: SN76489A #1 / #2, users: sys1 (every set)
chip_pool_pkg::sn76489_i_t [1:0] sn76489_i;
chip_pool_pkg::sn76489_o_t [1:0] sn76489_o;

genvar si;
generate
    for (si = 0; si < 2; si = si + 1) begin : g_sn76489
        logic signed [10:0] sound;
        logic               ready;
        sn76489sv #(.VARIANT(1)) sn76489
        (
            .rst(sn76489_i[si].rst), .clk(clk), .ce(sn76489_i[si].ce), .wr_n(sn76489_i[si].wr_n),
            .cs_n(sn76489_i[si].cs_n), .din(sn76489_i[si].din), .sound(sound), .ready(ready)
        );
        assign sn76489_o[si].sound = sound; assign sn76489_o[si].ready = ready;
    end
endgenerate

// sega_decrypt_0: Sega 315 / 317 security CPU decryption, users: sys1 encrypted sets
chip_pool_pkg::sega_decrypt_i_t sega_decrypt_0_i;
chip_pool_pkg::sega_decrypt_o_t sega_decrypt_0_o;

sega_decrypt sega_decrypt_0
(
    .clk(clk), .chip(sega_decrypt_0_i.chip), .op(sega_decrypt_0_i.op), .a(sega_decrypt_0_i.a),
    .din(sega_decrypt_0_i.din), .dout(sega_decrypt_0_o.dout)
);

// mc8123_0: NEC MC-8123 decryption (key = the mckey block), users: sys1 MC-8123 sets
chip_pool_pkg::mc8123_i_t mc8123_0_i, mc8123_0_ib;
chip_pool_pkg::mc8123_o_t mc8123_0_o;
logic [7:0] key_d;

always_comb begin
    mc8123_0_i       = mc8123_0_ib;
    mc8123_0_i.key_d = key_d;
end

mc8123_fleet #(.STAGES(1)) mc8123_0 (.clk(clk), .i(mc8123_0_i), .o(mc8123_0_o));

// z80pio_0: Z80 PIO, users: sys1 PIO boards
chip_pool_pkg::z80pio_i_t z80pio_0_i;
chip_pool_pkg::z80pio_o_t z80pio_0_o;

z80pio z80pio_0
(
    .clk(clk), .reset(z80pio_0_i.reset),
    .cs(z80pio_0_i.cs), .wr(z80pio_0_i.wr), .ba_sel(z80pio_0_i.ba_sel), .cd_sel(z80pio_0_i.cd_sel),
    .din(z80pio_0_i.din), .dout(z80pio_0_o.dout),
    .pa_in(z80pio_0_i.pa_in), .pb_in(z80pio_0_i.pb_in), .pa_out(z80pio_0_o.pa_out), .pb_out(z80pio_0_o.pb_out),
    .pa_upd(z80pio_0_o.pa_upd), .pb_upd(z80pio_0_o.pb_upd), .astb_n(z80pio_0_i.astb_n), .ardy(z80pio_0_o.ardy)
);

// i8255_0: 8255 PPI (floating inputs PA 00, PB 40, PC 80), users: sys1 PPI boards
chip_pool_pkg::i8255_i_t i8255_0_i;
chip_pool_pkg::i8255_o_t i8255_0_o;

i8255 #(.TRI_PA(8'h00), .TRI_PB(8'h40), .TRI_PC(8'h80)) i8255_0
(
    .clk(clk), .reset(i8255_0_i.reset),
    .cs(i8255_0_i.cs), .rd(i8255_0_i.rd), .wr(i8255_0_i.wr), .a(i8255_0_i.a), .din(i8255_0_i.din), .dout(i8255_0_o.dout),
    .pa_in(i8255_0_i.pa_in), .pb_in(i8255_0_i.pb_in), .pc_in(i8255_0_i.pc_in),
    .stb_a_n(i8255_0_i.stb_a_n), .ack_a_n(i8255_0_i.ack_a_n), .pc2_n(i8255_0_i.pc2_n),
    .pa_out(i8255_0_o.pa_out), .pb_out(i8255_0_o.pb_out), .pc_out(i8255_0_o.pc_out)
);

// mcs51_0: 8751 (mcs51sv; program = the mcu block, 0 from 0x1000 up), users: sys1 8751 sets, nob
chip_pool_pkg::mcs51_i_t mcs51_0_i, mcs51_0_ib;
chip_pool_pkg::mcs51_o_t mcs51_0_o;
logic [7:0] mcu_d;
logic       mcu_hi = 1'b0;

always_ff @(posedge clk) mcu_hi <= |mcs51_0_o.rom_a[15:12];
always_comb begin
    mcs51_0_i       = mcs51_0_ib;
    mcs51_0_i.rom_d = mcu_hi ? 8'h00 : mcu_d;
end

mcs51sv_fleet mcs51_0 (.clk(clk), .i(mcs51_0_i), .o(mcs51_0_o));

/////////////////////////////  Shared ROM blocks  /////////////////////////////

// ioctl index 0 (tools/gen_mra.py, storage order): 00000 rom0 | 20000 rom1 | 40000 rom2 | 48000 rom3 |
// 4A000 mckey | 4C000 8751 | 50000 / 58000 / 60000 tile planes | 80000 sprites (DDR3, ddr_rom in the top level)
//   rom0   64K  main CPU region 0x00000-0x07FFF (+ 0x20000-0x27FFF opcode half)
//   rom1  128K  main CPU 0x08000-0x0FFFF / banks 0x10000-0x1FFFF (+ the 0x20000 half)
//   rom2   32K  sound CPU
//   rom3    4K  000 mixer PROM, 400 / 500 / 600 colour PROMs, 800 decryption PROM
//   mckey   8K  MC-8123 key
//   mcu     4K  8751 program
//   cprom  3 x 256  colour PROMs R G B (scanout, in parallel)
//   tile   3 x 32K  tile planes (16K planes fill the lower half)
wire load_r0  = ioctl_wr0 && (ioctl_addr[24:16] == 9'd0);
wire load_r1  = ioctl_wr0 && (ioctl_addr[24:17] == 8'd1);
wire load_r2  = ioctl_wr0 && (ioctl_addr[24:15] == 10'd8);
wire load_r3  = ioctl_wr0 && (ioctl_addr[24:12] == 13'h048);
wire load_key = ioctl_wr0 && (ioctl_addr[24:13] == 12'h025);

logic [15:0] rom0_a;
logic  [7:0] rom0_d;
dpram_dc #(.widthad_a(16)) rom0
(
    .clock_a(clk), .address_a(ioctl_addr[15:0]), .data_a(ioctl_dout), .wren_a(load_r0), .q_a(),
    .clock_b(clk), .address_b(rom0_a), .data_b(8'h00), .wren_b(1'b0), .q_b(rom0_d)
);

logic [16:0] rom1_a;
logic  [7:0] rom1_d;
dpram_dc #(.widthad_a(17)) rom1
(
    .clock_a(clk), .address_a(ioctl_addr[16:0]), .data_a(ioctl_dout), .wren_a(load_r1), .q_a(),
    .clock_b(clk), .address_b(rom1_a), .data_b(8'h00), .wren_b(1'b0), .q_b(rom1_d)
);

logic [14:0] rom2_a;
logic  [7:0] rom2_d;
dpram_dc #(.widthad_a(15)) rom2
(
    .clock_a(clk), .address_a(ioctl_addr[14:0]), .data_a(ioctl_dout), .wren_a(load_r2), .q_a(),
    .clock_b(clk), .address_b(rom2_a), .data_b(8'h00), .wren_b(1'b0), .q_b(rom2_d)
);

logic [11:0] rom3_a;
logic  [7:0] rom3_d;
dpram_dc #(.widthad_a(12)) rom3
(
    .clock_a(clk), .address_a(ioctl_addr[11:0]), .data_a(ioctl_dout), .wren_a(load_r3), .q_a(),
    .clock_b(clk), .address_b(rom3_a), .data_b(8'h00), .wren_b(1'b0), .q_b(rom3_d)
);

dpram_dc #(.widthad_a(13)) mckey
(
    .clock_a(clk), .address_a(ioctl_addr[12:0]), .data_a(ioctl_dout), .wren_a(load_key), .q_a(),
    .clock_b(clk), .address_b(mc8123_0_o.key_a), .data_b(8'h00), .wren_b(1'b0), .q_b(key_d)
);

dpram_dc #(.widthad_a(12)) mcu
(
    .clock_a(clk), .address_a(ioctl_addr[11:0]), .data_a(ioctl_dout), .wren_a(ioctl_wr0 && (ioctl_addr[24:12] == 13'h04C)),
    .q_a(),
    .clock_b(clk), .address_b(mcs51_0_o.rom_a[11:0]), .data_b(8'h00), .wren_b(1'b0), .q_b(mcu_d)
);

logic [7:0] cp_a;
logic [7:0] cp_d [3];
genvar ci;
generate
    for (ci = 0; ci < 3; ci = ci + 1) begin : g_cprom
        wire load_c = ioctl_wr0 && (ioctl_addr[24:8] == 17'h00484 + ci);
        dpram_dc #(.widthad_a(8)) rom
        (
            .clock_a(clk), .address_a(ioctl_addr[7:0]), .data_a(ioctl_dout), .wren_a(load_c), .q_a(),
            .clock_b(clk), .address_b(cp_a), .data_b(8'h00), .wren_b(1'b0), .q_b(cp_d[ci])
        );
    end
endgenerate

// sprites: index-0 0x80000-0xBFFFF in DDR3, one 8-byte row buffer in front of the board's word port (row port:
// rom_req pulse with rom_addr, rom_q + rom_rdy pulse back)
logic        sdr_req, sdr_busy;
logic [16:0] sdr_waddr;
logic [15:0] sdr_word;
logic [63:0] rb = 64'd0;
logic [21:0] rb_tag = 22'd0, rb_ptag = 22'd0;
logic        rb_ok = 1'b0, rb_pend = 1'b0;
wire  [24:0] sbyte = 25'h080000 + {7'd0, sdr_waddr, 1'b0};
wire         rb_hit = rb_ok && rb_tag == sbyte[24:3];
assign sdr_word = rb[{sbyte[2:1], 4'd0} +: 16];
assign sdr_busy = !rb_hit;
always_ff @(posedge clk) begin
    rom_req <= 1'b0;
    if (reset) begin
        rb_ok <= 1'b0; rb_pend <= 1'b0;
    end
    else begin
        if (sdr_req && !rb_hit && !rb_pend) begin
            rom_req <= 1'b1; rom_addr <= {sbyte[24:3], 3'd0}; rb_ptag <= sbyte[24:3]; rb_pend <= 1'b1;
        end
        if (rom_rdy) begin rb <= rom_q; rb_tag <= rb_ptag; rb_ok <= 1'b1; rb_pend <= 1'b0; end
    end
end

logic [14:0] tile_a;
logic  [7:0] tile_q [3];
genvar ti;
generate
    for (ti = 0; ti < 3; ti = ti + 1) begin : g_tile
        wire load_t = ioctl_wr0 && (ioctl_addr[24:15] == 10'd10 + ti);
        dpram_dc #(.widthad_a(15)) rom
        (
            .clock_a(clk), .address_a(ioctl_addr[14:0]), .data_a(ioctl_dout), .wren_a(load_t), .q_a(),
            .clock_b(clk), .address_b(tile_a), .data_b(8'h00), .wren_b(1'b0), .q_b(tile_q[ti])
        );
    end
endgenerate

/////////////////////////////  Shared RAM pool  /////////////////////////////

//   block  size  sys1
//   0       4K   main RAM C000 (port B = hiscore)
//   1       2K   sprite RAM D000 (port B = video)
//   2       2K   palette RAM D800 (port B = video)
//   3      16K   video RAM E000, System 2: 8 pages (port B = video)
//   4       1K   sprite collision bits (port B = video sets them)
//   5       2K   sound RAM 8000
//   6 / 7   512  fg line buffer bits 7-0 / 10-8 (2 x 256 tile pixels; A = scanout, B = render)
//   8 / 9   1K   bg line buffer bits 7-0 / 10-8 (2 x 512)
//   10 / 11 1K   sprite line buffer bits 7-0 / 8 (2 x 512; A = scanout + clear, B = render)
localparam int RAM_BLOCKS = 12;

ram_pool_pkg::pram_i_t [RAM_BLOCKS-1:0] pool_i;
ram_pool_pkg::pram_o_t [RAM_BLOCKS-1:0] pool_o;

function automatic int ram_aw(input int n);
    case (n)
        0:       ram_aw = 12;
        3:       ram_aw = 14;
        4:       ram_aw = 10;
        6, 7:    ram_aw = 9;
        8, 9, 10, 11: ram_aw = 10;
        default: ram_aw = 11;
    endcase
endfunction

genvar pn;
generate
    for (pn = 0; pn < RAM_BLOCKS; pn = pn + 1) begin : rpool
        localparam int AW = ram_aw(pn);
        dpram_dc #(.widthad_a(AW)) ram
        (
            .clock_a(clk), .address_a(pool_i[pn].a_addr[AW-1:0]), .data_a(pool_i[pn].a_d), .wren_a(pool_i[pn].a_we),
            .q_a(pool_o[pn].a_q),
            .clock_b(clk), .address_b(pool_i[pn].b_addr[AW-1:0]), .data_b(pool_i[pn].b_d), .wren_b(pool_i[pn].b_we),
            .q_b(pool_o[pn].b_q)
        );
    end
endgenerate

/////////////////////////////  Boards  /////////////////////////////

// sys1: System 1 / System 2 (rtl/boards/sys1/sys1_board.sv), every set
sys1_board sys1
(
    .clk(clk), .reset(reset), .pause(pause),
    .cfg_board(cfg_board), .cfg_crypt(cfg_crypt), .cfg_opc(cfg_opc), .cfg_bank(cfg_bank), .cfg_tiles(cfg_tiles),
    .cfg_sprbanks(cfg_sprbanks), .cfg_io(cfg_io), .mj_rows(mj_rows), .cfg_sndclk(cfg_sndclk), .cfg_scramble(cfg_scramble),
    .gun_x(gun_x), .gun_y(gun_y), .gun_trig(gun_trig), .xhair_en(xhair_en),
    .in_p1(in_p1), .in_p2(in_p2), .in_sys(in_sys), .in_swa(in_swa), .in_swb(in_swb),
    .crt_flip(crt_flip), .h_adj(h_adj), .v_adj(v_adj),
    .ce_pix(ce_pix), .video_r(video_r), .video_g(video_g), .video_b(video_b),
    .video_hs(video_hs), .video_vs(video_vs), .video_hblank(video_hblank), .video_vblank(video_vblank),
    .audio(audio),
    .sdr_req(sdr_req), .sdr_waddr(sdr_waddr), .sdr_word(sdr_word), .sdr_busy(sdr_busy),
    .hs_act(hs_act), .hs_address(hs_address), .hs_data_in(hs_data_in), .hs_data_out(hs_data_out), .hs_write(hs_write),
    .z80_0_i(z80_0_i), .z80_0_o(z80_0_o), .z80_0_busrq_n(z80_0_busrq_n), .z80_0_busak_n(z80_0_busak_n),
    .z80_1_i(z80_1_i), .z80_1_o(z80_1_o), .sn76489_i(sn76489_i), .sn76489_o(sn76489_o),
    .mc8123_0_i(mc8123_0_ib), .mc8123_0_o(mc8123_0_o), .sega_decrypt_0_i(sega_decrypt_0_i), .sega_decrypt_0_o(sega_decrypt_0_o),
    .z80pio_0_i(z80pio_0_i), .z80pio_0_o(z80pio_0_o), .i8255_0_i(i8255_0_i), .i8255_0_o(i8255_0_o),
    .mcs51_0_i(mcs51_0_ib), .mcs51_0_o(mcs51_0_o),
    .rom0_a(rom0_a), .rom0_d(rom0_d), .rom1_a(rom1_a), .rom1_d(rom1_d), .rom2_a(rom2_a), .rom2_d(rom2_d),
    .rom3_a(rom3_a), .rom3_d(rom3_d), .cp_a(cp_a), .cp_d(cp_d), .tile_a(tile_a), .tile_q(tile_q),
    .pr_i(pool_i), .pr_o(pool_o)
);

endmodule
