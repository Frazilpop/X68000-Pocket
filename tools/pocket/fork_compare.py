#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""A save-state fork's two runs side by side (the harness's --state-fork).

    python3 -I tools/pocket/fork_compare.py OUT [fork_MM]

OUT is the run's --out: OUT/ is the run that saved going on, OUT/fork/ the loaded run, or OUT/fork_MM/
one of --fork-also's. For each record both write from the let-go (the bus trace, each access's clock, the frames, the ADPCM bytes, the sound
chips' writes) it prints how many each holds, how many are the same from the start, and the first that
differ. Times in the sound files are taken from each run's let-go, so a saving run held longer
(--fork-delay) compares too.
"""
import itertools
import os
import re
import sys


def letgo(log):
    """The let-go's time (us) and the frame the save was asked at, from a run's log."""
    us = frame = None
    with open(log, errors='replace') as f:
        for line in f:
            m = re.match(r'state: let go at ([0-9.]+) us', line)
            if m:
                us = float(m.group(1))
            m = re.match(r'state: save asked at frame (\d+)', line)
            if m:
                frame = int(m.group(1))
    return us, frame


def lines(path, keep=None, conv=None):
    if not os.path.exists(path):
        return None
    def gen():
        with open(path, errors='replace') as f:
            for line in f:
                line = line.rstrip('\n')
                if keep and not keep(line):
                    continue
                yield conv(line) if conv else line
    return gen()


def compare(name, a, b, show=3):
    if a is None or b is None:
        print(f'{name:16} missing')
        return True
    same = 0
    na = nb = 0
    diffs = []
    for x, y in itertools.zip_longest(a, b):
        if x is not None:
            na += 1
        if y is not None:
            nb += 1
        if x == y and not diffs:
            same += 1
        elif x != y and len(diffs) < show:
            diffs.append((na if x is not None else None, x, y))
    ok = not diffs
    print(f'{name:16} {"SAME" if ok else "DIFFER"}: {na:,} against {nb:,}, the first {same:,} the same')
    for n, x, y in diffs:
        print(f'    at {n}: saving {x!r}\n           loaded {y!r}')
    return ok


def main():
    out = sys.argv[1]
    kid = os.path.join(out, sys.argv[2] if len(sys.argv) > 2 else 'fork')
    logs = [os.path.join(out, n) for n in ('stdout.txt', 'log', 'run.log')]
    p_us, frame = letgo(next((l for l in logs if os.path.exists(l)), logs[1]))
    c_us, _ = letgo(os.path.join(kid, 'log'))
    if p_us is None or c_us is None:
        print('no let-go in one of the logs')
        return 2
    print(f'saved at frame {frame}; let go at {p_us:.1f} us (saving), {c_us:.1f} us (loaded)')
    # the sound files' times: from the let-go if the harness wrote them so, else shifted here
    # a file whose first time is past the let-go holds times from power-on: all of it shifted
    def rel_us(base):
        shift = None
        def conv(line):
            nonlocal shift
            t, rest = line.split(' ', 1)
            v = float(t)
            if shift is None:
                shift = base if v >= base else 0.0
            return f'{v - shift:.3f} {rest}'
        return conv
    def rel_c40(base_us):
        base = None
        def conv(line):
            nonlocal base
            t, rest = line.split(' ', 1)
            v = int(t)
            if base is None:
                base = round(base_us * 1e9 / 24992000) if v >= base_us * 40 else 0
            return f'{v - base} {rest}'
        return conv
    ok = True
    ok &= compare('bus trace', lines(os.path.join(out, 'trace_after.txt')), lines(os.path.join(kid, 'trace_after.txt')))
    ok &= compare('access clocks', lines(os.path.join(out, 'times_after.txt')), lines(os.path.join(kid, 'times_after.txt')))
    first7 = lambda l: ' '.join(l.split()[:7])
    ok &= compare('frames', lines(os.path.join(out, 'frames.txt'), keep=lambda l: int(l.split()[0]) > frame, conv=first7),
                  lines(os.path.join(kid, 'frames.txt'), conv=first7))
    ok &= compare('ADPCM bytes', lines(os.path.join(out, 'pcm_after.txt'), conv=rel_c40(p_us)),
                  lines(os.path.join(kid, 'pcm.txt'), conv=rel_c40(c_us)))
    ok &= compare('sound writes', lines(os.path.join(out, 'sound_writes_after.txt'), conv=rel_us(p_us)),
                  lines(os.path.join(kid, 'sound_writes.txt'), conv=rel_us(c_us)))
    print('the same throughout' if ok else 'they part')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
