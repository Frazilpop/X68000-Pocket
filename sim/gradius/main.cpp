// SPDX-License-Identifier: GPL-3.0-or-later
// The machine in Verilator, from reset to whatever a disk does. Built twice: SIM_PORT, the real
// core_top with main.cpp playing APF over the bridge, target commands and all; otherwise upstream's own
// X68K_top, with main.cpp playing MiSTer's HPS. Everything below prints what the CPU reached, as a run
// that passes with nothing running proves nothing.
#include <verilated.h>
#include <zlib.h>
#include <coroutine>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <map>
#include <string>
#include <vector>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#if VM_TRACE
#include <verilated_vcd_c.h>
#endif
#ifdef SIM_PORT
#include "Vsim_port.h"
#include "Vsim_port___024root.h"
typedef Vsim_port Top;
#else
#include "Vsim_upstream.h"
#include "Vsim_upstream___024root.h"
typedef Vsim_upstream Top;
#endif

static Top *t;
static uint64_t now_fs;            // simulated time
#if VM_TRACE
static VerilatedVcdC *vcd;
static double vcd_from = -1, vcd_to = -1;
static std::string vcd_path;
static inline void vcd_step(uint64_t now) {
    double u = now * 1e-9;
    if (vcd_from >= 0 && u >= vcd_from && u <= vcd_to) {
        if (!vcd) { vcd = new VerilatedVcdC; t->trace(vcd, 99); vcd->open(vcd_path.c_str()); printf("VCD from %.1f us\n", u); }
        vcd->dump(now / 1000);
    } else if (vcd && u > vcd_to) { vcd->close(); delete vcd; vcd = nullptr; vcd_from = -1; printf("VCD closed\n"); }
}
#define EVAL() do { t->eval(); vcd_step(now_fs); } while (0)
#else
#define EVAL() t->eval()
#endif
static uint64_t c40;               // rising edges of clk40
static uint64_t c74;

// ------------------------------------------------------------------------- options
struct Press { int frame, n; uint32_t keys; };
struct Event { int frame; int value; };
static struct {
    std::string out = "build/sim_run", boot = "build/pocket/x68000_boot.rom";
    std::string disk[7], sav_in, sav_out, trace, io_log;
    int frames = 300, every = 0;
    long trace_max = 200000;
    int trace_from = 0;             // --trace-from: the first frame traced
    std::vector<int> save;
    std::vector<Press> press;
    std::vector<Event> drive0, drive1, menu, reset, overlay, reload, keyset;
    std::vector<Event> dac15;      // --dac15 F:0|1, 15 kHz (Docked) (persisted: frame 0 is written before Reset Exit)
    int ctype = 0;                 // --ctype N: player 1's controller type, cont1_key[31:28] (1 the Pocket's own; 0 as docked)
    int seek_us = 500, kb_us = 100, rom_us = -1;
    int pad = 0;                   // Pad type, as persisted
    bool apf_launch = false;       // APF writes the drives' settings off their defaults and back as it starts the core
    int reload_disks = 0;          // the set loaded at --reload has only its first N files
    uint32_t ghost[7] = {};        // a size in the table for a disk with no file, as an entry left from another set
    int bridge_clocks = 30;
    int apf_ignore = 0, apf_hang = 0;   // the first N card commands after each start: left in the mailbox, or 'bu' and never 'ok'
    bool apf_no_rtr = false;       // 0x0140 never answered
    std::string game_path;         // --game-path P: File 1's name as 0x0190 gives it (else /Assets/x68000/common/ and the file's
                                   //   folder and name); "err" the slot not defined, "none" the command never taken up
    double stop_seconds = 0;
    bool audio = false;
    uint32_t rtc_date = 0x20261105, rtc_time = 0x00120000;   // what APF tells the core, BCD
    long sdram_fill = -1;          // --sdram-fill: main RAM starts holding this word, as the card's SDRAM holds anything
    int state_fork = -1;           // --state-fork F: a save at frame F; once frozen the run forks, the child loads
    int fork_delay = -1;           // --fork-delay N: the saving run's go held N clocks of 40 MHz after the fork; by default
                                   // it goes as the loaded run tells it, so the two let go --fork-hold periods apart
    int fork_hold = 0;             // --fork-hold K: the saving run lets go K x 134,680 clocks of 40 MHz after the loaded run:
                                   // 3,367 clocks of 40 MHz are 6,248 of 74.25 (the card's side in the same phase), and the
                                   // let-go waits for the 68000's E clock, a turn every 40; so the freeze lasts longer in
                                   // the saving run with every phase the same, and what keeps time through it shows
    int fork_reset = 0;            // --fork-reset MASK: the loaded run resets these parts alone first (X68K_top's ss_prst)
    std::vector<int> fork_also;    // --fork-also M,M: loaded runs with these masks first, one at a time from the same frozen
                                   // point, each into OUT/fork_MM/ and run to the end before the next; then the fork as above
    int state_save = -1;           // --state-save F FILE: a Memory at frame F through the bridge, as the Pocket makes one,
    std::string state_save_file;   //   read into FILE (FILE.meta beside it: its let-go's clock); the run goes on
    int state_load = -1;           // --state-load F FILE: FILE written through the bridge at frame F and Savestate Load;
    std::string state_load_file;   //   with FILE.meta, the let-go held to the saving run's phase
    int state_clocks = 38;         // --state-pace N: clocks of 74.25 MHz a bridge word of the file (38: 512 ns, the Pocket's quickest)
    int state_k74 = 40000;         // the APF goes back to its loop this long after a save state's let-go, in both runs
    int state_hold_p = 2;          // --state-hold P: a load's let-go held to the first phase-matched clock P periods on from its ok
    int state_save2 = -1;          // --state-resave F FILE: a second Memory, at frame F of this run (a loaded one read back)
    double state_save2_us = -1;    // --state-resave-us U FILE: the second Memory U us after the first let-go (save's or load's)
    std::string state_save2_file;
    double hold_read_us = -1;      // --hold-read-at-load US: with --state-load, a disk read posted from the load's frame on is
                                   //   taken and held; the load goes in over it and the read is answered US us after
                                   //   Savestate Load ok (before or after the let-go), as a card slow to answer would
    long state_cut = -1;           // --state-load-cut BYTES: only the file's first BYTES written (a Pocket whose card read failed)
    bool state_noload = false;     // --state-load-noload: no Savestate Load after the file (a Pocket that gave up on it)
    long state_swap = -1;          // --state-load-swap N: pair N written after pair N+1 (a pair out of order)
    int state_load2 = -1;          // --state-load2 F FILE: a second load at frame F, whole, over whatever the first left
    double state_load2_us = -1;    // --state-load2-us U FILE: the same at U us (frames stop while a load holds the machine)
    std::string state_load2_file;
    std::string state_wake;        // --state-wake FILE: FILE written straight after Reset Exit and Savestate Load, as a wake
    double state_save_us = -1;     // --state-save-us U FILE: the Memory at U us of the run (frames stop while a load holds the machine)
    double probe_from = -1, probe_step = 0, probe_to = 0;   // --state-probe FROM:STEP:TO (us): Savestate Start at each moment,
                                   //   its answer and the clean point's wait printed, then only the file's last word read
                                   //   so the machine lets go at once; the run goes on to the next
    double trials_from = -1; int trials = 0, trials_jobs = 3;   // --state-trials FROM:N[:JOBS] (us): from FROM on, at each of N vertical blanks a
                                   //   copy of the run (fork) saves and lets go; one that never does is printed. The run itself never saves
    int state_frc = 0;             // --state-force-wait MASK: a load's replay made to wait: 1 the FM chip's busy held, 2 its phase
} opt;

static double sim_us() { return now_fs * 1e-9; }

// ------------------------------------------------------------------------- bus trace
static FILE *trace_f;
static long trace_n, bus_total, bus_writes, gvram_writes, tvram_writes;
static uint32_t last_addr[8]; static int last_i;
static bool as_q; static uint32_t tr_addr; static int tr_rw, tr_mask, tr_fc, tr_dma; static uint32_t tr_data;
static uint32_t fetch_hi;          // the top megabyte's highest fetch etc, for the summary
static std::map<uint32_t, long> region_reads;

static FILE *snd_log_f;            // --audio: writes to the FM chip, the ADPCM and the PPI's port C, timed
static unsigned fd_q;
static int frame_no;
static FILE *io_log_f;             // --io-log: every access to the MFP and the PPI, by frame, and each frame's
                                   // pad lines (sim_port's t_pad) as "<frame> pad <hex>"; and the drives' lines
                                   // (sim_port's t_fd) each time they change, as "<frame> fd <hex> <seconds>"
static void io_log(uint32_t a);
// The CPU's bus cycles by how long AS was out (clocks of 40 MHz), main RAM (below C00000) and the rest:
// what the CPU's read cache (CPU_CACHE_BLOCKS) saves it
static uint64_t as_from;
static long cyc_n[2][2]; static uint64_t cyc_clk[2][2]; static long cyc_hist[2][2][8];
static long main_ram(long fill);
static long main_ram_blocks();
static std::vector<uint8_t> st_loaded;   // the file a --state-load wrote, to check main RAM against
static void main_ram_vs_file();
static long main_ram_blocks();      // main RAM's 1 KB blocks that aren't zero, in the SDRAM model
static bool ram_check_due;          // a reset asked: main RAM counted at the first access after a pause of 1 ms
static uint64_t last_bus_fs;
static FILE *times_f;              // --state-fork: each access's end, in clocks of 40 MHz from the let-go, the first 2,000,000
static uint64_t letgo_c40, letgo_fs; static long times_n;   // the let-go: a fork's times after it are from it
static void bus_end() {
    if (times_f && times_n < 2000000) { fprintf(times_f, "%llu %06x %c\n", (unsigned long long)(c40 - letgo_c40), tr_addr & 0xfffffe, tr_rw ? 'R' : 'W'); times_n++; }
    if (bus_total == 0 || (ram_check_due && now_fs - last_bus_fs > 1000000000000ull)) {
        printf("%s CPU bus access at %.1f us, main RAM non-zero words then: %ld\n", bus_total ? "first after the reset," : "first", now_fs * 1e-9, main_ram(-1));
        ram_check_due = false;
    }
    last_bus_fs = now_fs;
    bus_total++;
    if (!tr_dma) {
        int ram = (tr_addr & 0xfffffe) < 0xc00000 ? 0 : 1, w = tr_rw ? 0 : 1;
        uint64_t n = c40 - as_from;
        cyc_n[ram][w]++; cyc_clk[ram][w] += n;
        cyc_hist[ram][w][n < 8 ? 0 : n < 12 ? 1 : n < 16 ? 2 : n < 24 ? 3 : n < 32 ? 4 : n < 64 ? 5 : n < 128 ? 6 : 7]++;
    }
    if (tr_rw == 0) bus_writes++;
    uint32_t a = tr_addr & 0xfffffe;
    last_addr[last_i++ & 7] = a;
    if (tr_rw == 0) {
        if (a >= 0xc00000 && a < 0xe00000) gvram_writes++;
        else if (a >= 0xe00000 && a < 0xe80000) tvram_writes++;
    }
    region_reads[a >> 20]++;
    if (snd_log_f && tr_rw == 0 && ((a >= 0xe90000 && a < 0xe90004) || (a >= 0xe92000 && a < 0xe92004) || (a >= 0xe9a004 && a < 0xe9a008))) {
        bool lo = tr_mask & 1;
        fprintf(snd_log_f, "%.3f %06x %02x\n", (now_fs - letgo_fs) * 1e-9, a | (lo ? 1 : 0), lo ? tr_data & 0xff : (tr_data >> 8) & 0xff);
    }
    if (io_log_f && ((a >= 0xe88000 && a < 0xe88040) || (a >= 0xe9a000 && a < 0xe9a008))) io_log(a);
    if (trace_f && trace_n < opt.trace_max && frame_no >= opt.trace_from) {
        uint32_t m = tr_mask == 3 ? 0xffff : tr_mask == 2 ? 0xff00 : 0x00ff;
        fprintf(trace_f, "%06x %c %04x %04x\n", a, tr_rw ? 'R' : 'W', tr_data & 0xffff, m);
        trace_n++;
        if (!(trace_n & 0xff)) fflush(trace_f);
        if (trace_n == opt.trace_max) { fclose(trace_f); trace_f = nullptr; printf("trace: %ld accesses\n", trace_n); }
    }
}

// On each clk40. The CPU's own lines when it has the bus, so an interrupt acknowledge can be left out
// (MAME's tap doesn't see those), the shared bus's when the DMAC has it.
static inline void bus_tick() {
    if (c40 < 64) return;                  // the first clocks' registers are anything
    bool dma = t->t_dma;
    bool as = dma ? !t->t_as : !t->t_asn;
    bool ds = !(t->t_uds_n && t->t_lds_n);
    if (as && ds) {
        tr_addr = dma ? t->t_abus : (uint32_t)t->t_eab << 1;
        tr_rw = dma ? t->t_rw_n : t->t_rwn;
        tr_mask = (t->t_uds_n ? 0 : 2) | (t->t_lds_n ? 0 : 1);
        tr_fc = t->t_fc;
        tr_dma = dma;
        tr_data = (tr_rw || dma) ? t->t_dbus : t->t_cpu_o;
    }
    if (as && !as_q) as_from = c40;
    if (as_q && !as && (tr_dma || tr_fc != 7) && tr_mask) { bus_end(); tr_mask = 0; }
    as_q = as;
}

// ------------------------------------------------------------------------- frames
static std::vector<uint32_t> fb(1024 * 1024);
static int fx, fy, fw, fh, line_w, bad_lines, line_first = -1, slot_word = -1, slot_shown = -1;
static void io_log(uint32_t a) {
    bool lo = tr_mask & 1;
    fprintf(io_log_f, "%d %06x %c %02x\n", frame_no, a | (lo ? 1 : 0), tr_rw ? 'R' : 'W', lo ? tr_data & 0xff : (tr_data >> 8) & 0xff);
}
static std::map<std::string, int> modes_seen;
static long slot_junk;             // anything but zero on the bus with DE low, past the clock after it falls
static long bus_breaks;            // APF's video rules broken: DE twice a line, SKIP without DE, HS beside DE, HS within 3 of VS
static long bus_breaks_frame;
static const char *bus_break_first;
static int  bus_break_line, bus_break_frames;
static void bus_break(const char *what) {
    if (!bus_breaks_frame++) { bus_break_first = what; bus_break_line = fy; }
    bus_breaks++;
}
static void bus_break_frame_end() {        // a line for each frame with breaks, the first 30 such frames
    if (bus_breaks_frame && bus_break_frames++ < 30)
        printf("frame %d: video bus broken %ld times, first at line %d: %s\n", frame_no, bus_breaks_frame, bus_break_line, bus_break_first);
    bus_breaks_frame = 0;
}
static FILE *frames_f;
static FILE *frames_after_f;       // a save state's runs: each frame from the let-go, its number counted from there
static int letgo_frame;
static uint32_t crc_table[256];
// frame rates on the video bus, VS to VS, of frames with any DE
static uint64_t vs_fs_last;
static double hz_min = 1e9, hz_max = 0;
static long rate_out;               // frames outside 47 to 61.5 Hz
static void frame_rate(double hz) {
    if (hz < hz_min) hz_min = hz;
    if (hz > hz_max) hz_max = hz;
    if (hz < 47.0 || hz > 61.5) {
        if (rate_out++ < 10) printf("frame %d: %.2f Hz, outside the screen's 47 to 61 Hz\n", frame_no + 1, hz);
    }
}

