// SPDX-License-Identifier: GPL-3.0-or-later
// X68000 for Analogue Pocket — save states: the file
//
// x68k_state takes the machine at its clean point and gives it back; this makes the file of it and
// puts a file back. The file (big-endian 16-bit words; W is a word's address, its byte offset / 2):
//
//   W 0000-001F  the header: "X68S", version 2, 0, the file's size, main RAM's size, the FM chip's
//                timing generator (phi1's phase and its cycle counter, 7 bits), the seven disk
//                slots' sizes from the data table (a long each), the game's identity (W 22, a sum of
//                File 1's folder and name: pocket_disk), 0
//   W 0040-00FF  x68k_state's words 0-191: the 68000, the chain
//   W 0100-011F  its words 256-287: the DMAC's store
//   W 0200-02FF  its words 288-543: the floppy's sector buffer
//   W 0800-09FF  the write shadow's 512 words, W 0C00-0DFF their lanes written ({hi, lo})
//   W 1000-11FF  the palettes, E82000-E823FF
//   W 2000-3FFF  SRAM, ED0000-ED3FFF
//   W 4000-43FF  the bitmap: a bit a 1 KB block of the block space, bit 15 of the word first; 1 sent
//   W 4400-      the blocks marked, 1 KB each, in block order
//   anything else in the fixed part is zero.
//
// The block space: block n is the n-th KB of EB0000-EBFFFF (n 0-63: the sprite registers, BG
// control, PCG and BG; only the addresses the machine has are read or written, the rest is zero),
// TVRAM (64-575), GVRAM (576-1087), then main RAM from 000000 to the size SRAM declares (ED0008,
// read at the save, rounded up to a megabyte, at most 12). A block of zeros is left out: a save
// passes over the whole space first (a block's read stops at its first word that isn't zero) and
// the size follows; a load writes the blocks it gets and fills the rest with zeros once the file is in.
//
// THE WAYS IN. Main RAM and the VRAMs by memcont's and the VRAM ports' own port (X68K_top ss_m*),
// at their word addresses there; the I/O window's memories by the bus (ss_b*), at the machine's own
// decode: read with the machine frozen (their RAMs answer with no clock enable), written with a
// clock enable of their own (ss_bce) so nothing else moves; SRAM by its RAM's port. Registers
// the program writes and the bus can't read back are kept by the WRITE SHADOW as the program
// writes them (the slots below), and written again on a load through the bus with the machine
// running, the parts whose state is chained held or overwritten after.
//
// WHOSE FILE. The disks' sizes tell few games apart (most are one disk of the same size), so the header
// carries the game's identity as well, and a file with another's is refused with the rest of the header. On
// a wake the file comes before the Pocket has been asked File 1's name, which is known only once the boot
// ROM is in: there it's checked then, before the machine is let run, and another game's file starts the
// machine again. SRAM goes to the player's .sav, so its words wait in spare SDRAM until that check. A file
// with no identity (0: made where the Pocket gave no name) is taken on the sizes alone.
//
// A LOAD. The header's first 24 words checked as they come (the magic, the version, the sizes, the
// disks against the data table, the identity); if they fit, the machine is taken (x68k_state's load: frozen, the
// CPU in its reset), a main RAM clear under way is given up, pocket_disk drops a sector it is
// fetching, and each word goes to its place as it comes. At Savestate Load, with the file whole,
// the blocks left out are filled with zeros and the load is answered; then, once the machine is
// out of its own reset (at a launch, the boot ROM still loading), SRAM is written and it is let run for the replay: its
// reset for 100 us (every register back to its reset value), the shadow written back, the scan-out
// left to settle into the CRTC's mode; then frozen again, and x68k_state's go puts the chain and the
// ports' words back and lets the CPU go.
//
// HOW A LOAD ENDS. Every load gives the machine back. A header that doesn't fit leaves it as it
// was. Once the machine is taken: the file whole at Savestate Load, the load goes on as above; the
// file short or a pair out of order at Savestate Load, or no pair and no Savestate Load for 2 s
// (a Pocket that gave up on the file), the machine starts again (f_abort: its reset, the IPL boots
// afresh); a new file's first pair starts the load again from its header, and if that header
// doesn't fit, the machine starts again. The replay's two waits on the FM chip give up after 1 ms
// and go on, the machine whole but for that chip. dbg_end says which way the last one ended.
//
// This runs on clk40, the machine's clock.

