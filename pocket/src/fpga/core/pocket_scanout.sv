// SPDX-License-Identifier: GPL-3.0-or-later
// X68000 for Analogue Pocket: the board's scan line to the APF video bus, on one fixed clock
//
// THE CLOCK. The machine's dots come at 4.9 to 34.8 MHz as the program chooses, from a fractional
// enable on clk80. APF's video clock stays at 40.0125 MHz in every mode: DE is high across a line's
// active span, and SKIP is high on every clock of it that carries no new pixel, so the scaler latches
// one value a dot. Nothing to reprogram when a game changes mode, and no line store but the one 15 kHz (Docked)
// uses (below).
//
// THE CROSSING. clk40 rises with every other edge of clk80, and two pixels are always at least two
// clocks of clk80 apart, so at most one lands between two edges of clk40. So a pixel is held on clk80
// with a toggle, and clk40 takes them together: the toggle having changed says there's a pixel.
// This is a synchronous path the fitter times, with no synchroniser.
//
// THE BUS (Analogue: Bus Communication, VIDEO). VS and HS are single-cycle pulses, an HS never within
// three clocks of a VS. DE rises and falls once a line, never in the same clock as HS or the clock
// next to it, and SKIP is only ever high with DE. The scaler takes its "set scaler slot" word on the
// first clock after DE falls: the slot in bits 15:13, function 0 in bits 2:0, taking effect the next
// frame. Everywhere else with DE low the bus is zero. (DE a clock a pixel, with gaps inside a line,
// is what the first build did: the Pocket showed a red field with fine vertical lines, 5 Nov.)
//
// THE SLOT is found from the raster: the pixels in the last line and the lines in the last frame,
// each to the next of the sizes video.json lists. So a mode nobody listed still gets a picture.
//
// THE CROP. The board gives two blanks: the box (hb, vb), upstream's nominal CRT area for the mode
// with the program's window centred in it, and the window itself (hbw, vbw: CRTC R04-R07). The box
// goes out unless the pair of sizes is one of two known here, where the window goes out alone:
//   384 x 224 in 512 x 256 (15 kHz, as Final Fight and SF2 use it)   4:3, slot 6
//   256 x 512 in 384 x 512 (HRL, as Cho Ren Sha uses it)             2.667 : 3 = 8:9, slot 7
// Slot 6 is the arcade's own 384 x 224 at 4:3, as MAME shows this window too: the box's 4:3 in the
// window's proportion (8:7, an unadjusted monitor) drew these arcade pictures 14 % too narrow, round
// shapes tall. Slot 7 is the box's 4:3 in the window's proportion, as the X68000's monitor shows a
// game drawn for it.
// Where the window already fills the box's width nothing is gained: the Pocket's screen is 10:9,
// and a picture wider than that is as wide either way. Any other pair keeps the box, so a mode
// nobody listed is shown whole, as before.
//
// 15 KHZ (DOCKED) (dac15). Analogue's DAC puts out 15 kHz only and lays "Can't be displayed on DAC"
// over a 31 kHz raster: every 512-line mode here, double-scanned or not. With dac15 on, a frame of
// over 300 lines goes out a line for each pair, counted from the top of the window, where the CRTC
// starts its doubling (from VS the pairs fell across two lines of the picture, each half of one and
// half of the next, in Bubble Bobble): the first line kept in a line store and blank on the bus, its
// HS the one that goes out; the second's DE and pixels, each the mean of the two lines' (the second's
// HS swallowed). So a line out is two of the board's long (15.75 kHz, HRL's 15.53), about 284 lines a
// frame, the refresh the board's: a double-scanned picture is exactly as drawn, and a real 512-line
// one (Human68k's text, a 512-line title) keeps every line, as a mean, so a stroke one line thin stays
// at half its level instead of going. It goes into the slots a 15 kHz picture already has, so no slot
// of the screen's changes: 256 wide to 256 x 256 (slot 5), anything wider to 512 x 256 (slot 1), HRL's
// 384 with every third pixel latched twice, 768 two pixels out of three, each the mean of a pixel and
// the one before it (so every pixel is in one or two of them), each still 4:3. The crop to HRL's
// window is off with it (the box goes out, as the X68000's own monitor shows it); Final Fight's stays.
// dac15 is taken with the slot, at VS, so a frame never changes part way and the lines follow the slot
// word. The overlay is drawn over the means, unblended. With it off every clock of the bus is as
// before.