static void png_write(const std::string &path, int w, int h) {
    std::vector<uint8_t> raw; raw.reserve((w * 3 + 1) * h);
    for (int y = 0; y < h; y++) {
        raw.push_back(0);
        for (int x = 0; x < w; x++) {
            uint32_t p = fb[y * 1024 + x];
            raw.push_back(p >> 16); raw.push_back(p >> 8); raw.push_back(p);
        }
    }
    uLongf n = compressBound(raw.size());
    std::vector<uint8_t> z(n);
    compress2(z.data(), &n, raw.data(), raw.size(), 1);
    FILE *f = fopen(path.c_str(), "wb");
    if (!f) return;
    auto chunk = [&](const char *ty, const uint8_t *d, uint32_t len) {
        uint8_t l[4] = {uint8_t(len >> 24), uint8_t(len >> 16), uint8_t(len >> 8), uint8_t(len)};
        fwrite(l, 1, 4, f); fwrite(ty, 1, 4, f); if (len) fwrite(d, 1, len, f);
        uLong c = crc32(0, (const Bytef *)ty, 4); if (len) c = crc32(c, d, len);
        uint8_t k[4] = {uint8_t(c >> 24), uint8_t(c >> 16), uint8_t(c >> 8), uint8_t(c)};
        fwrite(k, 1, 4, f);
    };
    static const uint8_t sig[8] = {0x89, 'P', 'N', 'G', 13, 10, 26, 10};
    fwrite(sig, 1, 8, f);
    uint8_t ih[13] = {uint8_t(w >> 24), uint8_t(w >> 16), uint8_t(w >> 8), uint8_t(w),
                      uint8_t(h >> 24), uint8_t(h >> 16), uint8_t(h >> 8), uint8_t(h), 8, 2, 0, 0, 0};
    chunk("IHDR", ih, 13);
    chunk("IDAT", z.data(), n);
    chunk("IEND", nullptr, 0);
    fclose(f);
}

#ifdef SIM_PORT
static bool gv_clr_pending;   // t_clr, held for one rising edge of clk40 after a frame
#endif
static int hs_n, hs_n_last;   // HS on the bus in the frame under way, and in the last
#ifdef SIM_PORT
// The 15 kHz picture against the reference's (build.sh SCANOUT_REF): the reference's bus caught as the main one is,
// and at each VS the frame just ended set beside it. Halved (the reference twice as tall): each line out is the mean
// of the reference's lines 2k-p and 2k-p+1, p fixed for the frame, its pixels mapped back (512 from 384: a b c c;
// 512 from 768: (a+b)/2 (b+c)/2 of a b c), and the pair 2k, 2k+1 compared too (equal in a double-scanned picture). Otherwise: line for line, pixel for
// pixel. A line a frame goes to dac.txt, and each kind of frame is printed once.
static std::vector<uint32_t> rfb(1024 * 1024);
static int rfx, rfy, rfw, ref_slot_word = -1, ref_slot_shown = -1;
static long dac_frames, dac_bad_frames, dac_pairs_unequal, dac_blends_unequal;
static FILE *dac_f;
static std::map<std::string, long> dac_kinds;
static inline void ref_line_end() {
    if (rfx > 0) { if (rfx > rfw) rfw = rfx; if (rfy < 1023) rfy++; }
    rfx = 0;
}
static int dac_src_x(int x, int wm, int wr) {
    if (wm == wr) return x;
    if (wr * 4 == wm * 3) return (x / 4) * 3 + std::min(x % 4, 2);     // 384 to 512
    if (wr * 2 == wm * 3) return (x / 2) * 3 + x % 2;                   // 768 to 512: the first of the two blended
    return -1;
}
static inline uint32_t dac_mean(uint32_t a, uint32_t b) {
    return (((((a >> 16) & 255) + ((b >> 16) & 255)) >> 1) << 16) | (((((a >> 8) & 255) + ((b >> 8) & 255)) >> 1) << 8) |
           (((a & 255) + (b & 255)) >> 1);
}
// The line out k of a halved frame as the scan-out makes it from the reference's: the pair's mean (the reference's
// line 2k - p the first, absent above the box), then 768 to 512 each pixel the mean of two side by side
static uint32_t dac_want(int k, int p, int x, int wm, int wr, int hr) {
    int f = 2 * k - p, s = f + 1;
    auto v = [&](int sx) { uint32_t b = rfb[s * 1024 + sx]; return f < 0 ? b : dac_mean(rfb[f * 1024 + sx], b); };
    if (s >= hr) return 0xFFFFFFFF;
    if (wr * 2 == wm * 3) { int sx = dac_src_x(x, wm, wr); return dac_mean(v(sx), v(sx + 1)); }
    int sx = dac_src_x(x, wm, wr);
    return sx < 0 ? 0xFFFFFFFF : v(sx);
}
static void dac_compare() {
    int wm = fw, hm = fy, wr = rfw, hr = rfy;
    if (!hm || !hr || !dac_f) return;
    bool half = hr == 2 * hm;
    long bad = 0, pairs = 0, blends = 0; int p = 0, first_bad = -1;
    if (half) {
        auto line_eq = [&](int k, int pp) {
            for (int x = 0; x < wm; x++) if (fb[k * 1024 + x] != dac_want(k, pp, x, wm, wr, hr)) return false;
            return true;
        };
        for (int k = 0; k < hm; k++) { if (!line_eq(k, 0)) { if (line_eq(k, 1)) p = 1; break; } }
        for (int k = 0; k < hm; k++) {
            if (!line_eq(k, p)) { bad++; if (first_bad < 0) first_bad = k; }
            if (memcmp(&rfb[2 * k * 1024], &rfb[(2 * k + 1) * 1024], wr * 4)) pairs++;
            int f = 2 * k - p;                          // the two lines this one blends, if they differ: soft
            if (f >= 0 && f + 1 < hr && memcmp(&rfb[f * 1024], &rfb[(f + 1) * 1024], wr * 4)) blends++;
        }
    } else {
        for (int k = 0; k < std::min(hm, hr); k++)
            for (int x = 0; x < wm; x++) { int sx = dac_src_x(x, wm, wr); if (sx < 0 || fb[k * 1024 + x] != rfb[k * 1024 + sx]) { bad++; if (first_bad < 0) first_bad = k; break; } }
        bad += std::abs(hm - hr);
    }
    dac_frames++; if (bad) dac_bad_frames++; dac_pairs_unequal += pairs; dac_blends_unequal += blends;
    fprintf(dac_f, "%d ref %dx%d slot %d, out %dx%d slot %d, %d HS%s p %d: %ld lines differ (first %d), %ld pairs unequal, %ld lines out of two unequal\n",
            frame_no + 1, wr, hr, ref_slot_shown, wm, hm, slot_shown, hs_n, half ? " halved" : "", p, bad, first_bad, pairs, blends);
    char k[128]; snprintf(k, sizeof k, "ref %dx%d slot %d -> %dx%d slot %d%s, %d HS, %s", wr, hr, ref_slot_shown, wm, hm, slot_shown,
                          half ? " halved" : "", hs_n, bad ? "lines differ" : "whole");
    if (!dac_kinds.count(k)) { printf("frame %d: DAC %s\n", frame_no + 1, k); fflush(stdout); }
    dac_kinds[k]++;
}
#endif
static void frame_end() {
    int w = fw, h = fy;
    if (h == 0) { fx = 0; slot_shown = slot_word; return; }     // none of it drawn: not a frame yet
    frame_no++;
#ifdef SIM_PORT
    if (io_log_f) fprintf(io_log_f, "%d pad %03x\n", frame_no, t->t_pad);
#endif
    if (w > 0 && h > 0) {
        uint32_t c = 0;
        for (int y = 0; y < h; y++) c = crc32(c, (const Bytef *)&fb[y * 1024], w * 4);
#ifdef SIM_PORT
        // then the graphics fetch's busiest raster line in the frame (clocks of 40 MHz busy / that line's clocks) and the CPU's longest wait
        fprintf(frames_f, "%d %d %d %d %08x %06x %ld %04x %d/%d %d %03x\n", frame_no, w, h, slot_shown, c, last_addr[(last_i - 1) & 7], bus_total, t->flags,
                t->gv_busy_peak, t->gv_busy_line, t->gv_wait_peak, t->t_drv);
        t->t_clr = 1; gv_clr_pending = true;
#else
        fprintf(frames_f, "%d %d %d %d %08x %06x %ld\n", frame_no, w, h, slot_shown, c, last_addr[(last_i - 1) & 7], bus_total);
#endif
        fflush(frames_f);
        if (frames_after_f) { fprintf(frames_after_f, "%d %d %d %d %08x\n", frame_no - letgo_frame, w, h, slot_shown, c); fflush(frames_after_f); }
        char m[64]; snprintf(m, sizeof m, "%dx%d slot %d, %d HS", w, h, slot_shown, hs_n_last);
        if (!modes_seen.count(m)) { modes_seen[m] = frame_no; printf("frame %d: mode %s\n", frame_no, m); }
        bool save = opt.every && frame_no % opt.every == 0;
        for (int s : opt.save) if (s == frame_no) save = true;
        if (save) {
            char p[64]; snprintf(p, sizeof p, "/f_%05d.png", frame_no);
            png_write(opt.out + p, w, h);
        }
    }
    fy = 0; fw = 0; fx = 0;
    slot_shown = slot_word;
}

static inline void line_end() {
    if (fx > 0) {
        if (fw && fx != fw && frame_no > 4) {
            if (bad_lines < 20) printf("frame %d line %d: %d pixels where the frame has %d\n", frame_no + 1, fy, fx, fw);
            bad_lines++;
        }
        if (fx > fw) fw = fx;
        fy++;
        if (fy >= 1024) fy = 1023;
    }
    fx = 0;
}

static inline void pixel(uint32_t rgb) {
    if (fx < 1024) fb[fy * 1024 + fx] = rgb;
    fx++;
}

// ------------------------------------------------------------------------- the card
static std::vector<uint8_t> boot_rom, sav;
static std::vector<uint8_t> disks[7];
static long sectors_read, sectors_written, rom_chunks, cmds_failed;
static double sector_time_sum, sector_time_max;

static bool slurp(const std::string &p, std::vector<uint8_t> &v) {
    FILE *f = fopen(p.c_str(), "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    v.resize(n);
    size_t got = fread(v.data(), 1, n, f);
    fclose(f);
    return (long)got == n;
}

static std::vector<uint8_t> *slot_file(int id) {
    if (id == 1) return &boot_rom;
    if (id >= 10 && id <= 16) return &disks[id - 10];
    return nullptr;
}

#ifdef SIM_PORT
// ------------------------------------------------------------------------- APF, on clk_74a
//
// APF as a coroutine. A bridge word is an address, then its data, with bridge_clocks in all at
// clk_74a; a read takes the bus value a few clocks after its address, then strobes bridge_rd, as
// io_bridge_peripheral does. So what a read returns is what the strobe before it fetched.
struct Co {
    struct promise_type {
        Co get_return_object() { return {std::coroutine_handle<promise_type>::from_promise(*this)}; }
        std::suspend_always initial_suspend() { return {}; }
        std::suspend_always final_suspend() noexcept { return {}; }
        void return_void() {}
        void unhandled_exception() { abort(); }
    };
    std::coroutine_handle<promise_type> h;
};

static std::coroutine_handle<> apf_h;
static long apf_wait;

struct Wait {
    long n;
    bool await_ready() const { return n <= 0; }
    void await_suspend(std::coroutine_handle<> h) { apf_h = h; apf_wait = n; }
    void await_resume() {}
};
static Wait clocks(long n) { return Wait{n}; }
static Wait us(double u) { return Wait{(long)(u * 74.25)}; }

static inline void strobes_low() { t->bridge_wr = 0; t->bridge_rd = 0; }

// the words as coroutines of their own would be slow to write; they're macros of awaits
#define BR_WR(a, d) do { t->bridge_addr = (a); t->bridge_wr_data = (d); co_await clocks(8); \
    t->bridge_wr = 1; co_await clocks(1); t->bridge_wr = 0; co_await clocks(opt.bridge_clocks - 9); } while (0)
#define BR_RD(a, v) do { t->bridge_addr = (a); co_await clocks(8); (v) = t->bridge_rd_data; \
    t->bridge_rd = 1; co_await clocks(1); t->bridge_rd = 0; co_await clocks(opt.bridge_clocks - 9); } while (0)
// a register: read twice, as the first only starts its fetch
#define BR_REG(a, v) do { uint32_t dummy_; BR_RD(a, dummy_); (void)dummy_; BR_RD(a, v); } while (0)

#define HOST_CMD(cmd, p0, p1, p2) do { \
    BR_WR(0xF8000020, (p0)); BR_WR(0xF8000024, (p1)); BR_WR(0xF8000028, (p2)); \
    BR_WR(0xF8000000, 0x434D0000u | (cmd)); \
    for (;;) { uint32_t s_; BR_REG(0xF8000000, s_); if ((s_ >> 16) == 0x4F4B) { host_result = s_ & 0xffff; break; } co_await us(5); } \
} while (0)

static int host_result;
static bool shutting_down, shut_done;
#ifdef SIM_PORT
// the overlay's save-state figures as the card shows them: counter 1's read gap, end and state, counter 2's write gap
// and FIFO peak, counter 7's watchdog asks
static void print_ss_overlay(const char *when) {
    auto *r = t->rootp;
    printf("overlay %s: read gap %04x, end %x, file state %x; write gap %04x, FIFO peak %03x; watchdog asks %02x; the game %04x\n", when,
           (unsigned)r->sim_port__DOT__u_core__DOT__st_rd_gap, (unsigned)r->sim_port__DOT__u_core__DOT__st_dbg_end,
           (unsigned)(r->sim_port__DOT__u_core__DOT__st_dbg_state & 15), (unsigned)r->sim_port__DOT__u_core__DOT__st_wr_gap,
           (unsigned)r->sim_port__DOT__u_core__DOT__st_dbg_fmax, (unsigned)r->sim_port__DOT__u_core__DOT__target_wd_count, (unsigned)r->sim_port__DOT__u_core__DOT__game_id);
    fflush(stdout);
}
#endif

