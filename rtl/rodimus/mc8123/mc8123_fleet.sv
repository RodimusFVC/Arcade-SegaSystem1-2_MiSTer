// Copyright (C) 2026 Rodimus
// SPDX-License-Identifier: BSD-3-Clause
// mc8123 on the fleet master bus type (chip_pool_pkg::mc8123_i_t / mc8123_o_t; proposed in verify/pool_type_proposal.sv).
// One decrypt stage in front of the Z80's data input; the 8 KB key stays in the core's ROM store (o.key_a out,
// i.key_d in). STAGES = latency in clocks (1 or 2). Fields are assigned one by one (Quartus 17: no whole-struct
// outputs driven from a sub-instance).

module mc8123_fleet
#(
    parameter STAGES = 1
)
(
    input  logic                       clk,
    input  chip_pool_pkg::mc8123_i_t   i,
    output chip_pool_pkg::mc8123_o_t   o
);

logic [12:0] key_a;
logic  [7:0] dout;
logic        vout;

mc8123 #(.STAGES(STAGES)) u_mc8123 (
    .clk(clk), .en(i.en), .m1(i.m1), .a(i.a),
    .key_a(key_a), .key_d(i.key_d),
    .din(i.din), .vin(i.vin),
    .dout(dout), .vout(vout)
);

assign o.key_a = key_a;
assign o.dout  = dout;
assign o.vout  = vout;

endmodule
