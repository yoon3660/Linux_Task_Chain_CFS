#!/usr/bin/env python3
"""demo_summary.py results_demo/<시각>
demo.sh가 남긴 frames.csv와 marks.txt로 정책 구간별 지연을 요약한다."""
import os
import sys

import pandas as pd

d = sys.argv[1]
fr = pd.read_csv(os.path.join(d, "frames.csv"))
marks = open(os.path.join(d, "marks.txt")).read().split()
bounds = [(0, 0)] + [(int(m.split(":")[0]), int(m.split(":")[1])) for m in marks]
# 첫 구간의 정책은 demo.sh의 PHASES 첫 값(기본 0)
first = int(os.environ.get("FIRST_POLICY", "0"))
segs = []
for k, (start, pol) in enumerate(bounds):
    end = bounds[k + 1][0] if k + 1 < len(bounds) else len(fr)
    segs.append((start, end, first if k == 0 else pol))

print(f"\n구간별 종단 간 지연 (ms)  — 프레임 {len(fr)}개, 배경 부하 중")
print(f"{'구간(프레임)':<16} {'정책':>4} {'p50':>7} {'p99':>7} {'최대':>7} {'10ms 초과':>9}")
for s, e, pol in segs:
    x = fr.iloc[s + 10:e]["e2e_ns"] / 1e6   # 구간 시작 10프레임은 전환 과도기로 버림
    if len(x) == 0:
        continue
    print(f"{s:>6}~{e:<9} {pol:>4} {x.quantile(.5):7.2f} {x.quantile(.99):7.2f} {x.max():7.2f} {(x > 10).sum():>6}개")

# chain_stats 증가분 (정책 1 구간에서 크레딧이 실제로 쓰였는지)
def read_stats(p):
    rows = [l.split() for l in open(p).read().splitlines()[1:]]
    cols = open(p).readline().split()[1:]
    tot = {c: 0 for c in cols}
    for r in rows:
        for c, v in zip(cols, r[1:]):
            tot[c] += int(v)
    return tot

files = sorted(f for f in os.listdir(d) if f.startswith("stats_"))
if "stats_0.txt" in files and "stats_end.txt" in files:
    a, b = read_stats(os.path.join(d, "stats_0.txt")), read_stats(os.path.join(d, "stats_end.txt"))
    print("\n시연 중 커널 카운터 증가분:")
    for c in ("credit_issued", "credit_preempt", "credit_consumed", "credit_expired"):
        if c in b:
            print(f"  {c:<16} {b[c] - a[c]}")