// save states through the bridge (--state-save, --state-load), as the Pocket makes and loads a Memory
static double probe_next;          // --state-probe: the next moment
// --state-probe's monitor: at every vertical blank, would a save's clean point have come (x68k_state freezes at a clock
// with clean and vbl both up)? A stretch of blanks with none, 50 ms or more, is printed with the terms that never let go
// in it ({DMAC on the bus, vidcont busy, KBCONV not idle, pocket_kbd not idle, FM busy, a sector passing}); and vbl
// itself not rising for 100 ms. The machine frozen or paused is left out.
static bool mon_vbl, mon_win_ok;
static unsigned mon_win_ok_terms, mon_stretch_terms;
static double mon_last_ok_us = -1, mon_stretch_from = -1, mon_vbl_rise_us = -1, mon_max_gap;
static long mon_windows, mon_fails, mon_stretch_n;
static int mon_stretch_frame;
static void mon_tick() {
    auto *r = t->rootp;
    unsigned m = t->t_ss_mon;
    bool vbl = m >> 6 & 1;
    if (!(r->sim_port__DOT__u_core__DOT__ldr_done) || r->sim_port__DOT__u_core__DOT__u_state__DOT__st != 0 ||
        r->sim_port__DOT__u_core__DOT__u_pstate__DOT__st != 0) { mon_vbl = vbl; mon_last_ok_us = -1; mon_stretch_from = -1; mon_vbl_rise_us = -1; return; }
    unsigned ok_terms = (~m >> 5 & 1) << 5 | (~m >> 4 & 1) << 4 | (m >> 3 & 1) << 3 | (m >> 2 & 1) << 2 | (~m >> 1 & 1) << 1 | (~m & 1);
    double now = sim_us();
    if (vbl && !mon_vbl) {
        mon_win_ok = false; mon_win_ok_terms = 0;
        if (mon_vbl_rise_us >= 0 && now - mon_vbl_rise_us > 100000)
            printf("MON no vertical blank from %.0f to %.0f us (%.1f ms), frame %d\n", mon_vbl_rise_us, now, (now - mon_vbl_rise_us) / 1000, frame_no);
        mon_vbl_rise_us = now;
        if (mon_last_ok_us < 0) mon_last_ok_us = now;
    }
    if (vbl) { mon_win_ok_terms |= ok_terms; if (ok_terms == 0x3F) mon_win_ok = true; }
    if (!vbl && mon_vbl) {
        mon_windows++;
        if (mon_win_ok) {
            if (mon_stretch_from >= 0 && now - mon_stretch_from >= 50000)
                printf("MON no clean point from %.0f us (frame %d) for %.1f ms, %ld blanks; terms that never let go: %02x\n",
                       mon_stretch_from, mon_stretch_frame, (now - mon_stretch_from) / 1000, mon_stretch_n, (~mon_stretch_terms) & 0x3F);
            mon_stretch_from = -1; mon_last_ok_us = now;
        } else {
            mon_fails++;
            if (mon_stretch_from < 0) { mon_stretch_from = mon_last_ok_us >= 0 ? mon_last_ok_us : now; mon_stretch_frame = frame_no; mon_stretch_n = 0; mon_stretch_terms = 0x3F; }
            mon_stretch_n++; mon_stretch_terms &= mon_win_ok_terms;
            if (now - mon_stretch_from > mon_max_gap) mon_max_gap = now - mon_stretch_from;
        }
    }
    mon_vbl = vbl;
    static double next_sum = 10e6;
    if (now >= next_sum) {
        printf("MON at %.0f s, frame %d: %ld blanks, %ld without a clean point, the longest stretch %.1f ms\n", now / 1e6, frame_no, mon_windows, mon_fails, mon_max_gap / 1000);
        fflush(stdout); next_sum += 10e6;
    }
}
// --state-trials: a copy of the run asks x68k_state for a save just before each vertical blank and watches it: frozen, the CPU's
// registers handed over (status 2), let go, running again. What it saw goes to the parent as a line; the parent runs on untouched
static bool tr_child;
static uint64_t tr_c0, tr_frz, tr_got, tr_go;
static int tr_phase, tr_n, tr_live;
static double tr_vbl_rise = -1, tr_vbl_per = 0;
static bool tr_vbl_q, tr_due;
static long tr_bad;
static std::string tr_log;
static int tr_e = -1, tr_e_shown;   // the CPU's cycles are printed for the first that sticks
static void trials_reap(bool all) {
    int ws;
    while (tr_live > 0) {
        pid_t p = waitpid(-1, &ws, (all || tr_live >= opt.trials_jobs) ? 0 : WNOHANG);
        if (p <= 0) break;
        tr_live--;
        if (!WIFEXITED(ws) || WEXITSTATUS(ws) != 0) { tr_bad++; tr_e_shown = 1; }
    }
}
static void trials_tick() {
    auto *r = t->rootp;
    bool vbl = t->t_ss_mon >> 6 & 1, dma = t->t_ss_mon >> 5 & 1, frz = r->sim_port__DOT__u_core__DOT__ss_frz_eng;
    if (tr_child) {
        t->t_ss_save = 0; t->t_ss_go = 0;
        int st = t->t_ss_status;
        uint64_t n = c40 - tr_c0;
        auto end = [&](const char *what, int code) {
            char b[256]; int k = snprintf(b, sizeof b, "TRIAL %d at %.1f us: E %d at the acknowledge, %s; asked, frozen +%lld, handed over +%lld, the engine %d, DMA on the bus %d\n", tr_n, sim_us(), tr_e, what,
                                          tr_frz ? (long long)(tr_frz - tr_c0) : -1LL, tr_got ? (long long)(tr_got - tr_c0) : -1LL,
                                          (int)r->sim_port__DOT__u_core__DOT__u_state__DOT__st, (int)dma);
            (void)!write(1, b, k);
            if (code && tr_e_shown < 1) (void)!write(1, tr_log.data(), tr_log.size());
            _exit(code);
        };
        if (frz && !tr_frz) tr_frz = c40;
        {   // the CPU's cycles on the engine's bus, the first 120 kept for a trial that sticks
            static bool done_q; static int nl;
            {   // every change of the CPU's strobe and the engine's answer from the ask to the first forty after the acknowledge
                static uint32_t q = ~0u; static int nc;
                auto *u = r;
                uint32_t k = (uint32_t)(u->sim_port__DOT__u_core__DOT__u_state__DOT__as_q | u->sim_port__DOT__u_core__DOT__u_state__DOT__iack7 << 1 | u->sim_port__DOT__u_core__DOT__ss_own << 2 |
                             u->sim_port__DOT__u_core__DOT__ss_vpa_n << 3 | u->sim_port__DOT__u_core__DOT__u_state__DOT__st << 4 | u->sim_port__DOT__u_core__DOT__ss_ipl7 << 7 |
                             u->sim_port__DOT__u_core__DOT__u_state__DOT__cyc << 8 | u->sim_port__DOT__u_core__DOT__u_state__DOT__cyc_ds << 9 |
                             (uint32_t)u->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__mpu__DOT__rFC << 10 | (uint32_t)u->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__mpu__DOT__Vpai << 13 | (uint32_t)u->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__mpu__DOT__rVma << 14);
                // the E clock's count as the save's own acknowledge begins
                if (tr_e < 0 && u->sim_port__DOT__u_core__DOT__u_state__DOT__st == 1 && u->sim_port__DOT__u_core__DOT__u_state__DOT__iack7 && u->sim_port__DOT__u_core__DOT__ss_own)
                    tr_e = u->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__mpu__DOT__eCntr;
                if (k != q && n > 380 && nc < 60) {
                    char b[220]; snprintf(b, sizeof b, " *+%llu as %d iack7 %d own %d vpa_n %d st %d ipl7 %d cyc %d ds %d done %d abus %06x fc %d Vpai %d rVma %d E %d\n", (unsigned long long)n, k & 1, k >> 1 & 1, k >> 2 & 1, k >> 3 & 1, k >> 4 & 7, k >> 7 & 1, k >> 8 & 1, k >> 9 & 1,
                                          (int)u->sim_port__DOT__u_core__DOT__u_state__DOT__cyc_done, t->t_abus, k >> 10 & 7, k >> 13 & 1, k >> 14 & 1, (int)u->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__mpu__DOT__eCntr);
                    tr_log += b; nc++;
                }
                q = k;
            }
            bool done = r->sim_port__DOT__u_core__DOT__u_state__DOT__cyc_done;
            if (done && !done_q && nl < 120)
                tr_log += "  +" + std::to_string(c40 - tr_c0) + " st " + std::to_string((int)r->sim_port__DOT__u_core__DOT__u_state__DOT__st) + " kind " + std::to_string((int)r->sim_port__DOT__u_core__DOT__u_state__DOT__kind) +
                          [&] { char b[96]; snprintf(b, sizeof b, " abus %06x din %04x wa %d wd %04x stop %d\n", t->t_abus, r->sim_port__DOT__u_core__DOT__ss_din, r->sim_port__DOT__u_core__DOT__u_state__DOT__wa, r->sim_port__DOT__u_core__DOT__u_state__DOT__wd, r->sim_port__DOT__u_core__DOT__u_state__DOT__was_stop); return std::string(b); }(), nl++;
            done_q = done;
        }
        if (tr_phase == 0) { if (n >= 2) { t->t_ss_save = 1; tr_phase = 1; } }
        else if (tr_phase == 1) {
            if (n > 8 && st == 3) end("refused", 1);
            if (n > 8 && st == 2) { tr_got = c40; t->t_ss_go = 1; tr_phase = 2; }
            else if (tr_frz && c40 - tr_frz > 40000) end("FROZEN FOR GOOD: the CPU never handed over", 2);
            else if (n > 4000000) end("no clean point in 100 ms", 3);
        }
        else { if (c40 - tr_got > 8 && st == 0) end("whole", 0); if (c40 - tr_got > 80000) end("FROZEN FOR GOOD: never let go", 4); }
        return;
    }
    double now = sim_us();
    if (vbl && !tr_vbl_q) {
        if (tr_vbl_rise >= 0) tr_vbl_per = now - tr_vbl_rise;
        tr_vbl_rise = now; tr_due = tr_vbl_per > 0;
    }
    tr_vbl_q = vbl;
    // ten microseconds before the next blank, by the last frame's length
    if (tr_due && now >= opt.trials_from && tr_n < opt.trials && now >= tr_vbl_rise + tr_vbl_per - 10) {
        tr_due = false; tr_n++;
        fflush(stdout); for (FILE *f : {trace_f, snd_log_f, io_log_f}) if (f) fflush(f);
        trials_reap(false);
        pid_t p = fork();
        if (p == 0) { tr_child = true; tr_c0 = c40; tr_phase = 0; tr_frz = tr_got = 0; return; }
        if (p > 0) tr_live++;
        if (tr_n % 50 == 0 || tr_n == opt.trials) { if (tr_n == opt.trials) trials_reap(true); printf("%d of %d save moments, %ld bad, sim %.3f s\n", tr_n, opt.trials, tr_bad, now / 1e6); fflush(stdout); }
    }
}
static bool st_save_done, st_save2_done, st_load_done, st_load2_done, st_wake_done;
static int st_mode;                 // 1 a save under way, 2 a load: its let-go watched for
static bool st_letgo;
static uint64_t st_letgo_c40, st_letgo_c74;
static uint64_t st_target;          // a load's let-go held to this clock of 40 MHz
static uint64_t st_align = ~0ull;   // the saving run's let-go, from its FILE.meta
static uint64_t st_turn_a = ~0ull;  // the saving run's E clock turn (the frame's first read let go), from its FILE.meta
static uint64_t st_turn;            // this run's, when it came
static bool st_find_e;              // a loaded run: its E clock's phase looked for, to choose the turn it lets go on
static std::string st_meta_out;
static const uint64_t ST_PERIOD = 134680;   // clk40 and clk_74a in the same phase, and the E clock's turn (--fork-hold)
static std::vector<std::pair<int, std::string>> apf_log;
static FILE *apf_log_f;
static bool menu_now, menu_want;
static int drive0_want = 0, drive1_want = 1, overlay_want = 0, reset_want = 0, reload_want = 0, keyset_want = 0;
static int drive0_now = 0, drive1_now = 1, overlay_now = 0, keyset_now = 0;
static int dac15_want = 0, dac15_now = 0;
// --hold-read-at-load: the read held across the load
static bool hr_on;
static uint32_t hr_cmd, hr_id, hr_off, hr_addr, hr_len;
static int hr_err;
static double hr_t0, hr_took;
static int hr_watch;                // state_tick prints pocket_disk's states from the load until a sector is poured after the let-go
static int disk_st() { return t->rootp->sim_port__DOT__u_core__DOT__u_disk__DOT__st; }
// the held read answered: its bytes into the window, then 'ok'
#define HR_ANSWER(when) do { \
    auto *file_ = slot_file(hr_id); \
    printf("APF: the held read (id %u off %u) answered %s at %.1f us, %.1f us after it was taken; pocket_disk in state %d, dropping %d\n", \
           hr_id, hr_off, when, sim_us(), sim_us() - hr_t0, disk_st(), (int)t->rootp->sim_port__DOT__u_core__DOT__u_disk__DOT__dropping); \
    if (!hr_err) for (uint32_t i_ = 0; i_ < hr_len; i_ += 4) { \
        const uint8_t *p_ = file_->data() + hr_off + i_; \
        BR_WR(hr_addr + i_, (uint32_t)((p_[0] << 24) | (p_[1] << 16) | (p_[2] << 8) | p_[3])); \
    } \
    sectors_read++; \
    { double d_ = sim_us() - hr_t0; sector_time_sum += d_; if (d_ > sector_time_max) sector_time_max = d_; } \
    BR_WR(0xF8001000, 0x6F6B0000u | hr_err); \
    if (apf_log_f) { fprintf(apf_log_f, "%.1f %04x id %u off %u len %u err %d frame %d held\n", sim_us(), hr_cmd, hr_id, hr_off, hr_len, hr_err, frame_no); fflush(apf_log_f); } \
    hr_on = false; fflush(stdout); \
} while (0)

