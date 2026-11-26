// SPDX-License-Identifier: GPL-3.0-or-later
// X68000 for Analogue Pocket — save states: the 68000 by code fed to it, the freeze and the settle
//
// The 68000 is fx68k as upstream has it, with nothing added: its state is taken through its own bus.
//
// TAKING IT. A save asks the CPU for a level 7 interrupt (ss_ipl7), which it takes at its next
// instruction boundary. Its interrupt acknowledge is the clean point: from that cycle on the engine
// owns the CPU's bus (the machine sees the CPU idle), and once the machine has nothing under way that
// the state can't hold (clean), it freezes. The exception frame the CPU pushes (SR, PC; a push made
// before the acknowledge went to RAM as well, which is free stack, and is caught on the way) is kept
// by its address bits [2:1]; the vector read gets the code page here, and the CPU runs
//     MOVEM.L D0-D7/A0-A7,$EAFF00 ; MOVE USP,A0 ; MOVE.L A0,$EAFF40 ; BRA.S *
// the engine keeping the writes, A7 being the frame's address. It is then parked, looping.
//
// LETTING GO, in the run that saved and in a loaded one alike: the loop's word becomes a NOP and the
// CPU runs on into
//     MOVEA.L $EAFF40,A0 ; MOVE A0,USP ; MOVEM.L $EAFF00,D0-D7/A0-A6 ; MOVEA.L $EAFF3C,A7 ;
//     [SUBQ.L #4,2(A7)] ; RTE
// its reads answered from the words kept. The first read of the frame waits until memcont has settled
// (ss_settle: the write buffer out, the read caches empty, the SDRAM idle) and the CPU's E clock is at
// the same count, so from that clock the two runs are the same; the RTE's next fetch, from the saved
// PC, is the let-go: the bus back to the machine and the freeze down. The SUBQ is there when the CPU
// was stopped (STOP) at the save: it goes back to the STOP. A loaded run resets the CPU (alone), gives
// it this page's address for its reset vector, and joins the same code at the NOP.
//
// THE WORDS (w_addr, a word each; the file's 68000 part): 0-31 D0-D7, A0-A7 (A7 the supervisor
// stack after the frame), high word first; 32-33 USP; 34-37 the frame, by address bits [2:1];
// 38 bit 0: stopped. Readable and writable while frozen (ss_status 2).
//
// The code page EAFE00-EAFEFF and the words' EAFF00-EAFF7F lie in the I/O window's expansion
// space, where no program runs or keeps a stack.

