// SPDX-License-Identifier: GPL-3.0-or-later
// The DMAC in lockstep: the rebuilt one (n_) and the released one (r_) driven by one random machine, every
// output compared every clock. The CPU programs channels (sensible modes mostly, anything now and then),
// starts, halts, continues and aborts them and reads every register back; memory answers the DMAC's cycles
// after a random wait, with chain tables where the bench points BAR; the requests, PCL and DONE lines move
// on their own. b_addr is compared while a strobe is out and b_dout while it is driven: between transfers
// the rebuilt one shows its engine's last address, upstream the next channel's own.
//   run [cycles] [seed]
#include "Vdmac_pair.h"
#include "verilated.h"
#include "verilated_vcd_c.h"
#include <cstdio>
#include <cstdlib>
#include <cstdint>
#include <vector>
#include <deque>

static uint64_t rs;
static uint32_t rnd() { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return (uint32_t)(rs >> 11); }
static int rr(int n) { return rnd() % n; }
static bool pr(int permille) { return rr(1000) < permille; }

// memory: a hash, except the chain tables
static const uint32_t ARR = 0x0C0000, LNK = 0x0D0000;
static uint16_t mem(uint32_t a) {
  a &= 0xfffffe;
  if (a >= ARR && a < ARR + 0x600) {          // array chain: 6 bytes an entry
    uint32_t k = (a - ARR) / 6, w = (a - ARR) % 6 / 2;
    if (w == 0) return 0x0002;
    if (w == 1) return (uint16_t)(0x1000 + 0x40 * k + ((k % 13 == 12) ? 1 : 0));
    return (uint16_t)((k % 17 == 16) ? 0 : 1 + k % 5);
  }
  if (a >= LNK && a < LNK + 0xa00) {          // link chain: 10 bytes an entry
    uint32_t k = (a - LNK) / 10, w = (a - LNK) % 10 / 2;
    if (w == 0) return 0x0003;
    if (w == 1) return (uint16_t)(0x2000 + 0x40 * k);
    if (w == 2) return (uint16_t)((k % 19 == 18) ? 0 : 1 + k % 4);
    uint32_t nx = (k % 4 == 3) ? 0 : (k % 23 == 22) ? LNK + 10 * (k + 1) + 1 : LNK + 10 * (k + 1);
    return w == 3 ? (uint16_t)(nx >> 16) : (uint16_t)nx;
  }
  uint32_t h = a * 2654435761u; h ^= h >> 15; return (uint16_t)h;
}

struct Op { int kind; uint32_t addr; uint16_t data; int be; };   // kind 0 none, 1 read, 2 write
static std::deque<Op> q;
static void wr(int ch, int off, uint16_t d, int be = 3) { q.push_back({2, 0xe84000u + ch * 0x40 + (off & 0x3e), d, be}); }
static void wb(int ch, int off, uint8_t d) {   // a byte to an odd or even address
  if (off & 1) wr(ch, off, d, 1); else wr(ch, off, (uint16_t)(d << 8), 2);
}
static void rd(int ch, int off) { q.push_back({1, 0xe84000u + ch * 0x40 + (off & 0x3e), 0, 3}); }
static void idle(int n) { for (int i = 0; i < n; i++) q.push_back({0, (uint32_t)(0x100000 + rr(0x100000)) & ~1u, 0, 3}); }

static int pickch() { int x = rr(100); return x < 35 ? 0 : x < 70 ? 3 : x < 92 ? 2 : 1; }

