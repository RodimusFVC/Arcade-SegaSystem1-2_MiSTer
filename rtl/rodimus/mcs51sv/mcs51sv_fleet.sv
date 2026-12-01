// Copyright (C) 2026 Rodimus
// mcs51sv on the fleet master bus type (chip_pool_pkg::mcs51_i_t / mcs51_o_t).
// 8031 / 8051 / 8751 are the same CPU here: the program ROM is outside (i.rom_d for o.rom_a, one clk later; the board
// decides the size, 4 KB for the 8751 sets). Fields are assigned one by one (Quartus 17: no whole-struct outputs driven
// from a sub-instance).

module mcs51sv_fleet (
    input  logic                       clk,
    input  chip_pool_pkg::mcs51_i_t    i,
    output chip_pool_pkg::mcs51_o_t    o
);

logic [15:0] rom_a, x_a;
logic  [7:0] x_do, p0, p1, p2, p3;
logic        x_rd, x_wr;
logic  [3:0] p_wr;

mcs51sv cpu (
    .clk(clk), .rst(i.rst), .por(i.por), .osc_ce(i.osc_ce),
    .rom_a(rom_a), .rom_d(i.rom_d),
    .x_a(x_a), .x_do(x_do), .x_di(i.x_di), .x_rd(x_rd), .x_wr(x_wr), .x_ack(i.x_ack),
    .p0_i(i.p0_in), .p1_i(i.p1_in), .p2_i(i.p2_in), .p3_i(i.p3_in),
    .p0_o(p0), .p1_o(p1), .p2_o(p2), .p3_o(p3), .p_wr(p_wr)
);

assign o.rom_a = rom_a;
assign o.x_a   = x_a;
assign o.x_do  = x_do;
assign o.x_rd  = x_rd;
assign o.x_wr  = x_wr;
assign o.p0    = p0;
assign o.p1    = p1;
assign o.p2    = p2;
assign o.p3    = p3;
assign o.p_wr  = p_wr;

endmodule
