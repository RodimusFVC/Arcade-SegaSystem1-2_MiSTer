// Copyright (C) 2026 Rodimus
// mcs51sv: Intel MCS-51 core (8031 / 8051 / 8751: same CPU, the program memory is outside), own design from the
// behaviour of MAME's mcs51_cpu_device (src/devices/cpu/mcs51: i8051.cpp, mcs51ops.cpp; BSD-3-Clause, copyright-holders
// Steve Ellenoff, Manuel Abadia, Couriersud). MAME is the reference for every instruction, flag, cycle count and quirk;
// verify/ holds the lockstep bench against MAME's own code.
//
// Structure (see README.md):
//   * one instruction engine at fabric speed: fetch, [Ri], [read], execute, [write]; MAME executes an instruction
//     atomically at its first cycle and then "burns" its machine cycles, and so does this core: every effect of the
//     instruction (port write, MOVX, SFR / IRAM write) happens in the first clocks of the step, then the step's machine
//     cycles are counted off by the oscillator divider while the peripherals (timers, UART) advance one tick per
//     machine cycle, as MAME's burn_cycles() does.
//   * osc_ce / 12 = machine-cycle tick. The tick stream is free running; the engine consumes ticks (up to 3 can queue
//     while it is busy, so a slow clk or a long fetch only delays, never loses, machine cycles).
//   * IRAM 128 x 8 (one M10K / MLAB, synchronous read). @Ri above 0x7F: reads 0, writes dropped (MAME: unmapped idata).
//   * program memory: rom_a out, rom_d in, one clock of latency. MOVX: x_a / x_do / x_rd / x_wr with x_ack handshake.
//
// Timing contract: clk must be at least ~2x faster than the machine-cycle rate x 12 / 8 (i.e. the core needs about
// 20 clk per step; with osc_ce every clk that is 12 clk per machine cycle, so use osc_ce at most every 2nd clk for
// full speed on 1-cycle instructions). Slower clk just makes the CPU run slow, it stays functionally exact.

module mcs51sv (
    input  logic        clk,
    input  logic        rst,        // synchronous, active high: the reset pin (internal RAM kept, as on the chip)
    input  logic        por,        // power-on: as rst, and clears the internal RAM (hold >= 128 clk)
    input  logic        osc_ce,     // oscillator clock enable (8 MHz on both boards), 12 per machine cycle

    // program memory (external): rom_a presented in clock n, rom_d sampled at the end of clock n+1
    output logic [15:0] rom_a,
    input  logic [7:0]  rom_d,

    // external data space (MOVX). x_rd / x_wr rise with x_a / x_do stable, stay high until the clock in which x_ack = 1
    output logic [15:0] x_a,
    output logic [7:0]  x_do,
    input  logic [7:0]  x_di,       // sampled in the x_ack clock (reads)
    output logic        x_rd,
    output logic        x_wr,
    input  logic        x_ack,

    // ports: *_i = pin levels, *_o = latch (P3: what MAME passes to the port callback), p_wr = one clock strobe, high in
    // the first clock in which the new *_o value is visible (a write to the port, even of the same value)
    input  logic [7:0]  p0_i,
    input  logic [7:0]  p1_i,
    input  logic [7:0]  p2_i,
    input  logic [7:0]  p3_i,       // P3.0 RXD, P3.2 /INT0, P3.3 /INT1, P3.4 T0, P3.5 T1 (active-low pins)
    output logic [7:0]  p0_o,
    output logic [7:0]  p1_o,
    output logic [7:0]  p2_o,
    output logic [7:0]  p3_o,
    output logic [3:0]  p_wr
);

// ---------------------------------------------------------------------------------------------------------------
// generated tables (verify/gen_tables.py, from MAME mcs51ops.cpp)
// ---------------------------------------------------------------------------------------------------------------
wire [767:0] CYC_TAB = 768'h24924924949224924924949249249225125224924924925249249249225249249248c452249249249492492492494492249249251492249249249452249249249452249249249452249249249292249249249292249249249292249249249291;
wire [511:0] LEN_TAB = 512'h404000004045555081500000415aaaaaa155555501500000516555558155555591500000595000005950000059500000506000005060000042600000424;

// ---------------------------------------------------------------------------------------------------------------
// state encoding
// ---------------------------------------------------------------------------------------------------------------
localparam [5:0] S_BURN = 6'd0,  S_TK0 = 6'd1,  S_TK1 = 6'd2,  S_TK2 = 6'd3,  S_TK3 = 6'd4,
                 S_POLL0 = 6'd5, S_POLL1 = 6'd6, S_POLL2 = 6'd7, S_POLL3 = 6'd8,
                 S_PU0 = 6'd9,   S_PU1 = 6'd10,
                 S_F0 = 6'd11,   S_F1 = 6'd12,  S_F2 = 6'd13,  S_F3 = 6'd14,  S_F4 = 6'd15,
                 S_DEC = 6'd16,  S_RI0 = 6'd17, S_RI1 = 6'd18, S_RD0 = 6'd19, S_RD1 = 6'd20,
                 S_EX = 6'd21,   S_WR = 6'd22,  S_POP2 = 6'd23,
                 S_RT0 = 6'd24,  S_RT1 = 6'd25, S_RT2 = 6'd26, S_RT3 = 6'd27,
                 S_MX = 6'd28,   S_MC0 = 6'd29, S_MC1 = 6'd30, S_MC2 = 6'd31, S_DV = 6'd32;

// read kinds / write kinds of an opcode
localparam [2:0] RD_NONE = 3'd0, RD_DIR = 3'd1, RD_IND = 3'd2, RD_REG = 3'd3, RD_STK = 3'd4, RD_BIT = 3'd5;
localparam [2:0] WR_NONE = 3'd0, WR_EA = 3'd1, WR_B1 = 3'd2, WR_B2 = 3'd3, WR_PTR = 3'd4, WR_REG = 3'd5, WR_SP = 3'd6;

// UART states (MAME serial_state)
localparam [3:0] SIO_IDLE = 4'd0, SIO_START_LE = 4'd1, SIO_START = 4'd2, SIO_DATA0 = 4'd3, SIO_DATA7 = 4'd10,
                 SIO_DATA8 = 4'd11, SIO_STOP = 4'd12;