static void program() {
  int ch = pickch();
  int x = rr(100);
  if (x < 8) {                       // anything at all
    int n = 1 + rr(6);
    for (int i = 0; i < n; i++) {
      int off = rr(64);
      if (pr(500)) rd(rr(4), off); else wr(rr(4), off, (uint16_t)rnd(), 1 + rr(3));
    }
    return;
  }
  if (x < 20) {                      // look at everything
    for (int i = 0; i < 64; i += 2) if (pr(400)) rd(ch, i);
    return;
  }
  if (x < 30) {                      // poke a running channel: halt, continue, abort, protected writes
    int y = rr(6);
    if (y == 0) wb(ch, 0x07, 0x20 | (pr(500) ? 0x08 : 0));
    else if (y == 1) wb(ch, 0x07, pr(500) ? 0x08 : 0);
    else if (y == 2) { wr(ch, 0x1a, (uint16_t)(1 + rr(4))); wr(ch, 0x1c, 0); wr(ch, 0x1e, (uint16_t)(0x3000 + 2 * rr(64))); wb(ch, 0x07, 0x48); }
    else if (y == 3) wb(ch, 0x07, 0x10);
    else if (y == 4) wr(ch, rr(2) ? 0x0a : 0x0e, (uint16_t)rnd());
    else wr(ch, 0x04, (uint16_t)rnd(), 1 + rr(3));
    rd(ch, 0); rd(ch, 0x0a);
    return;
  }
  if (x < 38) { wr(ch, 0, 0xff00); rd(ch, 0); return; }   // clear the status
  // set a channel up and start it
  wr(ch, 0, 0xff00);
  int xrm = pr(150) ? 1 : (int[]){0, 2, 3}[rr(3)];
  int dtype = pr(850) ? 0 : 1 + rr(3);
  int dps = rr(2), pcl = rr(4);
  int dir = rr(2), btd = rr(2), size = rr(4);
  int chain = pr(700) ? 0 : pr(800) ? (rr(2) ? 2 : 3) : 1;
  int reqg = rr(4);
  int mac = pr(950) ? rr(3) : 3, dac = pr(950) ? rr(3) : 3;
  if (pr(600)) { dtype = 0; if (dps && (size == 3 || (size == 0 && (reqg & 2)))) size = 1; xrm = pr(200) ? 0 : 2 + rr(2); }
  uint16_t dcr = (uint16_t)((xrm << 14) | (dtype << 12) | (dps << 11) | (pcl << 8));
  uint16_t ocr = (uint16_t)((dir << 7) | (btd << 6) | (size << 4) | (chain << 2) | reqg);
  wr(ch, 0x04, dcr | ocr);
  wb(ch, 0x06, (uint8_t)((mac << 2) | dac));
  int odd = pr(100) ? 1 : 0;
  uint16_t mtc = pr(30) ? 0 : pr(50) ? (uint16_t)(20 + rr(300)) : (uint16_t)(1 + rr(10));
  wr(ch, 0x0a, mtc);
  uint32_t mar = (0x010000 + 2 * rr(0x8000)) | odd, dar = (0x020000 + 2 * rr(0x8000)) | (pr(100) ? 1 : 0);
  if (pr(100)) dar = 0xe84000 + 0x40 * rr(4) + 2 * rr(32);   // pointing at the DMAC itself: left out (see main)
  wr(ch, 0x0c, (uint16_t)(mar >> 16)); wr(ch, 0x0e, (uint16_t)mar);
  wr(ch, 0x14, (uint16_t)(dar >> 16)); wr(ch, 0x16, (uint16_t)dar);
  uint32_t bar = chain == 2 ? ARR + 6 * rr(40) : chain == 3 ? LNK + 10 * rr(40) : (uint32_t)(0x030000 + 2 * rr(100));
  if (pr(40)) bar |= 1;
  if (pr(20)) bar = 0;
  wr(ch, 0x1a, pr(50) ? 0 : (uint16_t)(1 + rr(5)));
  wr(ch, 0x1c, (uint16_t)(bar >> 16)); wr(ch, 0x1e, (uint16_t)bar);
  if (pr(300)) { wb(ch, 0x25, (uint8_t)rnd()); wb(ch, 0x27, (uint8_t)rnd()); }
  if (pr(300)) wb(ch, 0x2d, (uint8_t)rr(4));
  if (pr(200)) { wb(ch, 0x29, (uint8_t)rnd()); wb(ch, 0x31, (uint8_t)rnd()); wb(ch, 0x39, (uint8_t)rnd()); }
  if (pr(200)) wr(3, 0x3e, (uint16_t)rnd(), 1 + rr(3));   // GCR
  uint8_t ccr = 0x80 | (pr(600) ? 0x08 : 0) | (pr(80) ? 0x40 : 0) | (pr(50) ? 0x20 : 0) | (pr(20) ? 0x10 : 0);
  if (pr(30)) wr(ch, 0x06, (uint16_t)((((mac << 2) | dac) << 8) | ccr));   // STR with the upper byte: an error
  else wb(ch, 0x07, ccr);
  rd(ch, 0);
}

