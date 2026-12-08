#!/usr/bin/env python3
"""cv_compare.py results_main/cv_p0 results_main/cv_p1
정책 0과 정책 A의 실제 영상 전처리 결과가 프레임별로 같은지 확인하고, 지연을 요약한다.
비교 항목: 처리한 프레임 수, 프레임 번호별 윤곽선 수·엣지 픽셀 수(정수, 완전 일치)."""
import glob, os, sys
import pandas as pd

def load(d):
    runs = sorted(glob.glob(os.path.join(d, "load*_rep*")))
    return {os.path.basename(r): pd.read_csv(os.path.join(r, "frames.csv")) for r in runs if os.path.exists(os.path.join(r, "frames.csv"))}

a, b = load(sys.argv[1]), load(sys.argv[2])
print(f"{sys.argv[1]}: {len(a)}회, {sys.argv[2]}: {len(b)}회")
ref = None; mismatch = 0; total = 0
for name, fr in list(a.items()) + list(b.items()):
    key = fr.set_index("frame")[["cv_contours", "cv_edge_pixels"]]
    if ref is None: ref = key; continue
    common = ref.index.intersection(key.index)
    diff = (ref.loc[common] != key.loc[common]).any(axis=1).sum()
    mismatch += int(diff); total += len(common)
    print(f"  {name}: 프레임 {len(fr)}개, 기준 실행과 다른 프레임 {int(diff)}개")
print(f"결과 동일성: 비교한 {total} 프레임 중 불일치 {mismatch}개 → {'동일' if mismatch == 0 else '차이 있음'}")

def summ(runs, col="e2e_ns"):
    p99 = [fr[col].quantile(.99) / 1e6 for fr in runs.values()]
    p50 = [fr[col].quantile(.5) / 1e6 for fr in runs.values()]
    mx = [fr[col].max() / 1e6 for fr in runs.values()]
    med = lambda v: sorted(v)[len(v) // 2]
    return med(p50), med(p99), min(p99), max(p99), max(mx)
print("\n지연 (ms): 프레임 준비 → 제어 끝 (e2e)")
print(f"{'조건':<24} {'p50':>7} {'p99':>7} {'p99 범위':>16} {'최대':>7}")
for lab, runs in ((sys.argv[1], a), (sys.argv[2], b)):
    if runs:
        p50, p99, lo, hi, mx = summ(runs)
        print(f"{os.path.basename(lab):<24} {p50:7.2f} {p99:7.2f} {lo:7.2f}~{hi:<7.2f} {mx:7.2f}")
print("\n지연 (ms): 입력 예정 시각 → 제어 끝 (디코딩 포함)")
for lab, runs in ((sys.argv[1], a), (sys.argv[2], b)):
    if runs:
        for fr in runs.values(): fr["full_ns"] = fr["ctrl_end_ns"] - fr["sensor_start_ns"]
        p50, p99, lo, hi, mx = summ(runs, "full_ns")
        print(f"{os.path.basename(lab):<24} {p50:7.2f} {p99:7.2f} {lo:7.2f}~{hi:<7.2f} {mx:7.2f}")
# 단계별 계산 시간
fr = next(iter((b or a).values()))
print("\n단계별 계산 시간 중앙값 (ms): 인지 %.2f, 판단 %.2f, 제어 %.2f, 디코딩 %.2f" % (
    (fr.perc_end_ns - fr.perc_start_ns).median() / 1e6, (fr.plan_end_ns - fr.plan_start_ns).median() / 1e6,
    (fr.ctrl_end_ns - fr.ctrl_start_ns).median() / 1e6, (fr.t_sensor_ns - fr.sensor_start_ns).median() / 1e6))