// ---------------------------------------------------------------------------------------------------------------
// state
// ---------------------------------------------------------------------------------------------------------------
logic [5:0]  st;
logic [15:0] pc;
logic [7:0]  op, b1, b2, t, ptr, ea;
logic        ea_ind;
logic [15:0] tgt;
logic [7:0]  wd;
logic [2:0]  cyc_left;
logic [3:0]  phase;
logic [1:0]  pend;
logic        last_tick, t1ovf, irq_ent;
logic [4:0]  pre5, delayed;
logic [2:0]  irq_src;
logic [1:0]  act;
logic        lastjb0, lastjb1;
logic [15:0] jbfall;
logic [3:0]  dv_cnt;
logic [7:0]  dv_a, dv_r;

// SFRs
logic [7:0]  acc, breg, sp, dpl, dph, p0, p1, p2, p3, tcon, tmod, tl0, th0, tl1, th1, scon, sbuf, ie, ip, pcon;
logic        cy, ac, f0, ov, f1;
logic [1:0]  rs;
initial sbuf = 8'd0;                              // power-up value (MAME device_start); a reset leaves it alone
logic [7:0]  t0_cnt, t1_cnt;
logic        ls_i0, ls_i1, ls_t0, ls_t1;     // MAME m_last_line_state: 1 = line asserted = pin low

// UART
logic [7:0]  u_dout, u_din;
logic [3:0]  u_txbit, u_rxbit;
logic        u_txd, u_rxb8, u_smod;
logic [4:0]  u_txclk, u_rxclk;

wire         par = ^acc;
wire [7:0]   psw = {cy, ac, f0, rs, ov, f1, par};