`default_nettype none

module x68k_file (
    input  wire         clk,
    input  wire         rst,                // the machine's reset (launch, Reset Game): the shadow cleared

    // ---- pocket_state, the Pocket's side
    input  wire         f_save,             // pulse: Savestate Start
    output reg          f_ready,            // the file ready to read: f_size its bytes (until the let-go)
    output reg          f_serr,             // the save refused (until the next ask)
    output reg  [23:0]  f_size,
    output wire         f_hvalid,           // the stream: the pair at f_ha
    output wire [31:0]  f_hd,
    output reg  [21:0]  f_ha,
    input  wire         f_pop,
    input  wire         f_seek,             // the stream again from pair f_seek_a
    input  wire [21:0]  f_seek_a,
    input  wire         f_go,               // pulse: the reads are over: let go
    input  wire         f_wr,               // a pair of a file coming in
    input  wire [21:0]  f_wa,
    input  wire [31:0]  f_wd,
    output wire         f_match,            // a load under way (its header fitted), to its let-go
    output reg          f_refused,          // the header didn't fit: the file goes nowhere
    input  wire         f_load,             // pulse: Savestate Load, the file in
    output reg          f_lok,              // the load answered ok (until the next)
    output reg          f_lerr,             // the load refused
    output reg          f_abort,            // pulse: part of a state written: the machine starts again
    output wire         f_busy,             // a save or a load under way: the menu's pause lifted
    output wire         f_idle,             // nothing under way: a save may be asked

    input  wire [146:0] dsize,              // the seven disk slots' sizes from the data table, 21 bits each
    input  wire [15:0]  gid,                // the game's identity, once gid_ok; 0 if the Pocket gave no name
    input  wire         gid_ok,

    // ---- x68k_state
    output reg          e_save,
    output reg          e_load,
    output reg          e_go,
    input  wire [1:0]   e_status,
    output reg  [9:0]   e_addr,
    output reg          e_rd,
    output reg          e_wr,
    output reg  [15:0]  e_di,
    input  wire [15:0]  e_do,

    // ---- X68K_top
    input  wire         sys_ce,             // the machine's enable: its registers take writes on it
    output reg          m_mem,
    output reg  [22:0]  m_a,
    output reg  [15:0]  m_wd,
    output reg          m_rd,
    output reg  [1:0]   m_wr,
    input  wire [15:0]  m_q,
    input  wire         m_ack,
    input  wire         m_free,
    output reg          b_bus,
    output reg          b_ce,
    output reg  [23:0]  b_a,
    output reg  [15:0]  b_wd,
    output reg          b_rd,
    output reg  [1:0]   b_wr,
    input  wire [15:0]  b_q,
    input  wire         b_iowait,
    input  wire         opm_busy,
    input  wire [6:0]   opm_phase,          // the FM chip's timing generator as it runs
    input  wire [23:0]  t_a,                // the bus's writes
    input  wire [15:0]  t_d,
    input  wire [1:0]   t_wr,
    input  wire         t_rd,
    input  wire         m_ready,
    input  wire         scan_ok,
    output reg          ld_run,             // the machine let run under x68k_state's freeze
    output reg          ld_mrst,            // its reset
    output reg          ld_hold,            // vidcont, the sprite engine, the raster copy, the keyboard path held in reset
    output reg          ld_crst,            // the CRTC's chained part held in reset
    output reg          ld_mclr_stop,
    output reg          ld_drop,            // pulse: pocket_disk drops a sector it is fetching

    output reg  [15:0]  dbg_pass,           // the last save's pass, in units of 2^16 clocks (1.6 ms)
    output reg  [15:0]  dbg_marked,         // its blocks marked
    output reg  [7:0]   dbg_state,
    output reg  [9:0]   dbg_fmax,           // the FIFO's most pairs in a load
    output reg  [3:0]   dbg_end             // how the last load or save ended (below); kept through a reset
);

    // dbg_end: 0 none yet, 1 loaded and let go, 2 a header that didn't fit (the machine as it was),
    // 3 short or out of order at Savestate Load, 4 no pair and no Savestate Load for 2 s, 5 a new
    // file's header that didn't fit over a load under way (3-5: the machine started again), 6 the
    // FM chip's busy flag given up on in the replay, 7 its phase given up on (6-7: let go all the
    // same), 8 a save made, 9 a save refused (no clean point)
    localparam [3:0] END_OK = 4'd1, END_REF = 4'd2, END_SHORT = 4'd3, END_QUIET = 4'd4, END_REREF = 4'd5,
                     END_BUSY = 4'd6, END_PHASE = 4'd7, END_SAVED = 4'd8, END_SERR = 4'd9;
    localparam [26:0] CLK_2S = 27'd80000000;
    localparam [27:0] CLK_1MS = 28'd40000;

    // ================================================================ the write shadow's slots
    //   000-017 the CRTC's R00-R23 (E80000-E8002E)      018 E80480, the CRTC's operation port
    //   019-01B the video controller, E82400/E82500/E82600
    //   01C E8E001 (contrast)  01D E8E007 (HRL)  01E E8E00D (SRAM's write enable)
    //   01F E9C001, 020 E9C003, 021 E94005, 022 E94007 (the I/O controller, the floppy's drive control)
    //   030-047 the MFP, E88001-E8802F
    //   051 the SCC's WR1 (channel B: the mouse's interrupt), 052 WR2 (the vector), 059 WR9 (the master
    //   interrupt control), the last two from either channel, by the pointers as the SCC keeps them
    //   060-068 BG control, EB0800-EB0810     06A E82000, 06B E82200: palette 0s, which a reset clears
    //   0E0-0E7 the FM chip's key-on (register 08) by channel, 0E8 its PMD (19 with bit 7)
    //   0E9 the FM chip's address last written
    //   100-1FF the FM chip's registers 00-FF
    // a RAM a lane: the bytes, and whether the program has written each
    reg  [7:0]  sh_dh [0:511];
    reg  [7:0]  sh_dl [0:511];
    reg         sh_vh [0:511];
    reg         sh_vl [0:511];
    reg  [8:0]  shw_a, shr_a;
    reg  [15:0] shw_d;
    reg  [1:0]  shw_be, shw_vbe, shw_v;
    reg  [15:0] shr_d;
    reg  [1:0]  shr_v;
    always @(posedge clk) begin
        if (shw_be[1]) sh_dh[shw_a] <= shw_d[15:8];
        if (shw_be[0]) sh_dl[shw_a] <= shw_d[7:0];
        if (shw_vbe[1]) sh_vh[shw_a] <= shw_v[1];
        if (shw_vbe[0]) sh_vl[shw_a] <= shw_v[0];
        shr_d <= {sh_dh[shr_a], sh_dl[shr_a]};
        shr_v <= {sh_vh[shr_a], sh_vl[shr_a]};
    end

    // ---- the tap: a write is taken once, on the first clock enable of its strobes
    reg        t_act = 1'b0;
    reg  [3:0] scc_no [0:1];
    reg  [1:0] scc_sel = 2'b00, scc_lwr = 2'b00, scc_lrd = 2'b00;
    reg  [7:0] opm_a = 8'd0;
    wire       t_ev  = sys_ce && t_wr != 2'b00 && !t_act;
    wire [1:0] scc_wr = {ta[23:1] == 23'h74C002 && t_wr[0], ta[23:1] == 23'h74C000 && t_wr[0]};
    wire [1:0] scc_rd = {ta[23:1] == 23'h74C002 && t_rd, ta[23:1] == 23'h74C000 && t_rd};
    integer    sc;
    wire [23:0] ta = t_a;
    wire [7:0]  td_lo = t_d[7:0];
    reg  [9:0]  t_slot;                  // bit 9: none
    always @* begin
        t_slot = 10'h200;
        if (ta[23:6] == 18'h3A000 && ta[5:1] < 5'd24)       t_slot = {5'd0, ta[5:1]};
        else if (ta[23:1] == 23'h740240)                    t_slot = 10'h018;
        else if (ta[23:1] == 23'h741200)                    t_slot = 10'h019;
        else if (ta[23:1] == 23'h741280)                    t_slot = 10'h01A;
        else if (ta[23:1] == 23'h741300)                    t_slot = 10'h01B;
        else if (ta[23:1] == 23'h747000)                    t_slot = 10'h01C;
        else if (ta[23:1] == 23'h747003)                    t_slot = 10'h01D;
        else if (ta[23:1] == 23'h747006)                    t_slot = 10'h01E;
        else if (ta[23:1] == 23'h74E000)                    t_slot = 10'h01F;
        else if (ta[23:1] == 23'h74E001)                    t_slot = 10'h020;
        else if (ta[23:1] == 23'h74A002)                    t_slot = 10'h021;
        else if (ta[23:1] == 23'h74A003)                    t_slot = 10'h022;
        else if (ta[23:6] == 18'h3A200 && ta[5:1] < 5'd24)  t_slot = 10'h030 + {5'd0, ta[5:1]};
        else if (ta[23:5] == 19'h75840 && ta[4:1] <= 4'd8)  t_slot = 10'h060 + {6'd0, ta[4:1]};
        else if (ta[23:1] == 23'h741000)                    t_slot = 10'h06A;
        else if (ta[23:1] == 23'h741100)                    t_slot = 10'h06B;
        else if (ta[23:1] == 23'h748000 && t_wr[0])         t_slot = 10'h0E9;   // the FM chip's address
        else if (ta[23:1] == 23'h748001 && t_wr[0])         // its data
            t_slot = (opm_a == 8'h08) ? {7'h1C, td_lo[2:0]} :
                     (opm_a == 8'h19 && td_lo[7]) ? 10'h0E8 : {2'b01, opm_a};
    end

    // ================================================================ the bitmap
    reg  [15:0] bm [0:1023];
    reg  [9:0]  bmw_a, bmr_a;
    reg  [15:0] bmw_d, bmr_q;
    reg         bmw_e;
    always @(posedge clk) begin
        if (bmw_e) bm[bmw_a] <= bmw_d;
        bmr_q <= bm[bmr_a];
    end

    // ================================================================ the FIFO: the stream out, or the file in
    // A pair is written a clock after it's asked (fw_e, fw_a), and counted as it lands; the head is
    // read out at fr_p (fr_q is the RAM's word there, a clock on) into hd, the pair shown.
    reg  [31:0] fifo [0:511];
    reg  [8:0]  fw_a, wp, fr_p;
    reg  [9:0]  f_cnt;                   // pairs in the RAM
    reg         fw_e;
    reg  [31:0] fw_d;
    reg  [31:0] fr_q;
    always @(posedge clk) begin
        if (fw_e) fifo[fw_a] <= fw_d;
        fr_q <= fifo[fr_p];
    end
    reg         hv = 1'b0, h_rd = 1'b0;
    reg  [31:0] hd;
    assign f_hvalid = hv;
    assign f_hd     = hd;

    // ================================================================ the sizes
    reg  [3:0]  ram_mb;                  // main RAM's size in the file, in MB
    wire [14:0] nblk = 15'd1088 + {1'b0, ram_mb, 10'd0};

    function automatic [15:0] dsz(input [146:0] d, input [2:0] k, input hi);
        dsz = hi ? {11'd0, d[21*k + 16 +: 5]} : d[21*k +: 16];
    endfunction
    // the header's words; size, mb and ph are 0 where a load checks a word against itself
    function automatic [15:0] hdr_w(input [4:0] w, input [23:0] size, input [3:0] mb, input [6:0] ph, input [146:0] d);
        case (w)
        5'd0:  hdr_w = 16'h5836;  5'd1: hdr_w = 16'h3853;  5'd2: hdr_w = 16'h0002;  5'd3: hdr_w = 16'h0000;
        5'd4:  hdr_w = {8'd0, size[23:16]};  5'd5: hdr_w = size[15:0];
        5'd6:  hdr_w = {8'd0, mb, 4'd0};      5'd7: hdr_w = {9'd0, ph};
        5'd8:  hdr_w = dsz(d, 3'd0, 1'b1);  5'd9:  hdr_w = dsz(d, 3'd0, 1'b0);
        5'd10: hdr_w = dsz(d, 3'd1, 1'b1);  5'd11: hdr_w = dsz(d, 3'd1, 1'b0);
        5'd12: hdr_w = dsz(d, 3'd2, 1'b1);  5'd13: hdr_w = dsz(d, 3'd2, 1'b0);
        5'd14: hdr_w = dsz(d, 3'd3, 1'b1);  5'd15: hdr_w = dsz(d, 3'd3, 1'b0);
        5'd16: hdr_w = dsz(d, 3'd4, 1'b1);  5'd17: hdr_w = dsz(d, 3'd4, 1'b0);
        5'd18: hdr_w = dsz(d, 3'd5, 1'b1);  5'd19: hdr_w = dsz(d, 3'd5, 1'b0);
        5'd20: hdr_w = dsz(d, 3'd6, 1'b1);  5'd21: hdr_w = dsz(d, 3'd6, 1'b0);
        default: hdr_w = 16'h0000;
        endcase
    endfunction

    // ================================================================ where a word of the file is
    localparam [2:0] AK_ZERO = 3'd0, AK_ENG = 3'd1, AK_SHD = 3'd2, AK_SHV = 3'd3, AK_BM = 3'd4,
                     AK_BUS = 3'd5, AK_MEM = 3'd6, AK_HDR = 3'd7;
    // {kind, address}: the bus's a word address here, made a byte address by mad()
    function automatic [26:0] fixmap(input [22:0] w);
        if      (w < 23'h0020) fixmap = {AK_HDR,  19'd0, w[4:0]};
        else if (w < 23'h0040) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h0100) fixmap = {AK_ENG,  14'd0, w[9:0] - 10'h040};
        else if (w < 23'h0120) fixmap = {AK_ENG,  14'd0, w[9:0]};
        else if (w < 23'h0200) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h0300) fixmap = {AK_ENG,  14'd0, w[9:0] - 10'h200 + 10'd288};
        else if (w < 23'h0800) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h0A00) fixmap = {AK_SHD,  15'd0, w[8:0]};
        else if (w < 23'h0C00) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h0E00) fixmap = {AK_SHV,  15'd0, w[8:0]};
        else if (w < 23'h1000) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h1200) fixmap = {AK_BUS,  1'b0, 14'h3A08, w[8:0]};      // E82000-E823FF
        else if (w < 23'h2000) fixmap = {AK_ZERO, 24'd0};
        else if (w < 23'h4000) fixmap = {AK_BUS,  1'b0, 10'h3B4, w[12:0]};      // ED0000-ED3FFF
        else                   fixmap = {AK_BM,   14'd0, w[9:0]};
    endfunction
    // block n's word o; past the space, or where the machine has nothing, zero
    function automatic [26:0] blkmap(input [14:0] n, input [8:0] o, input [14:0] nb);
        if (n >= nb) blkmap = {AK_ZERO, 24'd0};
        else if (n < 15'd64) begin
            if (n == 15'd0 || (n == 15'd2 && o <= 9'd8) || n >= 15'd32)
                blkmap = {AK_BUS, 1'b0, 8'hEB, n[5:0], o};                      // EB0000-EBFFFF
            else blkmap = {AK_ZERO, 24'd0};
        end
        else if (n < 15'd1088) blkmap = {AK_MEM, 1'b0, 23'h6F8000 + {n[13:0], o}};   // TVRAM, GVRAM
        else                   blkmap = {AK_MEM, 1'b0, {n[13:0], o} - 23'h088000};   // main RAM
    endfunction
    // The VRAMs' blocks pass through spare SDRAM (word addresses 600000-67FFFF, which nothing maps): a
    // save copies them there in its pass and streams them from there, a load writes them there as they come
    // and copies them over once the file is in, so neither waits on the PSRAMs' single words at the
    // bridge's pace
    function automatic isv(input [14:0] n);
        isv = n >= 15'd64 && n < 15'd1088;
    endfunction
    function automatic [22:0] stg(input [14:0] n, input [8:0] o);
        reg [14:0] nm;
        nm  = n - 15'd64;
        stg = 23'h600000 + {4'd0, nm[9:0], o};
    endfunction
    function automatic [23:0] mad(input [26:0] m);
        mad = (m[26:24] == AK_BUS) ? {m[22:0], 1'b0} : m[23:0];
    endfunction
    function automatic [3:0] firstbit(input [15:0] v);     // bit 15 first
        casez (v)
        16'b1???????????????: firstbit = 4'd0;   16'b01??????????????: firstbit = 4'd1;
        16'b001?????????????: firstbit = 4'd2;   16'b0001????????????: firstbit = 4'd3;
        16'b00001???????????: firstbit = 4'd4;   16'b000001??????????: firstbit = 4'd5;
        16'b0000001?????????: firstbit = 4'd6;   16'b00000001????????: firstbit = 4'd7;
        16'b000000001???????: firstbit = 4'd8;   16'b0000000001??????: firstbit = 4'd9;
        16'b00000000001?????: firstbit = 4'd10;  16'b000000000001????: firstbit = 4'd11;
        16'b0000000000001???: firstbit = 4'd12;  16'b00000000000001??: firstbit = 4'd13;
        16'b000000000000001?: firstbit = 4'd14;  default:             firstbit = 4'd15;
        endcase
    endfunction

    // ================================================================ the replay's order
    //   0 the video controller (its mode first)   1 R20, the CRTC's mode   2 E8E007   3 the CRTC, its
    //   operation port last   4 the contrast, SRAM's write enable, the I/O controller, the drive control
    //   5 BG control, palette 0s   6 the MFP but IPR, ISR, RSR, UDR (chained, or acts)   7 the SCC's
    //   8 the FM chip's registers but key-on   9 its PMD   10 key-on, by channel
    //   11 the FM chip's last address written, alone
    function automatic [17:0] rp_range(input [3:0] ph);     // {first, last}
        case (ph)
        4'd0:  rp_range = {9'h019, 9'h01B};  4'd1:  rp_range = {9'h014, 9'h014};
        4'd2:  rp_range = {9'h01D, 9'h01D};  4'd3:  rp_range = {9'h000, 9'h018};
        4'd4:  rp_range = {9'h01C, 9'h022};  4'd5:  rp_range = {9'h060, 9'h06B};
        4'd6:  rp_range = {9'h030, 9'h047};  4'd7:  rp_range = {9'h051, 9'h059};
        4'd8:  rp_range = {9'h100, 9'h1FF};  4'd9:  rp_range = {9'h0E8, 9'h0E8};
        4'd10: rp_range = {9'h0E0, 9'h0E7};  default: rp_range = {9'h0E9, 9'h0E9};
        endcase
    endfunction
    function automatic rp_skip(input [3:0] ph, input [8:0] s);
        rp_skip = (ph == 4'd3 && s == 9'h014) || (ph == 4'd4 && s == 9'h01D) || s == 9'h069 ||
                  (s >= 9'h035 && s <= 9'h038) || s == 9'h045 || s == 9'h047 || s == 9'h058 || s == 9'h108;
    endfunction
    function automatic [23:0] rp_addr(input [8:0] s);
        if (s < 9'h018)                      rp_addr = 24'hE80000 + {18'd0, s[4:0], 1'b0};
        else if (s == 9'h018)                rp_addr = 24'hE80480;
        else if (s == 9'h019)                rp_addr = 24'hE82400;
        else if (s == 9'h01A)                rp_addr = 24'hE82500;
        else if (s == 9'h01B)                rp_addr = 24'hE82600;
        else if (s == 9'h01C)                rp_addr = 24'hE8E000;
        else if (s == 9'h01D)                rp_addr = 24'hE8E006;
        else if (s == 9'h01E)                rp_addr = 24'hE8E00C;
        else if (s == 9'h01F)                rp_addr = 24'hE9C000;
        else if (s == 9'h020)                rp_addr = 24'hE9C002;
        else if (s == 9'h021)                rp_addr = 24'hE94004;
        else if (s == 9'h022)                rp_addr = 24'hE94006;
        else if (s >= 9'h030 && s < 9'h048)  rp_addr = 24'hE88000 + {18'd0, s[4:0] - 5'h10, 1'b0};
        else if (s >= 9'h060 && s < 9'h069)  rp_addr = 24'hEB0800 + {19'd0, s[3:0], 1'b0};
        else if (s == 9'h06A)                rp_addr = 24'hE82000;
        else                                 rp_addr = 24'hE82200;
    endfunction
    function automatic [15:0] rp_mask(input [8:0] s);
        case (s)
        9'h018: rp_mask = 16'hFFFC;       // the operation port: no fast clear (bit 3, the raster copy's mode,
                                          // kept: the copy is held in reset through the replay)
        9'h021: rp_mask = 16'hFFDF;       // the drive control: no eject
        9'h046: rp_mask = 16'hFF1F;       // TSR: its status bits, not its control
        9'h059: rp_mask = 16'hFF3F;       // WR9: no reset command
        9'h114: rp_mask = 16'hFFCF;       // the FM timers' control: its flags not reset
        default: rp_mask = 16'hFFFF;
        endcase
    endfunction
    wire        rp_fm  = rp_s[8] || (rp_s >= 9'h0E0 && rp_s <= 9'h0E9);
    wire        rp_scc = rp_s >= 9'h050 && rp_s < 9'h060;
    wire [7:0]  rp_reg = rp_s[8] ? rp_s[7:0] : (rp_s == 9'h0E8) ? 8'h19 : (rp_s == 9'h0E9) ? shr_d[7:0] : 8'h08;
    wire [15:0] rp_val = shr_d & rp_mask(rp_s);
    reg  [3:0]  rp_ph;
    wire [17:0] rp_rng = rp_range(rp_ph);                // Quartus takes no part-select of a call
    reg  [8:0]  rp_s;
    reg         rp_step;

    // ================================================================ the access unit
    // One word of a kind at a time: asked with a_go, done with a_dn (a_q a read's word).
    reg         a_go = 1'b0, a_bsy = 1'b0, a_dn = 1'b0;
    reg  [2:0]  a_k;
    reg  [23:0] a_ad;
    reg         a_we = 1'b0, a_reg = 1'b0;
    reg  [1:0]  a_ln = 2'b11;
    reg  [15:0] a_wd = 16'd0, a_q = 16'd0;
    reg  [4:0]  a_c;
    reg         a_ph;
    reg  [2:0]  a_ce;
    reg  [23:0] h_size;                  // the save's header
    reg  [3:0]  h_mb;
    reg  [6:0]  h_ph, l_ph;            // the FM chip's phase: a save's, frozen; a load's, from its header
    reg  [6:0]  ph_q;

    // ================================================================ the block finder
    // The first block marked from fd_n on; fd_ok 0 for none in the space.
    reg         fd_go = 1'b0, fd_bsy = 1'b0, fd_dn = 1'b0, fd_ok = 1'b0;
    reg  [1:0]  fd_ph = 2'd0;
    reg  [14:0] fd_n;
    wire [15:0] fd_bits = bmr_q & (16'hFFFF >> fd_n[3:0]);

    // ================================================================ the engine
    localparam [4:0] S_CLR = 5'd0, S_IDLE = 5'd1, S_REF = 5'd2,
                     S_SV_FRZ = 5'd3, S_SV_RAM = 5'd4, S_SV_PASS = 5'd5, S_SV_TAIL = 5'd6, S_SV_RDY = 5'd7,
                     S_SV_GO = 5'd8, S_LD_DATA = 5'd9, S_LD_ZERO = 5'd10, S_LD_WAIT = 5'd11,
                     S_LD_RST = 5'd12, S_LD_RP = 5'd13, S_LD_SET = 5'd14, S_LD_GO = 5'd15, S_LD_SR = 5'd16;
    reg  [4:0]  st = S_CLR;
    reg  [2:0]  sub;
    reg  [27:0] tmr;
    reg         matched = 1'b0, saving = 1'b0;
    reg  [9:0]  clr_a = 10'd0;
    // the pass, and the load's fill: block pn, word po
    reg  [14:0] pn;
    reg  [8:0]  po;
    reg  [15:0] pacc, pq;
    reg  [14:0] pcnt;
    reg         pnz;
    // the stream: the next word g_w, its block g_n once g_res (7FFF before the first), g_need finds to make
    reg  [22:0] g_w, g_end;
    reg  [14:0] g_n, g_need;
    reg         g_res, g_half, g_stop;
    reg  [15:0] g_hi;
    // the file coming in: pairs to the FIFO; then a word at a time, W l_w
    reg  [21:0] l_pa;                    // the next pair expected
    reg         l_bad, l_hok, l_last, l_pend;
    reg         lp_v = 1'b0, lp_h = 1'b0, lp_rd = 1'b0;
    reg  [31:0] lp_d;
    wire [15:0] lw = lp_h ? lp_d[15:0] : lp_d[31:16];
    reg  [22:0] l_w, l_end;
    reg  [15:0] l_id;                    // the file's identity
    wire        l_idok = l_id == 16'd0 || l_id == gid;
    reg  [14:0] l_n, l_need;
    reg         l_res;
    reg         l_rs = 1'b0;             // a new file's first pair came over a load under way: start again
    reg  [26:0] l_qt = 27'd0;            // clocks since the last pair or Savestate Load
    reg  [15:0] wt;                      // the phase's wait
    reg  [3:0]  rp_end;                  // the replay's way out, if it gave up on a wait

    assign f_match = matched;
    assign f_busy  = saving | matched;
    assign f_idle  = (st == S_IDLE || st == S_REF) && !saving && !matched;

    reg         f_inc, f_dec;
    // a file's first pair: taken unless a save is under way or a load is past its data
    wire        w0 = f_wr && f_wa == 22'd0 && !saving && (!matched || st == S_IDLE || st == S_LD_DATA);

    always @(posedge clk) begin
        e_save <= 1'b0; e_load <= 1'b0; e_go <= 1'b0; e_rd <= 1'b0; e_wr <= 1'b0;
        a_dn <= 1'b0; fd_dn <= 1'b0; ld_drop <= 1'b0; f_abort <= 1'b0;
        bmw_e <= 1'b0; fw_e <= 1'b0;
        shw_be <= 2'b00; shw_vbe <= 2'b00;
        tmr <= tmr + 28'd1;
        ph_q <= opm_phase;
        if (f_wr || f_load) l_qt <= 27'd0; else if (l_qt != CLK_2S) l_qt <= l_qt + 27'd1;
        f_inc = fw_e; f_dec = 1'b0;

        // ---------------------------------------------------------------- the tap
        if (t_wr == 2'b00) t_act <= 1'b0;
        if (t_ev) begin
            t_act <= 1'b1;
            if (!t_slot[9]) begin
                shw_a <= t_slot[8:0]; shw_d <= t_d;
                shw_be <= t_wr; shw_vbe <= t_wr; shw_v <= 2'b11;
            end
            if (ta[23:1] == 23'h748000 && t_wr[0]) opm_a <= td_lo;
        end
        // the SCC's command ports, channel B (E98001, c 0) and A (E98005, c 1), as its sccreg takes them: a
        // write with no register selected and a top nibble of 0 selects one, the next write is that
        // register's, and a read or any other write selects none
        if (sys_ce) for (sc = 0; sc < 2; sc = sc + 1) begin
            scc_lwr[sc] <= scc_wr[sc]; scc_lrd[sc] <= scc_rd[sc];
            if (scc_wr[sc] && !scc_lwr[sc]) begin
                if (scc_sel[sc] && (scc_no[sc] == 4'd2 || scc_no[sc] == 4'd9 || (sc == 0 && scc_no[sc] == 4'd1))) begin
                    shw_a <= {5'h05, scc_no[sc]}; shw_d <= t_d; shw_be <= 2'b01; shw_vbe <= 2'b01; shw_v <= 2'b11;
                end
                if (!scc_sel[sc] && td_lo[7:4] == 4'd0) begin scc_no[sc] <= td_lo[3:0]; scc_sel[sc] <= 1'b1; end
                else begin scc_no[sc] <= 4'd0; scc_sel[sc] <= 1'b0; end
            end
            else if (scc_lrd[sc] && !scc_rd[sc]) begin scc_no[sc] <= 4'd0; scc_sel[sc] <= 1'b0; end
        end

        // ---------------------------------------------------------------- the stream's head
        if (h_rd) begin hd <= fr_q; hv <= 1'b1; h_rd <= 1'b0; end
        if (saving && f_pop && hv && !h_rd) begin hv <= 1'b0; f_ha <= f_ha + 22'd1; end
        if (saving && st == S_SV_RDY && !h_rd && (!hv || f_pop) && f_cnt != 10'd0) begin
            fr_p <= fr_p + 9'd1; f_dec = 1'b1; h_rd <= 1'b1;
        end
        // the load's: a pair into lp_d
        if (lp_rd) begin lp_d <= fr_q; lp_v <= 1'b1; lp_h <= 1'b0; lp_rd <= 1'b0; end
        if (!saving && !lp_v && !lp_rd && f_cnt != 10'd0 && (st == S_IDLE || st == S_REF || st == S_LD_DATA)) begin
            fr_p <= fr_p + 9'd1; f_dec = 1'b1; lp_rd <= 1'b1;
        end

        // ---------------------------------------------------------------- the access unit
        if (a_go && !a_bsy) begin
            a_go <= 1'b0; a_bsy <= 1'b1; a_c <= 5'd0; a_ph <= 1'b0; a_ce <= 3'd0;
        end
        else if (a_bsy) begin
            if (a_c != 5'd31) a_c <= a_c + 5'd1;
            case (a_k)
            AK_ZERO: begin a_q <= 16'd0; a_dn <= 1'b1; a_bsy <= 1'b0; end
            AK_HDR:  begin a_q <= (a_ad[4:0] == 5'd22) ? gid : hdr_w(a_ad[4:0], h_size, h_mb, h_ph, dsize); a_dn <= 1'b1; a_bsy <= 1'b0; end
            AK_ENG: begin
                // x68k_state's words: a read answers four clocks on
                if (a_c == 5'd0) begin e_addr <= a_ad[9:0]; e_di <= a_wd; e_rd <= !a_we; e_wr <= a_we; end
                if (a_we && a_c == 5'd1) begin a_dn <= 1'b1; a_bsy <= 1'b0; end
                if (!a_we && a_c == 5'd4) begin a_q <= e_do; a_dn <= 1'b1; a_bsy <= 1'b0; end
            end
            AK_SHD, AK_SHV: begin
                if (a_c == 5'd0) begin
                    shr_a <= a_ad[8:0];
                    if (a_we) begin
                        shw_a <= a_ad[8:0];
                        if (a_k == AK_SHD) begin shw_d <= a_wd; shw_be <= 2'b11; end
                        else begin shw_v <= a_wd[1:0]; shw_vbe <= 2'b11; end
                        a_dn <= 1'b1; a_bsy <= 1'b0;
                    end
                end
                if (!a_we && a_c == 5'd2) begin
                    a_q <= (a_k == AK_SHD) ? shr_d : {14'd0, shr_v};
                    a_dn <= 1'b1; a_bsy <= 1'b0;
                end
            end
            AK_BM: begin
                if (a_c == 5'd0) begin
                    bmr_a <= a_ad[9:0];
                    if (a_we) begin bmw_a <= a_ad[9:0]; bmw_d <= a_wd; bmw_e <= 1'b1; a_dn <= 1'b1; a_bsy <= 1'b0; end
                end
                if (!a_we && a_c == 5'd2) begin a_q <= bmr_q; a_dn <= 1'b1; a_bsy <= 1'b0; end
            end
            AK_BUS: begin
                if (a_c == 5'd0) begin
                    b_bus <= 1'b1; b_a <= a_ad; b_wd <= a_wd;
                    b_rd <= !a_we; b_wr <= a_we ? a_ln : 2'b00;
                end
                if (!a_we) begin
                    // a memory's RAM takes the address a clock on and answers the next
                    if (a_c == 5'd3) begin a_q <= b_q; b_rd <= 1'b0; b_bus <= 1'b0; a_dn <= 1'b1; a_bsy <= 1'b0; end
                end
                else if (!a_reg) begin
                    // a memory, the machine frozen: its own write enable for a clock
                    if (a_c == 5'd1) b_ce <= 1'b1;
                    if (a_c == 5'd2) begin b_ce <= 1'b0; b_wr <= 2'b00; b_bus <= 1'b0; a_dn <= 1'b1; a_bsy <= 1'b0; end
                end
                else begin
                    // a register, the machine running: the strobes held over three of its clock enables and
                    // until it has taken the write (the FM chip's wait), then the bus let go for 24 clocks,
                    // two of the FM chip's bus cycles
                    if (!a_ph) begin
                        if (a_c != 5'd0 && sys_ce && a_ce != 3'd7) a_ce <= a_ce + 3'd1;
                        if (a_ce >= 3'd3 && !b_iowait) begin b_wr <= 2'b00; b_bus <= 1'b0; a_ph <= 1'b1; a_c <= 5'd1; end
                    end
                    else if (a_c == 5'd24) begin a_dn <= 1'b1; a_bsy <= 1'b0; end
                end
            end
            AK_MEM: begin
                if (!a_ph) begin
                    if (m_free) begin
                        m_mem <= 1'b1; m_a <= a_ad[22:0]; m_wd <= a_wd;
                        m_rd <= !a_we; m_wr <= a_we ? 2'b11 : 2'b00;
                        a_ph <= 1'b1;
                    end
                end
                else if (m_ack) begin
                    a_q <= m_q; m_rd <= 1'b0; m_wr <= 2'b00; m_mem <= 1'b0;
                    a_dn <= 1'b1; a_bsy <= 1'b0;
                end
            end
            default: begin a_dn <= 1'b1; a_bsy <= 1'b0; end
            endcase
        end

        // ---------------------------------------------------------------- the finder
        if (fd_go && !fd_bsy) begin fd_go <= 1'b0; fd_bsy <= 1'b1; fd_ph <= 2'd0; end
        else if (fd_bsy) begin
            if (fd_n >= nblk) begin fd_ok <= 1'b0; fd_dn <= 1'b1; fd_bsy <= 1'b0; end
            else if (fd_ph == 2'd0) begin bmr_a <= fd_n[13:4]; fd_ph <= 2'd1; end
            else if (fd_ph == 2'd1) fd_ph <= 2'd2;
            else begin
                // two clocks on, bmr_q is the word asked
                fd_ph <= 2'd0;
                if (fd_bits != 16'd0) begin
                    fd_n <= {fd_n[14:4], firstbit(fd_bits)};
                    fd_ok <= 1'b1; fd_dn <= 1'b1; fd_bsy <= 1'b0;
                end
                else fd_n <= {fd_n[14:4] + 11'd1, 4'd0};
            end
        end

        // ---------------------------------------------------------------- a file coming in
        if (f_wr && !saving && (!matched || st == S_IDLE || st == S_LD_DATA)) begin
            if (w0) begin
                // a file's start: its header checked from here. Over a load under way (matched) the FIFO
                // starts again at once and the load goes back to the header once a word in hand is in
                // its place (l_rs); the machine stays taken
                l_pa <= 22'd1; l_bad <= 1'b0; l_hok <= 1'b1; l_last <= 1'b0; l_pend <= 1'b0;
                f_refused <= 1'b0; f_lok <= 1'b0; f_lerr <= 1'b0;
                lp_v <= 1'b0; lp_rd <= 1'b0;
                fr_p <= 9'd0; fw_a <= 9'd0; wp <= 9'd1; fw_d <= f_wd; fw_e <= 1'b1;
                f_inc = 1'b0; f_dec = 1'b0; f_cnt <= 10'd0;
                // (the shadow's clear after a reset finishes first; the pairs wait in the FIFO)
                if (st == S_LD_DATA) l_rs <= 1'b1;
                else begin l_w <= 23'd0; if (st != S_CLR) st <= S_IDLE; end
            end
            else begin
                if (f_wa != l_pa || f_cnt >= 10'd511) l_bad <= 1'b1;
                else begin fw_a <= wp; wp <= wp + 9'd1; fw_d <= f_wd; fw_e <= 1'b1; end
                l_pa <= f_wa + 22'd1;
            end
        end

        // ---------------------------------------------------------------- where it is
        case (st)
        S_CLR: begin
            // the shadow empty: every slot unwritten
            shw_a <= clr_a[8:0]; shw_v <= 2'b00; shw_vbe <= 2'b11;
            clr_a <= clr_a + 10'd1;
            if (clr_a == 10'd511) st <= S_IDLE;
        end

        S_IDLE: begin
            ld_run <= 1'b0; ld_mrst <= 1'b0; ld_hold <= 1'b0; ld_crst <= 1'b0;
            if (!matched) ld_mclr_stop <= 1'b0;
            if (f_save && !matched) begin
                saving <= 1'b1; f_ready <= 1'b0; f_serr <= 1'b0; f_lok <= 1'b0; f_lerr <= 1'b0; f_refused <= 1'b0;
                lp_v <= 1'b0; lp_rd <= 1'b0;
                e_save <= 1'b1; tmr <= 28'd0;
                st <= S_SV_FRZ;
            end
            else if (lp_v && !w0) begin
                // a load's header, a word at a time: W l_w is lw
                if (l_w < 23'd4 || (l_w >= 23'd8 && l_w < 23'd22))
                    l_hok <= l_hok && lw == hdr_w(l_w[4:0], 24'd0, 4'd0, 7'd0, dsize);
                if (l_w == 23'd4) begin l_end[22:15] <= lw[7:0]; l_hok <= l_hok && lw[15:8] == 8'd0; end
                if (l_w == 23'd5) begin l_end[14:0] <= lw[15:1]; l_hok <= l_hok && lw[9:0] == 10'd0; end
                if (l_w == 23'd6) begin h_mb <= lw[7:4]; l_hok <= l_hok && lw[15:8] == 8'd0 && lw[3:0] == 4'd0 && lw[7:4] <= 4'd12; end
                if (l_w == 23'd7) begin l_ph <= lw[6:0]; l_hok <= l_hok && lw[15:7] == 9'd0; end
                if (l_w == 23'd22) l_id <= lw;
                l_w <= l_w + 23'd1;
                if (lp_h) lp_v <= 1'b0; else lp_h <= 1'b1;
                if (l_w == 23'd23) begin
                    if (l_hok && (l_idok || !gid_ok) && !l_bad && l_end >= 23'h4400 && h_mb != 4'd0) begin
                        // it fits: the machine taken
                        matched <= 1'b1; ram_mb <= h_mb;
                        e_load <= 1'b1; ld_drop <= 1'b1; ld_mclr_stop <= 1'b1;
                        l_res <= 1'b0; l_n <= 15'h7FFF; l_need <= 15'd0; l_pend <= 1'b0;
                        sub <= 3'd0; st <= S_LD_DATA;
                    end
                    else if (matched) begin
                        // a new file over a load under way, and it doesn't fit: part of the old one is in the
                        // machine, which starts again
                        f_refused <= 1'b1; f_lerr <= 1'b1; f_abort <= 1'b1; matched <= 1'b0; dbg_end <= END_REREF;
                        st <= S_REF;
                    end
                    else begin f_refused <= 1'b1; dbg_end <= END_REF; st <= S_REF; end
                end
            end
            if (matched && (f_load || l_qt == CLK_2S)) begin
                // a new file over a load under way, its header not all in: the machine starts again
                f_lerr <= 1'b1; f_lok <= 1'b0; f_abort <= 1'b1; matched <= 1'b0;
                dbg_end <= f_load ? END_SHORT : END_QUIET; st <= S_IDLE;
            end
        end

        S_REF: begin
            // the rest of a file that didn't fit goes nowhere; a save may be asked meanwhile
            lp_v <= 1'b0;
            if (f_load) begin f_lerr <= 1'b1; f_refused <= 1'b0; st <= S_IDLE; end
            else if (f_save) begin
                saving <= 1'b1; f_ready <= 1'b0; f_serr <= 1'b0; f_lok <= 1'b0; f_lerr <= 1'b0; f_refused <= 1'b0;
                lp_rd <= 1'b0;
                e_save <= 1'b1; tmr <= 28'd0;
                st <= S_SV_FRZ;
            end
        end

        // ============================================================ a save
        S_SV_FRZ:
            if (e_status == 2'd2) begin
                // frozen: main RAM's size, from SRAM's long at ED0008; the FM chip's phase
                h_ph <= opm_phase;
                a_k <= AK_BUS; a_ad <= 24'hED0008; a_we <= 1'b0; a_reg <= 1'b0; a_go <= 1'b1;
                sub <= 3'd0; st <= S_SV_RAM;
            end
            else if (e_status == 2'd3 || (e_status == 2'd0 && tmr > 28'd8)) begin
                f_serr <= 1'b1; saving <= 1'b0; dbg_end <= END_SERR; st <= S_IDLE;
            end

        S_SV_RAM:
            if (a_dn) begin
                if (sub == 3'd0) begin pacc <= a_q; a_ad <= 24'hED000A; a_go <= 1'b1; sub <= 3'd1; end
                else begin
                    // rounded up to a megabyte, at most 12; none declared, 12
                    if (pacc[15:8] != 8'd0 || pacc[7:4] > 4'd12 || (pacc[7:4] == 4'd12 && (pacc[3:0] != 4'd0 || a_q != 16'd0)))
                        ram_mb <= 4'd12;
                    else if (pacc[3:0] != 4'd0 || a_q != 16'd0) ram_mb <= pacc[7:4] + 4'd1;
                    else ram_mb <= (pacc[7:4] == 4'd0) ? 4'd12 : pacc[7:4];
                    pn <= 15'd0; po <= 9'd0; pacc <= 16'd0; pcnt <= 15'd0; pnz <= 1'b0; tmr <= 28'd0;
                    sub <= 3'd0; st <= S_SV_PASS;
                end
            end

        S_SV_PASS: begin
            // each block read until a word that isn't zero, or to its end
            if (sub == 3'd0) begin
                if (pn == nblk) begin sub <= 3'd0; st <= S_SV_TAIL; end
                else if (blkmap(pn, po, nblk) >> 24 == AK_ZERO) begin
                    if (po == 9'd511) sub <= 3'd2; else po <= po + 9'd1;
                end
                else if (blkmap(pn, po, nblk) >> 24 == AK_MEM) sub <= 3'd4;
                else begin
                    a_k <= blkmap(pn, po, nblk) >> 24; a_ad <= mad(blkmap(pn, po, nblk));
                    a_we <= 1'b0; a_reg <= 1'b0; a_go <= 1'b1;
                    sub <= 3'd1;
                end
            end
            else if (sub == 3'd4) begin
                // main RAM and the VRAMs read straight, a word every few clocks
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= mad(blkmap(pn, po, nblk)); m_rd <= 1'b1; m_wr <= 2'b00; end
                end
                else if (m_ack) begin
                    m_rd <= 1'b0; m_mem <= 1'b0;
                    if (isv(pn)) begin
                        // a VRAM block read whole, each word to the staging area
                        if (m_q != 16'd0) pnz <= 1'b1;
                        pq <= m_q; sub <= 3'd6;
                    end
                    else if (m_q != 16'd0) begin pnz <= 1'b1; sub <= 3'd2; end
                    else if (po == 9'd511) sub <= 3'd2;
                    else po <= po + 9'd1;
                end
            end
            else if (sub == 3'd6) begin
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= stg(pn, po); m_wd <= pq; m_rd <= 1'b0; m_wr <= 2'b11; end
                end
                else if (m_ack) begin
                    m_wr <= 2'b00; m_mem <= 1'b0;
                    if (po == 9'd511) sub <= 3'd2; else begin po <= po + 9'd1; sub <= 3'd4; end
                end
            end
            else if (sub == 3'd1) begin
                if (a_dn) begin
                    if (a_q != 16'd0) begin pnz <= 1'b1; sub <= 3'd2; end
                    else if (po == 9'd511) sub <= 3'd2;
                    else begin po <= po + 9'd1; sub <= 3'd0; end
                end
            end
            else begin
                // the block's bit, bit 15 of the word first
                pacc <= pacc | ({15'd0, pnz} << (4'd15 - pn[3:0]));
                if (pnz) pcnt <= pcnt + 15'd1;
                if (pn[3:0] == 4'd15) begin
                    bmw_a <= pn[13:4]; bmw_d <= pacc | {15'd0, pnz}; bmw_e <= 1'b1;
                    pacc <= 16'd0;
                end
                pn <= pn + 15'd1; po <= 9'd0; pnz <= 1'b0;
                sub <= 3'd0;
            end
        end

        S_SV_TAIL:
            // the bitmap's words past the space zero (the space is a whole number of its words); then the
            // size, and the stream from the file's start
            if (pn[14:4] != 11'd1024) begin bmw_a <= pn[13:4]; bmw_d <= 16'd0; bmw_e <= 1'b1; pn <= pn + 15'd16; end
            else begin
                f_size <= 24'h008800 + {pcnt[13:0], 10'd0};
                h_size <= 24'h008800 + {pcnt[13:0], 10'd0};
                h_mb <= ram_mb;
                g_end <= 23'h004400 + {pcnt[13:0], 9'd0};
                dbg_pass <= tmr[27:12]; dbg_marked <= {1'b0, pcnt};
                g_w <= 23'd0; g_n <= 15'h7FFF; g_need <= 15'd0; g_res <= 1'b0; g_half <= 1'b0; g_stop <= 1'b0;
                f_ha <= 22'd0; fw_a <= 9'd0; wp <= 9'd0; fr_p <= 9'd0; f_cnt <= 10'd0; f_inc = 1'b0; f_dec = 1'b0;
                hv <= 1'b0; h_rd <= 1'b0;
                f_ready <= 1'b1; tmr <= 28'd0; dbg_end <= END_SAVED;
                sub <= 3'd0; st <= S_SV_RDY;
            end

        S_SV_RDY: begin
            // the stream: words into pairs, while the FIFO has room
            if (sub == 3'd0) begin
                if (g_stop || g_w >= g_end || f_cnt >= 10'd500) ;
                else if (g_w >= 23'h4400 && !g_res) begin
                    if (g_need == 15'd0) g_res <= 1'b1;
                    else begin fd_n <= g_n + 15'd1; fd_go <= 1'b1; sub <= 3'd2; end
                end
                else if (g_w >= 23'h4400 && blkmap(g_n, g_w[8:0], nblk) >> 24 == AK_MEM) sub <= 3'd4;
                else begin
                    if (g_w < 23'h4400) begin a_k <= fixmap(g_w) >> 24; a_ad <= mad(fixmap(g_w)); end
                    else begin a_k <= blkmap(g_n, g_w[8:0], nblk) >> 24; a_ad <= mad(blkmap(g_n, g_w[8:0], nblk)); end
                    a_we <= 1'b0; a_reg <= 1'b0; a_go <= 1'b1; sub <= 3'd1;
                end
            end
            else if (sub == 3'd4) begin
                // main RAM straight, the VRAMs from the staging area
                if (!m_mem) begin
                    if (m_free) begin
                        m_mem <= 1'b1; m_rd <= 1'b1; m_wr <= 2'b00;
                        m_a <= isv(g_n) ? stg(g_n, g_w[8:0]) : mad(blkmap(g_n, g_w[8:0], nblk));
                    end
                end
                else if (m_ack) begin
                    m_rd <= 1'b0; m_mem <= 1'b0;
                    if (!g_half) begin g_hi <= m_q; g_half <= 1'b1; end
                    else begin fw_a <= wp; wp <= wp + 9'd1; fw_d <= {g_hi, m_q}; fw_e <= 1'b1; g_half <= 1'b0; end
                    g_w <= g_w + 23'd1;
                    if (g_w[8:0] == 9'd511) begin g_res <= 1'b0; g_need <= 15'd1; end
                    sub <= 3'd0;
                end
            end
            else if (sub == 3'd1) begin
                if (a_dn) begin
                    if (!g_half) begin g_hi <= a_q; g_half <= 1'b1; end
                    else begin fw_a <= wp; wp <= wp + 9'd1; fw_d <= {g_hi, a_q}; fw_e <= 1'b1; g_half <= 1'b0; end
                    g_w <= g_w + 23'd1;
                    // the next word starts a block: its number found first
                    if (g_w + 23'd1 >= 23'h4400 && g_w[8:0] == 9'd511) begin g_res <= 1'b0; g_need <= 15'd1; end
                    sub <= 3'd0;
                end
            end
            else if (sub == 3'd2) begin
                if (fd_dn) begin
                    g_n <= fd_ok ? fd_n : nblk;
                    g_need <= g_need - 15'd1;
                    if (g_need == 15'd1) g_res <= 1'b1;
                    sub <= 3'd0;
                end
            end
            else if (sub == 3'd3) begin
                // a seek: once an access under way has ended
                if (!a_bsy && !a_go && !fd_bsy && !fd_go && !m_mem) sub <= 3'd0;
            end
            if (f_seek && sub != 3'd4) begin
                g_w <= {f_seek_a, 1'b0}; f_ha <= f_seek_a; g_half <= 1'b0;
                fr_p <= 9'd0; wp <= 9'd0; f_cnt <= 10'd0; f_inc = 1'b0; f_dec = 1'b0; hv <= 1'b0; h_rd <= 1'b0;
                g_n <= 15'h7FFF; g_res <= 1'b0;
                g_need <= ({f_seek_a, 1'b0} >= 23'h4400) ? (({f_seek_a, 1'b0} - 23'h4400) >> 9) + 15'd1 : 15'd1;
                sub <= 3'd3;
            end
            if (f_go) g_stop <= 1'b1;
            if (g_stop && !a_bsy && !a_go && !fd_bsy && !fd_go && !m_mem) begin
                e_go <= 1'b1; tmr <= 28'd0; f_ready <= 1'b0; hv <= 1'b0; h_rd <= 1'b0; f_cnt <= 10'd0; f_inc = 1'b0; f_dec = 1'b0;
                st <= S_SV_GO;
            end
        end

        S_SV_GO:
            if (tmr > 28'd8 && (e_status == 2'd0 || e_status == 2'd3)) begin saving <= 1'b0; st <= S_IDLE; end

        // ============================================================ a load
        S_LD_DATA: begin
            if (f_load) l_pend <= 1'b1;
            if (l_qt == CLK_2S) begin
                // no pair and no Savestate Load for 2 s, or a Savestate Load 2 s unanswered: the Pocket
                // gave up on the file; part of a state is in the machine, which starts again
                f_lerr <= 1'b1; f_abort <= 1'b1; matched <= 1'b0; dbg_end <= END_QUIET; st <= S_IDLE;
            end
            else if (l_rs && (sub == 3'd0 || sub == 3'd2)) begin
                // a new file's first pair came: its header from here, the machine still taken
                l_rs <= 1'b0; l_w <= 23'd0; st <= S_IDLE;
            end
            else if (sub == 3'd0) begin
                if (!lp_v) begin
                    if (l_pend && f_cnt == 10'd0 && !lp_rd && !f_inc) begin
                        // the file is in
                        tmr <= 28'd0;
                        if (l_last && !l_bad) begin pn <= 15'd0; po <= 9'd0; sub <= 3'd0; st <= S_LD_ZERO; end
                        else begin
                            // short: part of a state is in the machine, which starts again
                            f_lerr <= 1'b1; f_abort <= 1'b1; matched <= 1'b0; dbg_end <= END_SHORT; st <= S_IDLE;
                        end
                    end
                end
                else if (l_w >= 23'h4400 && !l_res) begin
                    if (l_need == 15'd0) l_res <= 1'b1;
                    else begin fd_n <= l_n + 15'd1; fd_go <= 1'b1; sub <= 3'd3; end
                end
                else begin
                    // W l_w to its place; the header's and the zeros' to none
                    if (l_w[22:13] == 10'd1) begin a_k <= AK_MEM; a_ad <= {1'b0, 23'h680000 + {10'd0, l_w[12:0]}}; end   // SRAM's wait
                    else if (l_w < 23'h4400) begin a_k <= fixmap(l_w) >> 24; a_ad <= mad(fixmap(l_w)); end
                    else begin
                        a_k <= blkmap(l_n, l_w[8:0], nblk) >> 24;
                        a_ad <= isv(l_n) ? {1'b0, stg(l_n, l_w[8:0])} : mad(blkmap(l_n, l_w[8:0], nblk));
                    end
                    a_wd <= lw; a_we <= 1'b1; a_reg <= 1'b0; a_ln <= 2'b11;
                    sub <= 3'd1;
                end
            end
            else if (sub == 3'd1) begin
                if (a_k == AK_HDR || a_k == AK_ZERO) sub <= 3'd2;
                else if (a_k == AK_ENG && e_status != 2'd2) ;      // x68k_state's words once it holds the CPU
                else if (a_k == AK_MEM) sub <= 3'd5;               // main RAM and the VRAMs straight
                else begin a_go <= 1'b1; sub <= 3'd4; end
            end
            else if (sub == 3'd5) begin
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= a_ad[22:0]; m_wd <= a_wd; m_rd <= 1'b0; m_wr <= 2'b11; end
                end
                else if (m_ack) begin m_wr <= 2'b00; m_mem <= 1'b0; sub <= 3'd2; end
            end
            else if (sub == 3'd4) begin
                if (a_dn) sub <= 3'd2;
            end
            else if (sub == 3'd3) begin
                if (fd_dn) begin l_n <= fd_ok ? fd_n : nblk; l_need <= 15'd0; l_res <= 1'b1; sub <= 3'd0; end
            end
            else if (sub == 3'd2) begin
                // the next word
                if (l_w + 23'd1 == l_end) l_last <= 1'b1;
                if (l_w + 23'd1 >= 23'h4400 && l_w[8:0] == 9'd511) begin l_res <= 1'b0; l_need <= 15'd1; end
                l_w <= l_w + 23'd1;
                if (lp_h) lp_v <= 1'b0; else lp_h <= 1'b1;
                sub <= 3'd0;
            end
        end

        S_LD_ZERO: begin
            // the blocks left out filled with zeros, the VRAMs' marked ones copied from the staging area
            if (sub == 3'd0) begin
                if (pn >= nblk) begin f_lok <= 1'b1; tmr <= 28'd0; rp_end <= END_OK; st <= S_LD_WAIT; end
                else begin bmr_a <= pn[13:4]; sub <= 3'd5; end
            end
            else if (sub == 3'd5) sub <= 3'd6;           // the bitmap's word, two clocks on
            else if (sub == 3'd6) begin
                if (bmr_q[4'd15 - pn[3:0]]) begin
                    if (isv(pn)) begin po <= 9'd0; sub <= 3'd1; end
                    else begin pn <= pn + 15'd1; po <= 9'd0; sub <= 3'd0; end
                end
                else sub <= 3'd7;
            end
            else if (sub == 3'd1) begin
                // a marked VRAM block: each word from the staging area ...
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= stg(pn, po); m_rd <= 1'b1; m_wr <= 2'b00; end
                end
                else if (m_ack) begin pq <= m_q; m_rd <= 1'b0; m_mem <= 1'b0; sub <= 3'd2; end
            end
            else if (sub == 3'd2) begin
                // ... into its place
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= mad(blkmap(pn, po, nblk)); m_wd <= pq; m_rd <= 1'b0; m_wr <= 2'b11; end
                end
                else if (m_ack) begin
                    m_wr <= 2'b00; m_mem <= 1'b0;
                    if (po == 9'd511) begin pn <= pn + 15'd1; po <= 9'd0; sub <= 3'd0; end
                    else begin po <= po + 9'd1; sub <= 3'd1; end
                end
            end
            else if (sub == 3'd7) begin
                if (blkmap(pn, po, nblk) >> 24 == AK_ZERO) begin
                    if (po == 9'd511) begin pn <= pn + 15'd1; po <= 9'd0; sub <= 3'd0; end else po <= po + 9'd1;
                end
                else if (blkmap(pn, po, nblk) >> 24 == AK_MEM) begin
                    // main RAM and the VRAMs written straight
                    if (!m_mem) begin
                        if (m_free) begin m_mem <= 1'b1; m_a <= mad(blkmap(pn, po, nblk)); m_wd <= 16'd0; m_rd <= 1'b0; m_wr <= 2'b11; end
                    end
                    else if (m_ack) begin
                        m_wr <= 2'b00; m_mem <= 1'b0;
                        if (po == 9'd511) begin pn <= pn + 15'd1; po <= 9'd0; sub <= 3'd0; end else po <= po + 9'd1;
                    end
                end
                else begin
                    a_k <= blkmap(pn, po, nblk) >> 24; a_ad <= mad(blkmap(pn, po, nblk));
                    a_we <= 1'b1; a_reg <= 1'b0; a_ln <= 2'b11; a_wd <= 16'd0; a_go <= 1'b1; sub <= 3'd4;
                end
            end
            else if (sub == 3'd4) begin
                if (a_dn) begin
                    if (po == 9'd511) begin pn <= pn + 15'd1; po <= 9'd0; sub <= 3'd0; end
                    else begin po <= po + 9'd1; sub <= 3'd7; end
                end
            end
        end

        S_LD_WAIT:
            // the machine out of its own reset (at a launch the boot ROM is still to come)
            if (m_ready && e_status == 2'd2 && gid_ok) begin
                if (l_idok) begin pn <= 15'd0; po <= 9'd0; sub <= 3'd0; st <= S_LD_SR; end
                else begin
                    // a wake sent another game's file: its machine is in, so this one's starts again
                    f_abort <= 1'b1; matched <= 1'b0; dbg_end <= END_REF; st <= S_IDLE;
                end
            end

        S_LD_SR:
            // SRAM's 8K words from the spare SDRAM they waited in
            if (sub == 3'd0) begin
                if (!m_mem) begin
                    if (m_free) begin m_mem <= 1'b1; m_a <= 23'h680000 + {10'd0, pn[3:0], po}; m_rd <= 1'b1; m_wr <= 2'b00; end
                end
                else if (m_ack) begin pq <= m_q; m_rd <= 1'b0; m_mem <= 1'b0; sub <= 3'd1; end
            end
            else if (sub == 3'd1) begin
                a_k <= AK_BUS; a_ad <= 24'hED0000 + {10'd0, pn[3:0], po, 1'b0};
                a_we <= 1'b1; a_reg <= 1'b0; a_ln <= 2'b11; a_wd <= pq; a_go <= 1'b1; sub <= 3'd2;
            end
            else if (a_dn) begin
                sub <= 3'd0;
                {pn[3:0], po} <= {pn[3:0], po} + 13'd1;
                if ({pn[3:0], po} == 13'h1FFF) begin
                    ld_run <= 1'b1; ld_mrst <= 1'b1; ld_hold <= 1'b1; ld_crst <= 1'b1; tmr <= 28'd0;
                    st <= S_LD_RST;
                end
            end

        S_LD_RST: begin
            // its reset for 100 us, the machine running, every register back to where a reset puts it
            if (tmr == 28'd4000) begin ld_mrst <= 1'b0; ld_crst <= 1'b0; end
            if (tmr == 28'd4400) begin rp_ph <= 4'd0; sub <= 3'd0; st <= S_LD_RP; end
        end

        S_LD_RP: begin
            // the shadow written back, slot by slot in the replay's order, each lane the program wrote
            if (sub == 3'd0) begin
                if (rp_ph == 4'd12) begin tmr <= 28'd0; wt <= 16'd0; st <= S_LD_SET; end
                else begin rp_s <= rp_rng[17:9]; sub <= 3'd1; end
            end
            else if (sub == 3'd1) begin shr_a <= rp_s; sub <= 3'd2; end
            else if (sub == 3'd2) sub <= 3'd3;           // the slot's words, two clocks on
            else if (sub == 3'd3) begin
                rp_step <= 1'b0;
                if (shr_v == 2'b00 || rp_skip(rp_ph, rp_s)) sub <= 3'd6;
                else sub <= 3'd4;
            end
            else if (sub == 3'd4) begin
                // the FM chip: its address, then its data; the SCC: its pointer, then the register;
                // anything else at once
                a_k <= AK_BUS; a_we <= 1'b1; a_reg <= 1'b1; a_ln <= 2'b01;
                if (rp_fm) begin
                    a_ad <= !rp_step ? 24'hE90001 : 24'hE90003;
                    a_wd <= !rp_step ? {2{rp_reg}} : {2{rp_val[7:0]}};
                    a_go <= 1'b1; sub <= 3'd5;
                end
                else if (rp_scc) begin
                    a_ad <= 24'hE98001;
                    a_wd <= !rp_step ? {2{4'h0, rp_s[3], rp_s[2:0]}} : {2{rp_val[7:0]}};
                    a_go <= 1'b1; sub <= 3'd5;
                end
                else begin
                    a_ad <= rp_addr(rp_s) | {23'd0, shr_v == 2'b01}; a_ln <= shr_v;
                    a_wd <= (shr_v == 2'b01) ? {2{rp_val[7:0]}} : rp_val;
                    a_go <= 1'b1; sub <= 3'd5;
                end
            end
            else if (sub == 3'd5) begin
                if (a_dn) begin
                    rp_step <= 1'b1; tmr <= 28'd0;
                    sub <= rp_fm ? 3'd7 : (rp_scc && !rp_step) ? 3'd4 : 3'd6;
                end
            end
            else if (sub == 3'd7) begin
                // the FM chip takes a write through its synchroniser (two of its 2 MHz cycles), and a data
                // write for 20-FF waits for its register's turn of the 32 (its busy flag, up to 16 us): an
                // address written sooner overtakes it and the data is lost. So 6 us, then its busy flag down
                if (tmr >= 28'd240 && (!opm_busy || tmr >= CLK_1MS)) begin
                    // a busy flag up for 1 ms: given up on, the replay goes on
                    if (opm_busy) rp_end <= END_BUSY;
                    sub <= (a_ad[1] == 1'b0 && rp_s != 9'h0E9) ? 3'd4 : 3'd6;
                end
            end
            else if (sub == 3'd6) begin
                // the next slot
                if (rp_s == rp_rng[8:0]) begin rp_ph <= rp_ph + 4'd1; sub <= 3'd0; end
                else begin rp_s <= rp_s + 9'd1; sub <= 3'd1; end
            end
        end

        S_LD_SET:
            // the scan-out settled in the CRTC's mode a while (a quarter second at most): then frozen again,
            // on the clock the FM chip's timing generator comes to the saved one (it steps every 10 clocks,
            // round its 64 in 16 us), so x68k_state's go puts back the counter it already has: its register
            // rotors turn with the counter and were written by it in the replay, and a counter put back
            // elsewhere would move every register to another channel and operator
            // (its phase not come round in 1 ms: given up on, the machine frozen as it is)
            if (!scan_ok && tmr < 28'd10000000) begin tmr <= 28'd0; wt <= 16'd0; end
            else if (tmr >= 28'd4096) begin
                if ((opm_phase == l_ph && ph_q != l_ph) || wt == CLK_1MS[15:0]) begin
                    if (!(opm_phase == l_ph && ph_q != l_ph)) rp_end <= END_PHASE;
                    ld_run <= 1'b0; tmr <= 28'd0;
                    st <= S_LD_GO;
                end
                else wt <= wt + 16'd1;
            end

        S_LD_GO: begin
            // the held parts let out of their reset once the machine is frozen again: the clock enable is a
            // register, so one let go with the run would take a step first (KBCONV handed its PS/2 side the
            // FF of its setup, which isn't chained and went out at the let-go); then x68k_state's go: the
            // chain and the ports' words put back, the CPU let out of its reset
            if (tmr == 28'd8) ld_hold <= 1'b0;
            if (tmr == 28'd16) e_go <= 1'b1;
            if (tmr > 28'd24 && (e_status == 2'd0 || e_status == 2'd3)) begin
                matched <= 1'b0; ld_mclr_stop <= 1'b0; dbg_end <= rp_end; st <= S_IDLE;
            end
        end

        default: st <= S_IDLE;
        endcase

        // a Savestate Load with no load under way (none, a save's, or the shadow clearing after a reset): refused
        if (f_load && !matched && st != S_REF) begin f_lerr <= 1'b1; f_lok <= 1'b0; end

        if (matched && f_cnt > dbg_fmax) dbg_fmax <= f_cnt;
        if (f_inc && !f_dec) f_cnt <= f_cnt + 10'd1;
        else if (f_dec && !f_inc) f_cnt <= f_cnt - 10'd1;

        if (rst) begin
            st <= S_CLR; clr_a <= 10'd0; matched <= 1'b0; saving <= 1'b0;
            // a load's answer stands through the reset a short file brings: the Pocket hasn't read it yet
            f_ready <= 1'b0; f_serr <= 1'b0; f_refused <= 1'b0; f_lok <= 1'b0;
            a_go <= 1'b0; a_bsy <= 1'b0; fd_go <= 1'b0; fd_bsy <= 1'b0;
            m_mem <= 1'b0; m_rd <= 1'b0; m_wr <= 2'b00; b_bus <= 1'b0; b_ce <= 1'b0; b_rd <= 1'b0; b_wr <= 2'b00;
            ld_run <= 1'b0; ld_mrst <= 1'b0; ld_hold <= 1'b0; ld_crst <= 1'b0; ld_mclr_stop <= 1'b0;
            f_cnt <= 10'd0; hv <= 1'b0; h_rd <= 1'b0; lp_v <= 1'b0; lp_rd <= 1'b0; l_rs <= 1'b0;
            scc_sel <= 2'b00; scc_lwr <= 2'b00; scc_lrd <= 2'b00; scc_no[0] <= 4'd0; scc_no[1] <= 4'd0;
        end
        dbg_state <= {3'd0, st};
    end

    initial begin
        f_ready = 1'b0; f_serr = 1'b0; f_refused = 1'b0; f_lok = 1'b0; f_lerr = 1'b0; f_abort = 1'b0;
        m_mem = 1'b0; m_rd = 1'b0; m_wr = 2'b00; b_bus = 1'b0; b_ce = 1'b0; b_rd = 1'b0; b_wr = 2'b00;
        ld_run = 1'b0; ld_mrst = 1'b0; ld_hold = 1'b0; ld_crst = 1'b0; ld_mclr_stop = 1'b0; ld_drop = 1'b0;
        e_save = 1'b0; e_load = 1'b0; e_go = 1'b0; e_rd = 1'b0; e_wr = 1'b0;
        f_cnt = 10'd0; fw_a = 9'd0; wp = 9'd0; fr_p = 9'd0; ram_mb = 4'd12; h_mb = 4'd12;
        dbg_pass = 16'd0; dbg_marked = 16'd0; f_ha = 22'd0; dbg_fmax = 10'd0; dbg_end = 4'd0; rp_end = 4'd0;
    end

endmodule

`default_nettype wire