`default_nettype none

module x68k_state (
    input  wire        clk,             // clk40, the machine's
    input  wire        rst,             // the machine's reset (power-up, launch, Reset Game)

    input  wire        ss_save,         // pulse: take the machine at its next clean point
    input  wire        ss_load,         // pulse: a load: the machine frozen, the CPU reset and held
    input  wire        ss_go,           // pulse: let go
    output wire [1:0]  ss_status,       // 0 running, 1 busy, 2 frozen (the words readable, writable), 3 error

    input  wire [5:0]  w_addr,
    input  wire        w_rd,
    input  wire        w_wr,
    input  wire [15:0] w_di,
    output reg  [15:0] w_do,

    input  wire        clean,           // the machine has nothing under way the state can't hold

    input  wire        cpu_as, cpu_rw, cpu_uds, cpu_lds,
    input  wire [2:0]  cpu_fc,
    input  wire [23:1] cpu_addr,
    input  wire [15:0] cpu_dout,
    input  wire        cpu_en2,         // the CPU's PHI2 enable
    input  wire        cpu_pwrup,       // its power-up reset
    output wire        own,             // the CPU's bus is the engine's
    output reg         dtack_n,
    output reg         vpa_n,
    output reg  [15:0] din,
    output reg         ipl7,
    output reg         cpu_rst,

    output reg         freeze,
    output reg         settle,
    input  wire        settled,         // memcont's, clk80

    output reg  [15:0] dbg_wait,        // the longest wait for a clean point, in units of 1024 clocks
    output reg         dbg_stop         // the last save found the CPU stopped
);

    localparam [15:0] PAGE_CODE = 16'hEAFE;      // cpu_addr[23:8]
    localparam [15:0] PAGE_WORD = 16'hEAFF;
    localparam [3:0]  E_AT      = 4'd9;          // the E count the first frame read is let go on

    // ------------------------------------------------------------------ the CPU's E clock, counted
    // fx68k counts its E clock on PHI2 and clears it only at its power-up reset
    reg  [3:0] ecnt = 4'd0;
    always @(posedge clk)
        if (cpu_pwrup) ecnt <= 4'd0;
        else if (cpu_en2) ecnt <= (ecnt == 4'd9) ? 4'd0 : ecnt + 4'd1;

    // the CPU's clocks since its last bus cycle: a CPU found idle this long before the interrupt was
    // stopped (no instruction goes 255 clocks without one; the DMAC stops the CPU's clock, not this)
    reg  [7:0] gap = 8'd0;
    reg        as_q = 1'b0;
    always @(posedge clk) begin
        as_q <= cpu_as;
        if (cpu_as) gap <= 8'd0;
        else if (cpu_en2 && gap != 8'hFF) gap <= gap + 8'd1;
    end
    wire as_rise = cpu_as & ~as_q;

    reg  [1:0] settled_s = 2'b00;
    always @(posedge clk) settled_s <= {settled_s[0], settled};

    // ------------------------------------------------------------------ the words
    reg  [15:0] words [0:63];
    reg  [5:0]  wa;
    reg  [15:0] wd;
    reg         we;
    reg  [5:0]  ra;
    reg  [15:0] rq;
    always @(posedge clk) begin
        if (we) words[wa] <= wd;
        rq <= words[ra];
    end

    // ------------------------------------------------------------------ the code
    reg         release_r, was_stop;
    reg  [15:0] code;
    always @* begin
        case (cpu_addr[7:1])
        7'h00: code = 16'h48F9;  7'h01: code = 16'hFFFF;  7'h02: code = 16'h00EA;  7'h03: code = 16'hFF00;
        7'h04: code = 16'h4E68;
        7'h05: code = 16'h23C8;  7'h06: code = 16'h00EA;  7'h07: code = 16'hFF40;
        7'h08: code = release_r ? 16'h4E71 : 16'h60FE;
        7'h09: code = 16'h2079;  7'h0A: code = 16'h00EA;  7'h0B: code = 16'hFF40;
        7'h0C: code = 16'h4E60;
        7'h0D: code = 16'h4CF9;  7'h0E: code = 16'h7FFF;  7'h0F: code = 16'h00EA;  7'h10: code = 16'hFF00;
        7'h11: code = 16'h2E79;  7'h12: code = 16'h00EA;  7'h13: code = 16'hFF3C;
        7'h14: code = was_stop ? 16'h59AF : 16'h4E71;
        7'h15: code = was_stop ? 16'h0002 : 16'h4E71;
        7'h16: code = 16'h4E73;
`ifdef SS_SCRAMBLE
        // the simulation's: a loaded run's registers set to rubbish first, so a register the
        // restore missed shows
        7'h20: code = 16'h4CF9;  7'h21: code = 16'hFFFF;  7'h22: code = 16'h00EA;  7'h23: code = 16'hFF80;
        7'h24: code = 16'h4E60;
        7'h25: code = 16'h4EF9;  7'h26: code = 16'h00EA;  7'h27: code = 16'hFE10;
`endif
        default: code = 16'h4E71;
        endcase
    end
`ifdef SS_SCRAMBLE
    localparam [15:0] RESET_PC = 16'hFE40;
    reg [31:0] junk = 32'h1234_5678;
`else
    localparam [15:0] RESET_PC = 16'hFE10;
`endif

    // ------------------------------------------------------------------ the engine
    localparam E_RUN = 3'd0, E_TAKE = 3'd1, E_IACK = 3'd2, E_FRAME = 3'd3, E_CODE = 3'd4, E_LRST = 3'd5;
    reg  [2:0]  st = E_RUN;
    reg         own_r = 1'b0, err = 1'b0, parked = 1'b0, held = 1'b0, frame_read = 1'b0, nofreeze = 1'b0;
    reg  [8:0]  rcnt;
    reg  [26:0] tmr;
    reg         first_as;
    // the cycle being answered
    reg         cyc = 1'b0, cyc_ds = 1'b0, cyc_done = 1'b0;
    reg  [2:0]  cyc_lat;
    reg  [2:0]  kind;
    localparam K_CODE = 3'd0, K_WORD = 3'd1, K_FRAME = 3'd2, K_CONST = 3'd3, K_IACK = 3'd4, K_JUNK = 3'd5;
    reg  [15:0] konst;

    wire fetch    = cpu_fc[1] & ~cpu_fc[0];                      // program space (FC 010, 110)
    wire iack     = &cpu_fc;
    // the engine's own acknowledge is level 7's; one for an interrupt already under way goes to the machine
    wire iack7    = iack && cpu_addr[3:1] == 3'b111;
    wire in_code  = cpu_addr[23:8] == PAGE_CODE;
    wire in_word  = cpu_addr[23:8] == PAGE_WORD;
    // the let-go: the first fetch from outside the page once the restore is under way
    wire letgo    = st == E_CODE && release_r && frame_read && cpu_as && fetch && !in_code;
    assign own    = (own_r | (st == E_TAKE && cpu_as && iack7)) & ~letgo;
    assign ss_status = err ? 2'd3 : st == E_RUN ? 2'd0 :
                       ((st == E_CODE && parked && !release_r && !nofreeze) || (st == E_LRST && held)) ? 2'd2 : 2'd1;

    always @(posedge clk) begin
        we <= 1'b0;
        if (w_rd) ra <= w_addr;
        w_do <= rq;