int main(int argc, char** argv) {
  long cycles = argc > 1 ? atol(argv[1]) : 2000000;
  rs = argc > 2 ? strtoull(argv[2], 0, 0) : 1;
  if (!rs) rs = 1;
  for (int i = 0; i < 10; i++) rnd();
  Verilated::commandArgs(argc, argv);
  Vdmac_pair* t = new Vdmac_pair;
  // TRACE_FROM=<cycle>: a VCD of both from that clock, to build/sim/dmac/trace.vcd (built with --trace)
  VerilatedVcdC* vcd = nullptr;
  long trace_from = getenv("TRACE_FROM") ? atol(getenv("TRACE_FROM")) : -1;
  if (trace_from >= 0) { Verilated::traceEverOn(true); vcd = new VerilatedVcdC; t->trace(vcd, 99); vcd->open("build/sim/dmac/trace.vcd"); }
  int scsi = rr(2);
  t->scsi_mode = scsi;
  int drqmode[4] = {0, 0, 0, 0}, drqper[4] = {7, 9, 11, 13};
  int as_low = 0, as_high = 0, cpu_len = 0, ack_wait = 0, ack_hold = 0;
  bool cpu_cyc = false; Op cur = {0, 0, 0, 3};
  int dma_as_cnt = 0, lag = 0;
  long bad = 0, dmacyc = 0, done[4] = {0, 0, 0, 0}, regrd = 0, regwr = 0, chainrd = 0, ints = 0;
  long reset_at = 0;
  uint8_t last_as = 1;
  t->clk = 0; t->rstn = 0; t->ce = 1; t->m_as = 1; t->b_ack = 1;
  t->eval();
  for (long c = 0; c < cycles; c++) {
    // inputs for this clock, from the outputs as the last edge left them
    t->rstn = (c < 4 || (c >= reset_at && c < reset_at + 3)) ? 0 : 1;
    if (pr(1) && c > 1000) reset_at = c + 1;
    t->ce = pr(950) ? 1 : 0;
    // requests
    uint8_t drq = t->drq;
    for (int i = 0; i < 4; i++) {
      if (pr(2)) drqmode[i] = rr(5), drqper[i] = 3 + rr(40);
      int b;
      switch (drqmode[i]) {
        case 0: b = 0; break;
        case 1: b = (drq >> i) & 1; if (pr(50)) b ^= 1; break;
        case 2: b = (c % drqper[i]) < 2; break;
        case 3: b = 1; break;
        default: b = (drq >> i) & 1; if (pr(5)) b ^= 1; break;
      }
      drq = (uint8_t)((drq & ~(1 << i)) | (b << i));
    }
    t->drq = drq;
    uint8_t pc = t->pcli;
    for (int i = 0; i < 4; i++) if (pr(i == 3 ? 30 : 3)) pc ^= (uint8_t)(1 << i);
    t->pcli = pc;
    t->donei = pr(1) ? 1 : 0;
    // the CPU: a cycle at a time while the DMAC hasn't the bus
    t->b_rd = 0; t->b_wr = 0;
    if (cpu_cyc) {
      if (as_low > 0) {
        as_low--;
        t->m_as = 0;
        if (cur.kind == 1 && (cur.addr & 0xffff00) == 0xe84000) { t->b_rd = 1; }
        if (cur.kind == 2 && (cur.addr & 0xffff00) == 0xe84000) { t->b_wr = cur.be; }
        if (as_low == 0) { cpu_cyc = false; as_high = 1 + rr(3); }
      }
    } else {
      t->m_as = 1;
      if (as_high > 0) as_high--;
      else if (!t->r_conte) {
        if (q.empty()) { if (pr(300)) program(); else idle(1 + rr(4)); }
        cur = q.front(); q.pop_front();
        cpu_cyc = true; as_low = 3 + rr(5); cpu_len++;
        t->m_as = 0;
        t->cpu_addr = cur.addr;
        if (cur.kind == 1 && (cur.addr & 0xffff00) == 0xe84000) { t->b_rd = 1; regrd++; }
        if (cur.kind == 2 && (cur.addr & 0xffff00) == 0xe84000) { t->b_wr = cur.be; regwr++; }
      }
    }
    // memory, for the DMAC's cycles
    bool das = t->r_conte && !t->r_as;
    if (das) { if (last_as) { dma_as_cnt = 0; ack_wait = rr(4); dmacyc++; if ((t->r_addr & 0xff0000) == 0x0c0000 || (t->r_addr & 0xff0000) == 0x0d0000) chainrd++; } else dma_as_cnt++; }
    if (das && dma_as_cnt >= ack_wait) { t->b_ack = 0; lag = pr(300) ? 1 : 0; }
    else if (lag > 0) { lag--; }
    else t->b_ack = 1;
    last_as = das ? 0 : 1;
    if (das && t->r_rwn) t->b_din = mem(t->r_addr);
    else if (cpu_cyc && cur.kind == 2) t->b_din = cur.data;
    else if (pr(200)) t->b_din = (uint16_t)rnd();
    t->eval();
    // compare
    bool ok = true;
#define CMP(x) if (t->r_##x != t->n_##x) { if (bad < 20) printf("cycle %ld: " #x " ref %x new %x\n", c, (unsigned)t->r_##x, (unsigned)t->n_##x); ok = false; }
    CMP(as) CMP(rwn) CMP(uds) CMP(lds) CMP(doe) CMP(conte) CMP(dack) CMP(pclo) CMP(done) CMP(drd) CMP(dwr) CMP(int) CMP(ivect) CMP(sab)
    if (!t->r_as || !t->r_uds || !t->r_lds || t->r_dack || !t->r_conte) { CMP(addr) }
    if (t->r_doe) { CMP(dout) }
    if (vcd && c >= trace_from) vcd->dump((uint64_t)(c * 10));
    if (!ok) { bad++; if (bad >= 20) { if (vcd) vcd->close(); printf("stopped at cycle %ld (seed %s)\n", c, argc > 2 ? argv[2] : "1"); return 1; } }
    for (int i = 0; i < 4; i++) if ((t->r_done >> i) & 1) done[i]++;
    if (t->r_int) ints++;
    t->clk = 1; t->eval();
    if (vcd && c >= trace_from) vcd->dump((uint64_t)(c * 10 + 5));
    t->clk = 0; t->eval();
    if (cycles >= 10 && c % (cycles / 10) == 0 && c) printf("%ld of %ld cycles\n", c, cycles);
  }
  printf("%s: %ld cycles, seed %s, scsi_mode %d: DMA cycles %ld (chain table reads %ld), blocks done ch0 %ld ch1 %ld ch2 %ld ch3 %ld,"
         " register reads %ld writes %ld, clocks with INT %ld\n",
         bad ? "DIFFER" : "same", cycles, argc > 2 ? argv[2] : "1", scsi, dmacyc, chainrd, done[0], done[1], done[2], done[3],
         regrd, regwr, ints);
  delete t;
  return bad ? 1 : 0;
}
