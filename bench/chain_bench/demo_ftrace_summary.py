#!/usr/bin/env python3
"""demo_ftrace_summary.py results_demo/ftrace_<시각>
trace_p0.txt / trace_p1.txt에서 ch_plan·ch_ctrl의 깨어남 → CPU 획득 간격을 계산한다."""
import os
import re
import sys

d = sys.argv[1]
WK = re.compile(r"^\s*(\S+)\s+\[(\d+)\].*?\s+([\d.]+): sched_wakeup: comm=(\S+) pid=(\d+)")
SW = re.compile(r"^\s*(\S+)\s+\[(\d+)\].*?\s+([\d.]+): sched_switch: prev_comm=(\S+) prev_pid=(\d+).*?==> next_comm=(\S+) next_pid=(\d+)")

def analyze(path):
    pending, lat, examples = {}, {"ch_perc": [], "ch_plan": [], "ch_ctrl": []}, []
    for line in open(path, errors="replace"):
        m = WK.search(line)
        if m:
            comm, pid, t = m.group(4), int(m.group(5)), float(m.group(3))
            if comm in lat:
                pending[pid] = (t, line.rstrip())
            continue
        m = SW.search(line)
        if m:
            nc, npid, t = m.group(6), int(m.group(7)), float(m.group(3))
            if npid in pending and nc in lat:
                t0, wl = pending.pop(npid)
                us = (t - t0) * 1e6
                lat[nc].append(us)
                if nc == "ch_plan" and len(examples) < 3 and us > 1000:
                    examples.append((us, wl, line.rstrip()))
    return lat, examples

def q(v, p):
    v = sorted(v); return v[min(len(v) - 1, int(len(v) * p))] if v else float("nan")

print("\n깨어난 시각 → CPU를 받은 시각 (µs), ftrace sched_wakeup → sched_switch")
print(f"{'정책':<6} {'단계':<8} {'횟수':>6} {'p50':>8} {'p99':>8} {'최대':>8}")
for P in (0, 1):
    path = os.path.join(d, f"trace_p{P}.txt")
    if not os.path.exists(path):
        continue
    lat, ex = analyze(path)
    for st in ("ch_perc", "ch_plan", "ch_ctrl"):
        v = lat[st]
        print(f"{P:<6} {st:<8} {len(v):>6} {q(v,.5):8.0f} {q(v,.99):8.0f} {max(v) if v else 0:8.0f}")
    if P == 0 and ex:
        print("\n  정책 0에서 판단 단계가 1 ms 넘게 기다린 예 (원본 트레이스 두 줄):")
        for us, a, b in ex:
            print(f"   {us:8.0f} µs")
            print("     " + a.strip()[:150])
            print("     " + b.strip()[:150])
print()
