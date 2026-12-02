#!/usr/bin/env python3
"""regress_summary.py results_regress/regress.csv

(커널, 정책, 벤치)별 중앙값·최소·최대와, 기준(policy 0 → 없으면 vanilla) 대비 중앙값 차이(%)를 출력한다.
결과는 같은 폴더의 regress_summary.csv에도 저장한다.
"""
import os
import sys

import pandas as pd

csv = sys.argv[1] if len(sys.argv) > 1 else "results_regress/regress.csv"
df = pd.read_csv(csv, dtype={"policy": str})
df["cond"] = df.apply(lambda r: "vanilla" if r.policy == "vanilla" else f"policy {r.policy}", axis=1)

g = df.groupby(["bench", "cond"])["seconds"]
s = g.agg(n="count", median="median", min="min", max="max").reset_index()

ref_name = "policy 0" if (s.cond == "policy 0").any() else s.cond.iloc[0]
ref = s[s.cond == ref_name].set_index("bench")["median"]
s["vs_" + ref_name.replace(" ", "")] = s.apply(
    lambda r: (r["median"] / ref[r.bench] - 1) * 100 if r.bench in ref else float("nan"), axis=1)

out = os.path.join(os.path.dirname(csv), "regress_summary.csv")
s.to_csv(out, index=False)

col = s.columns[-1]
print(f"\n성능 저하 확인 — 걸린 시간(s), 작을수록 좋음. 마지막 열 = {ref_name} 대비 중앙값 차이(%)")
print(f"{'bench':<13} {'조건':<9} {'n':>3} {'중앙값':>9} {'최소':>9} {'최대':>9} {'차이%':>7}")
for _, r in s.sort_values(["bench", "cond"]).iterrows():
    d = "" if pd.isna(r[col]) or r.cond == ref_name else f"{r[col]:+.1f}"
    print(f"{r.bench:<13} {r.cond:<9} {r.n:>3} {r['median']:>9.3f} {r['min']:>9.3f} {r['max']:>9.3f} {d:>7}")
print(f"\n→ {out}")
