#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A save state's two runs side by side: the one that saved, going on, and one loaded from its file.

    python3 -I tools/pocket/state_compare.py SAVED LOADED

SAVED is the --out of a harness run with --state-save, LOADED of one with --state-load of its file. Both
write their records from their own let-go (the bus trace, each access's clock, the frames numbered from
there, the ADPCM bytes, the sound chips' writes, their times from the let-go); for each this prints how
many each holds, how many are the same from the start, and the first that differ. The FM chip's writes
are compared as they come, and its sound (fm_after.s16) shown by windows and from where it is the same (a note
held across a save starts again from its attack).
"""
import itertools
import os
import sys
import zlib


def lines(path, conv=None):
    if not os.path.exists(path):
        return None
    def gen():
        with open(path, errors='replace') as f:
            for line in f:
                line = line.rstrip('\n')
                if line and not line.endswith(' '):
                    yield conv(line) if conv else line
    return gen()


def compare(name, a, b, show=3):
    if a is None or b is None:
        print(f'{name:16} missing')
        return True
    same = na = nb = 0
    diffs = []
    for x, y in itertools.zip_longest(a, b):
        if x is not None:
            na += 1
        if y is not None:
            nb += 1
        if x == y and not diffs:
            same += 1
        elif x != y and len(diffs) < show:
            diffs.append((na if x is not None else nb, x, y))
    # one run longer than the other at the end is the run's length, not a difference
    short = min(na, nb)
    ok = not diffs or (same == short and all(x is None or y is None for _, x, y in diffs))
    print(f'{name:16} {"SAME" if ok else "DIFFER"}: {na:,} against {nb:,}, the first {same:,} the same')
    if not ok:
        for n, x, y in diffs:
            print(f'    at {n}: saving {x!r}\n           loaded {y!r}')
    return ok


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    a, b = sys.argv[1], sys.argv[2]
    ok = True
    # a frame: its number from the let-go, width, height, the scaler's slot, the picture's sum. The slot is
    # the shell's scan-out's, chosen from the frame before, so the first after a load can be the run's
    # own from before it: compared apart
    pic = lambda l: ' '.join(l.split()[i] for i in (0, 1, 2, 4))
    slot = lambda l: ' '.join(l.split()[i] for i in (0, 3))
    for name, f, conv in (('bus trace', 'trace_after.txt', None), ('access clocks', 'times_after.txt', None),
                          ('ADPCM bytes', 'pcm_after.txt', None), ('sound writes', 'sound_writes_after.txt', None)):
        ok &= compare(name, lines(os.path.join(a, f), conv), lines(os.path.join(b, f), conv))
    # the frames' pictures, the first after the let-go left out: the scan-out's frames stand in the run's own
    # phase to the machine (a load's replay changes mode, which the scan-out counts), so the loaded run's may
    # come a frame earlier or later; the offset that matches longest is taken
    fa = [l.split()[1:] for l in lines(os.path.join(a, 'frames_after.txt'), pic) or []]
    fb = [l.split()[1:] for l in lines(os.path.join(b, 'frames_after.txt'), pic) or []]
    best = None
    for off in (0, 1, -1, 2, -2):
        xa, xb = fa[1 + max(off, 0):], fb[1 + max(-off, 0):]
        n = min(len(xa), len(xb))
        same = next((i for i in range(n) if xa[i] != xb[i]), n)
        if best is None or same > best[1]:
            best = (off, same, n)
    if best and best[2]:
        off, same, n = best
        fok = same == n
        print(f'{"frames":16} {"SAME" if fok else "DIFFER"}: {n:,} compared, the first {same:,} the same'
              f'{f" (the loaded run {abs(off)} frame{chr(115) if abs(off) > 1 else chr(0)}".replace(chr(0), "") + (" earlier)" if off > 0 else " later)") if off else ""}')
        ok &= fok
    # where the traces part, whether it is a read of the RTC (E8A000-E8A01F: a load keeps the Pocket's time)
    ta = lines(os.path.join(a, 'trace_after.txt')); tb = lines(os.path.join(b, 'trace_after.txt'))
    if ta is not None and tb is not None:
        for k, (x, y) in enumerate(zip(ta, tb)):
            if x != y:
                addr = int(x.split()[0], 16)
                if 0xE8A000 <= addr < 0xE8A020:
                    print(f'  the traces part at access {k + 1:,}, a read of the RTC: a load keeps the Pocket\'s own time')
                break
    # the slots: the scan-out holds the picture black for the frame a save state cuts and the two after it, whose slot
    # comes from a cut frame, so they are compared from the first frame the hold can have let through (the 4th)
    def black_mark(path):
        out = []
        for l in lines(path) or []:
            n, w, h, _, c = l.split()[:5]
            out.append(int(c, 16) == zlib.crc32(bytes(int(w) * int(h) * 4)))
            if len(out) == 4:
                break
        return ''.join('B' if x else '.' for x in out)
    print(f'{"held black":16} the first four frames, saving {black_mark(os.path.join(a, "frames_after.txt"))}, '
          f'loaded {black_mark(os.path.join(b, "frames_after.txt"))} (B black)')
    later = lambda l: slot(l) if int(l.split()[0]) >= 4 else None
    sa = (x for x in (lines(os.path.join(a, 'frames_after.txt'), later) or []) if x is not None)
    sb = (x for x in (lines(os.path.join(b, 'frames_after.txt'), later) or []) if x is not None)
    ok &= compare('scaler slots', sa, sb)
    fm_sound(os.path.join(a, 'fm_after.s16'), os.path.join(b, 'fm_after.s16'))
    print('the same throughout' if ok else 'they part')
    return 0 if ok else 1


def fm_sound(pa, pb):
    """The FM chip's output from each let-go (stereo 16-bit, a sample every 640 clocks of 40 MHz). A note held
    across the save starts again from its attack in the loaded run, so the two needn't be the same at first;
    shown in windows of 100 ms (each run's level and their difference's), and the sample from which they are
    the same to the end of the shorter, at the offset of up to two samples that makes it soonest."""
    if not (os.path.exists(pa) and os.path.exists(pb)):
        print(f'{"FM sound":16} missing')
        return
    def read(p):
        with open(p, 'rb') as f:
            d = f.read()
        return [int.from_bytes(d[i:i + 2], 'little', signed=True) for i in range(0, len(d) - len(d) % 4, 2)]
    xa, xb = read(pa), read(pb)
    best = None
    for off in (0, 1, -1, 2, -2):
        ya, yb = xa[2 * max(off, 0):], xb[2 * max(-off, 0):]
        n = min(len(ya), len(yb))
        k = n
        while k > 0 and ya[k - 1] == yb[k - 1]:
            k -= 1
        if best is None or k < best[1]:
            best = (off, k, n, ya, yb)
    off, k, n, ya, yb = best
    rate = 40.0125e6 / 640
    print(f'{"FM sound":16} {n // 2:,} samples each; ' +
          (f'the same from {k // 2 / rate * 1000:.1f} ms to the end' if k < n else 'apart to the end') +
          (f' (the loaded run {abs(off)} sample{"s" if abs(off) > 1 else ""} {"earlier" if off > 0 else "later"})' if off else ''))
    w = int(rate * 0.1) * 2
    rms = lambda v: (sum(s * s for s in v) / max(len(v), 1)) ** 0.5
    for i in range(0, min(n, w * 10), w):
        sa, sb = ya[i:i + w], yb[i:i + w]
        d = [p - q for p, q in zip(sa, sb)]
        print(f'    {i // 2 / rate * 1000:6.0f} ms  saving {rms(sa):7.0f}  loaded {rms(sb):7.0f}  difference {rms(d):7.0f}')


if __name__ == '__main__':
    sys.exit(main())