static Co apf_main() {
    uint32_t v;
    co_await clocks(1000);
    // booting: ask until it says it's ready for setup
    for (;;) {
        HOST_CMD(0x0000, 0, 0, 0);
        if (host_result >= 2) break;
        co_await us(50);
    }
startup:
    HOST_CMD(0x0010, 0, 0, 0);          // Reset Enter
    // the table of slots, in data.json's order: id, size. Only the slots the set has a file for are written, so after
    // --reload-disks an entry for a file the new set lacks keeps what the last set's start put there
    {
        static const int ids[10] = {0, 1, 2, 10, 11, 12, 13, 14, 15, 16};
        for (int i = 0; i < 10; i++) {
            uint32_t size = 0;
            if (ids[i] == 0) size = 256;
            else if (ids[i] == 1) size = boot_rom.size();
            else if (ids[i] == 2) size = sav.size();
            else size = disks[ids[i] - 10].empty() ? opt.ghost[ids[i] - 10] : disks[ids[i] - 10].size();
            if (!size && ids[i] >= 10) continue;
            BR_WR(0xF8002000 + i * 8, ids[i]);
            BR_WR(0xF8002004 + i * 8, size);
        }
    }
    // the save comes first, over the bridge, if there's a file for it
    if (!sav.empty()) {
        HOST_CMD(0x0080, 2, 0, 0);
        for (size_t i = 0; i + 4 <= sav.size(); i += 4) {
            uint32_t w = (sav[i] << 24) | (sav[i + 1] << 16) | (sav[i + 2] << 8) | sav[i + 3];
            BR_WR(0x20000000 + i, w);
        }
        printf("APF: save loaded, %zu bytes\n", sav.size());
    }
    // --apf-launch: the drives' settings off their defaults and back, as APF seems to on the card before the first mount
    if (opt.apf_launch) {
        BR_WR(0xF1000020, 0); BR_WR(0xF1000024, 0);
        BR_WR(0xF1000020, 0); BR_WR(0xF1000024, 1);
    }
    // persisted settings come just before Reset Exit (the docs' order)
    if (drive0_want != 0) { drive0_now = drive0_want; BR_WR(0xF1000020, drive0_now); }
    if (drive1_want != 1) { drive1_now = drive1_want; BR_WR(0xF1000024, drive1_now); }
    if (opt.pad) BR_WR(0xF1000028, opt.pad);
    if (dac15_want) { dac15_now = dac15_want; BR_WR(0xF1000030, dac15_now); }
    HOST_CMD(0x0090, 0, opt.rtc_date, opt.rtc_time);   // the time
    HOST_CMD(0x008F, 0, 0, 0);          // all complete
    HOST_CMD(0x0011, 0, 0, 0);          // Reset Exit
    printf("APF: running at %.1f us\n", sim_us());
    // --state-wake: the sleep state's file straight after Reset Exit, then Savestate Load, before any card command is answered
    if (!opt.state_wake.empty() && !st_wake_done) {
        st_wake_done = true;
        std::vector<uint8_t> f;
        if (!slurp(opt.state_wake, f)) { printf("APF: no file at %s\n", opt.state_wake.c_str()); exit(2); }
        st_loaded = f;
        int pace = opt.bridge_clocks; opt.bridge_clocks = opt.state_clocks;
        printf("APF: waking from %zu bytes at %.1f us\n", f.size(), sim_us()); fflush(stdout);
        st_mode = 2; st_letgo = false;
        t->t_ss_frc = opt.state_frc;
        for (size_t i = 0; i + 4 <= f.size(); i += 4) {
            uint32_t w = (f[i] << 24) | (f[i + 1] << 16) | (f[i + 2] << 8) | f[i + 3];
            BR_WR(0x50000000 + (uint32_t)i, w);
        }
        HOST_CMD(0x00A4, 1, 0, 0);
        for (;;) { HOST_CMD(0x00A4, 0, 0, 0); if (host_result >= 2) break; co_await us(100); }
        printf("APF: the wake's Savestate Load %s at %.1f us, the file's end code %d\n", host_result == 2 ? "ok" : "refused", sim_us(),
               (int)t->rootp->sim_port__DOT__u_core__DOT__st_dbg_end); fflush(stdout);
        opt.bridge_clocks = pace;
        if (host_result != 2) st_mode = 0;
        print_ss_overlay("at the wake's answer");
    }

    // running: answer the core's commands, and do what the run asks of the menu
    long poll = 0;
    // A Pocket that drops a command: one left alone is not looked at again until the mailbox changes
    int ignore_left = opt.apf_ignore, hang_left = opt.apf_hang;
    uint32_t dropped = 0;
    for (;;) {
        if (shutting_down) break;
        if (menu_want != menu_now) { menu_now = menu_want; HOST_CMD(0x00B0, menu_now, 0, 0); printf("APF: menu %d at frame %d\n", menu_now, frame_no); }
        if (drive0_want != drive0_now) { drive0_now = drive0_want; BR_WR(0xF1000020, drive0_now); printf("APF: drive 0 = %d at frame %d\n", drive0_now, frame_no); }
        if (drive1_want != drive1_now) { drive1_now = drive1_want; BR_WR(0xF1000024, drive1_now); printf("APF: drive 1 = %d at frame %d\n", drive1_now, frame_no); }
        if (overlay_want != overlay_now) { overlay_now = overlay_want; BR_WR(0xF1000014, overlay_now); }
        if (keyset_want != keyset_now) { keyset_now = keyset_want; BR_WR(0xF100002C, keyset_now); printf("APF: keys on X, Y = %d at frame %d\n", keyset_now, frame_no); }
        if (dac15_want != dac15_now) { dac15_now = dac15_want; BR_WR(0xF1000030, dac15_now); printf("APF: 15 kHz (Docked) = %d at frame %d\n", dac15_now, frame_no); }
        if (reset_want) { reset_want = 0; BR_WR(0xF100000C, 1); ram_check_due = true; printf("APF: reset at frame %d\n", frame_no); }
        // A game loaded again from the menu, with the core kept: the menu open, APF's start again from Reset Enter, and
        // no word that the menu has closed (the worst the Pocket could do short of loading the bitstream again)
        if (reload_want) {
            reload_want = 0;
            if (!menu_now) { menu_now = menu_want = true; HOST_CMD(0x00B0, 1, 0, 0); }
            printf("APF: reload at frame %d\n", frame_no);
            // another set: only its first files
            if (opt.reload_disks) for (int i = opt.reload_disks; i < 7; i++) { disks[i].clear(); opt.ghost[i] = 0; }
            goto startup;
        }

        // a Memory: Savestate Start, its answer and size, the file read a word ahead; the run goes on. The
        // APF answers no card command meanwhile (the Pocket's own way), and goes back to its loop a fixed time
        // after the let-go, so a run loaded from the file finds it in the same place
        {
            std::string sv_file; bool sv = false;
            if (opt.state_save >= 0 && !st_save_done && frame_no >= opt.state_save) { st_save_done = true; sv = true; sv_file = opt.state_save_file; }
            else if (opt.state_save_us >= 0 && !st_save_done && sim_us() >= opt.state_save_us) { st_save_done = true; sv = true; sv_file = opt.state_save_file; }
            else if (opt.state_save2 >= 0 && !st_save2_done && frame_no >= opt.state_save2) { st_save2_done = true; sv = true; sv_file = opt.state_save2_file; }
            else if (opt.state_save2_us >= 0 && !st_save2_done && st_letgo_c40 && (c40 - st_letgo_c40) / 40.0125 >= opt.state_save2_us) {
                st_save2_done = true; sv = true; sv_file = opt.state_save2_file;
            }
            if (sv) {
                int pace = opt.bridge_clocks; opt.bridge_clocks = opt.state_clocks;
                printf("APF: Savestate Start at frame %d, %.1f us\n", frame_no, sim_us());
                st_mode = 1; st_letgo = false;
                HOST_CMD(0x00A0, 1, 0, 0);
                for (;;) { HOST_CMD(0x00A0, 0, 0, 0); if (host_result >= 2) break; co_await us(100); }
                if (host_result != 2) { printf("APF: the save refused (%d) at %.1f us\n", host_result, sim_us()); st_mode = 0; }
                else {
                    uint32_t size;
                    BR_REG(0xF8000048, size);
                    printf("APF: saving %u bytes from %.1f us\n", size, sim_us()); fflush(stdout);
                    std::vector<uint8_t> f(size);
                    BR_RD(0x50000000, v);
                    for (uint32_t i = 0; i < size; i += 4) {
                        BR_RD(0x50000000 + (i + 4 < size ? i + 4 : i), v);
                        f[i] = v >> 24; f[i + 1] = v >> 16; f[i + 2] = v >> 8; f[i + 3] = v;
                    }
                    {   // the bitmap's main RAM blocks against the SDRAM model's, the machine frozen
                        long marked = 0, ram = 0;
                        for (uint32_t k = 0; k < 13376 && 0x8000 + k / 8 < size; k++) if (f[0x8000 + k / 8] >> (7 - k % 8) & 1) { marked++; if (k >= 1088) ram++; }
                        printf("APF: the file read by %.1f us: %ld blocks, %ld of main RAM; the SDRAM holds %ld that aren't zero\n",
                               sim_us(), marked, ram, main_ram_blocks());
                        st_loaded = f; main_ram_vs_file();      // the machine still frozen
                        auto &ew = t->rootp->sim_port__DOT__u_core__DOT__u_state__DOT__words;
                        printf("APF: the engine's words 60-71:"); for (int k = 60; k < 72; k++) printf(" %04x", ew[k]);
                        printf(", the chain %u bits; reads before their pair was ready: %u\n", (unsigned)t->rootp->sim_port__DOT__u_core__DOT__u_state__DOT__clen_r,
                               (unsigned)t->rootp->sim_port__DOT__u_core__DOT__u_pstate__DOT__dbg_late);
                    }
                    FILE *o = fopen(sv_file.c_str(), "wb");
                    if (o) { fwrite(f.data(), 1, f.size(), o); fclose(o); }
                    st_meta_out = sv_file + ".meta";
                    while (!st_letgo) co_await clocks(16);
                    if (c74 < st_letgo_c74 + opt.state_k74) co_await clocks((long)(st_letgo_c74 + opt.state_k74 - c74));
                }
                opt.bridge_clocks = pace;
            }
        }
        // --state-probe: a Savestate Start, as a Sleep or a Memory asks it, at each moment; its answer, then the file's
        // last word read alone so the machine lets go straight after
        if (opt.probe_step > 0 && probe_next <= opt.probe_to && sim_us() >= probe_next) {
            auto *r = t->rootp;
            double t0 = sim_us(); int f0 = frame_no;
            int ps = r->sim_port__DOT__u_core__DOT__u_pstate__DOT__st, lb = r->sim_port__DOT__u_core__DOT__u_pstate__DOT__load_busy;
            int rdy = r->sim_port__DOT__u_core__DOT__ldr_done && !r->sim_port__DOT__u_core__DOT__machine_rst;
            int fs = r->sim_port__DOT__u_core__DOT__u_file__DOT__st, fsv = r->sim_port__DOT__u_core__DOT__u_file__DOT__saving;
            int fm = r->sim_port__DOT__u_core__DOT__u_file__DOT__matched, es = r->sim_port__DOT__u_core__DOT__u_state__DOT__st;
            int ds = disk_st(); unsigned fd = t->t_fd;
            int pace = opt.bridge_clocks; opt.bridge_clocks = opt.state_clocks;
            HOST_CMD(0x00A0, 1, 0, 0);
            double frz = -1;
            for (;;) {
                HOST_CMD(0x00A0, 0, 0, 0);
                if (frz < 0 && t->t_ss_status == 2) frz = sim_us();
                if (host_result >= 2) break;
                co_await us(10);
            }
            double ans = sim_us(); int res = host_result;
            uint32_t size = 0; double back = -1;
            if (res == 2) {
                BR_REG(0xF8000048, size);
                uint32_t last = size >= 4 ? size - 4 : 0;
                BR_RD(0x50000000 + last, v); co_await us(50); BR_RD(0x50000000 + last, v);
                for (int k = 0; k < 400000; k++) {
                    if (r->sim_port__DOT__u_core__DOT__u_pstate__DOT__st == 0 && r->sim_port__DOT__u_core__DOT__u_state__DOT__st == 0) { back = sim_us(); break; }
                    co_await us(10);
                }
            }
            opt.bridge_clocks = pace;
            printf("PROBE %.0f us frame %d: before st %d ready %d load_busy %d file %d saving %d matched %d engine %d disk %d fd %03x; "
                   "answer %s %.1f ms, frozen %s%.1f ms, end %d, %u bytes, running again %.1f ms after the answer\n",
                   t0, f0, ps, rdy, lb, fs, fsv, fm, es, ds, fd, res == 2 ? "ok" : res == 3 ? "ERR" : "?", (ans - t0) / 1000.0,
                   frz < 0 ? "never " : "", frz < 0 ? 0.0 : (frz - t0) / 1000.0,
                   (int)r->sim_port__DOT__u_core__DOT__st_dbg_end, size, back < 0 ? -1.0 : (back - ans) / 1000.0);
            fflush(stdout);
            probe_next += opt.probe_step;
            if (probe_next < sim_us()) probe_next = sim_us() + opt.probe_step / 4;
        }
        // a Memory loaded: the file written, Savestate Load and its answer
        bool ld1 = opt.state_load >= 0 && !st_load_done && frame_no >= opt.state_load && (opt.hold_read_us < 0 || hr_on);
        bool ld2 = !ld1 && !st_load2_done && ((opt.state_load2 >= 0 && frame_no >= opt.state_load2) ||
                                              (opt.state_load2_us >= 0 && sim_us() >= opt.state_load2_us));
        if (ld1 || ld2) {
            if (ld1) st_load_done = true; else st_load2_done = true;
            const std::string &lf = ld1 ? opt.state_load_file : opt.state_load2_file;
            // the first load's faults: cut short, no Savestate Load, a pair out of order (the second goes in whole)
            long cut = ld1 ? opt.state_cut : -1, swap = ld1 ? opt.state_swap : -1;
            bool noload = ld1 && opt.state_noload, plain = cut < 0 && !noload && swap < 0;
            std::vector<uint8_t> f;
            if (!slurp(lf, f)) { printf("APF: no file at %s\n", lf.c_str()); exit(2); }
            st_loaded = f;
            t->t_ss_frc = opt.state_frc;
            if (cut >= 0 && (size_t)cut < f.size()) { f.resize(cut & ~3L); printf("APF: the file cut to its first %zu bytes\n", f.size()); }
            if (swap >= 0 && (size_t)(swap + 2) * 4 <= f.size()) {
                for (int k = 0; k < 4; k++) std::swap(f[swap * 4 + k], f[swap * 4 + 4 + k]);
                printf("APF: pairs %ld and %ld written the other way round\n", swap, swap + 1);
            }
            if (plain) if (FILE *m = fopen((lf + ".meta").c_str(), "r")) {
                unsigned long long a, b; if (fscanf(m, "letgo_c40 %llu turn_c40 %llu", &a, &b) == 2) { st_align = a; st_turn_a = b; } fclose(m);
            }
            int pace = opt.bridge_clocks; opt.bridge_clocks = opt.state_clocks;
            printf("APF: loading %zu bytes at frame %d, %.1f us; pocket_disk in state %d\n", f.size(), frame_no, sim_us(), disk_st()); fflush(stdout);
            if (hr_on) hr_watch = 1;
            st_mode = 2; st_letgo = false;
            if (st_align != ~0ull) t->t_ss_hold = 3;    // the settle held too: memcont keeps the SDRAM idle through it
            for (size_t i = 0; i + 4 <= f.size(); i += 4) {
                uint32_t w = (f[i] << 24) | (f[i + 1] << 16) | (f[i + 2] << 8) | f[i + 3];
                uint32_t a = (swap >= 0 && i / 4 == (size_t)swap) ? 4 : (swap >= 0 && i / 4 == (size_t)swap + 1) ? -4 : 0;
                BR_WR(0x50000000 + (uint32_t)i + a, w);
            }
            printf("APF: the file written by %.1f us, the load's FIFO at most %u pairs, %s; the file's state %d\n", sim_us(),
                   (unsigned)t->rootp->sim_port__DOT__u_core__DOT__st_dbg_fmax,
                   t->rootp->sim_port__DOT__u_core__DOT__u_file__DOT__l_bad ? "a pair lost or out of order" : "none lost",
                   (int)t->rootp->sim_port__DOT__u_core__DOT__u_file__DOT__st);
            if (noload) {
                printf("APF: no Savestate Load: the file left at %.1f us\n", sim_us()); fflush(stdout);
                opt.bridge_clocks = pace; st_mode = 0; t->t_ss_hold = 0;
                goto loaded;
            }
            HOST_CMD(0x00A4, 1, 0, 0);
            for (;;) { HOST_CMD(0x00A4, 0, 0, 0); if (host_result >= 2) break; co_await us(100); }
            printf("APF: Savestate Load %s at %.1f us, the file's end code %d\n", host_result == 2 ? "ok" : "refused", sim_us(),
                   (int)t->rootp->sim_port__DOT__u_core__DOT__st_dbg_end); fflush(stdout);
            opt.bridge_clocks = pace;
            double hr_at = sim_us() + opt.hold_read_us;
            if (hr_on) printf("APF: pocket_disk in state %d at the answer, dropping %d\n", disk_st(), (int)t->rootp->sim_port__DOT__u_core__DOT__u_disk__DOT__dropping);
            if (host_result == 2) {
                if (st_align != ~0ull) st_find_e = true;    // state_tick chooses the turn
                while (!st_letgo && !(hr_on && sim_us() >= hr_at)) co_await clocks(16);
                if (hr_on && !st_letgo) HR_ANSWER("before the let-go");
                while (!st_letgo) co_await clocks(16);
                if (c74 < st_letgo_c74 + opt.state_k74) co_await clocks((long)(st_letgo_c74 + opt.state_k74 - c74));
                if (hr_on) { if (sim_us() < hr_at) co_await us(hr_at - sim_us()); HR_ANSWER("after the let-go"); }
            } else {
                t->t_ss_hold = 0; st_mode = 0;
                if (hr_on) HR_ANSWER("after the refusal");
            }
        }
        loaded:

        uint32_t st;
        BR_REG(0xF8001000, st);
        if (dropped && st != dropped) dropped = 0;
        if (dropped) ;
        else if ((st >> 16) == 0x636D) {         // 'cm'
            int cmd = st & 0xffff;
            if (cmd == 0x0140 && opt.apf_no_rtr) {
                dropped = st;
                printf("APF: 0x0140 left unanswered at %.1f us\n", sim_us());
            } else if ((cmd == 0x0180 || cmd == 0x0184) && ignore_left) {
                ignore_left--; dropped = st;
                printf("APF: command %04x left in the mailbox at %.1f us\n", cmd, sim_us());
            } else if ((cmd == 0x0180 || cmd == 0x0184) && hang_left) {
                hang_left--; dropped = 0x62750000u | cmd;
                BR_WR(0xF8001000, dropped);
                printf("APF: command %04x taken up and never finished at %.1f us\n", cmd, sim_us());
            } else if (cmd == 0x0140) {
                BR_WR(0xF8001000, 0x6F6B0000u);  // Ready to Run
                printf("APF: 0x0140 at %.1f us\n", sim_us());
            } else if (cmd == 0x0180 || cmd == 0x0184) {
                uint32_t id, off, addr, len;
                BR_REG(0xF8001020, id); BR_REG(0xF8001024, off); BR_REG(0xF8001028, addr); BR_REG(0xF800102C, len);
                BR_WR(0xF8001000, 0x62750000u | cmd);   // 'bu'
                auto *file = slot_file(id);
                double t0 = sim_us();
                int err = 0;
                if (!file || file->empty() || off + len > file->size()) { err = 2; cmds_failed++; printf("APF: bad command %04x id %u off %u len %u\n", cmd, id, off, len); }
                double took = (id == 1 && opt.rom_us >= 0) ? opt.rom_us : opt.seek_us + opt.kb_us * (len / 1024.0);
                if (cmd == 0x0180 && id >= 10 && opt.hold_read_us >= 0 && opt.state_load >= 0 && !st_load_done && frame_no >= opt.state_load) {
                    // --hold-read-at-load: taken and left for the load to go in over
                    hr_on = true; hr_cmd = cmd; hr_id = id; hr_off = off; hr_addr = addr; hr_len = len; hr_err = err; hr_t0 = t0; hr_took = took;
                    printf("APF: a read (id %u off %u len %u) taken and held at frame %d, %.1f us; pocket_disk in state %d\n", id, off, len, frame_no, t0, disk_st());
                    co_await clocks(poll = 200);
                    continue;
                }
                if (cmd == 0x0180) {
                    co_await us(took);
                    if (!err) for (uint32_t i = 0; i < len; i += 4) {
                        const uint8_t *p = file->data() + off + i;
                        uint32_t w = (p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3];
                        BR_WR(addr + i, w);
                    }
                    if (id == 1) rom_chunks++; else sectors_read++;
                } else {
                    // APF reads a word ahead: the strobe at each address, its word on the next read
                    if (!err) {
                        BR_RD(addr, v);
                        for (uint32_t i = 0; i < len; i += 4) {
                            BR_RD(addr + (i + 4 < len ? i + 4 : i), v);
                            uint8_t *p = file->data() + off + i;
                            p[0] = v >> 24; p[1] = v >> 16; p[2] = v >> 8; p[3] = v;
                        }
                    }
                    co_await us(took);
                    sectors_written++;
                }
                double d = sim_us() - t0;
                if (id != 1) { sector_time_sum += d; if (d > sector_time_max) sector_time_max = d; }
                BR_WR(0xF8001000, 0x6F6B0000u | err);    // 'ok'
                if (apf_log_f) { fprintf(apf_log_f, "%.1f %04x id %u off %u len %u err %d frame %d\n", sim_us(), cmd, id, off, len, err, frame_no); fflush(apf_log_f); }
            } else if (cmd == 0x0190) {
                // Get filename of a data slot: its whole path, ended by a zero, in 256 bytes at the address given
                uint32_t id, addr;
                BR_REG(0xF8001020, id); BR_REG(0xF8001024, addr);
                if (opt.game_path == "none") {
                    dropped = st;
                    printf("APF: 0x0190 left in the mailbox at %.1f us\n", sim_us());
                } else {
                    BR_WR(0xF8001000, 0x62750000u | cmd);
                    std::string path = opt.game_path;
                    if (path.empty() && id >= 10 && id < 17) {
                        const std::string &d = opt.disk[id - 10];
                        size_t s1 = d.rfind('/'), s0 = (s1 == std::string::npos || s1 == 0) ? std::string::npos : d.rfind('/', s1 - 1);
                        path = "/Assets/x68000/common/" + (s0 == std::string::npos ? d : d.substr(s0 + 1));
                    }
                    bool no = opt.game_path == "err" || id < 10 || id > 16 || disks[id - 10].empty();
                    co_await us(opt.seek_us);
                    path.resize(256, '\0'); path[255] = 0;
                    if (!no) for (uint32_t i = 0; i < 256; i += 4)
                        BR_WR(addr + i, ((uint8_t)path[i] << 24) | ((uint8_t)path[i + 1] << 16) | ((uint8_t)path[i + 2] << 8) | (uint8_t)path[i + 3]);
                    BR_WR(0xF8001000, 0x6F6B0000u | (no ? 1 : 0));
                    printf("APF: slot %u's name at %.1f us: %s\n", id, sim_us(), no ? "none" : path.c_str());
                }
            } else {
                printf("APF: command %04x not handled\n", cmd);
                BR_WR(0xF8001000, 0x6F6BFFFFu);
            }
        }
        co_await clocks(poll = 200);
    }
    (void)poll;

    // quitting: the save read back, a word ahead
    if (!opt.sav_out.empty()) {
        // the size APF goes by is the one in the table, which the core keeps for a slot with no file
        uint32_t size;
        BR_REG(0xF8002014, size);
        printf("APF: the table says the save is %u bytes\n", size);
        HOST_CMD(0x0082, 2, size, 0);
        sav.assign(size, 0);
        BR_RD(0x20000000, v);
        for (uint32_t i = 0; i < size; i += 4) {
            BR_RD(0x20000000 + (i + 4 < size ? i + 4 : i), v);
            sav[i] = v >> 24; sav[i + 1] = v >> 16; sav[i + 2] = v >> 8; sav[i + 3] = v;
        }
        FILE *f = fopen(opt.sav_out.c_str(), "wb");
        if (f) { fwrite(sav.data(), 1, sav.size(), f); fclose(f); }
        printf("APF: save written out to %s\n", opt.sav_out.c_str());
    }
    shut_done = true;
    for (;;) co_await clocks(1000000);
}

