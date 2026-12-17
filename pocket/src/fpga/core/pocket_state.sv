// SPDX-License-Identifier: GPL-3.0-or-later
// X68000 for Analogue Pocket — save states between the Pocket's bridge and the file
// (rtl/state/x68k_file.sv), from Cave 68000's pocket_state.sv
//
// Saving: Savestate Start asks the file for the machine at its clean point and a pass over its
// memories; ok once frozen and sized (savestate_size is this save's), an error if no clean point
// comes, or at once while the file has a load under way (a save would wait on it). The Pocket then reads the file from the 0x5 window. The bridge gives back what the read
// before it fetched (apf/io_bridge_peripheral.v), so each read is answered with its pair before the
// next comes: from the stream's head when it is the pair asked, again from the pair answered last
// when the Pocket reads an address twice, and otherwise by starting the stream again from there.
// After the last pair, or when the reads stop (2 s; 5 s before the first), the game goes on.
//
// Loading: the file comes before Savestate Load. Every pair goes to the file, which checks the
// header against the machine and the data table as it comes and, if it fits, takes the machine and
// puts each word in its place. Savestate Load is answered once the file has finished with it: ok,
// or an error for a file that didn't fit (the game goes on as it was) or one that stopped short
// (part of a state is in the machine, which starts again: abort_rst, 2 ms).
//
// Words are big-endian in the file. The bridge's words with bridge_endian_little 0 are
// {first word, second word}.

