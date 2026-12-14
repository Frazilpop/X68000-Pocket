// SPDX-License-Identifier: GPL-3.0-or-later
// The simulation's top for this tree: the real core_top, from APF's bridge to the chips' pins, with
// the SDRAM and the two PSRAMs modelled. main.cpp plays APF and the clocks.
module sim_port (
  input  wire        clk_74a,
  input  wire        clk80,
  input  wire        clk40,
  input  wire        clk40_90,

  input  wire [31:0] bridge_addr,
  input  wire        bridge_rd,
  output wire [31:0] bridge_rd_data,
  input  wire        bridge_wr,
  input  wire [31:0] bridge_wr_data,

  input  wire [31:0] cont1_key,
  input  wire [31:0] cont2_key,

  output wire [23:0] video_rgb,
  output wire        video_de,
  output wire        video_hs,
  output wire        video_vs,
  output wire        video_skip,

  // what the bench reads, in the board's words
  output wire [23:0] t_abus,
  output wire [15:0] t_dbus,
  output wire [15:0] t_cpu_o,
  output wire        t_as, t_uds_n, t_lds_n, t_rw_n, t_ack,
  output wire [2:0]  t_fc,
  output wire        t_dma,
  output wire [23:1] t_eab,
  output wire        t_asn, t_rwn,
  output wire [15:0] snd_l, snd_r,
  output wire [15:0] ym_l, ym_r,          // the FM chip's own output and the ADPCM decoder's, ahead of the mix
  output wire [11:0] pcm_raw,
  output wire        aud_new,             // the resampler wrote a new 48 kHz sample on this clock
  output wire [15:0] flags,
  output wire [9:0]  t_pad,               // {keyboard set up, Auto's strobe seen, port A's strobe, rapid shot pressing, port A's six lines}
  output wire [31:0] t_lba,
  output wire [9:0]  t_drv,               // {touch1, touch0, pre_off, drive 1's file, drive 0's file}
  output wire [9:0]  t_fd,                // {program's eject (2), swap ready, its 5 s up, mounted (2), ejected (2), disk in (2)}
  output wire [6:0]  t_ss_mon,            // a save's clean point's terms: {vbl, DMAC on the bus, vidcont busy, KBCONV idle,
                                          //   pocket_kbd idle, FM busy, a sector passing}
  output int unsigned sdram_viol, psram0_viol, psram1_viol,
  output wire [15:0] psram0_bcr, psram1_bcr,
  // graphics VRAM's fetch, the bench's own measure, each since the last t_clr (main.cpp: every frame):
  // the most clocks of 40 MHz a raster line (hcomp to hcomp) spent filling or clearing, that line's
  // length, and the CPU's longest wait
  input  wire        t_clr,
  // the save-state engine, held from main.cpp (--state-fork)
  input  wire        t_ss_save, t_ss_load, t_ss_go,
  output wire [1:0]  t_ss_status,
  input  wire [23:0] t_ss_prst,
  input  wire [1:0]  t_ss_hold,
  input  wire [1:0]  t_ss_frc,
  // the scan-out against a reference (build.sh with SCANOUT_REF=<commit>): that commit's pocket_scanout and
  // this tree's with dac15 held off, both on core_top's scan-out's inputs. t_ref_diff counts the clocks
  // their buses differ; the reference's bus comes out, for the 15 kHz picture to be set beside it
  output wire [23:0] t_ref_rgb,
  output wire        t_ref_de, t_ref_hs, t_ref_vs, t_ref_skip,
  output int unsigned t_ref_diff,
  output reg  [15:0] gv_busy_peak,
  output reg  [15:0] gv_busy_line,
  output reg  [7:0]  gv_wait_peak
);
  wire [12:0] dram_a;
  wire [1:0]  dram_ba, dram_dqm;
  wire [15:0] dram_dq;
  wire        dram_clk, dram_cke, dram_ras_n, dram_cas_n, dram_we_n;
  wire [15:0] sd_o;
  wire        sd_oe;
  assign dram_dq = sd_oe ? sd_o : 16'hzzzz;

  sdram_model u_sdram (
    .clk(dram_clk), .cke(dram_cke), .ras_n(dram_ras_n), .cas_n(dram_cas_n), .we_n(dram_we_n),
    .ba(dram_ba), .a(dram_a), .dqm(dram_dqm), .dq_i(dram_dq), .dq_o(sd_o), .dq_oe(sd_oe),
    .violations(sdram_viol), .reads_served(), .writes_served()
  );

  wire [21:16] c0_a, c1_a;
  wire [15:0]  c0_dq, c1_dq, c0_o, c1_o;
  wire         c0_oe, c1_oe, c0_clk, c1_clk;
  wire         c0_adv, c0_cre, c0_ce, c0_oen, c0_we, c0_ub, c0_lb;
  wire         c1_adv, c1_cre, c1_ce, c1_oen, c1_we, c1_ub, c1_lb;
  assign c0_dq = c0_oe ? c0_o : 16'hzzzz;
  assign c1_dq = c1_oe ? c1_o : 16'hzzzz;

  psram_model #(.LAT_R(`PSRAM_LAT_R), .LAT_W(`PSRAM_LAT_W)) u_cram0 (
    .clk(clk80), .a(c0_a), .dq_i(c0_dq), .dq_oe_i(1'b0), .dq_o(c0_o), .dq_oe_o(c0_oe), .cram_clk(c0_clk),
    .adv_n(c0_adv), .cre(c0_cre), .ce0_n(c0_ce), .oe_n(c0_oen), .we_n(c0_we), .ub_n(c0_ub), .lb_n(c0_lb),
    .violations(psram0_viol), .bcr(psram0_bcr)
  );
  psram_model #(.LAT_R(`PSRAM_LAT_R), .LAT_W(`PSRAM_LAT_W)) u_cram1 (
    .clk(clk80), .a(c1_a), .dq_i(c1_dq), .dq_oe_i(1'b0), .dq_o(c1_o), .dq_oe_o(c1_oe), .cram_clk(c1_clk),
    .adv_n(c1_adv), .cre(c1_cre), .ce0_n(c1_ce), .oe_n(c1_oen), .we_n(c1_we), .ub_n(c1_ub), .lb_n(c1_lb),
    .violations(psram1_viol), .bcr(psram1_bcr)
  );

  core_top u_core (
    .clk_74a(clk_74a), .clk_74b(clk_74a),
    .port_ir_rx(1'b1), .cram0_wait(1'b0), .cram1_wait(1'b0),
    .cram0_a(c0_a), .cram0_dq(c0_dq), .cram0_clk(c0_clk), .cram0_adv_n(c0_adv), .cram0_cre(c0_cre),
    .cram0_ce0_n(c0_ce), .cram0_ce1_n(), .cram0_oe_n(c0_oen), .cram0_we_n(c0_we), .cram0_ub_n(c0_ub), .cram0_lb_n(c0_lb),
    .cram1_a(c1_a), .cram1_dq(c1_dq), .cram1_clk(c1_clk), .cram1_adv_n(c1_adv), .cram1_cre(c1_cre),
    .cram1_ce0_n(c1_ce), .cram1_ce1_n(), .cram1_oe_n(c1_oen), .cram1_we_n(c1_we), .cram1_ub_n(c1_ub), .cram1_lb_n(c1_lb),
    .dram_a(dram_a), .dram_ba(dram_ba), .dram_dq(dram_dq), .dram_dqm(dram_dqm), .dram_clk(dram_clk), .dram_cke(dram_cke),
    .dram_ras_n(dram_ras_n), .dram_cas_n(dram_cas_n), .dram_we_n(dram_we_n),
    .vblank(1'b0), .dbg_rx(1'b1), .user2(1'b1),
    .video_rgb(video_rgb), .video_rgb_clock(), .video_rgb_clock_90(), .video_de(video_de), .video_skip(video_skip),
    .video_vs(video_vs), .video_hs(video_hs),
    .audio_mclk(), .audio_adc(1'b0), .audio_dac(), .audio_lrck(),
    .bridge_endian_little(), .bridge_addr(bridge_addr), .bridge_rd(bridge_rd), .bridge_rd_data(bridge_rd_data),
    .bridge_wr(bridge_wr), .bridge_wr_data(bridge_wr_data),
    .cont1_key(cont1_key), .cont2_key(cont2_key), .cont3_key(32'd0), .cont4_key(32'd0),
    .cont1_joy(32'd0), .cont2_joy(32'd0), .cont3_joy(32'd0), .cont4_joy(32'd0),
    .cont1_trig(16'd0), .cont2_trig(16'd0), .cont3_trig(16'd0), .cont4_trig(16'd0),
    .t_ss_save(t_ss_save), .t_ss_load(t_ss_load), .t_ss_go(t_ss_go), .t_ss_status(t_ss_status), .t_ss_prst(t_ss_prst), .t_ss_hold(t_ss_hold), .t_ss_frc(t_ss_frc)
  );

  assign t_pad   = {u_core.kbd_ready, u_core.strobed, u_core.str_a, u_core.rapid_ok & u_core.k1[9] & ~u_core.rap1[1], u_core.joy_a};
  assign t_abus  = u_core.u_x68k.chip.abus;
  assign t_dbus  = u_core.u_x68k.chip.dbus;
  assign t_cpu_o = u_core.u_x68k.chip.mpu_od;
  assign t_as    = u_core.u_x68k.chip.b_as;
  assign t_uds_n = u_core.u_x68k.chip.b_udsn;
  assign t_lds_n = u_core.u_x68k.chip.b_ldsn;
  assign t_rw_n  = u_core.u_x68k.chip.b_rwn;
  assign t_ack   = u_core.u_x68k.chip.b_ack;
  assign t_fc    = u_core.u_x68k.chip.mpu_fc;
  assign t_dma   = u_core.u_x68k.chip.dma_bconte;
  assign t_asn   = u_core.u_x68k.chip.i_asn;
  assign t_rwn   = u_core.u_x68k.chip.i_rwn;
  assign t_eab   = u_core.u_x68k.chip.mpu_addr[23:1];
  assign snd_l   = u_core.aud_l;                   // what goes to the I2S: the mix at 48 kHz (pocket_audio_interp)
  assign snd_r   = u_core.aud_r;
  assign ym_l    = u_core.u_x68k.chip.opm_sndr;    // swapped back, as core_top swaps pSndL and pSndR
  assign ym_r    = u_core.u_x68k.chip.opm_sndl;
  assign pcm_raw = u_core.u_x68k.chip.pcm_snd;
  assign aud_new = u_core.u_resample.e3;
  assign flags   = u_core.diag_flags;
  assign t_lba   = u_core.mist_lba;
  assign t_drv   = {u_core.touch1, u_core.touch0, u_core.pre_off, 1'b0, u_core.drv1_r, u_core.drv0_r};
  assign t_fd    = {u_core.fd_eject_cmd, u_core.fd_swap_ok, u_core.fd_wait_on == u_core.FD_SWAP_ON, u_core.fd_mounted,
                    u_core.fd_ejected, u_core.u_x68k.chip.fdc_indisk};

  assign t_ss_mon = {u_core.ss_vbl, u_core.ss_dma_bus, u_core.ss_vidbusy, u_core.ss_kbidle, u_core.kbd_idle, u_core.ss_opmbusy,
                     u_core.disk_taking};

`ifdef SCANOUT_REF
  wire [23:0] o_rgb;
  wire        o_de, o_hs, o_vs, o_skip;
  pocket_scanout_ref u_scan_ref (
    .clk80(u_core.u_scanout.clk80), .ce(u_core.u_scanout.ce), .hs(u_core.u_scanout.hs), .vs(u_core.u_scanout.vs),
    .hb(u_core.u_scanout.hb), .vb(u_core.u_scanout.vb), .hbw(u_core.u_scanout.hbw), .vbw(u_core.u_scanout.vbw),
    .r(u_core.u_scanout.r), .g(u_core.u_scanout.g), .b(u_core.u_scanout.b), .clk40(u_core.u_scanout.clk40),
    .black(u_core.u_scanout.black), .cut(u_core.u_scanout.cut), .own_raster(u_core.u_scanout.own_raster),
    .diag_on(u_core.u_scanout.diag_on), .bars(u_core.u_scanout.bars), .msg(u_core.u_scanout.msg),
    .flags(u_core.u_scanout.flags), .cnt(u_core.u_scanout.cnt),
    .video_rgb(t_ref_rgb), .video_de(t_ref_de), .video_hs(t_ref_hs), .video_vs(t_ref_vs), .video_skip(t_ref_skip)
  );
  pocket_scanout u_scan_off (
    .clk80(u_core.u_scanout.clk80), .ce(u_core.u_scanout.ce), .hs(u_core.u_scanout.hs), .vs(u_core.u_scanout.vs),
    .hb(u_core.u_scanout.hb), .vb(u_core.u_scanout.vb), .hbw(u_core.u_scanout.hbw), .vbw(u_core.u_scanout.vbw),
    .r(u_core.u_scanout.r), .g(u_core.u_scanout.g), .b(u_core.u_scanout.b), .clk40(u_core.u_scanout.clk40),
    .dac15(1'b0),
    .black(u_core.u_scanout.black), .cut(u_core.u_scanout.cut), .own_raster(u_core.u_scanout.own_raster),
    .diag_on(u_core.u_scanout.diag_on), .bars(u_core.u_scanout.bars), .msg(u_core.u_scanout.msg),
    .flags(u_core.u_scanout.flags), .cnt(u_core.u_scanout.cnt),
    .video_rgb(o_rgb), .video_de(o_de), .video_hs(o_hs), .video_vs(o_vs), .video_skip(o_skip)
  );
  reg [3:0] ref_start = 4'd0;
  initial t_ref_diff = 0;
  always @(posedge clk40) begin
    if (ref_start != 4'hF) ref_start <= ref_start + 4'd1;
    else if ({t_ref_rgb, t_ref_de, t_ref_hs, t_ref_vs, t_ref_skip} != {o_rgb, o_de, o_hs, o_vs, o_skip}) t_ref_diff <= t_ref_diff + 1;
  end
`else
  assign t_ref_rgb = 24'd0;
  assign {t_ref_de, t_ref_hs, t_ref_vs, t_ref_skip} = 4'd0;
  assign t_ref_diff = 0;
`endif

  wire gv_hcomp = u_core.u_x68k.chip.gvram_psram_i.hcomp;
  wire gv_fill  = u_core.u_x68k.chip.gvram_psram_i.fill_active | u_core.u_x68k.chip.gvram_psram_i.clr_active;
  wire [7:0] gv_wait = u_core.u_x68k.chip.gvram_psram_i.cpu_wait;
  reg  gv_hcomp_q = 1'b0;
  reg  [15:0] gv_busy = 16'd0, gv_len = 16'd0;
  always @(posedge clk40) begin
    gv_hcomp_q <= gv_hcomp;
    if (gv_hcomp && !gv_hcomp_q) begin
      if (gv_busy > gv_busy_peak) begin gv_busy_peak <= gv_busy; gv_busy_line <= gv_len; end
      gv_busy <= {15'd0, gv_fill};
      gv_len  <= 16'd1;
    end else begin
      if (gv_fill && gv_busy != 16'hFFFF) gv_busy <= gv_busy + 16'd1;
      if (gv_len != 16'hFFFF) gv_len <= gv_len + 16'd1;
    end
    if (gv_wait > gv_wait_peak) gv_wait_peak <= gv_wait;
    if (t_clr) begin gv_busy_peak <= 16'd0; gv_busy_line <= 16'd0; gv_wait_peak <= 8'd0; end
  end
`ifdef RCPY_LOG
  // SIM_VFLAGS=-DRCPY_LOG (with SIM_OBJ= for a build of its own): the raster copy's handshake, event by event,
  // in clocks of 40 MHz, into rcpy.log in the translation's folder (the run's working directory). A stop
  // finding busy with the memory side still on a block is marked HAZARD, two acknowledges within four
  // clocks CLOSE.
  wire rc_start = u_core.u_x68k.chip.rcpy.start, rc_stop = u_core.u_x68k.chip.rcpy.stop;
  wire rc_busy  = u_core.u_x68k.chip.rcpy.busy,  rc_cpy  = u_core.u_x68k.chip.rcpy.cpy;
  wire rc_ack   = u_core.u_x68k.chip.rcpy.ack,   rc_ce   = u_core.u_x68k.chip.rcpy.ce;
  wire tv_act   = u_core.u_x68k.chip.tvram_psram_i.cpy_active, tv_pend = u_core.u_x68k.chip.tvram_psram_i.cpy_pending;
  wire rc_iow   = u_core.u_x68k.chip.iowait_rcpy;
  integer rl;
  longint unsigned cyc = 0, last_ack = 0;
  reg q_start = 0, q_stop = 0, q_busy = 0, q_ack = 0, q_act = 0, q_pend = 0, q_iow = 0;
  initial rl = $fopen("rcpy.log", "w");
  always @(posedge clk40) begin
    cyc <= cyc + 1;
    q_start <= rc_start; q_stop <= rc_stop; q_busy <= rc_busy; q_ack <= rc_ack; q_act <= tv_act; q_pend <= tv_pend; q_iow <= rc_iow;
    if (rc_start != q_start) $fwrite(rl, "%0d start %0d\n", cyc, rc_start);
    if (rc_stop && !q_stop) $fwrite(rl, "%0d stop busy %0d tv_act %0d tv_pend %0d%s\n", cyc, rc_busy, tv_act, tv_pend,
                                    (rc_busy && (tv_act || tv_pend)) ? " HAZARD" : "");
    if (rc_busy != q_busy) $fwrite(rl, "%0d busy %0d\n", cyc, rc_busy);
    if (rc_ce && rc_cpy) $fwrite(rl, "%0d cpy\n", cyc);
    if (rc_ack != q_ack) begin
      $fwrite(rl, "%0d ack%s\n", cyc, (cyc - last_ack < 5) ? " CLOSE" : "");
      last_ack <= cyc;
    end
    if (tv_act != q_act) $fwrite(rl, "%0d tv_act %0d\n", cyc, tv_act);
    if (tv_pend != q_pend) $fwrite(rl, "%0d tv_pend %0d\n", cyc, tv_pend);
    if (rc_iow != q_iow) $fwrite(rl, "%0d iowait %0d\n", cyc, rc_iow);
  end
`endif
endmodule