// --fork-hold: the saving run's APF stands still for the hold's clocks of 74.25 MHz, from a clock with no strobe
// up, so its polling loop is in the same place at both runs' let-go (it polls every 260 clocks, which the hold's
// 249,920 a period isn't a multiple of: a command the core raises after the let-go was taken up a few clocks apart)
static long apf_skip;
static bool apf_skipping;
static inline void apf_tick() {
    if (apf_skip > 0 && (apf_skipping || (!t->bridge_rd && !t->bridge_wr))) { apf_skipping = true; if (--apf_skip == 0) apf_skipping = false; return; }
    if (apf_wait > 0 && --apf_wait == 0) { auto h = apf_h; apf_h = nullptr; h.resume(); }
}
#else
// ------------------------------------------------------------------------- the HPS, on clk40
static enum { L_WAIT, L_WR, L_ACK, L_ACK2, L_NAK, L_DONE } ldr = L_WAIT;
static uint32_t ldr_i; static long ldr_delay = 2000;
static uint32_t mnt[2];
static int fd_size_known;
static enum { D_IDLE, D_DELAY, D_RD, D_RD2, D_WR, D_WR2, D_END } dsk = D_IDLE;
static int d_unit; static long d_wait; static int d_k; static uint32_t d_lba; static bool d_is_wr;

static inline void hps_tick() {
    if (c40 == 200) t->plllock = 1;
    // the boot ROM, a byte at a time, each on the board's ack: X68000.sv's ldr_wr
    switch (ldr) {
    case L_WAIT:
        if (--ldr_delay == 0) { t->rstn = 1; t->ldr_aen = 1; ldr = L_WR; }
        break;
    case L_WR:
        t->ldr_addr = ldr_i; t->ldr_wdat = boot_rom[ldr_i]; t->ldr_wr = 1; ldr = L_ACK;
        break;
    case L_ACK:
        if (t->ldr_ack) ldr = L_ACK2;      // X68000.sv's ldr_wr falls a clock after it sees this
        break;
    case L_ACK2:
        t->ldr_wr = 0; ldr = L_NAK;
        break;
    case L_NAK:
        if (!t->ldr_ack) {
            if (++ldr_i == boot_rom.size()) {
                t->ldr_aen = 0; t->ldr_done = 1; ldr = L_DONE; printf("HPS: boot ROM in at %.1f us\n", sim_us());
                for (int u = 0; u < 2; u++) if (!disks[u].empty()) mnt[u] = 0xFFFFFF;
            } else ldr = L_WR;
        }
        break;
    case L_DONE: break;
    }
    // mounting, as mount_count: taken out for 0.4 s, then shown as mounted for 1.6 ms
    for (int u = 0; u < 2; u++) if (mnt[u]) mnt[u]--;
    uint32_t e = ((mnt[1] >> 16) ? 2 : 0) | ((mnt[0] >> 16) ? 1 : 0);
    uint32_t m = ((mnt[1] && !(e & 2) && !disks[1].empty()) ? 2 : 0) | ((mnt[0] && !(e & 1) && !disks[0].empty()) ? 1 : 0);
    t->fd_eject = e;
    t->fd_mounted = m;
    t->fd_size = (m & 1) ? disks[0].size() : disks[1].size();
    // a sector
    t->mist_buffwr = 0;
    switch (dsk) {
    case D_IDLE:
        if (t->mist_rd & 3) { d_unit = (t->mist_rd & 2) ? 1 : 0; d_is_wr = false; d_lba = t->mist_lba; d_wait = opt.seek_us * 40 + opt.kb_us * 20; dsk = D_DELAY; }
        else if (t->mist_wr & 3) { d_unit = (t->mist_wr & 2) ? 1 : 0; d_is_wr = true; d_lba = t->mist_lba; d_wait = 8; dsk = D_DELAY; }
        break;
    case D_DELAY:
        if (--d_wait == 0) { t->mist_ack = 1 << d_unit; d_k = 0; dsk = d_is_wr ? D_WR : D_RD; }
        break;
    case D_RD:
        { size_t off = (size_t)d_lba * 512 + d_k;
          t->mist_buffaddr = d_k; t->mist_buffdout = off < disks[d_unit].size() ? disks[d_unit][off] : 0; t->mist_buffwr = 1; }
        dsk = D_RD2;
        break;
    case D_RD2:
        if (++d_k == 512) { dsk = D_END; sectors_read++; } else dsk = D_RD;
        break;
    case D_WR:
        t->mist_buffaddr = d_k; dsk = D_WR2; d_wait = 2;
        break;
    case D_WR2:
        if (--d_wait == 0) {
            size_t off = (size_t)d_lba * 512 + d_k;
            if (off < disks[d_unit].size()) disks[d_unit][off] = t->mist_buffdin;
            if (++d_k == 512) { dsk = D_END; sectors_written++; } else dsk = D_WR;
        }
        break;
    case D_END:
        t->mist_ack = 0; dsk = D_IDLE;
        break;
    }
}
#endif

// ------------------------------------------------------------------------- audio
static FILE *wav_f; static long wav_samples; static double wav_next_us;
#ifdef SIM_PORT
// the FM chip's own output at its rate, 4 MHz / 64: every 640 clocks of 40 MHz, left and right; the
// ADPCM decoder's 12 bits each time they change, with the clock of 40 MHz they changed on
static FILE *fm_f, *pcm_f; static int fm_div; static int pcm_q = -1;
#endif
static void wav_header() {
    uint32_t bytes = wav_samples * 4, rate = 48000;
    uint8_t h[44] = {'R','I','F','F',0,0,0,0,'W','A','V','E','f','m','t',' ',16,0,0,0,1,0,2,0,0,0,0,0,0,0,0,0,4,0,16,0,'d','a','t','a',0,0,0,0};
    auto p32 = [&](int o, uint32_t v) { h[o]=v; h[o+1]=v>>8; h[o+2]=v>>16; h[o+3]=v>>24; };
    p32(4, 36 + bytes); p32(24, rate); p32(28, rate * 4); p32(40, bytes);
    fseek(wav_f, 0, SEEK_SET); fwrite(h, 1, 44, wav_f); fseek(wav_f, 0, SEEK_END);
}

// Main RAM (000000-BFFFFF) in the SDRAM model: filled with a word before the run, or its non-zero words counted.
static long main_ram(long fill) {
#ifdef SIM_PORT
    auto &m = t->rootp->sim_port__DOT__u_sdram__DOT__mem;
#else
    auto &m = t->rootp->sim_upstream__DOT__u_sdram__DOT__mem;
#endif
    long n = 0;
    for (uint32_t w = 0; w < 0x600000; w++) {
        uint32_t idx = (((w >> 22) & 3) << 23) | (((w >> 9) & 0x1fff) << 10) | (w & 0x1ff);
        if (fill >= 0) m[idx] = (uint16_t)(fill ^ (w * 0x9E37));
        else if (m[idx]) n++;
    }
    return n;
}
#ifdef SIM_PORT
// a loaded file's main RAM against the SDRAM model's: each block the bitmap marks word for word, each other zero
static void main_ram_vs_file() {
    auto &m = t->rootp->sim_port__DOT__u_sdram__DOT__mem;
    auto &f = st_loaded;
    if (f.size() < 0x8800) return;
    uint32_t mb = f[0x0D] >> 4, nb = 1088 + mb * 1024;
    long bad = 0, shown = 0, j = 0;
    for (uint32_t n = 0; n < nb; n++) {
        bool marked = f[0x8000 + n / 8] >> (7 - n % 8) & 1;
        if (n >= 1088) for (uint32_t o = 0; o < 512; o++) {
            uint32_t w = (n - 1088) * 512 + o;
            uint32_t idx = (((w >> 22) & 3) << 23) | (((w >> 9) & 0x1fff) << 10) | (w & 0x1ff);
            uint16_t want = marked ? (f[0x8800 + j * 1024 + o * 2] << 8) | f[0x8800 + j * 1024 + o * 2 + 1] : 0;
            if (m[idx] != want) { bad++; if (shown++ < 16) printf("state: main RAM %06x holds %04x, the file %04x (block %u, %s)\n", w * 2, m[idx], want, n, marked ? "marked" : "zero"); }
        }
        if (marked) j++;
    }
    printf("state: main RAM against the file: %ld words differ\n", bad);
}
static long main_ram_blocks() {
    auto &m = t->rootp->sim_port__DOT__u_sdram__DOT__mem;
    long n = 0;
    for (uint32_t b = 0; b < 0x600000 / 512; b++) {
        bool nz = false;
        for (uint32_t w = b * 512; w < b * 512 + 512 && !nz; w++) {
            uint32_t idx = (((w >> 22) & 3) << 23) | (((w >> 9) & 0x1fff) << 10) | (w & 0x1ff);
            if (m[idx]) nz = true;
        }
        n += nz;
    }
    return n;
}
#endif