`default_nettype none

module pocket_state (
    input  wire        clk_74a,
    input  wire        clk,                 // clk40, the file's

    input  wire        bridge_endian_little,
    input  wire [31:0] bridge_addr,
    input  wire        bridge_rd,
    output reg  [31:0] bridge_rd_data = 0,
    input  wire        bridge_wr,
    input  wire [31:0] bridge_wr_data,

    input  wire        savestate_start,
    output wire        savestate_start_ack,
    output wire        savestate_start_busy,
    output wire        savestate_start_ok,
    output wire        savestate_start_err,
    output reg  [31:0] savestate_size = 0,  // clk_74a

    input  wire        savestate_load,
    output wire        savestate_load_ack,
    output wire        savestate_load_busy,
    output wire        savestate_load_ok,
    output wire        savestate_load_err,

    input  wire        ready,               // clk: the machine loaded and running (the boot ROM in)

    // the file (clk)
    output reg         f_save = 0,
    input  wire        f_idle,              // the file has nothing under way: a save is taken at once
    input  wire        f_ready,
    input  wire        f_serr,
    input  wire [23:0] f_size,
    input  wire        f_hvalid,
    input  wire [31:0] f_hd,
    input  wire [21:0] f_ha,
    output reg         f_pop = 0,
    output reg         f_seek = 0,
    output reg  [21:0] f_seek_a = 0,
    output reg         f_go = 0,
    output reg         f_wr = 0,
    output reg  [21:0] f_wa = 0,
    output reg  [31:0] f_wd = 0,
    output reg         f_load = 0,
    input  wire        f_lok,
    input  wire        f_lerr,
    input  wire        f_abort,

    output wire        abort_rst,           // clk: a short file: the machine reset (2 ms)
    output reg  [15:0] dbg_rd_gap,          // clk: the shortest gap between two reads of the save, clocks
    output reg  [15:0] dbg_wr_gap,          // and between two writes of a load
    output reg  [15:0] dbg_late = 0         // reads that came before the pair asked last was answered
);

// Quartus ignores a start value given in the port list, with no warning (seen on the hardware: both read
// 0000): one that isn't 0 goes here
initial begin
    dbg_rd_gap = 16'hFFFF;
    dbg_wr_gap = 16'hFFFF;
end

localparam [27:0] CLK_2S = 28'd80000000;
localparam [27:0] CLK_5S = 28'd200000000;

// ---- the commands, from clk_74a ----

reg ack_start = 0, ack_load = 0;
reg start_busy = 0, start_ok = 0, start_err = 0;
reg load_busy = 0, load_ok = 0, load_err = 0;

wire start_s, load_s;
synch_3 #(.WIDTH(2)) cmd_s (.i({savestate_start, savestate_load}), .o({start_s, load_s}), .clk(clk), .rise(), .fall());
synch_3 #(.WIDTH(8)) flags_s (
    .i({ack_start, start_busy, start_ok, start_err, ack_load, load_busy, load_ok, load_err}),
    .o({savestate_start_ack, savestate_start_busy, savestate_start_ok, savestate_start_err,
        savestate_load_ack, savestate_load_busy, savestate_load_ok, savestate_load_err}),
    .clk(clk_74a), .rise(), .fall());

// the size, steady before ok is up on clk_74a's side
reg [23:0] size_r = 0;
always @(posedge clk_74a) savestate_size <= {8'd0, size_r};

// ---- the reads, from clk_74a ----

reg        rd_d = 0, kick_t = 0;
reg [21:0] kick_a = 0;
always @(posedge clk_74a) begin
    rd_d <= bridge_rd;
    if (bridge_rd & ~rd_d && bridge_addr[31:28] == 4'h5) begin
        kick_a <= bridge_addr[23:2];
        kick_t <= ~kick_t;
    end
end

reg  [31:0] bus_d = 0;
reg         bus_t = 0, bus_t_d = 0;
wire        bus_t_s;
synch_3 bus_s (.i(bus_t), .o(bus_t_s), .clk(clk_74a), .rise(), .fall());
always @(posedge clk_74a) begin
    bus_t_d <= bus_t_s;
    if (bus_t_s != bus_t_d)
        bridge_rd_data <= bridge_endian_little ?
            {bus_d[7:0], bus_d[15:8], bus_d[23:16], bus_d[31:24]} : bus_d;
end

wire kick_s;
reg  kick_d = 0;
synch_3 kick_sync (.i(kick_t), .o(kick_s), .clk(clk), .rise(), .fall());
wire kick = kick_s != kick_d;

// ---- the writes, from clk_74a ----

reg        wr_t = 0;
reg [21:0] wr_a = 0;
reg [31:0] wr_d = 0;
always @(posedge clk_74a)
    if (bridge_wr && bridge_addr[31:28] == 4'h5) begin
        wr_a <= bridge_addr[23:2];
        wr_d <= bridge_endian_little ?
            {bridge_wr_data[7:0], bridge_wr_data[15:8], bridge_wr_data[23:16], bridge_wr_data[31:24]} : bridge_wr_data;
        wr_t <= ~wr_t;
    end
wire wr_s;
reg  wr_sd = 0;
synch_3 wr_sync (.i(wr_t), .o(wr_s), .clk(clk), .rise(), .fall());

// ---- the machine ----

localparam [2:0] B_IDLE = 3'd0, B_SEEK = 3'd1, B_READ = 3'd2, B_UNWIND = 3'd3, B_LOAD = 3'd4;
reg  [2:0]  st = B_IDLE;
reg         start_d = 0, load_d = 0;
reg  [2:0]  ack_dly_s = 0, ack_dly_l = 0;
reg  [27:0] tmr = 0;
reg         rd_any = 0, all_read = 0;
reg         want = 0, cur_ok = 0;
reg  [21:0] want_a = 0, cur_a = 0, last_a = 0;
reg  [31:0] cur_d = 0;
reg  [5:0]  ld_quiet = 0;
reg  [16:0] abort_cnt = 0;
reg  [15:0] rd_gap = 0, wr_gap = 0;
reg         load_pend = 0;
reg  [2:0]  seek_hold = 0;

assign abort_rst = abort_cnt != 0;

always @(posedge clk) begin
    f_save <= 0; f_pop <= 0; f_seek <= 0; f_go <= 0; f_wr <= 0; f_load <= 0;
    if (seek_hold != 0) seek_hold <= seek_hold - 1'd1;
    start_d <= start_s; load_d <= load_s; kick_d <= kick_s; wr_sd <= wr_s;

    // an ack a few clocks after busy and the old answers are gone, so the command's own result code is
    // the new one; it goes when the command does
    if (ack_dly_s != 0) ack_dly_s <= ack_dly_s - 1'd1;
    if (ack_dly_s == 1) ack_start <= 1;
    if (~start_s) ack_start <= 0;
    if (ack_dly_l != 0) ack_dly_l <= ack_dly_l - 1'd1;
    if (ack_dly_l == 1) ack_load <= 1;
    if (~load_s) ack_load <= 0;

    tmr <= tmr + 1'd1;
    if (abort_cnt != 0) abort_cnt <= abort_cnt - 1'd1;
    if (f_abort) abort_cnt <= 17'h13880;            // 2 ms
    if (rd_gap != 16'hFFFF) rd_gap <= rd_gap + 1'd1;
    if (wr_gap != 16'hFFFF) wr_gap <= wr_gap + 1'd1;

    // ---- Savestate Start ----
    if (start_s & ~start_d) begin
        ack_dly_s <= 3'd4;
        start_ok <= 0; start_err <= 0; load_ok <= 0; load_err <= 0;
        if (st == B_IDLE && ready && !load_busy && f_idle) begin
            start_busy <= 1; dbg_late <= 0;
            f_save <= 1;
            tmr <= 0;
            rd_any <= 0; all_read <= 0; want <= 0; cur_ok <= 0; rd_gap <= 16'hFFFF;
            st <= B_SEEK;
        end
        else start_err <= 1;
    end

    // ---- Savestate Load ----
    if (load_s & ~load_d) begin
        ack_dly_l <= 3'd4;
        start_ok <= 0; start_err <= 0; load_ok <= 0; load_err <= 0;
        if (st == B_IDLE) begin
            load_busy <= 1; ld_quiet <= 0;
            st <= B_LOAD;
        end
        else load_err <= 1;
    end

    // ---- a file coming in: every pair to the file ----
    if (&ld_quiet == 0) ld_quiet <= ld_quiet + 1'd1;
    if (wr_s != wr_sd) begin
        ld_quiet <= 0;
        if (st == B_IDLE || st == B_LOAD) begin
            f_wr <= 1; f_wa <= wr_a; f_wd <= wr_d;
            if (wr_a != 0 && wr_gap < dbg_wr_gap) dbg_wr_gap <= wr_gap;
            wr_gap <= 0;
        end
    end

    // ---- the reads ----
    if (kick) begin
        tmr <= 0;
        if (st == B_READ || st == B_UNWIND) begin
            rd_any <= 1; want <= 1; want_a <= kick_a;
            if (want && dbg_late != 16'hFFFF) dbg_late <= dbg_late + 1'd1;
            if (rd_any && rd_gap < dbg_rd_gap) dbg_rd_gap <= rd_gap;
            rd_gap <= 0;
        end
    end

    if (want && st == B_READ) begin
        if (want_a >= f_size[23:2]) begin
            // past the file's end
            bus_d <= 32'd0; bus_t <= ~bus_t; want <= 0;
        end
        else if (cur_ok && want_a == cur_a) begin
            bus_d <= cur_d; bus_t <= ~bus_t; want <= 0;
        end
        else if (f_hvalid && f_ha == want_a) begin
            f_pop <= 1;
            cur_a <= f_ha; cur_d <= f_hd; cur_ok <= 1;
            bus_d <= f_hd; bus_t <= ~bus_t; want <= 0;
            if (f_ha == last_a) all_read <= 1;
        end
        else if (f_ha != want_a && seek_hold == 0) begin
            // not the pair coming: the stream again from where it asks
            f_seek <= 1; f_seek_a <= want_a; seek_hold <= 3'd7;
        end
    end

    // ---- where it is ----
    case (st)
    B_SEEK:
        if (tmr >= 28'd4) begin
            if (f_ready) begin
                size_r <= f_size; last_a <= f_size[23:2] - 1'd1;
                start_busy <= 0; start_ok <= 1;
                tmr <= 0;
                st <= B_READ;
            end
            else if (f_serr) begin
                start_busy <= 0; start_err <= 1;
                st <= B_IDLE;
            end
        end

    B_READ:
        // the last pair read, or the reads stopped: the game goes on
        if (all_read || tmr >= (rd_any ? CLK_2S : CLK_5S)) begin
            f_go <= 1;
            tmr <= 0;
            st <= B_UNWIND;
        end

    B_UNWIND:
        if (tmr >= 28'd8 && !f_ready) st <= B_IDLE;

    B_LOAD: begin
        // the file's last pair passed on, then its answer
        if (!load_pend && &ld_quiet) begin f_load <= 1; load_pend <= 1; tmr <= 0; end
        if (load_pend && tmr >= 28'd8 && (f_lok || f_lerr)) begin
            load_busy <= 0; load_ok <= f_lok; load_err <= ~f_lok;
            load_pend <= 0;
            st <= B_IDLE;
        end
    end

    default: ;
    endcase

    if (!ready && st == B_SEEK) begin start_busy <= 0; start_err <= 1; st <= B_IDLE; end
end

endmodule

`default_nettype wire