`ifdef SS_SCRAMBLE
        junk <= {junk[30:0], junk[31] ^ junk[21] ^ junk[1] ^ junk[0]};
`endif

        // ---- a cycle of the CPU's on the engine's bus: decoded when its strobes come (a write's come
        // later than its AS), answered two clocks on; an acknowledge is answered with VPA
        if (own && as_rise) begin cyc <= 1'b1; cyc_ds <= 1'b0; cyc_done <= 1'b0; cyc_lat <= 3'd0; end
        if (cyc && !cyc_ds && (iack || cpu_uds || cpu_lds)) begin
            cyc_ds <= 1'b1; cyc_lat <= 3'd0;
            kind <= K_CONST; konst <= 16'h4E71;
            if (iack) kind <= K_IACK;
            else if (fetch && in_code) kind <= K_CODE;
            else if (st == E_LRST) begin
                // the reset vectors: the stack anywhere, the PC this page's
                case (cpu_addr[2:1])
                2'd0: konst <= 16'h00EA;  2'd1: konst <= 16'hFF80;
                2'd2: konst <= 16'h00EA;  default: konst <= RESET_PC;
                endcase
            end
            else if (st == E_FRAME || st == E_IACK) begin
                if (cpu_rw) konst <= cpu_addr[1] ? 16'hFE00 : 16'h00EA;    // the vector: this page
                else kind <= K_FRAME;
            end
            else if (in_word) begin
`ifdef SS_SCRAMBLE
                kind <= cpu_addr[7] ? K_JUNK : K_WORD;
`else
                kind <= K_WORD;
`endif
                ra <= cpu_addr[6:1];
            end
            else begin
                kind <= K_FRAME;
                ra <= 6'd34 + {4'd0, cpu_addr[2:1]};
            end
        end
        if (cyc && cyc_ds) begin
            if (cyc_lat != 3'd7) cyc_lat <= cyc_lat + 3'd1;
            // a write's data is out with its strobes
            if (!cpu_rw && cyc_lat == 3'd0 && !cyc_done) begin
                if (kind == K_WORD) begin we <= 1'b1; wa <= cpu_addr[6:1]; wd <= cpu_dout; end
                if (kind == K_FRAME) begin we <= 1'b1; wa <= 6'd34 + {4'd0, cpu_addr[2:1]}; wd <= cpu_dout; end
                if (st == E_CODE && kind == K_WORD && cpu_addr[6:1] == 6'd33) parked <= 1'b1;   // USP's low word: all out
            end
            if (cyc_lat == 3'd1 && !cyc_done) begin
                case (kind)
                K_CODE:  din <= code;
                K_WORD, K_FRAME: din <= rq;
                K_IACK:  din <= 16'hFFFF;
`ifdef SS_SCRAMBLE
                K_JUNK:  din <= junk[15:0];