// The boot ROM as it lies in the SDRAM model, against the file: says the loader worked.
static void check_rom() {
#ifdef SIM_PORT
    auto &m = t->rootp->sim_port__DOT__u_sdram__DOT__mem;
#else
    auto &m = t->rootp->sim_upstream__DOT__u_sdram__DOT__mem;
#endif
    long bad = 0, first = -1;
    for (uint32_t i = 0; i + 1 < boot_rom.size(); i += 2) {
        uint32_t w = (0xF00000 + i) >> 1;
        uint32_t idx = (((w >> 22) & 3) << 23) | (((w >> 9) & 0x1fff) << 10) | (w & 0x1ff);
        uint32_t want = (boot_rom[i] << 8) | boot_rom[i + 1];
        if (m[idx] != want) { if (first < 0) { first = i; printf("ROM check: at %06x SDRAM %04x file %04x\n", 0xF00000 + i, (unsigned)m[idx], want); } bad++; }
    }
    printf("ROM check: %ld of %zu words differ\n", bad, boot_rom.size() / 2);
}

// ------------------------------------------------------------------------- run
static uint32_t key_mask(const std::string &s) {
    static const std::map<std::string, int> b = {{"up",0},{"down",1},{"left",2},{"right",3},{"a",4},{"b",5},{"x",6},{"y",7},
        {"l",8},{"r",9},{"select",14},{"start",15}};
    uint32_t m = 0; size_t i = 0;
    while (i < s.size()) {
        size_t j = s.find('+', i); if (j == std::string::npos) j = s.size();
        auto it = b.find(s.substr(i, j - i));
        if (it == b.end()) { fprintf(stderr, "unknown key %s\n", s.substr(i, j - i).c_str()); exit(2); }
        m |= 1u << it->second; i = j + 1;
    }
    return m;
}
static Event parse_ev(const char *a) { Event e{}; sscanf(a, "%d:%d", &e.frame, &e.value); return e; }

static void usage() {
    puts("--frames N  --every K  --save F[,F...]  --out DIR  --boot FILE|none  --disk N FILE (1-7)  --trace FILE  --trace-max N  --io-log FILE\n"
         "--press F:keys[:N]  --drive0 F:slot  --drive1 F:slot  --menu F:0|1  --reset F  --reload F  --overlay F:0|1  --keyset F:0|1|2\n"
         "--reload-disks N  --apf-launch  --apf-ignore N  --apf-hang N  --apf-no-rtr  --game-path P|err|none (File 1's name as the Pocket gives it)  --pad K  --ghost N:BYTES (the table sizes disk N, which has no file)  --sav-in FILE --sav-out FILE  --seek-us N --kb-us N --rom-us N  --audio  --rtc YYYYMMDD:00HHMMSS (APF's time, BCD)  --sdram-fill HEX (main RAM holds a pattern at the start)  --state-fork F (a save at frame F, then the run forks: out/ the saving run going on, out/fork/ a loaded one, each from the fork)  --fork-hold K (the saving run frozen K x 134,680 clocks longer, every phase kept)  --fork-delay N  --fork-reset MASK (hex: the parts the loaded run resets first; 80 the ports left unloaded, a control)  --fork-also M,M (loaded runs with these masks first, one at a time, into out/fork_MM/)  --state-save F FILE (a Memory at frame F through the bridge, the run going on)  --state-load F FILE (FILE loaded at frame F; with FILE.meta the let-go put in the saving run's phase)  --state-resave F FILE  --state-pace N (clocks of 74.25 MHz a word of the file)  --state-hold P  --hold-read-at-load US (a disk read from the load's frame held across it, answered US us after its ok)  --state-load-cut BYTES  --state-load-noload  --state-load-swap N (the first load's faults)  --state-load2 F FILE (a second load, whole)  --state-load2-us U FILE  --state-wake FILE (written after Reset Exit, then Savestate Load)  --state-force-wait MASK (1 the FM busy held, 2 its phase held, in the replay)  --state-save-us U FILE (a Memory at U us)  --state-trials FROM:N[:JOBS] (us: at N vertical blanks from FROM a copy of the run saves and lets go)  --state-probe FROM:STEP:TO (us: a Savestate Start at each, answered, the last word read, let go)  --dac15 F:0|1 (15 kHz (Docked))  --ctype N (player 1's controller type)");
    exit(2);
}

// ------------------------------------------------------------------------- --state-fork
// At frame F a save is asked of the engine; once the machine is frozen and the CPU parked, the process
// forks. The parent is the run that saved: it lets go. The child is a loaded run on the same machine:
// the engine resets the CPU, sets its registers to rubbish (SS_SCRAMBLE) and puts the saved ones back.
// Each writes its trace, frames and sound from the fork on (trace_after.txt, frames.txt, pcm.txt,
// sound_writes.txt in out/ and out/fork/), so the two are compared from the same point.
#ifdef SIM_PORT
static int fork_phase;             // 0 waiting for F, 1 asked, 2 child: load asked, 3 the go asked, 4 done
static bool fork_child;
static std::string fork_dir = "/fork";
static uint64_t fork_c40;
static int fork_pipe[2] = {-1, -1};  // the loaded run's let-go, in clocks after the fork, to the saving run
static uint64_t fork_go_at, fork_child_lg;
static const uint64_t FORK_PERIOD = 134680, FORK_PERIOD_74 = 249920;   // the same time in clocks of 40 and 74.25 MHz
static uint64_t fork_target;         // the saving run's let-go, held (t_ss_hold) until a clock or so before it
static void reopen(FILE *&f, const std::string &path, const char *mode) { if (f) { fclose(f); f = fopen(path.c_str(), mode); } }
static void fork_tick() {
    t->t_ss_save = 0; t->t_ss_load = 0; t->t_ss_go = 0;
    int st = t->t_ss_status;
    switch (fork_phase) {
    case 0:
        if (frame_no >= opt.state_fork) { t->t_ss_save = 1; fork_phase = 1; fork_c40 = c40; printf("state: save asked at frame %d, %.1f us\n", frame_no, sim_us()); }
        break;
    case 1:
        if (st == 3) { printf("state: the save failed\n"); fork_phase = 4; break; }
        if (st == 2) {
            printf("state: frozen at %.1f us, %llu clocks after the ask\n", sim_us(), (unsigned long long)(c40 - fork_c40));
            fflush(stdout);
            for (FILE *f : {frames_f, trace_f, snd_log_f, fm_f, pcm_f, wav_f, io_log_f, apf_log_f}) if (f) fflush(f);
            // --fork-also: each extra loaded run to its end, one at a time, the run that saved waiting frozen
            for (size_t k = 0; k < opt.fork_also.size() && !fork_child; k++) {
                if (pipe(fork_pipe) != 0) { perror("pipe"); exit(2); }
                pid_t pid = fork();
                if (pid < 0) { perror("fork"); exit(2); }
                if (pid == 0) {
                    fork_child = true;
                    char d[16]; snprintf(d, sizeof d, "/fork_%02x", opt.fork_also[k]);
                    fork_dir = d;
                    opt.fork_reset = opt.fork_also[k];
                } else {
                    int ws; waitpid(pid, &ws, 0);
                    uint64_t lg = 0;
                    if (read(fork_pipe[0], &lg, sizeof lg) == sizeof lg) printf("state: loaded run %02x let go %llu clocks after the fork\n", opt.fork_also[k], (unsigned long long)lg);
                    else printf("state: loaded run %02x never let go\n", opt.fork_also[k]);
                    close(fork_pipe[0]); close(fork_pipe[1]); fflush(stdout);
                }
            }
            if (!fork_child) {
                if (pipe(fork_pipe) != 0) { perror("pipe"); exit(2); }
                pid_t pid = fork();
                if (pid < 0) { perror("fork"); exit(2); }
                fork_child = pid == 0;
            }
            if (fork_child) {
                opt.out += fork_dir;
                mkdir(opt.out.c_str(), 0755);
                reopen(frames_f, opt.out + "/frames.txt", "w");
                reopen(snd_log_f, opt.out + "/sound_writes.txt", "w");
                reopen(pcm_f, opt.out + "/pcm.txt", "w");
                reopen(fm_f, opt.out + "/fm.s16", "wb");
                reopen(apf_log_f, opt.out + "/apf.log", "w");
                reopen(io_log_f, opt.out + "/io.log", "w");
                if (wav_f) { reopen(wav_f, opt.out + "/audio.wav", "wb"); wav_samples = 0; wav_header(); }
                if (!freopen((opt.out + "/log").c_str(), "w", stdout)) exit(2);
                setvbuf(stdout, nullptr, _IOLBF, 0);
                printf("state: the loaded run, forked at %.1f us\n", sim_us());
            } else {
                // the parent's own files go on; its trace and pcm from here are written apart as well
                reopen(pcm_f, opt.out + "/pcm_after.txt", "w");
                reopen(snd_log_f, opt.out + "/sound_writes_after.txt", "w");
            }
            if (trace_f) { reopen(trace_f, opt.out + "/trace_after.txt", "w"); trace_n = 0; }
            fork_c40 = c40;
            // The loaded run takes longer to let go; the saving run waits 1,040 clocks (measured, 26 Nov), so both let go on
            // the same clock: the APF side (clk_74a) then stands in the same phase to the machine in both, and a
            // card read after the let-go lands on the same clock
            fork_phase = fork_child ? 2 : 5;
            if (fork_child) { t->t_ss_load = 1; t->t_ss_prst = opt.fork_reset; if (opt.fork_reset) printf("state: parts %02x reset\n", opt.fork_reset); }
        }
        break;
    case 2:
        if (c40 - fork_c40 >= 16) t->t_ss_prst &= 0x80;     // bit 7, the ports left unloaded, held to the let-go
        if (c40 - fork_c40 > 16 && st == 2) { t->t_ss_go = 1; fork_phase = 3; }
        break;
    case 5:
        if (!fork_go_at) {
            if (opt.fork_delay >= 0) fork_go_at = opt.fork_delay;
            else {
                uint64_t lg = 0;
                if (read(fork_pipe[0], &lg, sizeof lg) != sizeof lg) { printf("state: no let-go from the loaded run\n"); exit(2); }
                fork_child_lg = lg;
                // the go well ahead, the let-go held until the clock before the target: the engine lets go at the
                // E clock's next turn, which the target is on, as the loaded run's let-go was
                fork_target = lg + (uint64_t)opt.fork_hold * FORK_PERIOD;
                fork_go_at = fork_target > 1500 + (c40 - fork_c40) ? fork_target - 1500 : c40 - fork_c40;
                t->t_ss_hold = 1;
                apf_skip = (long)opt.fork_hold * FORK_PERIOD_74;
                printf("state: the loaded run let go %llu clocks after the fork; this one lets go at %llu\n", (unsigned long long)lg, (unsigned long long)fork_target);
            }
        }
        if (c40 - fork_c40 >= fork_go_at) { t->t_ss_go = 1; fork_phase = 3; }
        break;
    case 3:
        // the frame read the hold gates comes 20-60 clocks before the let-go (the RTE's reads after it): let it
        // take the E clock's turn that puts the let-go on the target (measured, 27 Nov)
        if (fork_target && c40 - fork_c40 + 60 >= fork_target) t->t_ss_hold = 0;
        if (st == 0 && c40 - fork_c40 > 8) {
            printf("state: let go at %.1f us, %llu clocks after the fork\n", sim_us(), (unsigned long long)(c40 - fork_c40)); fflush(stdout);
            t->t_ss_prst = 0;
            if (!fork_child && fork_child_lg) {
                uint64_t d = c40 - fork_c40 - fork_child_lg;
                printf("state: %llu clocks after the loaded run (%s)\n", (unsigned long long)d,
                       d % FORK_PERIOD ? "NOT a whole number of periods: the card's side and the E clock in another phase" : "every phase the same");
            }
            if (fork_child) { uint64_t lg = c40 - fork_c40; if (write(fork_pipe[1], &lg, sizeof lg) != sizeof lg) perror("pipe"); }
            fork_phase = 4;
            letgo_c40 = c40; letgo_fs = now_fs; times_f = fopen((opt.out + "/times_after.txt").c_str(), "w");
        }
        if (st == 3) { printf("state: error after the go\n"); fork_phase = 4; }
        break;
    default: break;
    }
}
#endif