`default_nettype none

module pocket_scanout (
    input  wire         clk80,
    input  wire         ce,             // a pixel on r, g, b, for one clock of clk80
    input  wire         hs, vs,         // levels
    input  wire         hb, vb,         // the box
    input  wire         hbw, vbw,       // the window
    input  wire [7:0]   r, g, b,

    input  wire         clk40,
    input  wire         dac15,          // 15 kHz (Docked) (above), on clk40
    input  wire         black,          // the picture black, the syncs running
    input  wire         cut,            // a save state under way: the board's raster stops, or starts again
                                        // where the file has it
    input  wire         own_raster,     // the boot ROM not in yet: no syncs from the board, black. The
                                        // scan-out goes to its own raster by itself too, once the board has
                                        // given no whole frame for a second: a machine that never started, or
                                        // has switched itself off, still shows the overlay
    input  wire         diag_on,
    input  wire         bars,
    input  wire [1:0]   msg,            // a message in the middle (pocket_diag lists them)
    input  wire [15:0]  flags,
    input  wire [255:0] cnt,

    output reg  [23:0]  video_rgb,
    output reg          video_de = 1'b0,
    output reg          video_hs,
    output reg          video_vs,
    output reg          video_skip = 1'b0
);

    // ------------------------------------------------------------------ clk80
    reg [23:0] h_rgb;
    reg        h_hs, h_vs, h_hb, h_vb, h_hbw, h_vbw, h_tog = 1'b0;
    always @(posedge clk80) if (ce) begin
        h_rgb <= {r, g, b};
        h_hs  <= hs;
        h_vs  <= vs;
        h_hb  <= hb;
        h_vb  <= vb;
        h_hbw <= hbw;
        h_vbw <= vbw;
        h_tog <= ~h_tog;
    end

    // ------------------------------------------------------------------ clk40
    reg [23:0] s_rgb;
    reg        s_hs, s_vs, s_hb, s_vb, s_hbw, s_vbw, s_tog = 1'b0, s_tog_d = 1'b0;
    always @(posedge clk40) begin
        s_rgb   <= h_rgb;
        s_hs    <= h_hs;
        s_vs    <= h_vs;
        s_hb    <= h_hb;
        s_vb    <= h_vb;
        s_hbw   <= h_hbw;
        s_vbw   <= h_vbw;
        s_tog   <= h_tog;
        s_tog_d <= s_tog;
    end

    // ------------------------------------------------------- the bars' raster
    // Until the boot ROM is in, the IPL hasn't set the CRTC, which gives no syncs at all. So the screen
    // (black, the message, or the bars and the overlay when it's on) runs on a raster of the scan-out's
    // own: 256 x 256 (slot 5), a pixel every 8 clocks, 320 a line (64 us), 262 lines.
    reg        own = 1'b1, own_q = 1'b1;
    reg  [2:0] o_div = 3'd0;
    reg  [8:0] o_x = 9'd0, o_y = 9'd0;
    // The board's frames, whether they go out or not: a VS with 127 lines or more before it. (A CRTC nobody
    // has programmed pulses its VS too, at 593 Hz, with no line between.)
    reg        s_vs_q = 1'b0, s_hs_q = 1'b0, dead = 1'b0;
    reg  [6:0] lines = 7'd0;
    reg [25:0] dead_t = 26'd0;                      // clocks since the last
    always @(posedge clk40) begin
        s_vs_q <= s_vs;
        s_hs_q <= s_hs;
        if (s_vs & ~s_vs_q) lines <= 7'd0;
        else if (s_hs & ~s_hs_q & ~(&lines)) lines <= lines + 7'd1;
        if (own_raster | cut | (s_vs & ~s_vs_q & (&lines))) begin
            dead_t <= 26'd0;
            dead   <= 1'b0;
        end else if (dead_t == 26'd40000000) dead <= 1'b1;
        else dead_t <= dead_t + 26'd1;
    end
    always @(posedge clk40) begin
        own_q <= own_raster | dead;
        own   <= own_q;
        o_div <= o_div + 3'd1;
        if (o_div == 3'd0) begin
            o_x <= (o_x == 9'd319) ? 9'd0 : o_x + 9'd1;
            if (o_x == 9'd319) o_y <= (o_y == 9'd261) ? 9'd0 : o_y + 9'd1;
        end
    end
    wire o_hb = (o_x < 9'd32) || (o_x >= 9'd288);
    wire o_vb = (o_y < 9'd3)  || (o_y >= 9'd259);

    reg         crop = 1'b0;                        // the window goes out, not the box (below)
    wire        hide;                               // the first line of a pair, for the DAC (below)
    wire [23:0] dac_rgb;                            // the pixel, blended for the DAC (below)
    wire        new_pix = own ? (o_div == 3'd1) : (s_tog ^ s_tog_d);
    wire        b_hb    = own ? o_hb : s_hb;            // the box
    wire        b_vb    = own ? o_vb : s_vb;
    wire        w_hb    = own ? o_hb : s_hbw;           // the window
    wire        w_vb    = own ? o_vb : s_vbw;
    wire        m_hb    = crop ? w_hb : b_hb;           // what goes out
    wire        m_vb    = crop ? w_vb : b_vb;
    wire        m_hs    = own ? (o_x >= 9'd4 && o_x < 9'd20) : s_hs;
    wire        m_vs    = own ? (o_y == 9'd0) : s_vs;
    reg         s_hs_d = 1'b0, s_vs_d = 1'b0, hs_pend = 1'b0, line_ok = 1'b0;
    wire        vs_rise = m_vs & ~s_vs_d;
    wire        out_hb  = m_hb | hide;              // a line stored for the DAC is all blank on the bus
    wire        s_de    = ~(out_hb | m_vb);

    // ---------------------------------------------------------------- overlay
    wire [7:0] dr, dg, db;
    pocket_diag u_diag (
        .clk    (clk40),
        .ce_pix (new_pix),
        .hblank (out_hb),
        .vblank (m_vb),
        .r_in   (dac_rgb[23:16]), .g_in (dac_rgb[15:8]), .b_in (dac_rgb[7:0]),
        .enable (diag_on),
        .bars   (bars),
        .blank  (own),
        .msg    (msg),
        .flags  (flags),
        .cnt    (cnt),
        .r_out  (dr), .g_out (dg), .b_out (db)
    );

    // ------------------------------------------------------------------- slot
    // Both rasters are counted every frame, whichever goes out: pixels in a line, lines with any. At
    // VS the slot for the frame just ended is chosen; it goes out after every line's DE in the next
    // frame, and the scaler takes it from the frame after that, so the crop follows it a frame later
    // and the two change on the same picture.
    wire       de_b = ~(b_hb | b_vb);
    wire       de_w = ~(w_hb | w_vb);
    reg  [9:0] xb = 10'd0, yb = 10'd0, wb = 10'd0, xw = 10'd0, yw = 10'd0, ww = 10'd0;
    reg        seen_b = 1'b0, seen_w = 1'b0, vs_q = 1'b0, crop_next = 1'b0;
    reg        half = 1'b0, half_next = 1'b0;      // one line of each pair goes out (dac15)
    reg  [1:0] wide = 2'd0, wide_next = 2'd0;      // 1: 384 to 512, every third pixel twice; 2: 768 to 512,
                                                   //   two of three, blended (dac15)
    reg  [2:0] slot = 3'd3;
    wire       crop6 = wb == 10'd512 && yb == 10'd256 && ww == 10'd384 && yw == 10'd224;
    wire       crop7 = wb == 10'd384 && yb == 10'd512 && ww == 10'd256 && yw == 10'd512;
    always @(posedge clk40) begin
        vs_q <= m_vs;
        if (new_pix) begin
            if (de_b) begin
                xb     <= xb + 10'd1;
                seen_b <= 1'b1;
            end else if (seen_b) begin                  // the line's last pixel has gone
                wb     <= xb;
                xb     <= 10'd0;
                seen_b <= 1'b0;
                yb     <= yb + 10'd1;
            end
            if (de_w) begin
                xw     <= xw + 10'd1;
                seen_w <= 1'b1;
            end else if (seen_w) begin
                ww     <= xw;
                xw     <= 10'd0;
                seen_w <= 1'b0;
                yw     <= yw + 10'd1;
            end
        end
        if (m_vs && !vs_q) begin
            yb        <= 10'd0;
            yw        <= 10'd0;
            crop      <= crop_next;
            crop_next <= crop6 | (crop7 & ~dac15);
            half      <= half_next;
            half_next <= dac15 & (yb > 10'd300);
            wide      <= wide_next;
            wide_next <= (!dac15 || crop6) ? 2'd0 :
                         (wb > 10'd256 && wb <= 10'd384) ? 2'd1 : (wb > 10'd512) ? 2'd2 : 2'd0;
            slot      <= crop6 ? 3'd6 :
                         dac15 ? ((wb <= 10'd256) ? 3'd5 : 3'd1) :
                         crop7 ? 3'd7 :
                         (yb > 10'd300) ?
                         ((wb <= 10'd256) ? 3'd0 : (wb <= 10'd384) ? 3'd2 :
                          (wb <= 10'd512) ? 3'd4 : 3'd3) :
                         ((wb <= 10'd256) ? 3'd5 : (wb <= 10'd512) ? 3'd1 : 3'd3);
        end
    end

    // A frame a save state cuts (its raster stopped for the save, or the file's raster started part way
    // through it) gives counts that are no mode at all, and the slot chosen from them goes to the scaler for
    // the frame after next: a loaded game showed two frames in the wrong slot, a 256 x 512 picture in the
    // 256 x 256 one. So the picture stays black for the two frames after the last one cut, the first whose
    // slot was chosen from a whole frame being the first shown.
    reg        cut_now = 1'b0;
    reg  [1:0] cut_hist = 2'b00;
    always @(posedge clk40) begin
        if (cut) cut_now <= 1'b1;
        if (m_vs && !vs_q) begin
            cut_hist <= {cut_hist[0], cut_now | cut};
            cut_now  <= cut;
        end
    end
    wire       cut_black = cut | cut_now | (|cut_hist);

    // ------------------------------------------------------ 15 kHz (Docked)
    // second: the line now is the second of its pair. The first HS after VS starts line 0, a first when
    // ph is 0 and a second when it is 1; ph is turned at VS when the window's top line in the frame
    // just ended was a second, as the CRTC doubles from that line. A frame with no window keeps it. p3:
    // the pixel's place in threes along the line, for the widths; dup_q: the clock after a pixel
    // latched once more. HRL's pixels are at least two clocks apart, so the repeat never meets the next
    // one.
    reg        second = 1'b1, dup_q = 1'b0;
    reg        ph = 1'b0, ph_next = 1'b0, w_top = 1'b0;   // w_top: the window's top line has come
    reg  [1:0] p3 = 2'd0;
    wire       hs_rise = m_hs & ~s_hs_d;
    always @(posedge clk40) begin
        if (vs_rise)      second <= ~hs_rise ^ ph_next;
        else if (hs_rise) second <= ~second;
        if (vs_rise) begin
            ph    <= ph_next;
            w_top <= 1'b0;
        end else if (new_pix && de_w && !w_top) begin
            ph_next <= ph ^ second;
            w_top   <= 1'b1;
        end
        if (new_pix) p3 <= s_de ? ((p3 == 2'd2) ? 2'd0 : p3 + 2'd1) : 2'd0;
        dup_q <= new_pix & s_de & wide[0] & (p3 == 2'd2);
    end
    assign     hide  = half & ~second & ~own;
    wire       hs_keep = ~half | own | (vs_rise ? ~ph_next : second);  // the HS starts a pair
    wire       latch = (new_pix & ~(wide[1] & (p3 == 2'd0))) | dup_q;

    // The line store: the first line of a pair written at its pixels' places, read back under the
    // second's. The read is a clock late, so its address is the place the next pixel will have; l_ok
    // says the first line had pixels at all (a box starting on a pair's second line has none to blend).
    (* ramstyle = "no_rw_check, M10K" *) reg [23:0] lbuf [0:1023];
    reg  [23:0] l_q;
    reg  [9:0]  lx = 10'd0;
    reg         l_ok = 1'b0;
    wire        m_de  = ~(m_hb | m_vb);
    wire        l_px  = new_pix & m_de;
    wire [9:0]  lx_nx = hs_rise ? 10'd0 : lx + {9'd0, l_px};
    always @(posedge clk40) begin
        lx  <= lx_nx;
        l_q <= lbuf[lx_nx];
        if (l_px && !second) lbuf[lx] <= s_rgb;
        if (hs_rise && second) l_ok <= 1'b0;                  // a pair starts
        else if (l_px && !second) l_ok <= 1'b1;
    end
    function automatic [23:0] mean(input [23:0] a, input [23:0] b);
        reg [8:0] r, g, bl;
        begin
            r  = {1'b0, a[23:16]} + {1'b0, b[23:16]};
            g  = {1'b0, a[15:8]}  + {1'b0, b[15:8]};
            bl = {1'b0, a[7:0]}   + {1'b0, b[7:0]};
            mean = {r[8:1], g[8:1], bl[8:1]};
        end
    endfunction
    // v: the pair's mean; h: v with the pixel before it, where 768 goes to 512 (h_prev: the last v)
    reg  [23:0] h_prev = 24'd0;
    wire [23:0] v_rgb  = (half & second & l_ok) ? mean(l_q, s_rgb) : s_rgb;
    always @(posedge clk40) if (new_pix) h_prev <= v_rgb;
    assign      dac_rgb = wide[1] ? mean(h_prev, v_rgb) : v_rgb;

    // -------------------------------------------------------------------- bus
    // s_de is the level of the latest pixel, and changes only with one: DE rises on a line's first
    // pixel and falls on the first blank one after its last, SKIP fills the clocks between. DE may
    // only rise once an HS has gone out since it last fell, so a raster with no syncs (the CRTC before
    // the IPL has set it) gives no DE at all rather than one APF can't read.
    reg [1:0]  since_vs = 2'd3;
    wire       de_next = s_de & (video_de | line_ok);
    always @(posedge clk40) begin
        s_hs_d <= m_hs;
        s_vs_d <= m_vs;

        video_vs <= vs_rise;
        if (vs_rise) since_vs <= 2'd0;
        else if (since_vs != 2'd3) since_vs <= since_vs + 2'd1;

        // HS out only with DE low in this clock and the one before it; DE no sooner than a clock after
        video_hs <= 1'b0;
        if ((hs_rise & hs_keep) || hs_pend) begin
            if (since_vs >= 2'd2 && !vs_rise && !de_next && !video_de) begin
                video_hs <= 1'b1;
                hs_pend  <= 1'b0;
            end else
                hs_pend  <= 1'b1;
        end
        if (video_hs)              line_ok <= 1'b1;
        else if (de_next)          line_ok <= 1'b0;

        video_de   <= de_next;
        video_skip <= de_next & ~latch;
        if (de_next) begin
            if (!dup_q)                                // a repeat keeps the pixel it repeats
                video_rgb <= (black | cut_black) ? 24'd0 : {dr, dg, db};
        end
        else if (video_de)
            video_rgb <= {8'd0, slot, 13'd0};          // DE has just fallen
        else
            video_rgb <= 24'd0;
    end

endmodule

`default_nettype wire
