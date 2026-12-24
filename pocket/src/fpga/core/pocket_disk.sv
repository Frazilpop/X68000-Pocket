// SPDX-License-Identifier: GPL-3.0-or-later
// X68000 for Analogue Pocket: the boot ROM and the floppies, on demand from the card
//
// Both are APF `deferload` slots: not loaded, read by the core with target commands (0x0180 read,
// 0x0184 write, any length from any offset) through one window of block RAM on the bridge at
// 0x40000000, 4 KB. There is no copy of a disk in SDRAM and no CPU on the data path, and a game's
// writes reach the file on the card as they would a floppy.
//
// THE BOOT ROM comes first, in 4 KB chunks, each poured a byte at a time through upstream's ldr_ port
// as that takes them, which is far slower than APF would push them: this is why it's pulled and not
// loaded. A chunk that comes back with an error (no file on the card) stops it there with rom_fail,
// and the machine is never let go on a ROM that isn't all there.
//
// THE BOOT DISK. Then one sector of each disk the set has, the first of a 2HD disk's root directory
// (0x1400 into the disk, after a DIM's 256-byte header: a file 256 bytes over a whole number of
// sectors is a DIM), is looked through for HUMAN.SYS, Human68k's own file, which says the disk boots.
// The updaters give a game's disks in the order of their names, and a few sets' names put the boot
// disk later ("[System]", "(Program Disk)"): `human` says which have it and core_top puts that one
// first. With no disk at all the machine isn't let go either, and `no_disk` says so on the screen:
// the X68000's own picture would only ask for a disk the folder doesn't have.
//
// WHOSE GAME IT IS. Last, the Pocket is asked File 1's name (0x0190, which writes its whole path, ended by a
// zero, into the window) and `gid` is a sum of the last two parts of it, the game's folder and the file:
// a save state carries it, so another game's isn't taken. Not of the disk itself, which a game may write
// to. 0 is kept for a Pocket that gives no name. ldr_done then lets the machine go.
//
// A SECTOR. The FDC asks with mist_rd or mist_wr for its drive and upstream's handshake: rd falls on
// ack, its data goes over while ack is high, ack falling ends it. A read pulls 512 bytes into the
// window, then raises ack and pours them into the FDC's buffer; a write raises ack and takes 512 bytes
// out of that buffer, then pushes them to the card. Upstream's `mist_lba` counts in 512-byte
// sectors from the start of the file, header included.
//
// APF's commands. A command rises on target_read or target_write and is finished when done rises;
// done falls as a command begins, so it's watched low and then high. `err` holds the result only
// once done is up. ack is not looked at: it can come and go between two samples.
//
// Bridge reads return the word a strobe before, as APF's own command bridge: the address is latched
// on the strobe and the word held until the next. Without that a target write would rotate every
// sector by a word (the lesson of Mille Miglia's save file).
//
// A SAVE STATE freezes the FDC and its emulator whole, so while `hold` is up a sector's handshake with
// them waits: a request isn't taken, and a read the card has answered isn't poured until the hold is over.
// A card command under way goes on (the Pocket answers when it will), so the clean point never waits on
// the card; `taking` says a handshake is about to start or is under way, which it does wait for.
// A LOAD puts another session's emulator in place, so a read under way for the one it replaces
// finishes its card command and pours nothing (`drop`, until the next is taken).
//
// This runs on clk (40 MHz), the FDC's clock; the window's other side, on clk_74a, is the bridge's.