#ifdef SIM_PORT
// --state-save, --state-load: a save state's let-go, in the run that saved and in a loaded one. From there each
// writes the same records as a fork's runs (trace_after.txt, times_after.txt, pcm_after.txt, sound_writes_after.txt,
// and frames_after.txt numbered from the let-go), so tools/pocket/state_compare.py sets them side by side.
static void state_tick() {
    static int st_q;
    {   // the file's own states, timed
        static int fst_q = -1;
        int fst = t->rootp->sim_port__DOT__u_core__DOT__u_file__DOT__st;
        if (fst != fst_q && (st_mode || fst >= 9)) printf("state: the file's state %d at %.1f us\n", fst, sim_us());
        fst_q = fst;
        static int ab_q, en_q = -1;
        int ab = (t->rootp->sim_port__DOT__u_core__DOT__u_pstate__DOT__abort_cnt != 0), en = t->rootp->sim_port__DOT__u_core__DOT__st_dbg_end;
        if (ab != ab_q) printf("state: the machine's reset for a load that stopped short %s at %.1f us, frame %d\n", ab ? "up" : "down", sim_us(), frame_no);
        if (en != en_q) printf("state: the file's end code %d at %.1f us\n", en, sim_us());
        ab_q = ab; en_q = en;
    }
    {   // the chain shifting out: clocks, shifts, ones
        static long n_sh, n_one, n_pp; static int pp_q;
        auto *r = t->rootp;
        int pp = r->sim_port__DOT__u_core__DOT__u_state__DOT__pp_st;
        static long n_sacc;
        if (pp == 2 && pp_q != 2) printf("state: before the chain: drives %d %d, strobe %u, rap %d %d\n", r->sim_port__DOT__u_core__DOT__drv0_r, r->sim_port__DOT__u_core__DOT__drv1_r,
                                          (unsigned)r->sim_port__DOT__u_core__DOT__strobe_t, r->sim_port__DOT__u_core__DOT__rap1, r->sim_port__DOT__u_core__DOT__rap2);
        if (pp == 2 && n_pp < 14) printf("state: shift %ld: p_sh %d drv %d %d rap %d %d strobe %d sacc %04x pc %d\n", n_pp, r->sim_port__DOT__u_core__DOT__ss_p_sh,
            r->sim_port__DOT__u_core__DOT__drv0_r, r->sim_port__DOT__u_core__DOT__drv1_r, r->sim_port__DOT__u_core__DOT__rap1, r->sim_port__DOT__u_core__DOT__rap2,
            r->sim_port__DOT__u_core__DOT__strobe_img, r->sim_port__DOT__u_core__DOT__u_state__DOT__sacc, r->sim_port__DOT__u_core__DOT__u_state__DOT__pc);
        if (pp == 2) { n_pp++; if (r->sim_port__DOT__u_core__DOT__u_state__DOT__sacc & 1) n_sacc++; if (r->sim_port__DOT__u_core__DOT__ss_p_sh) { n_sh++; if (r->sim_port__DOT__u_core__DOT__strobe_img) n_one++; } }
        if (pp_q == 2 && pp != 2) printf("state: sacc's ones %ld\n", n_sacc);
        if (pp_q == 2 && pp != 2) printf("state: the chain out: %ld clocks, %ld shifts, %ld ones; ld hold %d crst %d run %d mrst %d, the file's state %d, prst %06x\n", n_pp, n_sh, n_one,
            r->sim_port__DOT__u_core__DOT__ld_hold, r->sim_port__DOT__u_core__DOT__ld_crst, r->sim_port__DOT__u_core__DOT__ld_run, r->sim_port__DOT__u_core__DOT__ld_mrst,
            r->sim_port__DOT__u_core__DOT__u_file__DOT__st, t->t_ss_prst);
        pp_q = pp;
    }
    if (hr_watch) {   // --hold-read-at-load: pocket_disk's states from the load to the first sector poured after the let-go
        static int dq = -1, drop_q;
        auto *r = t->rootp;
        int ds = disk_st(), dr = r->sim_port__DOT__u_core__DOT__ld_drop;
        if (dr && !drop_q) printf("state: drop at %.1f us: pocket_disk in state %d\n", sim_us(), ds);
        drop_q = dr;
        if (ds != dq) {
            printf("state: pocket_disk %d -> %d at %.1f us%s, dropping %d, the emulator asks rd %d wr %d, hold %d\n", dq, ds, sim_us(), st_letgo ? " (after the let-go)" : "",
                   (int)r->sim_port__DOT__u_core__DOT__u_disk__DOT__dropping, (int)r->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__xdf_mist_rd,
                   (int)r->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__xdf_mist_wr, (int)r->sim_port__DOT__u_core__DOT__ss_frz_eng);
            if (st_letgo && ds == 11) hr_watch = 0;   // S_RD_COPY: a sector poured after the let-go
            dq = ds;
        }
    }
    int st = t->t_ss_status;
    // A loaded run lets go on the E clock turn that stands where the saving run's did to clk_74a (every 3,367 clocks
    // of 40 MHz the two clocks' phase repeats; the turns come every 40, so one turn in 134,680 is the one): its E
    // phase found from the next turn, the turn chosen past the hold, the settle let go 2,000 clocks ahead and the
    // frame's read on that clock alone
    if (st_find_e && t->rootp->sim_port__DOT__u_core__DOT__ss_cpu_en2 && t->rootp->sim_port__DOT__u_core__DOT__u_state__DOT__ecnt == 9) {
        st_find_e = false;
        uint64_t e0 = c40 + 1, k = 0;
        while ((e0 + 40 * k) % 3367 != st_turn_a % 3367) k++;
        st_target = e0 + 40 * k;
        while (st_target < c40 + ST_PERIOD * opt.state_hold_p) st_target += ST_PERIOD;
    }
    if (st_target && c40 + 2000 >= st_target) t->t_ss_hold &= 1;
    if (st_target && c40 + 1 == st_target) { t->t_ss_hold = 0; st_target = 0; }
    {   // a load's first clocks after its let-go: who has memcont's port and the bus
        static int n_after = -1;
        if (st_letgo && st_mode == 0 && n_after < 0 && opt.state_load >= 0) n_after = 0;
        if (n_after >= 0 && n_after < 200) {
            auto *r = t->rootp;
            if (n_after % 4 == 0 || r->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__ram_rd)
                printf("state: +%d mem %d bus %d ram_addr %06x rd %d t_abus %06x as %d dbus %04x\n", n_after, r->sim_port__DOT__u_core__DOT__st_mem,
                       r->sim_port__DOT__u_core__DOT__st_bus, r->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__ram_addr << 1,
                       r->sim_port__DOT__u_core__DOT__u_x68k__DOT__chip__DOT__ram_rd, t->t_abus, !t->t_asn, t->t_dbus);
            n_after++;
        }
    }
    {   // the frame's first read let go: the turn
        static int fr_q;
        int fr = t->rootp->sim_port__DOT__u_core__DOT__u_state__DOT__frame_read;
        if (fr && !fr_q && st_mode) st_turn = c40;
        fr_q = fr;
    }
    if (st_mode && st_q != 0 && st == 0 && !st_letgo) {
        st_letgo = true; st_letgo_c40 = c40; st_letgo_c74 = c74;
        printf("state: let go at %.1f us, frame %d, clock %llu\n", sim_us(), frame_no, (unsigned long long)c40);
        if (st_mode == 2) main_ram_vs_file();
        print_ss_overlay("at the let-go");
        if (st_mode == 2 && st_align != ~0ull)
            printf("state: the turn %s the saving run's against clk_74a, the let-go %llu clocks after it (the saving run's %llu)\n",
                   st_turn % 3367 == st_turn_a % 3367 ? "stands as" : "does NOT stand as", (unsigned long long)(c40 - st_turn),
                   (unsigned long long)(st_align - st_turn_a));
        if (!st_meta_out.empty()) {
            if (FILE *m = fopen(st_meta_out.c_str(), "w")) { fprintf(m, "letgo_c40 %llu turn_c40 %llu\n", (unsigned long long)c40, (unsigned long long)st_turn); fclose(m); }
            st_meta_out.clear();
        }
        static bool after_open;             // the records from the first let-go on (a second save's doesn't start them again)
        if (!after_open) {
            after_open = true;
            if (trace_f) { reopen(trace_f, opt.out + "/trace_after.txt", "w"); trace_n = 0; opt.trace_from = 0; }
            reopen(pcm_f, opt.out + "/pcm_after.txt", "w");
            reopen(snd_log_f, opt.out + "/sound_writes_after.txt", "w");
            if (fm_f) { reopen(fm_f, opt.out + "/fm_after.s16", "wb"); fm_div = 0; }
            if (!times_f) times_f = fopen((opt.out + "/times_after.txt").c_str(), "w");
            if (!frames_after_f) frames_after_f = fopen((opt.out + "/frames_after.txt").c_str(), "w");
            letgo_c40 = c40; letgo_fs = now_fs; letgo_frame = frame_no; times_n = 0;
        }
        st_mode = 0; fflush(stdout);
    }
    st_q = st;
}
#endif