`endif
                default: din <= konst;
                endcase
            end
            if (cyc_lat >= 3'd2 && !cyc_done) begin
                if (kind == K_IACK) begin
                    if (freeze || nofreeze) begin vpa_n <= 1'b0; cyc_done <= 1'b1; end
                end
                else if (kind == K_FRAME && cpu_rw && st == E_CODE && release_r && !frame_read) begin
                    // the first read of the frame: memcont settled and the E clock at its count first
                    if (!nofreeze) settle <= 1'b1;
                    if (nofreeze || (settled_s[1] && cpu_en2 && ecnt == E_AT)) begin
                        frame_read <= 1'b1; dtack_n <= 1'b0; cyc_done <= 1'b1;
                    end
                end
                else begin dtack_n <= 1'b0; cyc_done <= 1'b1; end
            end
        end
        if (cyc && !cpu_as) begin cyc <= 1'b0; dtack_n <= 1'b1; vpa_n <= 1'b1; end
        if (frame_read) settle <= 1'b0;

        // ---- the program's own pushes ahead of the acknowledge: kept as they go to RAM
        if (st == E_TAKE && cpu_as && !cpu_rw && (cpu_uds | cpu_lds) && !own) begin
            we <= 1'b1; wa <= 6'd34 + {4'd0, cpu_addr[2:1]}; wd <= cpu_dout;
        end

        // ---- the words, read and written as the file
        if (w_wr && ss_status == 2'd2) begin we <= 1'b1; wa <= w_addr; wd <= w_di; end
        if (w_wr && ss_status == 2'd2 && w_addr == 6'd38) was_stop <= w_di[0];

        tmr <= tmr + 27'd1;

        case (st)
        E_RUN:
            if (ss_save) begin
                err <= 1'b0; ipl7 <= 1'b1; first_as <= 1'b1; was_stop <= 1'b0; tmr <= '0;
                st <= E_TAKE;
            end
            else if (ss_load) begin
                err <= 1'b0; freeze <= 1'b1; own_r <= 1'b1; cpu_rst <= 1'b1; rcnt <= '0; held <= 1'b0;
                release_r <= 1'b0; frame_read <= 1'b0;
                st <= E_LRST;
            end

        E_TAKE: begin
            if (as_rise && first_as) begin first_as <= 1'b0; was_stop <= gap == 8'hFF; end
            if (cpu_as && iack7) begin
                // the acknowledge: the bus is the engine's from here
                own_r <= 1'b1; ipl7 <= 1'b0; tmr <= '0; parked <= 1'b0; release_r <= 1'b0;
                frame_read <= 1'b0; nofreeze <= 1'b0;
                st <= E_IACK;
            end
            else if (&tmr[24:0]) begin ipl7 <= 1'b0; err <= 1'b1; st <= E_RUN; end    // never taken
        end

        E_IACK: begin
            if (clean && !freeze) begin
                freeze <= 1'b1;
                if (tmr[25:10] > dbg_wait) dbg_wait <= tmr[25:10];
                st <= E_FRAME;
            end
            else if (&tmr[26:0]) begin
                // no clean point in 3 s: the CPU sent back as it came, the machine never stopped
                err <= 1'b1; nofreeze <= 1'b1; st <= E_FRAME;
            end
        end

        E_FRAME:
            if (cpu_as && fetch) begin
                dbg_stop <= was_stop;
                we <= 1'b1; wa <= 6'd38; wd <= {15'd0, was_stop};
                st <= E_CODE;
            end

        E_CODE: begin
            if ((ss_go || nofreeze) && parked && !release_r) release_r <= 1'b1;
            if (ss_load && ss_status == 2'd2) begin
                cpu_rst <= 1'b1; rcnt <= '0; held <= 1'b0; release_r <= 1'b0; frame_read <= 1'b0;
                st <= E_LRST;
            end
            if (letgo) begin
                own_r <= 1'b0; freeze <= 1'b0; parked <= 1'b0; release_r <= 1'b0; frame_read <= 1'b0;
                nofreeze <= 1'b0;
                st <= E_RUN;
            end
        end

        E_LRST: begin
            // the CPU in its reset with its clock running, until the words are in and the go comes;
            // then out of it, to this page's code
            if (rcnt != 9'h1FF) rcnt <= rcnt + 9'd1;
            if (rcnt == 9'd255) held <= 1'b1;
            if (held && ss_go) begin
                cpu_rst <= 1'b0; held <= 1'b0; release_r <= 1'b1; parked <= 1'b1;
            end
            if (!cpu_rst && cpu_as && fetch && in_code) st <= E_CODE;
        end

        default: st <= E_RUN;
        endcase

        if (rst) begin
            st <= E_RUN; own_r <= 1'b0; err <= 1'b0; ipl7 <= 1'b0; cpu_rst <= 1'b0; freeze <= 1'b0;
            settle <= 1'b0; parked <= 1'b0; release_r <= 1'b0; frame_read <= 1'b0; held <= 1'b0;
            nofreeze <= 1'b0; cyc <= 1'b0; dtack_n <= 1'b1; vpa_n <= 1'b1;
        end
    end

    initial begin
        dtack_n = 1'b1; vpa_n = 1'b1; din = 16'h0; ipl7 = 1'b0; cpu_rst = 1'b0; freeze = 1'b0; settle = 1'b0;
        dbg_wait = 16'd0; dbg_stop = 1'b0; release_r = 1'b0; was_stop = 1'b0;
    end

endmodule

`default_nettype wire
