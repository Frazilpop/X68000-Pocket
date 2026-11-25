// SPDX-License-Identifier: GPL-3.0-or-later
// The DMAC as rebuilt (dut) and as released (ref) on one bus: each sees its own address while it has the
// bus, as X68K_top's abus gives it, and the CPU's otherwise; everything else they share.
module dmac_pair(
  input clk, input ce, input rstn, input scsi_mode,
  input [23:0] cpu_addr, input m_as, input b_rd, input [1:0] b_wr, input [15:0] b_din, input b_ack,
  input [3:0] drq, input [3:0] pcli, input donei,
  output [23:0] r_addr, output r_as, output r_rwn, output r_uds, output r_lds, output [15:0] r_dout, output r_doe,
  output r_conte, output [3:0] r_dack, output [3:0] r_pclo, output [3:0] r_done, output r_drd, output r_dwr,
  output r_int, output [7:0] r_ivect, output r_sab,
  output [23:0] n_addr, output n_as, output n_rwn, output n_uds, output n_lds, output [15:0] n_dout, output n_doe,
  output n_conte, output [3:0] n_dack, output [3:0] n_pclo, output [3:0] n_done, output n_drd, output n_dwr,
  output n_int, output [7:0] n_ivect, output n_sab
);
  wire [23:0] r_ain = r_conte ? r_addr : cpu_addr;
  wire [23:0] n_ain = n_conte ? n_addr : cpu_addr;
  wire r_dtc, n_dtc;
  dma63450_ref ref(.addrin(r_ain), .m_as(m_as), .b_rd(b_rd), .b_wr(b_wr), .b_addr(r_addr), .b_as(r_as), .b_rwn(r_rwn),
    .b_uds(r_uds), .b_lds(r_lds), .b_dout(r_dout), .b_doe(r_doe), .b_din(b_din), .b_ack(b_ack), .b_conte(r_conte),
    .drq0(drq[0]), .dack0(r_dack[0]), .pcli0(pcli[0]), .pclo0(r_pclo[0]), .doneo0(r_done[0]),
    .drq1(drq[1]), .dack1(r_dack[1]), .pcli1(pcli[1]), .pclo1(r_pclo[1]), .doneo1(r_done[1]),
    .drq2(drq[2]), .dack2(r_dack[2]), .pcli2(pcli[2]), .pclo2(r_pclo[2]), .doneo2(r_done[2]),
    .drq3(drq[3]), .dack3(r_dack[3]), .pcli3(pcli[3]), .pclo3(r_pclo[3]), .doneo3(r_done[3]),
    .d_rd(r_drd), .d_wr(r_dwr), .donei(donei), .dtc(r_dtc), .int(r_int), .ivect(r_ivect), .iack(1'b0),
    .clk(clk), .ce(ce), .is_ch3(1'b0), .scsi_mode(scsi_mode), .rstn(rstn), .ch3_sabevt(r_sab));
  DMA63450 dut(.addrin(n_ain), .m_as(m_as), .b_rd(b_rd), .b_wr(b_wr), .b_addr(n_addr), .b_as(n_as), .b_rwn(n_rwn),
    .b_uds(n_uds), .b_lds(n_lds), .b_dout(n_dout), .b_doe(n_doe), .b_din(b_din), .b_ack(b_ack), .b_conte(n_conte),
    .drq0(drq[0]), .dack0(n_dack[0]), .pcli0(pcli[0]), .pclo0(n_pclo[0]), .doneo0(n_done[0]),
    .drq1(drq[1]), .dack1(n_dack[1]), .pcli1(pcli[1]), .pclo1(n_pclo[1]), .doneo1(n_done[1]),
    .drq2(drq[2]), .dack2(n_dack[2]), .pcli2(pcli[2]), .pclo2(n_pclo[2]), .doneo2(n_done[2]),
    .drq3(drq[3]), .dack3(n_dack[3]), .pcli3(pcli[3]), .pclo3(n_pclo[3]), .doneo3(n_done[3]),
    .d_rd(n_drd), .d_wr(n_dwr), .donei(donei), .dtc(n_dtc), .int(n_int), .ivect(n_ivect), .iack(1'b0),
    .clk(clk), .ce(ce), .is_ch3(1'b0), .scsi_mode(scsi_mode), .rstn(rstn), .ch3_sabevt(n_sab));
endmodule