int main(int argc, char **argv) {
    Verilated::commandArgs(argc, argv);
    Verilated::randReset(0);
    for (int i = 1; i < argc; i++) {
        std::string a = argv[i];
        auto next = [&]() -> const char * { if (++i >= argc) usage(); return argv[i]; };
        if (a == "--frames") opt.frames = atoi(next());
        else if (a == "--every") opt.every = atoi(next());
        else if (a == "--out") opt.out = next();
        else if (a == "--boot") opt.boot = next();
        else if (a == "--disk") { int n = atoi(next()); opt.disk[n - 1] = next(); }
        else if (a == "--trace") opt.trace = next();
        else if (a == "--io-log") opt.io_log = next();
        else if (a == "--trace-max") opt.trace_max = atol(next());
        else if (a == "--trace-from") opt.trace_from = atoi(next());
        else if (a == "--save") { std::string s = next(); size_t p = 0; while (p < s.size()) { opt.save.push_back(atoi(s.c_str() + p)); p = s.find(',', p); if (p == std::string::npos) break; p++; } }
        else if (a == "--press") { Press r{}; char keys[64] = {}; r.n = 4; sscanf(next(), "%d:%63[^:]:%d", &r.frame, keys, &r.n); r.keys = key_mask(keys); opt.press.push_back(r); }
        else if (a == "--drive0") opt.drive0.push_back(parse_ev(next()));
        else if (a == "--drive1") opt.drive1.push_back(parse_ev(next()));
        else if (a == "--menu") opt.menu.push_back(parse_ev(next()));
        else if (a == "--overlay") opt.overlay.push_back(parse_ev(next()));
        else if (a == "--keyset") opt.keyset.push_back(parse_ev(next()));
        else if (a == "--dac15") opt.dac15.push_back(parse_ev(next()));
        else if (a == "--ctype") opt.ctype = atoi(next());
        else if (a == "--reset") { Event e{atoi(next()), 1}; opt.reset.push_back(e); }
        else if (a == "--reload") { Event e{atoi(next()), 1}; opt.reload.push_back(e); }
        else if (a == "--reload-disks") opt.reload_disks = atoi(next());
        else if (a == "--apf-launch") opt.apf_launch = true;
        else if (a == "--pad") opt.pad = atoi(next());
        else if (a == "--apf-ignore") opt.apf_ignore = atoi(next());
        else if (a == "--apf-hang") opt.apf_hang = atoi(next());
        else if (a == "--apf-no-rtr") opt.apf_no_rtr = true;
        else if (a == "--game-path") opt.game_path = next();
        else if (a == "--ghost") { int n = 0; unsigned b = 0; sscanf(next(), "%d:%u", &n, &b); if (n < 1 || n > 7) usage(); opt.ghost[n - 1] = b; }
        else if (a == "--sav-in") opt.sav_in = next();
        else if (a == "--sav-out") opt.sav_out = next();
        else if (a == "--seek-us") opt.seek_us = atoi(next());
        else if (a == "--kb-us") opt.kb_us = atoi(next());
        else if (a == "--rom-us") opt.rom_us = atoi(next());
        else if (a == "--audio") opt.audio = true;
        else if (a == "--rtc") { unsigned d, h; if (sscanf(next(), "%x:%x", &d, &h) != 2) usage(); opt.rtc_date = d; opt.rtc_time = h; }
        else if (a == "--stop-s") opt.stop_seconds = atof(next());
        else if (a == "--sdram-fill") opt.sdram_fill = strtol(next(), nullptr, 16);
        else if (a == "--state-fork") opt.state_fork = atoi(next());
        else if (a == "--fork-delay") opt.fork_delay = atoi(next());
        else if (a == "--fork-hold") opt.fork_hold = atoi(next());
        else if (a == "--fork-reset") opt.fork_reset = strtol(next(), nullptr, 16);
        else if (a == "--state-save") { opt.state_save = atoi(next()); opt.state_save_file = next(); }
        else if (a == "--state-resave") { opt.state_save2 = atoi(next()); opt.state_save2_file = next(); }
        else if (a == "--state-resave-us") { opt.state_save2_us = atof(next()); opt.state_save2_file = next(); }
        else if (a == "--state-load") { opt.state_load = atoi(next()); opt.state_load_file = next(); }
        else if (a == "--state-pace") opt.state_clocks = atoi(next());
        else if (a == "--state-hold") opt.state_hold_p = atoi(next());
        else if (a == "--hold-read-at-load") opt.hold_read_us = atof(next());
        else if (a == "--state-load-cut") opt.state_cut = atol(next());
        else if (a == "--state-load-noload") opt.state_noload = true;
        else if (a == "--state-load-swap") opt.state_swap = atol(next());
        else if (a == "--state-load2") { opt.state_load2 = atoi(next()); opt.state_load2_file = next(); }
        else if (a == "--state-load2-us") { opt.state_load2_us = atof(next()); opt.state_load2_file = next(); }
        else if (a == "--state-wake") opt.state_wake = next();
        else if (a == "--state-probe") { if (sscanf(next(), "%lf:%lf:%lf", &opt.probe_from, &opt.probe_step, &opt.probe_to) != 3) usage(); probe_next = opt.probe_from; }
        else if (a == "--state-trials") { if (sscanf(next(), "%lf:%d:%d", &opt.trials_from, &opt.trials, &opt.trials_jobs) < 2) usage(); }
        else if (a == "--state-force-wait") opt.state_frc = atoi(next());
        else if (a == "--state-save-us") { opt.state_save_us = atof(next()); opt.state_save_file = next(); }
        else if (a == "--fork-also") { std::string v = next(); size_t q = 0; while (q < v.size()) { opt.fork_also.push_back(strtol(v.c_str() + q, nullptr, 16)); q = v.find(',', q); if (q == std::string::npos) break; q++; } }
#if VM_TRACE
        else if (a == "--vcd") { vcd_path = next(); vcd_from = atof(next()); vcd_to = atof(next()); Verilated::traceEverOn(true); }
#endif
        else usage();
    }
    mkdir(opt.out.c_str(), 0755);
    if (opt.boot == "none") boot_rom.clear();   // as a card without the file: every read of it fails
    else if (!slurp(opt.boot, boot_rom) || boot_rom.size() != 1048576) { fprintf(stderr, "no boot ROM at %s\n", opt.boot.c_str()); return 2; }
    for (int i = 0; i < 7; i++) if (!opt.disk[i].empty() && !slurp(opt.disk[i], disks[i])) { fprintf(stderr, "no disk at %s\n", opt.disk[i].c_str()); return 2; }
    if (!opt.sav_in.empty() && !slurp(opt.sav_in, sav)) { fprintf(stderr, "no save at %s\n", opt.sav_in.c_str()); return 2; }
    frames_f = fopen((opt.out + "/frames.txt").c_str(), "w");
#ifdef SCANOUT_REF
    dac_f = fopen((opt.out + "/dac.txt").c_str(), "w");
#endif
    if (!opt.trace.empty()) trace_f = fopen(opt.trace.c_str(), "w");
    if (!opt.io_log.empty()) io_log_f = fopen(opt.io_log.c_str(), "w");
    if (opt.audio) {
        wav_f = fopen((opt.out + "/audio.wav").c_str(), "wb"); wav_header();
        snd_log_f = fopen((opt.out + "/sound_writes.txt").c_str(), "w");
#ifdef SIM_PORT
        fm_f = fopen((opt.out + "/fm.s16").c_str(), "wb");
        pcm_f = fopen((opt.out + "/pcm.txt").c_str(), "w");
#endif
    }

    {   // the init files are named from the translation's folder; the run's own paths are kept
        char *abs = realpath(opt.out.c_str(), nullptr);
        if (abs) { opt.out = abs; free(abs); }
        char cwd[4096];
        if (getcwd(cwd, sizeof cwd))
            for (std::string *f : {&opt.state_save_file, &opt.state_save2_file, &opt.state_load_file, &opt.state_load2_file, &opt.state_wake})
                if (!f->empty() && (*f)[0] != '/') *f = std::string(cwd) + "/" + *f;
        if (const char *gen = getenv("X68K_SIM_GEN")) if (chdir(gen)) { perror(gen); return 2; }
    }
    t = new Top;
    if (opt.sdram_fill >= 0) { main_ram(opt.sdram_fill); printf("main RAM filled from %04lx\n", opt.sdram_fill); }
#ifdef SIM_PORT
    for (auto &e : opt.drive0) if (e.frame == 0) drive0_want = e.value;
    for (auto &e : opt.drive1) if (e.frame == 0) drive1_want = e.value;
    for (auto &e : opt.dac15) if (e.frame == 0) dac15_want = e.value;
    apf_log_f = fopen((opt.out + "/apf.log").c_str(), "w");
    Co apf = apf_main();
    apf_h = apf.h; apf_wait = 1;
    t->cont1_key = 0; t->cont2_key = 0; t->t_clr = 0;
    t->t_ss_save = 0; t->t_ss_load = 0; t->t_ss_go = 0; t->t_ss_prst = 0; t->t_ss_hold = 0; t->t_ss_frc = 0;
    const uint64_t half80 = 6248000, half74 = 6734000;   // fs, 80.025 and 74.25 MHz
#else
    t->plllock = 0; t->rstn = 0; t->ldr_aen = 0; t->ldr_wr = 0; t->ldr_done = 0; t->mist_ack = 0; t->mist_buffwr = 0;
    t->joy_a = 0x3F; t->sysrtc = {0, 0, 0}; t->fd_eject = 0; t->fd_mounted = 0;
    const uint64_t half80 = 6250000;
    uint64_t half_scan = 12865000, next_scan = half_scan;     // 38.86 MHz until a mode says otherwise
#endif
    uint64_t next80 = half80;
#ifdef SIM_PORT
    uint64_t next74 = half74;
#endif
    auto wall0 = std::chrono::steady_clock::now();
    int frames_done = 0, frame_seen = -1;
    bool vs_q = false, hs_q = false;
    size_t next_press = 0;
    uint32_t keys = 0; int keys_until = -1;
    double last_print = 0;

    auto run_events = [&]() {
#ifdef SIM_PORT
        for (auto &e : opt.drive0) if (e.frame == frame_no) drive0_want = e.value;
        for (auto &e : opt.drive1) if (e.frame == frame_no) drive1_want = e.value;
        for (auto &e : opt.menu) if (e.frame == frame_no) menu_want = e.value;
        for (auto &e : opt.overlay) if (e.frame == frame_no) overlay_want = e.value;
        for (auto &e : opt.keyset) if (e.frame == frame_no) keyset_want = e.value;
        for (auto &e : opt.dac15) if (e.frame == frame_no) dac15_want = e.value;
        for (auto &e : opt.reset) if (e.frame == frame_no) reset_want = 1;
        for (auto &e : opt.reload) if (e.frame == frame_no) reload_want = 1;
#endif
        keys = 0;
        for (auto &p : opt.press) if (frame_no >= p.frame && frame_no < p.frame + p.n) keys |= p.keys;
#ifdef SIM_PORT
        t->cont1_key = keys | (uint32_t)opt.ctype << 28;
#else
        // 2-button pad, active low: up, down, left, right, A, B on the port as the machine reads it
        uint32_t j = 0x3F;
        if (keys & 1) j &= ~1; if (keys & 2) j &= ~2; if (keys & 4) j &= ~4; if (keys & 8) j &= ~8;
        if (keys & 16) j &= ~16; if (keys & 32) j &= ~32;
        t->joy_a = j;
#endif
        (void)next_press; (void)keys_until;
    };

    for (;;) {
#ifdef SIM_PORT
        if (next74 <= next80) {
            now_fs = next74; next74 += half74;
            t->clk_74a = !t->clk_74a;
            EVAL();
            if (t->clk_74a) { c74++; apf_tick(); }
        } else
#else
        if (next_scan <= next80) {
            now_fs = next_scan; next_scan += half_scan;
            t->clk_scan = !t->clk_scan;
            EVAL();
            if (t->clk_scan && t->v_ce) {
                bool vs = t->v_vs, hs = t->v_hs;
                if (hs && !hs_q) line_end();
                if (vs && !vs_q) { line_end(); frame_end(); run_events(); }
                hs_q = hs; vs_q = vs;
                if (!t->v_hb && !t->v_vb) pixel((t->v_r << 16) | (t->v_g << 8) | t->v_b);
            }
        } else
#endif
        {
            now_fs = next80; next80 += half80;
            t->clk80 = !t->clk80;
            bool r40 = false;
            if (t->clk80) { t->clk40 = !t->clk40; r40 = t->clk40; }
#ifdef SIM_PORT
            else t->clk40_90 = t->clk40;
#endif
            EVAL();
            if (r40) {
                c40++;
                bus_tick();
#ifdef SIM_PORT
                if (opt.state_fork >= 0) fork_tick();
                if (opt.state_save >= 0 || opt.state_save_us >= 0 || opt.state_load >= 0 || opt.state_save2 >= 0 || opt.state_save2_us >= 0 ||
                    opt.state_load2 >= 0 || opt.state_load2_us >= 0 || !opt.state_wake.empty()) state_tick();
                if (io_log_f && t->t_fd != fd_q) { fd_q = t->t_fd; fprintf(io_log_f, "%d fd %03x %.6f\n", frame_no, fd_q, now_fs * 1e-15); }
                if (opt.probe_step > 0) mon_tick();
                if (opt.trials > 0 && st_mode == 0) trials_tick();
                if (gv_clr_pending) { t->t_clr = 0; gv_clr_pending = false; }
                // the scaler's view (Analogue: Bus Communication, VIDEO): a pixel on each clock with DE
                // high and SKIP low; the word on the first clock after DE falls, the last such in a line
                static bool de_q, hs_q, de_this_line, de_this_frame;
                static int since_vs = 99;
#ifdef SCANOUT_REF
                if (t->t_ref_hs) ref_line_end();
                if (t->t_ref_vs) {
                    ref_line_end();
                    if (t->video_vs) { line_end(); dac_compare(); }
                    rfy = 0; rfw = 0; rfx = 0; ref_slot_shown = ref_slot_word;
                }
                {
                    static bool rde_q;
                    if (t->t_ref_de) { if (!t->t_ref_skip && rfx < 1024) rfb[rfy * 1024 + rfx++] = t->t_ref_rgb; }
                    else if (rde_q) ref_slot_word = (t->t_ref_rgb >> 13) & 7;
                    rde_q = t->t_ref_de;
                }
#endif
                if (t->video_hs) hs_n++;
                if (t->video_vs) { hs_n_last = hs_n; hs_n = 0; }
                if (t->video_vs) {
                    // the screen takes 47 to about 61 Hz: a frame with a picture outside that is counted. (A VS
                    // straight after a line with DE is fine: Final Fight's 15 kHz box was that on the card, 9 Nov.)
                    if (de_this_frame && vs_fs_last) frame_rate(1e15 / double(now_fs - vs_fs_last));
                    vs_fs_last = now_fs; de_this_frame = false;
                    line_end(); frame_end(); bus_break_frame_end(); run_events();
                }
                if (t->video_hs) line_end();
                since_vs = t->video_vs ? 0 : since_vs + 1;
                if (t->video_hs) {
                    if (t->video_de || de_q) bus_break("HS beside DE");
                    if (since_vs < 3) bus_break("HS within 3 clocks of VS");
                    de_this_line = false;
                }
                if (t->video_skip && !t->video_de) bus_break("SKIP without DE");
                if (t->video_de && !de_q) {
                    if (de_this_line) bus_break("DE twice in a line");
                    if (hs_q) bus_break("DE the clock after HS");
                    de_this_line = true; de_this_frame = true;
                }
                if (t->video_de) { if (!t->video_skip) pixel(t->video_rgb); }
                else {
                    if (de_q) slot_word = (t->video_rgb >> 13) & 7;
                    else if (t->video_rgb) slot_junk++;
                }
                hs_q = t->video_hs;
                de_q = t->video_de;
#else
                hps_tick();
                static int mode_q = -1;
                if (t->scan_mode_o != mode_q) {
                    mode_q = t->scan_mode_o;
                    half_scan = (mode_q & 3) == 3 ? 9930000 : !(mode_q & 4) ? 12865000 : 7188000;   // 50.35, 38.86, 69.55 MHz
                }
#endif
#ifdef SIM_PORT
                if (fm_f && ++fm_div == 640) {
                    fm_div = 0;
                    int16_t s[2] = {(int16_t)t->ym_l, (int16_t)t->ym_r};
                    fwrite(s, 2, 2, fm_f);
                }
                // a loaded run's decoder output while its chain shifts in, before the let-go, isn't sound: left out
                if (pcm_f && (int)t->pcm_raw != pcm_q && !(fork_child && !letgo_c40)) {
                    pcm_q = t->pcm_raw;
                    fprintf(pcm_f, "%llu %d\n", (unsigned long long)(c40 - letgo_c40), (pcm_q & 0x800) ? pcm_q - 0x1000 : pcm_q);
                }
#endif
#ifdef SIM_PORT
                // the port's WAV: each sample the resampler makes, as sound_i2s takes them (the harness's clock40
                // is 40.0128 MHz, so 48,000.36 a second, not quite the header's; sampled at 48 kHz of its own,
                // one would slip every 3 s)
                if (wav_f && t->aud_new) {
#else
                if (wav_f && sim_us() >= wav_next_us) {
#endif
                    int16_t s[2] = {(int16_t)t->snd_l, (int16_t)t->snd_r};
                    fwrite(s, 2, 2, wav_f); wav_samples++; wav_next_us += 1e6 / 48000;
                }
            }
        }
        if (frame_no != frame_seen) {
            frame_seen = frame_no;
            double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - wall0).count();
            if (secs - last_print >= 10 || frame_no >= opt.frames) {
                last_print = secs;
                printf("%d of %d frames, %.0f s, sim %.3f s, CPU %ld bus accesses at %06x, sectors %ld + %ld\n",
                       frame_no, opt.frames, secs, sim_us() * 1e-6, bus_total, last_addr[(last_i - 1) & 7], sectors_read, sectors_written);
                fflush(stdout);
            }
            if (frame_no >= opt.frames) break;
        }
        if (!(c40 & 0xFFFFF)) {
            // no frames at all is a run that has to say so: the time limit
            static uint64_t last_c40 = ~0ull;
            if (c40 != last_c40) {
                last_c40 = c40;
                double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - wall0).count();
                if (secs - last_print >= 10) {
                    last_print = secs;
                    printf("still %d frames at sim %.3f s, %.0f s, CPU %ld bus accesses at %06x\n", frame_no, sim_us() * 1e-6, secs, bus_total, last_addr[(last_i - 1) & 7]);
                    fflush(stdout);
                }
                if (opt.stop_seconds > 0 && sim_us() * 1e-6 > opt.stop_seconds) break;
            }
        }
        if (Verilated::gotFinish()) break;
    }

#ifdef SIM_PORT
    // quit as APF does
    shutting_down = true;
    while (!shut_done) {
        if (next74 <= next80) { now_fs = next74; next74 += half74; t->clk_74a = !t->clk_74a; EVAL(); if (t->clk_74a) apf_tick(); }
        else { now_fs = next80; next80 += half80; t->clk80 = !t->clk80; if (t->clk80) t->clk40 = !t->clk40; else t->clk40_90 = t->clk40; EVAL(); }
    }
#endif
    check_rom();
    if (wav_f) { wav_header(); fclose(wav_f); }
    if (snd_log_f) fclose(snd_log_f);
#ifdef SIM_PORT
    if (fm_f) fclose(fm_f);
    if (pcm_f) fclose(pcm_f);
#endif
    if (trace_f) fclose(trace_f);
    if (times_f) fclose(times_f);
    if (io_log_f) fclose(io_log_f);
    for (int i = 0; i < 7; i++) if (!disks[i].empty() && sectors_written) {
        char p[64]; snprintf(p, sizeof p, "/disk_%d.dim", i + 1);
        FILE *f = fopen((opt.out + p).c_str(), "wb"); if (f) { fwrite(disks[i].data(), 1, disks[i].size(), f); fclose(f); }
    }
#ifdef SIM_PORT
    print_ss_overlay("at the end");
#endif
#ifdef SCANOUT_REF
    printf("scan-out with dac15 off against the reference: %u clocks differ\n", t->t_ref_diff);
    printf("15 kHz (Docked) against the reference: %ld frames, %ld with lines that differ, %ld unequal pairs in the halved, "
           "%ld lines out blending two unequal\n", dac_frames, dac_bad_frames, dac_pairs_unequal, dac_blends_unequal);
    for (auto &kv : dac_kinds) printf("  %6ld  %s\n", kv.second, kv.first.c_str());
#endif
    double secs = std::chrono::duration<double>(std::chrono::steady_clock::now() - wall0).count();
    FILE *j = fopen((opt.out + "/run.json").c_str(), "w");
    char sum[1024];
    snprintf(sum, sizeof sum,
             "{\"frames\": %d, \"sim_s\": %.4f, \"wall_s\": %.1f, \"s_per_frame\": %.2f, \"bus\": %ld, \"bus_writes\": %ld, "
             "\"gvram_writes\": %ld, \"tvram_writes\": %ld, \"last_addr\": \"%06x\", \"rom_chunks\": %ld, \"sectors_read\": %ld, "
             "\"sectors_written\": %ld, \"sector_us_max\": %.0f, \"cmds_failed\": %ld, \"lines_of_other_widths\": %d, \"sdram_violations\": %u, \"slot_junk\": %ld, \"video_bus_breaks\": %ld"
#ifdef SIM_PORT
             ", \"hz\": [%.2f, %.2f], \"frames_out_of_rate\": %ld"
             ", \"psram_violations\": [%u, %u], \"flags\": \"%04x\""
#endif
             "}\n",
             frame_no, sim_us() * 1e-6, secs, frame_no ? secs / frame_no : 0, bus_total, bus_writes, gvram_writes, tvram_writes,
             last_addr[(last_i - 1) & 7], rom_chunks, sectors_read, sectors_written, sector_time_max, cmds_failed, bad_lines, t->sdram_viol, slot_junk, bus_breaks
#ifdef SIM_PORT
             , hz_min > hz_max ? 0.0 : hz_min, hz_max, rate_out
             , t->psram0_viol, t->psram1_viol, t->flags
#endif
             );
    fputs(sum, stdout);
    if (j) { fputs(sum, j); fclose(j); }
    for (int r = 0; r < 2; r++) for (int w = 0; w < 2; w++) {
        printf("CPU %s %s: %ld cycles, %.2f clocks each (<8 %ld, <12 %ld, <16 %ld, <24 %ld, <32 %ld, <64 %ld, <128 %ld, more %ld)\n",
               r ? "elsewhere" : "main RAM", w ? "writes" : "reads", cyc_n[r][w], cyc_n[r][w] ? (double)cyc_clk[r][w] / cyc_n[r][w] : 0.0,
               cyc_hist[r][w][0], cyc_hist[r][w][1], cyc_hist[r][w][2], cyc_hist[r][w][3], cyc_hist[r][w][4], cyc_hist[r][w][5],
               cyc_hist[r][w][6], cyc_hist[r][w][7]);
    }
    printf("regions (1 MB each, accesses):");
    for (auto &kv : region_reads) printf(" %03x:%ld", kv.first << 20 >> 20, kv.second);
    printf("\nmodes:"); for (auto &kv : modes_seen) printf(" [%s from frame %d]", kv.first.c_str(), kv.second);
    printf("\n");
    delete t;
    return 0;
}