`default_nettype none

module pocket_disk (
    input  wire        clk_74a,
    input  wire        bridge_wr,
    input  wire        bridge_rd,
    input  wire [31:0] bridge_addr,
    input  wire [31:0] bridge_wr_data,
    output wire [31:0] bridge_rd_word,

    input  wire        clk,
    input  wire        rst,
    input  wire        go,              // APF's slots done and the memories ready, synchronised

    // the command to APF: held, and read by its bridge on the rising edge of read or write
    output reg         t_read,
    output reg         t_write,
    output reg         t_getfile,
    output reg  [15:0] t_id,
    output reg  [31:0] t_offset,
    output reg  [31:0] t_length,
    input  wire        t_done,          // synchronised
    input  wire [2:0]  t_err,

    // the drives: which slot each holds
    input  wire [15:0] drive0_id,
    input  wire [15:0] drive1_id,
    input  wire [20:0] drive0_size,     // the files' lengths: a sector may run past the end
    input  wire [20:0] drive1_size,

    // the boot ROM's way in
    output reg  [19:0] ldr_addr,
    output reg         ldr_aen,
    output reg  [7:0]  ldr_wdat,
    output reg         ldr_wr,
    input  wire        ldr_ack,
    output reg         ldr_done,
    output reg         rom_fail,        // a chunk came back with an error: the load has stopped
    output reg         no_disk,         // no disk in the set: the load has stopped
    output reg  [2:0]  scan_idx,        // the file being looked at for HUMAN.SYS ...
    input  wire [20:0] scan_size,       // ... and its size, 0 for none
    output reg  [15:0] gid,             // the game's identity, once ldr_done
    output reg  [6:0]  human,           // the files whose root directory's first sector has HUMAN.SYS

    // the FDC
    input  wire [31:0] mist_lba,
    input  wire [1:0]  mist_rd,
    input  wire [1:0]  mist_wr,
    output reg  [1:0]  mist_ack,
    output reg  [8:0]  mist_buffaddr,
    output reg  [7:0]  mist_buffdout,
    input  wire [7:0]  mist_buffdin,
    output reg         mist_buffwr,

    input  wire        hold,            // a save state's freeze: no sector passes to or from the FDC
    input  wire        drop,            // pulse: a save state's load: a sector being fetched goes nowhere
    output wire        taking,          // a sector passing to or from the FDC, or about to
    output wire        busy,            // a sector in hand: not the moment to stop the machine
    output reg         err,             // sticky: a command came back with an error
    output reg  [15:0] sector_peak,     // the longest sector, in 4096 clocks: 102 us
    input  wire        diag_clr,
    output wire [4:0]  state            // the machine's state, for the overlay
);

    // ----------------------------------------------------------------- window
    wire       win_hit = bridge_addr[31:28] == 4'h4;
    reg  [9:0] rd_a = 10'd0;
    always @(posedge clk_74a) if (bridge_rd && win_hit) rd_a <= bridge_addr[11:2];

    wire [9:0]  a_addr = bridge_wr ? bridge_addr[11:2] : rd_a;
    wire        a_we   = bridge_wr && win_hit;
    wire [31:0] a_q;

    reg  [11:0] b_addr;
    reg         b_we;
    reg  [7:0]  b_din;
    wire [7:0]  b_q [0:3];

    // Bridge bytes are big-endian: byte 4k of the file is [31:24].
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : lanes
        bram_block_dp #(.DATA(8), .ADDR(10)) u_lane (
            .a_clk(clk_74a), .a_wr(a_we), .a_addr(a_addr),
            .a_din(bridge_wr_data[8*(3-g) +: 8]), .a_dout(a_q[8*(3-g) +: 8]),
            .b_clk(clk), .b_wr(b_we && b_addr[1:0] == 2'(g)), .b_addr(b_addr[11:2]),
            .b_din(b_din), .b_dout(b_q[g])
        );
    end endgenerate
    assign bridge_rd_word = a_q;

    reg [1:0] b_lane;
    always @(posedge clk) b_lane <= b_addr[1:0];
    wire [7:0] b_byte = b_q[b_lane];

    // ---------------------------------------------------------------- machine
    localparam [4:0] S_WAIT = 5'd0, S_ROM_CMD = 5'd1, S_ROM_LOW = 5'd2, S_ROM_HIGH = 5'd3,
                     S_ROM_ADDR = 5'd4, S_ROM_DATA = 5'd5, S_ROM_ACK = 5'd6, S_ROM_NAK = 5'd7,
                     S_IDLE = 5'd8, S_RD_LOW = 5'd9, S_RD_HIGH = 5'd10, S_RD_COPY = 5'd11,
                     S_RD_END = 5'd12, S_WR_COPY = 5'd13, S_WR_LOW = 5'd14, S_WR_HIGH = 5'd15,
                     S_ROM_FAIL = 5'd16, S_SC_CMD = 5'd17, S_SC_LOW = 5'd18, S_SC_HIGH = 5'd19,
                     S_SC_CMP = 5'd20, S_NO_DISK = 5'd21, S_ID_LOW = 5'd22, S_ID_HIGH = 5'd23,
                     S_ID_ADDR = 5'd24, S_ID_BYTE = 5'd25, S_ID_SUM = 5'd26;
    reg [4:0]  st;
    reg        unit, wr_none;
    reg [8:0]  chunk;
    reg [12:0] n;
    reg [11:0] tick;
    reg [15:0] sector_t;
    reg        any_disk;
    reg [3:0]  sc_e, sc_k;              // the directory entry, the character of its name
    reg [1:0]  sc_ph;
    reg        dropping = 1'b0;
    // the path's two sums, CRC-16s a bit at a time: this part's, and the last part's going on through this one
    reg [15:0] id_a, id_b;
    reg [7:0]  id_c;
    function automatic [15:0] crc_bit(input [15:0] c, input d);
        crc_bit = {c[14:0], 1'b0} ^ ((c[15] ^ d) ? 16'h1021 : 16'h0000);
    endfunction
    initial gid = 16'd0;

    // the name as a directory entry has it: eight characters, space-padded, and the extension
    function automatic [7:0] human_ch(input [3:0] k);
        case (k)
            4'd0: human_ch = "H"; 4'd1: human_ch = "U"; 4'd2: human_ch = "M"; 4'd3: human_ch = "A";
            4'd4: human_ch = "N"; 4'd8: human_ch = "S"; 4'd9: human_ch = "Y"; 4'd10: human_ch = "S";
            default: human_ch = " ";
        endcase
    endfunction
    wire       sc_ok = b_byte == human_ch(sc_k);

    localparam [8:0] ROM_CHUNKS = 9'd256;      // 1 MB

    // A DIM has a 256-byte header ahead of whole sectors and upstream counts in 512 bytes from the file's
    // start, so a disk's last sector is half past its end. Only what's there is asked for.
    wire        req_unit = (mist_rd != 2'b00) ? mist_rd[1] : mist_wr[1];
    wire [21:0] req_off  = {mist_lba[12:0], 9'd0};
    wire [21:0] req_size = {1'b0, req_unit ? drive1_size : drive0_size};
    wire        req_none = req_off >= req_size;
    wire [21:0] req_left = req_size - req_off;
    wire [31:0] req_len  = (req_left < 22'd512) ? {10'd0, req_left} : 32'd512;

    assign busy  = (st != S_IDLE) && ldr_done;
    assign taking = st == S_RD_COPY || st == S_RD_END || st == S_WR_COPY || (st == S_RD_HIGH && t_done) ||
                    (st == S_IDLE && ldr_done && (mist_rd != 2'b00 || mist_wr != 2'b00));
    assign state = st;

    always @(posedge clk) begin
        mist_buffwr <= 1'b0;
        b_we        <= 1'b0;

        // the time a sector takes, the card's and the bus's together
        if (diag_clr) sector_peak <= 16'd0;
        if (st == S_IDLE) begin
            tick     <= 12'd0;
            sector_t <= 16'd0;
        end else begin
            tick <= tick + 12'd1;
            if (&tick) sector_t <= sector_t + 16'd1;
            if (ldr_done && sector_t > sector_peak) sector_peak <= sector_t;
        end
        if (drop) dropping <= 1'b1;
        if (st == S_IDLE && !drop) dropping <= 1'b0;
        if (t_done && t_err != 3'd0) err <= 1'b1;
        if (diag_clr) err <= 1'b0;

        if (rst) begin
            st       <= S_WAIT;
            t_read   <= 1'b0;
            t_write  <= 1'b0;
            t_getfile <= 1'b0;
            gid      <= 16'd0;
            ldr_aen  <= 1'b0;
            ldr_wr   <= 1'b0;
            ldr_done <= 1'b0;
            rom_fail <= 1'b0;
            no_disk  <= 1'b0;
            human    <= 7'd0;
            scan_idx <= 3'd0;
            any_disk <= 1'b0;
            mist_ack <= 2'b00;
            chunk    <= 9'd0;
            err      <= 1'b0;
        end else case (st)
            S_WAIT: if (go) begin
                ldr_aen <= 1'b1;
                st      <= S_ROM_CMD;
            end

            // ------------------------------------------------------- boot ROM
            S_ROM_CMD: begin
                if (chunk == ROM_CHUNKS) begin
                    ldr_aen  <= 1'b0;
                    scan_idx <= 3'd0;
                    st       <= S_SC_CMD;
                end else begin
                    t_id     <= 16'd1;
                    t_offset <= {11'd0, chunk, 12'd0};
                    t_length <= 32'd4096;
                    t_read   <= 1'b1;
                    st       <= S_ROM_LOW;
                end
            end
            S_ROM_LOW: if (!t_done) st <= S_ROM_HIGH;
            S_ROM_HIGH: if (t_done) begin
                t_read <= 1'b0;
                n      <= 13'd0;
                if (t_err != 3'd0) begin
                    ldr_aen  <= 1'b0;
                    rom_fail <= 1'b1;
                    st       <= S_ROM_FAIL;
                end else
                    st <= S_ROM_ADDR;
            end
            S_ROM_FAIL: ;                       // until the core is loaded again
            S_ROM_ADDR: begin
                b_addr <= n[11:0];
                st     <= S_ROM_DATA;
            end
            S_ROM_DATA: begin                   // the RAM's clock, then its byte
                st <= S_ROM_ACK;
            end
            S_ROM_ACK: begin
                if (!ldr_wr) begin
                    ldr_addr <= {chunk[7:0], n[11:0]};
                    ldr_wdat <= b_byte;
                    ldr_wr   <= 1'b1;
                end else if (ldr_ack) begin
                    ldr_wr <= 1'b0;
                    st     <= S_ROM_NAK;
                end
            end
            S_ROM_NAK: if (!ldr_ack) begin
                if (n[11:0] == 12'hFFF) begin
                    chunk <= chunk + 9'd1;
                    st    <= S_ROM_CMD;
                end else begin
                    n  <= n + 13'd1;
                    st <= S_ROM_ADDR;
                end
            end

            // ------------------------------------------------------- boot disk
            S_SC_CMD: begin
                if (scan_idx == 3'd7) begin
                    if (any_disk) begin
                        t_id      <= 16'd10;
                        t_getfile <= 1'b1;
                        st        <= S_ID_LOW;
                    end else begin
                        no_disk  <= 1'b1;
                        st       <= S_NO_DISK;
                    end
                end else if (scan_size == 21'd0) begin
                    scan_idx <= scan_idx + 3'd1;
                end else begin
                    any_disk <= 1'b1;
                    if (scan_size < 21'h001700)          // too short to hold the sector: no
                        scan_idx <= scan_idx + 3'd1;
                    else begin
                        t_id     <= 16'd10 + {13'd0, scan_idx};
                        t_offset <= scan_size[8] ? 32'h00001500 : 32'h00001400;
                        t_length <= 32'd512;
                        t_read   <= 1'b1;
                        st       <= S_SC_LOW;
                    end
                end
            end
            S_SC_LOW: if (!t_done) st <= S_SC_HIGH;
            S_SC_HIGH: if (t_done) begin
                t_read <= 1'b0;
                sc_e   <= 4'd0;
                sc_k   <= 4'd0;
                sc_ph  <= 2'd0;
                if (t_err != 3'd0) begin            // unread: taken as not a boot disk
                    scan_idx <= scan_idx + 3'd1;
                    st       <= S_SC_CMD;
                end else
                    st <= S_SC_CMP;
            end
            // sixteen 32-byte entries, a name's eleven characters each, three clocks a byte: the
            // address, the RAM's clock, then its byte
            S_SC_CMP: begin
                sc_ph <= sc_ph + 2'd1;
                if (sc_ph == 2'd0) b_addr <= {3'd0, sc_e, 1'b0, sc_k};
                if (sc_ph == 2'd2) begin
                    sc_ph <= 2'd0;
                    if (sc_ok && sc_k == 4'd10) begin
                        human[scan_idx] <= 1'b1;
                        scan_idx        <= scan_idx + 3'd1;
                        st              <= S_SC_CMD;
                    end else if (sc_ok)
                        sc_k <= sc_k + 4'd1;
                    else if (sc_e == 4'd15) begin
                        scan_idx <= scan_idx + 3'd1;
                        st       <= S_SC_CMD;
                    end else begin
                        sc_e <= sc_e + 4'd1;
                        sc_k <= 4'd0;
                    end
                end
            end
            S_NO_DISK: ;                        // until the core is loaded again

            // ------------------------------------------------------- the game
            S_ID_LOW: if (!t_done) st <= S_ID_HIGH;
            S_ID_HIGH: if (t_done) begin
                t_getfile <= 1'b0;
                n         <= 13'd0;
                id_a      <= 16'hFFFF;
                id_b      <= 16'hFFFF;
                if (t_err != 3'd0) begin
                    ldr_done <= 1'b1;
                    st       <= S_IDLE;
                end else
                    st <= S_ID_ADDR;
            end
            S_ID_ADDR: begin
                b_addr <= n[11:0];
                sc_ph  <= 2'd0;
                sc_k   <= 4'd0;
                st     <= S_ID_BYTE;
            end
            S_ID_BYTE: begin                    // the RAM's clock, then its byte
                sc_ph <= 2'd1;
                id_c  <= b_byte;
                if (sc_ph != 2'd0) begin
                    if (b_byte == 8'd0 || n[8]) begin
                        gid      <= (id_b == 16'd0) ? 16'd1 : id_b;
                        ldr_done <= 1'b1;
                        st       <= S_IDLE;
                    end else if (b_byte == "/") begin
                        id_b <= id_a;
                        id_a <= 16'hFFFF;
                        n    <= n + 13'd1;
                        st   <= S_ID_ADDR;
                    end else
                        st <= S_ID_SUM;
                end
            end
            S_ID_SUM: begin
                id_a <= crc_bit(id_a, id_c[7]);
                id_b <= crc_bit(id_b, id_c[7]);
                id_c <= {id_c[6:0], 1'b0};
                sc_k <= sc_k + 4'd1;
                if (sc_k == 4'd7) begin
                    n  <= n + 13'd1;
                    st <= S_ID_ADDR;
                end
            end

            // -------------------------------------------------------- sectors
            S_IDLE: if (!hold) begin
                if (mist_rd != 2'b00) begin
                    unit     <= mist_rd[1];
                    t_id     <= mist_rd[1] ? drive1_id : drive0_id;
                    t_offset <= {mist_lba[22:0], 9'd0};
                    t_length <= req_len;
                    if (req_none) begin              // nothing there: the window's bytes as they are
                        mist_ack[mist_rd[1]] <= 1'b1;
                        n  <= 13'd0;
                        st <= S_RD_COPY;
                    end else begin
                        t_read <= 1'b1;
                        st     <= S_RD_LOW;
                    end
                end else if (mist_wr != 2'b00) begin
                    unit           <= mist_wr[1];
                    t_id           <= mist_wr[1] ? drive1_id : drive0_id;
                    t_offset       <= {mist_lba[22:0], 9'd0};
                    t_length       <= req_len;
                    wr_none        <= req_none;
                    mist_ack[mist_wr[1]] <= 1'b1;
                    n              <= 13'd0;
                    mist_buffaddr  <= 9'd0;
                    st             <= S_WR_COPY;
                end
            end

            S_RD_LOW: if (!t_done) st <= S_RD_HIGH;
            S_RD_HIGH: if (t_done && (dropping || drop)) begin
                t_read <= 1'b0;
                st     <= S_IDLE;
            end else if (t_done && !hold) begin
                t_read         <= 1'b0;
                mist_ack[unit] <= 1'b1;
                n              <= 13'd0;
                st             <= S_RD_COPY;
            end
            // four clocks a byte: the address, the RAM's clock, then its byte over to the FDC
            S_RD_COPY: begin
                n <= n + 13'd1;
                if (n[1:0] == 2'd0) b_addr <= {3'd0, n[10:2]};
                if (n[1:0] == 2'd2) begin
                    mist_buffaddr <= n[10:2];
                    mist_buffdout <= b_byte;
                    mist_buffwr   <= 1'b1;
                end
                if (n == 13'd2047) st <= S_RD_END;
            end
            S_RD_END: begin
                mist_ack[unit] <= 1'b0;
                st             <= S_IDLE;
            end

            // the FDC's buffer answers a clock after its address; its byte goes into the window
            S_WR_COPY: begin
                n <= n + 13'd1;
                if (n[1:0] == 2'd0) mist_buffaddr <= n[10:2];
                if (n[1:0] == 2'd2) begin
                    b_addr <= {3'd0, n[10:2]};
                    b_din  <= mist_buffdin;
                    b_we   <= 1'b1;
                end
                if (n == 13'd2047) begin
                    mist_ack[unit] <= 1'b0;
                    if (wr_none) st <= S_IDLE;
                    else begin
                        t_write <= 1'b1;
                        st      <= S_WR_LOW;
                    end
                end
            end
            S_WR_LOW: if (!t_done) st <= S_WR_HIGH;
            S_WR_HIGH: if (t_done) begin
                t_write <= 1'b0;
                st      <= S_IDLE;
            end

            default: st <= S_IDLE;
        endcase
    end

endmodule

`default_nettype wire