// ---------------------------------------------------------------------------------------------------------------
// opcode decode (combinational from op, stable for the whole instruction)
// ---------------------------------------------------------------------------------------------------------------
wire [1:0] len_m1 = LEN_TAB[{op, 1'b0} +: 2];
wire [2:0] cyc    = CYC_TAB[({2'b00, op} * 10'd3) +: 3];
logic        a_ri, a_rwm;
logic [2:0]  a_rd, a_wr;

always_comb begin
    a_ri = 1'b0; a_rd = RD_NONE; a_wr = WR_NONE; a_rwm = 1'b0;
    casez (op)
        // INC / DEC
        8'b000?_0101: begin a_rd = RD_DIR; a_wr = WR_EA; a_rwm = 1'b1; end
        8'b000?_011?: begin a_ri = 1'b1; a_rd = RD_IND; a_wr = WR_EA; end
        8'b000?_1???: begin a_rd = RD_REG; a_wr = WR_EA; end
        8'h10:        begin a_rd = RD_BIT; a_wr = WR_EA; a_rwm = 1'b1; end          // JBC
        8'h20, 8'h30: a_rd = RD_BIT;                                                 // JB / JNB
        // ADD / ADDC / SUBB
        8'b001?_0101, 8'b1001_0101: a_rd = RD_DIR;
        8'b001?_011?, 8'b1001_011?: begin a_ri = 1'b1; a_rd = RD_IND; end
        8'b001?_1???, 8'b1001_1???: a_rd = RD_REG;
        // row 7
        8'h75: a_wr = WR_B1;
        8'h76, 8'h77: begin a_ri = 1'b1; a_wr = WR_PTR; end
        8'b0111_1???: a_wr = WR_REG;
        // ORL / ANL / XRL (A,x and dir,x)
        8'h72, 8'hA0, 8'h82, 8'hB0, 8'hA2: a_rd = RD_BIT;                            // ORL C,bit  ORL C,/bit  ANL C,bit  ANL C,/bit  MOV C,bit
        8'h92, 8'hB2, 8'hC2, 8'hD2: begin a_rd = RD_BIT; a_wr = WR_EA; a_rwm = 1'b1; end
        8'b010?_001?, 8'b0110_001?: begin a_rd = RD_DIR; a_wr = WR_EA; a_rwm = 1'b1; end   // ORL / ANL / XRL dir,A and dir,#
        8'b010?_0101, 8'b0110_0101: a_rd = RD_DIR;
        8'b010?_011?, 8'b0110_011?: begin a_ri = 1'b1; a_rd = RD_IND; end
        8'b010?_1???, 8'b0110_1???: a_rd = RD_REG;
        8'h85: begin a_rd = RD_DIR; a_wr = WR_B2; end
        8'h86, 8'h87: begin a_ri = 1'b1; a_rd = RD_IND; a_wr = WR_B1; end
        8'b1000_1???: begin a_rd = RD_REG; a_wr = WR_B1; end
        8'hA6, 8'hA7: begin a_ri = 1'b1; a_rd = RD_DIR; a_wr = WR_PTR; end
        8'b1010_1???: begin a_rd = RD_DIR; a_wr = WR_REG; end
        // CJNE
        8'hB5: a_rd = RD_DIR;
        8'hB6, 8'hB7: begin a_ri = 1'b1; a_rd = RD_IND; end
        8'b1011_1???: a_rd = RD_REG;
        // PUSH / POP / XCH
        8'hC0: begin a_rd = RD_DIR; a_wr = WR_SP; end
        8'hD0: begin a_rd = RD_STK; a_wr = WR_B1; end
        8'hC5: begin a_rd = RD_DIR; a_wr = WR_EA; end
        8'hC6, 8'hC7, 8'hD6, 8'hD7: begin a_ri = 1'b1; a_rd = RD_IND; a_wr = WR_EA; end
        8'b1100_1???: begin a_rd = RD_REG; a_wr = WR_EA; end
        8'hD5: begin a_rd = RD_DIR; a_wr = WR_EA; a_rwm = 1'b1; end                  // DJNZ dir
        8'b1101_1???: begin a_rd = RD_REG; a_wr = WR_EA; end                         // DJNZ Rn
        // MOVX / MOV A,x / MOV x,A
        8'hE2, 8'hE3, 8'hF2, 8'hF3: a_ri = 1'b1;
        8'hE5: a_rd = RD_DIR;
        8'hE6, 8'hE7: begin a_ri = 1'b1; a_rd = RD_IND; end
        8'b1110_1???: a_rd = RD_REG;
        8'hF5: a_wr = WR_B1;
        8'hF6, 8'hF7: begin a_ri = 1'b1; a_wr = WR_PTR; end
        8'b1111_1???: a_wr = WR_REG;
        default: ;
    endcase
end

// ---------------------------------------------------------------------------------------------------------------
// helper wires
// ---------------------------------------------------------------------------------------------------------------
wire [7:0]  bitbyte = b1[7] ? {b1[7:3], 3'b000} : {4'b0010, b1[6:3]};
wire [7:0]  bmask   = 8'd1 << b1[2:0];
wire        bitv    = |(t & bmask);
wire        rel2    = (op == 8'h10) || (op == 8'h20) || (op == 8'h30) || (op == 8'hD5) || ((op[7:4] == 4'hB) && (op[3:2] != 2'b00));
wire [7:0]  rel     = rel2 ? b2 : b1;
wire [15:0] rel_tgt = pc + {{8{rel[7]}}, rel};
wire [15:0] aj_tgt  = {pc[15:11], op[7:5], b1};
wire [7:0]  s_op    = (op[3:0] == 4'h4) ? b1 : t;
wire [7:0]  spp     = sp + 8'd1;
wire [2:0]  txi     = u_txbit[2:0] - 3'd3;     // data bit index of the UART tx state (DATA0 = 3)
wire [2:0]  rxi     = u_rxbit[2:0] - 3'd3;

// arithmetic
wire        is_sub  = (op[7:4] == 4'h9);
wire        cin     = (op[7:4] == 4'h2) ? 1'b0 : cy;
wire [8:0]  sum     = {1'b0, acc} + {1'b0, s_op} + {8'd0, cin};
wire        ac_add  = acc[4] ^ s_op[4] ^ sum[4];            // carry into bit 4
wire        ov_add  = (acc[7] == s_op[7]) && (sum[7] != acc[7]);
wire [8:0]  sbc     = {1'b0, s_op} + {8'd0, cin};
wire        cy_sub  = ({1'b0, acc} < sbc);
wire        ac_sub  = ({1'b0, acc[3:0]} < ({1'b0, s_op[3:0]} + {4'd0, cin}));
wire [7:0]  diff    = acc - s_op - {7'd0, cin};
wire        s8_7    = s_op[7] ^ (cin & (&s_op[6:0]));       // bit 7 of (data + c), MAME's (s8)(data + c)
wire        ov_sub  = (acc[7] != s8_7) && (diff[7] != acc[7]);
wire [8:0]  da1     = {1'b0, acc} + ((ac || (acc[3:0] > 4'd9)) ? 9'd6 : 9'd0);
wire        da_c    = cy || (da1[7:4] > 4'd9) || da1[8];
wire [8:0]  da2     = da1 + (da_c ? 9'h60 : 9'd0);
wire [15:0] mul_r   = {8'd0, acc} * {8'd0, breg};
wire [7:0]  cj_l    = ((op == 8'hB4) || (op == 8'hB5)) ? acc : t;
wire [7:0]  cj_r    = (op == 8'hB5) ? t : b1;

// ---------------------------------------------------------------------------------------------------------------
// IRAM
// ---------------------------------------------------------------------------------------------------------------
(* ramstyle = "M10K, no_rw_check" *) logic [7:0] iram [0:127];
logic [7:0]  iram_q;
logic [6:0]  ra, iram_wa;
logic [7:0]  iram_wd;
logic        iram_we;
logic [6:0]  por_a = 7'd0;
logic [7:0]  rd_addr, waddr;
logic        w_ind;

always_comb begin
    case (a_rd)
        RD_DIR:  rd_addr = b1;
        RD_IND:  rd_addr = ptr;
        RD_REG:  rd_addr = {3'b000, rs, op[2:0]};
        RD_STK:  rd_addr = sp;
        RD_BIT:  rd_addr = bitbyte;
        default: rd_addr = 8'd0;
    endcase
    case (a_wr)
        WR_B1:   waddr = b1;
        WR_B2:   waddr = b2;
        WR_PTR:  waddr = ptr;
        WR_REG:  waddr = {3'b000, rs, op[2:0]};
        WR_SP:   waddr = sp;
        default: waddr = ea;
    endcase
    w_ind = (a_wr == WR_PTR) || (a_wr == WR_SP) || ((a_wr == WR_EA) && ea_ind);

    case (st)
        S_RI0:          ra = {2'b00, rs, 2'b00, op[0]};
        S_RD0:          ra = rd_addr[6:0];
        S_RT0, S_RT2:   ra = sp[6:0];
        default:        ra = 7'd0;
    endcase

    iram_we = 1'b0; iram_wa = 7'd0; iram_wd = 8'd0;
    case (st)
        S_WR:  begin iram_we = ~waddr[7]; iram_wa = waddr[6:0]; iram_wd = wd; end
        S_PU0: begin iram_we = ~spp[7];   iram_wa = spp[6:0];   iram_wd = pc[7:0]; end
        S_PU1: begin iram_we = ~spp[7];   iram_wa = spp[6:0];   iram_wd = pc[15:8]; end
        default: ;
    endcase
end

always_ff @(posedge clk) begin
    if (por) begin iram[por_a] <= 8'd0; por_a <= por_a + 7'd1; end
    else if (iram_we) iram[iram_wa] <= iram_wd;
    iram_q <= iram[ra];
end

// ---------------------------------------------------------------------------------------------------------------
// SFR read mux (address = ea, registered at RD0)
// ---------------------------------------------------------------------------------------------------------------
logic [7:0] sfr_q;
wire        rwm = a_rwm;
always_comb begin
    case (ea)
        8'h80:   sfr_q = rwm ? p0 : (p0 & p0_i);
        8'h81:   sfr_q = sp;
        8'h82:   sfr_q = dpl;
        8'h83:   sfr_q = dph;
        8'h87:   sfr_q = pcon;
        8'h88:   sfr_q = tcon;
        8'h89:   sfr_q = tmod;
        8'h8A:   sfr_q = tl0;
        8'h8B:   sfr_q = tl1;
        8'h8C:   sfr_q = th0;
        8'h8D:   sfr_q = th1;
        8'h90:   sfr_q = rwm ? p1 : (p1 & p1_i);
        8'h98:   sfr_q = scon;
        8'h99:   sfr_q = sbuf;
        8'hA0:   sfr_q = rwm ? p2 : (p2 & p2_i);
        8'hA8:   sfr_q = ie;
        8'hB0:   sfr_q = rwm ? p3 : (p3 & p3_i & ~{2'b00, ls_t1, ls_t0, ls_i1, ls_i0, 2'b00});
        8'hB8:   sfr_q = ip;
        8'hD0:   sfr_q = psw;
        8'hE0:   sfr_q = acc;
        8'hF0:   sfr_q = breg;
        default: sfr_q = 8'd0;
    endcase
end
wire [7:0] rd_val  = ea[7] ? (ea_ind ? 8'd0 : sfr_q) : iram_q;
wire [7:0] stk_val = sp[7] ? 8'd0 : iram_q;

// ---------------------------------------------------------------------------------------------------------------
// interrupt poll (MAME check_irqs)
// ---------------------------------------------------------------------------------------------------------------
wire [4:0] pend5 = {scon[1] | scon[0], tcon[7], tcon[3], tcon[5], tcon[1]};
wire [4:0] ints  = pend5 & (ie[7] ? ie[4:0] : 5'd0) & ~delayed;
wire [4:0] hp    = ints & ip[4:0];
wire [3:0] lp    = ints[3:0] & ~ip[3:0];
wire       req_prio = |hp;
wire [3:0] sel   = req_prio ? hp[3:0] : lp;
wire [2:0] sel_i = sel[0] ? 3'd0 : sel[1] ? 3'd1 : sel[2] ? 3'd2 : sel[3] ? 3'd3 : 3'd4;
wire       take  = (|ints) && (req_prio ? ~act[1] : (act == 2'b00));

// ---------------------------------------------------------------------------------------------------------------
// input line events (pin falling edge = MAME 0->1 line transition), sampled every clk
// ---------------------------------------------------------------------------------------------------------------
wire [3:0] cur_ln   = ~{p3_i[5], p3_i[4], p3_i[3], p3_i[2]};         // {t1, t0, int1, int0}
wire [3:0] ev_as    = cur_ln & ~{ls_t1, ls_t0, ls_i1, ls_i0};
wire [1:0] ev_cl    = ~cur_ln[1:0] & {ls_i1, ls_i0};
wire       run0     = tcon[4] && !(tmod[3] && ls_i0);                  // MAME timer_running(0)
wire       run1     = tcon[6] && !(tmod[7] && ls_i1);

// ---------------------------------------------------------------------------------------------------------------
// timers (MAME update_timer_t0 / update_timer_t1, one tick)
// ---------------------------------------------------------------------------------------------------------------
logic [7:0]  n_tl0, n_th0, n_tl1, n_th1;
logic        n_tf0, n_tf1, n_t1ovf, take0, take1;
logic [8:0]  d0, d1;
logic [13:0] s13_0, s13_1;
logic [16:0] s16_0, s16_1;
logic [8:0]  s8_0, s8_1;
logic [7:0]  s8r_0, s8r_1;
logic [8:0]  s8h;
logic        ovf1;

always_comb begin
    n_tl0 = tl0; n_th0 = th0; n_tl1 = tl1; n_th1 = th1; n_tf0 = 1'b0; n_tf1 = 1'b0; n_t1ovf = 1'b0;
    take0 = 1'b0; take1 = 1'b0; ovf1 = 1'b0;
    d0 = tmod[2] ? {1'b0, t0_cnt} : 9'd1;
    if (tmod[3] && ls_i0) d0 = 9'd0;
    d1 = tmod[6] ? {1'b0, t1_cnt} : 9'd1;
    if (tmod[7] && ls_i1) d1 = 9'd0;
    s13_0 = {1'b0, th0, tl0[4:0]} + {5'd0, d0};
    s16_0 = {1'b0, th0, tl0} + {8'd0, d0};
    s8_0  = {1'b0, tl0} + d0;
    s8r_0 = s8_0[7:0] + th0;
    s13_1 = {1'b0, th1, tl1[4:0]} + {5'd0, d1};
    s16_1 = {1'b0, th1, tl1} + {8'd0, d1};
    s8_1  = {1'b0, tl1} + d1;
    s8r_1 = s8_1[7:0] + th1;
    s8h   = {1'b0, th0} + 9'd1;

    // timer 0
    if (tcon[4]) begin
        take0 = 1'b1;
        case (tmod[1:0])
            2'd0: begin n_tf0 = s13_0[13]; n_th0 = s13_0[12:5]; n_tl0 = {3'b000, s13_0[4:0]}; end
            2'd1: begin n_tf0 = s16_0[16]; n_th0 = s16_0[15:8]; n_tl0 = s16_0[7:0]; end
            2'd2: begin n_tf0 = s8_0[8]; n_tl0 = s8_0[8] ? s8r_0 : s8_0[7:0]; end
            default: begin n_tf0 = s8_0[8]; n_tl0 = s8_0[7:0]; end
        endcase
    end
    if (tcon[6] && (tmod[1:0] == 2'd3)) begin           // split timer: TH0 runs on TR1
        n_th0 = s8h[7:0];
        if (s8h[8]) n_tf1 = 1'b1;
    end

    // timer 1
    if (tmod[1:0] != 2'd3) begin
        if (tcon[6]) begin
            take1 = 1'b1;
            case (tmod[5:4])
                2'd0: begin ovf1 = s13_1[13]; n_th1 = s13_1[12:5]; n_tl1 = {3'b000, s13_1[4:0]}; end
                2'd1: begin ovf1 = s16_1[16]; n_th1 = s16_1[15:8]; n_tl1 = s16_1[7:0]; end
                2'd2: begin ovf1 = s8_1[8]; n_tl1 = s8_1[8] ? s8r_1 : s8_1[7:0]; end
                default: ;
            endcase
            if (ovf1) begin n_tf1 = 1'b1; n_t1ovf = 1'b1; end
        end
    end else begin                                      // T0 in mode 3: T1 free-runs as a timer, no TF1
        take1 = 1'b1;
        s13_1 = {1'b0, th1, tl1[4:0]} + 14'd1;
        s16_1 = {1'b0, th1, tl1} + 17'd1;
        s8_1  = {1'b0, tl1} + 9'd1;
        s8r_1 = s8_1[7:0] + th1;
        case (tmod[5:4])
            2'd0: begin ovf1 = s13_1[13]; n_th1 = s13_1[12:5]; n_tl1 = {3'b000, s13_1[4:0]}; end
            2'd1: begin ovf1 = s16_1[16]; n_th1 = s16_1[15:8]; n_tl1 = s16_1[7:0]; end
            2'd2: begin ovf1 = s8_1[8]; n_tl1 = s8_1[8] ? s8r_1 : s8_1[7:0]; end
            default: ;
        endcase
        if (ovf1) n_t1ovf = 1'b1;
    end
end

// ---------------------------------------------------------------------------------------------------------------
// serial port (MAME transmit_receive(source); source 1 = timer 1 overflow, 0 = every machine cycle)
// ---------------------------------------------------------------------------------------------------------------
wire        ser_src = (st == S_TK1);
wire [1:0]  s_mode  = {scon[7], scon[6]};
logic [7:0] n_dout, n_din, n_sbuf, n_p3, p3_evv;
logic [3:0] n_txbit, n_rxbit;
logic       n_txd, n_rxb8, n_smod, n_ti, n_ri, n_rb8, p3_ev, s_skip, s_data, tx_call, tx_val;
logic [4:0] n_txclk, n_rxclk;

always_comb begin
    n_dout = u_dout; n_din = u_din; n_sbuf = sbuf; n_p3 = p3; p3_evv = p3;
    n_txbit = u_txbit; n_rxbit = u_rxbit; n_txd = u_txd; n_rxb8 = u_rxb8; n_smod = u_smod;
    n_ti = scon[1]; n_ri = scon[0]; n_rb8 = scon[2];
    n_txclk = u_txclk; n_rxclk = u_rxclk;
    p3_ev = 1'b0; s_skip = 1'b0; s_data = p3_i[0]; tx_call = 1'b0; tx_val = 1'b0;

    if (ser_src) n_smod = ~pcon[7] & ~u_smod;       // (smod_div + 1) & !SMOD

    case (s_mode)
        2'd0: begin                                  // 8 bit shifter: only the per-machine-cycle call does anything
            if (!ser_src) begin
                case (u_txbit)
                    SIO_START: begin n_p3 = p3 | 8'h03; p3_ev = 1'b1; p3_evv = n_p3; n_txbit = SIO_DATA0; end
                    SIO_STOP: begin n_p3 = p3 | 8'h03; p3_ev = 1'b1; p3_evv = n_p3; n_txbit = SIO_IDLE; end
                    default: begin
                        if (u_txbit >= SIO_DATA0 && u_txbit <= SIO_DATA7) begin
                            n_p3 = {p3[7:2], 1'b0, u_dout[txi]};
                            p3_ev = 1'b1; p3_evv = n_p3;
                            if (u_txbit == SIO_DATA7) begin n_ti = 1'b1; n_txbit = SIO_STOP; end
                            else n_txbit = u_txbit + 4'd1;
                        end
                    end
                endcase
            end
            s_skip = 1'b1;
        end
        2'd1, 2'd3: if (ser_src) begin
            n_txclk = u_txclk + {4'd0, ~n_smod};
            n_rxclk = u_rxclk + {4'd0, ~n_smod};
        end
        default: if (!ser_src) begin                  // mode 2
            n_rxclk = u_rxclk + (pcon[7] ? 5'd6 : 5'd3);
            n_txclk = u_txclk + (pcon[7] ? 5'd6 : 5'd3);
        end
    endcase

    if (!s_skip) begin
        // transmit
        if (n_txclk >= 5'd16) begin
            n_txclk = {1'b0, n_txclk[3:0]};
            case (u_txbit)
                SIO_IDLE:  begin tx_call = 1'b1; tx_val = 1'b1; end
                SIO_START: begin tx_call = 1'b1; tx_val = 1'b0; n_txbit = SIO_DATA0; end
                SIO_DATA8: begin tx_call = 1'b1; tx_val = scon[3]; n_txbit = SIO_STOP; end
                SIO_STOP:  begin tx_call = 1'b1; tx_val = 1'b1; n_ti = 1'b1; n_txbit = SIO_IDLE; end
                default: begin
                    if (u_txbit >= SIO_DATA0 && u_txbit <= SIO_DATA7) begin
                        tx_call = 1'b1; tx_val = u_dout[txi];
                        if (s_mode == 2'd1 && u_txbit == SIO_DATA7) n_txbit = SIO_STOP;
                        else n_txbit = u_txbit + 4'd1;
                    end
                end
            endcase
            if (tx_call && (u_txd != tx_val)) begin       // MAME transmit(state)
                n_txd = tx_val;
                if (p3[1]) begin p3_ev = 1'b1; p3_evv = tx_val ? p3 : (p3 & 8'hFD); end
            end
        end
        // receive
        if (n_rxclk >= 5'd16 || u_rxbit < SIO_START) begin
            n_rxclk = {1'b0, n_rxclk[3:0]};
            if (scon[4]) begin
                case (u_rxbit)
                    SIO_IDLE:     if (s_data) n_rxbit = SIO_START_LE;
                    SIO_START_LE: if (!s_data) begin n_rxbit = SIO_START; n_rxclk = 5'd8; end
                    SIO_START:    if (!s_data) begin n_din = 8'd0; n_rxbit = SIO_DATA0; end
                                  else n_rxbit = SIO_START_LE;
                    SIO_DATA8:    begin n_rxb8 = s_data; n_rxbit = SIO_STOP; end
                    SIO_STOP: begin
                        if (!scon[0]) begin
                            if (s_mode == 2'd1) begin
                                n_sbuf = u_din;
                                if (!scon[5]) begin n_rb8 = s_data; n_ri = 1'b1; end
                                else if (s_data) n_ri = 1'b1;
                            end else begin
                                n_sbuf = u_din;
                                n_rb8 = u_rxb8;
                                if (!scon[5] || u_rxb8) n_ri = 1'b1;
                            end
                        end
                        n_rxbit = s_data ? SIO_START_LE : SIO_IDLE;
                    end
                    default: begin
                        if (u_rxbit >= SIO_DATA0 && u_rxbit <= SIO_DATA7) begin
                            if (s_data) n_din[rxi] = 1'b1;
                            if (s_mode == 2'd1 && u_rxbit == SIO_DATA7) n_rxbit = SIO_STOP;
                            else n_rxbit = u_rxbit + 4'd1;
                        end
                    end
                endcase
            end
        end
    end
end

// ---------------------------------------------------------------------------------------------------------------
// outputs
// ---------------------------------------------------------------------------------------------------------------
assign p0_o = p0;
assign p1_o = p1;
assign p2_o = p2;
assign x_a  = op[1] ? {p2, ptr} : {dph, dpl};
assign x_do = acc;
assign x_rd = (st == S_MX) && !op[4];
assign x_wr = (st == S_MX) &&  op[4];

wire tick_acc = (st == S_BURN) && (pend != 2'd0);
wire wrap     = osc_ce && (phase == 4'd11);
wire pend_inc = wrap && (st != S_MX) && (pend != 2'd3);

// ---------------------------------------------------------------------------------------------------------------
// main sequencer
// ---------------------------------------------------------------------------------------------------------------
always_ff @(posedge clk) begin
    p_wr <= 4'b0000;
    if (rst || por) begin
        st <= S_POLL0; pc <= 16'd0; cyc_left <= 3'd0; phase <= 4'd0; pend <= 2'd0;
        act <= 2'd0; delayed <= 5'd0; pre5 <= 5'd0; last_tick <= 1'b0; t1ovf <= 1'b0; irq_ent <= 1'b0; irq_src <= 3'd0;
        lastjb0 <= 1'b0; lastjb1 <= 1'b0; jbfall <= 16'd0;
        acc <= 8'd0; breg <= 8'd0; sp <= 8'd7; dpl <= 8'd0; dph <= 8'd0;
        cy <= 1'b0; ac <= 1'b0; f0 <= 1'b0; ov <= 1'b0; f1 <= 1'b0; rs <= 2'd0;
        p0 <= 8'hFF; p1 <= 8'hFF; p2 <= 8'hFF; p3 <= 8'hFF; p3_o <= 8'hFF;
        tcon <= 8'd0; tmod <= 8'd0; tl0 <= 8'd0; th0 <= 8'd0; tl1 <= 8'd0; th1 <= 8'd0;
        scon <= 8'd0; ie <= 8'd0; ip <= 8'd0; pcon <= 8'd0;     // SBUF (receive buffer) is not reset: MAME clears it in device_start only
        t0_cnt <= 8'd0; t1_cnt <= 8'd0; ls_i0 <= 1'b0; ls_i1 <= 1'b0; ls_t0 <= 1'b0; ls_t1 <= 1'b0;
        u_dout <= 8'd0; u_din <= 8'd0; u_txbit <= SIO_IDLE; u_rxbit <= SIO_IDLE; u_txd <= 1'b1; u_rxb8 <= 1'b0;
        u_smod <= 1'b0; u_txclk <= 5'd0; u_rxclk <= 5'd0;
        ea_ind <= 1'b0;
        rom_a <= 16'd0; op <= 8'd0; b1 <= 8'd0; b2 <= 8'd0; t <= 8'd0; ptr <= 8'd0; ea <= 8'd0; tgt <= 16'd0; wd <= 8'd0;
        dv_cnt <= 4'd0; dv_a <= 8'd0; dv_r <= 8'd0;
    end else begin
        // ---- oscillator divider: one machine-cycle tick per 12 osc_ce, queued while the engine is busy ----
        if (osc_ce) phase <= (phase == 4'd11) ? 4'd0 : phase + 4'd1;
        pend <= pend + {1'b0, pend_inc} - {1'b0, tick_acc};
        case (st)
            // ============================ machine-cycle tick processing ============================
            S_BURN: if (tick_acc) st <= S_TK0;
            S_TK0: begin
                last_tick <= (cyc_left == 3'd1);
                pre5    <= pend5;
                cyc_left  <= cyc_left - 3'd1;
                tl0 <= n_tl0; th0 <= n_th0; tl1 <= n_tl1; th1 <= n_th1;
                if (n_tf0) tcon[5] <= 1'b1;
                if (n_tf1) tcon[7] <= 1'b1;
                if (take0) t0_cnt <= 8'd0;
                if (take1) t1_cnt <= 8'd0;
                t1ovf <= n_t1ovf;
                st <= S_TK1;
            end
            S_TK1: st <= S_TK2;
            S_TK2: st <= S_TK3;
            S_TK3: begin
                if (last_tick) delayed <= delayed | (pend5 & ~pre5);
                st <= (cyc_left == 3'd0) ? S_POLL0 : S_BURN;
            end

            // ============================ interrupt poll ============================
            S_POLL0: st <= S_POLL1;           // retire point: the state is the architectural state after the step
            S_POLL1: st <= S_POLL2;
            S_POLL2: st <= S_POLL3;
            S_POLL3: begin
                delayed <= 5'd0;
                cyc_left <= 3'd0;
                irq_ent <= 1'b0;
                st <= S_F0;
                if (take) begin
                    irq_ent  <= 1'b1;
                    irq_src  <= sel_i;
                    act      <= act | (req_prio ? 2'b10 : 2'b01);
                    cyc_left <= 3'd2;
                    tgt      <= {8'd0, 2'b00, sel_i, 3'b011};
                    if ((sel_i == 3'd0 && lastjb0) || (sel_i == 3'd2 && lastjb1)) pc <= jbfall;   // MAME JB-INTx latency hack
                    st <= S_PU0;
                end
            end
            S_PU0: begin
                sp <= spp;
                st <= S_PU1;
            end
            S_PU1: begin
                sp <= spp;
                pc <= tgt;
                if (irq_ent) begin
                    irq_ent <= 1'b0;
                    case (irq_src)
                        3'd0: if (tcon[0]) tcon[1] <= 1'b0;
                        3'd1: tcon[5] <= 1'b0;
                        3'd2: if (tcon[2]) tcon[3] <= 1'b0;
                        3'd3: tcon[7] <= 1'b0;
                        default: ;
                    endcase
                    st <= S_F0;
                end else st <= S_BURN;
            end

            // ============================ fetch ============================
            S_F0: begin rom_a <= pc;              st <= S_F1; end
            S_F1: begin rom_a <= pc + 16'd1;      st <= S_F2; end
            S_F2: begin rom_a <= pc + 16'd2; op <= rom_d; st <= S_F3; end
            S_F3: begin b1 <= rom_d;              st <= S_F4; end
            S_F4: begin b2 <= rom_d;              st <= S_DEC; end
            S_DEC: begin
                pc <= pc + {14'd0, len_m1} + 16'd1;
                cyc_left <= cyc_left + cyc;
                lastjb0 <= (op == 8'h20) && (b1 == 8'hB2);
                lastjb1 <= (op == 8'h20) && (b1 == 8'hB3);
                jbfall  <= pc + 16'd3;
                if (op == 8'hC0) sp <= spp;                       // PUSH: SP increments pre5 the source is read
                st <= a_ri ? S_RI0 : (a_rd != RD_NONE) ? S_RD0 : S_EX;
            end
            S_RI0: st <= S_RI1;
            S_RI1: begin ptr <= iram_q; st <= (a_rd != RD_NONE) ? S_RD0 : S_EX; end
            S_RD0: begin ea <= rd_addr; ea_ind <= (a_rd == RD_IND) || (a_rd == RD_STK); st <= S_RD1; end
            S_RD1: begin t <= rd_val; st <= S_EX; end

            // ============================ execute ============================
            S_EX: begin
                st <= (a_wr != WR_NONE) ? S_WR : S_BURN;
                casez (op)
                    8'h00: ;
                    8'b???0_0001: pc <= aj_tgt;                                       // AJMP
                    8'b???1_0001: begin tgt <= aj_tgt; st <= S_PU0; end               // ACALL
                    8'h02: pc <= {b1, b2};                                            // LJMP
                    8'h12: begin tgt <= {b1, b2}; st <= S_PU0; end                    // LCALL
                    8'h03: acc <= {acc[0], acc[7:1]};
                    8'h13: begin acc <= {cy, acc[7:1]}; cy <= acc[0]; end
                    8'h23: acc <= {acc[6:0], acc[7]};
                    8'h33: begin acc <= {acc[6:0], cy}; cy <= acc[7]; end
                    8'h04: acc <= acc + 8'd1;
                    8'h14: acc <= acc - 8'd1;
                    8'b000?_0101, 8'b000?_011?, 8'b000?_1???: wd <= op[4] ? (t - 8'd1) : (t + 8'd1);   // INC / DEC mem
                    8'h10: begin                                                      // JBC
                        wd <= t & ~bmask;
                        if (bitv) pc <= rel_tgt; else st <= S_BURN;
                    end
                    8'h20: if (bitv) pc <= rel_tgt;                                   // JB
                    8'h30: if (!bitv) pc <= rel_tgt;                                  // JNB
                    8'h22: st <= S_RT0;                                               // RET
                    8'h32: begin                                                      // RETI
                        act <= act[1] ? {1'b0, act[0]} : 2'b00;
                        delayed <= 5'h1f;
                        st <= S_RT0;
                    end
                    8'b001?_01??, 8'b001?_1???, 8'b1001_01??, 8'b1001_1???: begin    // ADD ADDC SUBB
                        if (is_sub) begin
                            acc <= diff; cy <= cy_sub; ac <= ac_sub; ov <= ov_sub;
                        end else begin
                            acc <= sum[7:0]; cy <= sum[8]; ac <= ac_add; ov <= ov_add;
                        end
                    end
                    8'h40: if (cy) pc <= rel_tgt;                                     // JC
                    8'h50: if (!cy) pc <= rel_tgt;                                    // JNC
                    8'h60: if (acc == 8'd0) pc <= rel_tgt;                            // JZ
                    8'h70: if (acc != 8'd0) pc <= rel_tgt;                            // JNZ
                    8'h72: cy <= cy | bitv;                                           // ORL C,bit
                    8'h73: pc <= {dph, dpl} + {8'd0, acc};                            // JMP @A+DPTR
                    8'h74: acc <= b1;                                                 // MOV A,#
                    8'h75: wd <= b2;                                                  // MOV dir,#
                    8'h76, 8'h77, 8'b0111_1???: wd <= b1;                             // MOV @Ri,# / Rn,#
                    8'h80: pc <= rel_tgt;                                             // SJMP
                    8'h82: cy <= cy & bitv;                                           // ANL C,bit
                    8'h83, 8'h93: st <= S_MC0;                                        // MOVC
                    8'h84: begin                                                      // DIV
                        cy <= 1'b0;
                        if (breg == 8'd0) ov <= 1'b1;
                        else begin dv_a <= acc; dv_r <= 8'd0; dv_cnt <= 4'd7; st <= S_DV; end
                    end
                    8'h85, 8'h86, 8'h87, 8'b1000_1???: wd <= t;                       // MOV dir,dir / dir,@Ri / dir,Rn
                    8'h90: begin dph <= b1; dpl <= b2; end                            // MOV DPTR,#
                    8'h92: wd <= cy ? (t | bmask) : (t & ~bmask);                     // MOV bit,C
                    8'hA0: cy <= cy | ~bitv;                                          // ORL C,/bit
                    8'hA2: cy <= bitv;                                                // MOV C,bit
                    8'hA3: {dph, dpl} <= {dph, dpl} + 16'd1;                          // INC DPTR
                    8'hA4: begin                                                      // MUL
                        acc <= mul_r[7:0]; breg <= mul_r[15:8]; ov <= mul_r[8]; cy <= 1'b0;
                    end
                    8'hA5: ;                                                          // reserved
                    8'hA6, 8'hA7, 8'b1010_1???: wd <= t;                              // MOV @Ri,dir / Rn,dir
                    8'hB0: cy <= cy & ~bitv;                                          // ANL C,/bit
                    8'hB2: wd <= t ^ bmask;                                           // CPL bit
                    8'hB3: cy <= ~cy;
                    8'b1011_01??, 8'b1011_1???: begin                                 // CJNE
                        if (cj_l != cj_r) pc <= rel_tgt;
                        cy <= (cj_l < cj_r);
                    end
                    8'hC0: wd <= t;                                                   // PUSH
                    8'hC2: wd <= t & ~bmask;                                          // CLR bit
                    8'hC3: cy <= 1'b0;
                    8'hC4: acc <= {acc[3:0], acc[7:4]};                               // SWAP
                    8'hC5, 8'hC6, 8'hC7, 8'b1100_1???: begin acc <= t; wd <= acc; end   // XCH
                    8'hD0: wd <= t;                                                   // POP
                    8'hD2: wd <= t | bmask;                                           // SETB bit
                    8'hD3: cy <= 1'b1;
                    8'hD4: begin acc <= da2[7:0]; if (da2[8]) cy <= 1'b1; end         // DA
                    8'hD5, 8'b1101_1???: begin                                        // DJNZ
                        wd <= t - 8'd1;
                        if ((t - 8'd1) != 8'd0) pc <= rel_tgt;
                    end
                    8'hD6, 8'hD7: begin                                               // XCHD
                        acc <= {acc[7:4], t[3:0]};
                        wd  <= {t[7:4], acc[3:0]};
                    end
                    8'hE0, 8'hE2, 8'hE3, 8'hF0, 8'hF2, 8'hF3: st <= S_MX;            // MOVX
                    8'hE4: acc <= 8'd0;
                    8'hE5, 8'hE6, 8'hE7, 8'b1110_1???: acc <= t;                      // MOV A,x
                    8'hF4: acc <= ~acc;
                    8'hF5, 8'hF6, 8'hF7, 8'b1111_1???: wd <= acc;                     // MOV x,A
                    8'b010?_001?, 8'b0110_001?: begin                                 // ORL / ANL / XRL dir,A and dir,#
                        case (op[5:4])
                            2'd0:    wd <= op[0] ? (t | b2) : (t | acc);
                            2'd1:    wd <= op[0] ? (t & b2) : (t & acc);
                            default: wd <= op[0] ? (t ^ b2) : (t ^ acc);
                        endcase
                    end
                    8'b010?_01??, 8'b010?_1???, 8'b0110_01??, 8'b0110_1???: begin     // ORL / ANL / XRL A,x
                        case (op[5:4])
                            2'd0:    acc <= acc | s_op;
                            2'd1:    acc <= acc & s_op;
                            default: acc <= acc ^ s_op;
                        endcase
                    end
                    default: ;
                endcase
            end

            // ============================ write back ============================
            S_WR: begin
                st <= (op == 8'hD0) ? S_POP2 : S_BURN;
                if (waddr[7] && !w_ind) begin
                    case (waddr)
                        8'h80: begin p0 <= wd; p_wr[0] <= 1'b1; end
                        8'h81: sp <= wd;
                        8'h82: dpl <= wd;
                        8'h83: dph <= wd;
                        8'h87: pcon <= wd;
                        8'h88: tcon <= wd;
                        8'h89: tmod <= wd;
                        8'h8A: tl0 <= wd;
                        8'h8B: tl1 <= wd;
                        8'h8C: th0 <= wd;
                        8'h8D: th1 <= wd;
                        8'h90: begin p1 <= wd; p_wr[1] <= 1'b1; end
                        8'h98: begin scon <= wd; if (!scon[4] && wd[4]) u_rxbit <= SIO_IDLE; end
                        8'h99: begin u_dout <= wd; u_txbit <= SIO_START; end
                        8'hA0: begin p2 <= wd; p_wr[2] <= 1'b1; end
                        8'hA8: begin ie <= wd; delayed <= 5'h1f; end
                        8'hB0: begin p3 <= wd; p3_o <= u_txd ? wd : (wd & 8'hFD); p_wr[3] <= 1'b1; end
                        8'hB8: begin ip <= wd; delayed <= 5'h1f; end
                        8'hD0: begin cy <= wd[7]; ac <= wd[6]; f0 <= wd[5]; rs <= wd[4:3]; ov <= wd[2]; f1 <= wd[1]; end
                        8'hE0: acc <= wd;
                        8'hF0: breg <= wd;
                        default: ;
                    endcase
                end
            end
            S_POP2: begin sp <= sp - 8'd1; st <= S_BURN; end

            // ============================ RET / RETI ============================
            S_RT0: st <= S_RT1;
            S_RT1: begin tgt[15:8] <= stk_val; sp <= sp - 8'd1; st <= S_RT2; end
            S_RT2: st <= S_RT3;
            S_RT3: begin pc <= {tgt[15:8], stk_val}; sp <= sp - 8'd1; st <= S_BURN; end

            // ============================ MOVX / MOVC / DIV ============================
            S_MX: if (x_ack) begin
                if (!op[4]) acc <= x_di;
                st <= S_BURN;
            end
            S_MC0: begin rom_a <= {8'd0, acc} + ((op == 8'h93) ? {dph, dpl} : pc); st <= S_MC1; end
            S_MC1: st <= S_MC2;
            S_MC2: begin acc <= rom_d; st <= S_BURN; end
            S_DV: begin
                dv_cnt <= dv_cnt - 4'd1;
                if ({dv_r, dv_a[7]} >= {1'b0, breg}) begin
                    dv_r <= {dv_r[6:0], dv_a[7]} - breg;
                    dv_a <= {dv_a[6:0], 1'b1};
                end else begin
                    dv_r <= {dv_r[6:0], dv_a[7]};
                    dv_a <= {dv_a[6:0], 1'b0};
                end
                if (dv_cnt == 4'd0) begin
                    acc <= ({dv_r, dv_a[7]} >= {1'b0, breg}) ? {dv_a[6:0], 1'b1} : {dv_a[6:0], 1'b0};
                    breg <= ({dv_r, dv_a[7]} >= {1'b0, breg}) ? ({dv_r[6:0], dv_a[7]} - breg) : {dv_r[6:0], dv_a[7]};
                    ov <= 1'b0;
                    st <= S_BURN;
                end
            end
            default: st <= S_POLL0;
        endcase

        // ---- serial port step (after the timers, MAME order: timer 1 overflow call, then the per-cycle call) ----
        if ((st == S_TK1 && t1ovf) || st == S_TK2) begin
            u_dout <= n_dout; u_din <= n_din; u_txbit <= n_txbit; u_rxbit <= n_rxbit; u_txd <= n_txd;
            u_rxb8 <= n_rxb8; u_smod <= n_smod; u_txclk <= n_txclk; u_rxclk <= n_rxclk;
            sbuf <= n_sbuf; scon[1] <= n_ti; scon[0] <= n_ri; scon[2] <= n_rb8;
            p3 <= n_p3;
            if (p3_ev) begin p3_o <= p3_evv; p_wr[3] <= 1'b1; end
        end

        // ---- external line events (every clk, override the writes above like MAME's execute_set_input) ----
        ls_i0 <= cur_ln[0]; ls_i1 <= cur_ln[1]; ls_t0 <= cur_ln[2]; ls_t1 <= cur_ln[3];
        if (ev_as[0]) tcon[1] <= 1'b1;
        else if (ev_cl[0] && !tcon[0]) tcon[1] <= 1'b0;
        if (ev_as[1]) tcon[3] <= 1'b1;
        else if (ev_cl[1] && !tcon[2]) tcon[3] <= 1'b0;
        if (ev_as[2] && run0) t0_cnt <= (st == S_TK0 && take0) ? 8'd1 : ((t0_cnt == 8'hFF) ? t0_cnt : t0_cnt + 8'd1);
        if (ev_as[3] && run1) t1_cnt <= (st == S_TK0 && take1) ? 8'd1 : ((t1_cnt == 8'hFF) ? t1_cnt : t1_cnt + 8'd1);

    end
end

endmodule
