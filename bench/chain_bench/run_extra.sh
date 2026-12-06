#!/usr/bin/env bash
# run_extra.sh — 발표 전 추가 실험 3종을 한 번에 돌린다 (패치 커널 6.1.192-chain+에서, 약 3시간)
#
#   cd /srv/chain/bench2 && make && sudo -E ./run_extra.sh
#
# 순서 (중요한 것부터, 중간에 끊겨도 다시 실행하면 끝난 실행은 건너뜀):
#   cmp10   기존 방법 비교 10fps: 체인만 nice -20 / SCHED_FIFO 50 (정책 0, 등록 안 함)   약 1시간 45분
#   regress 성능 저하 확인: hackbench·perf bench, 정책 0 vs 3                           약 10분
#   tune30  30fps 재실험: 정책 1, 크레딧 최소 간격 50→10 ms                              약 35분
#             p1_30_int10       크레딧 4 ms (간격만 바꿈 → 원인 1 확인)
#             p1_30_int10_lat10 크레딧 10 ms (간격 + 크레딧 크기 → 원인 3까지)
#   cmp30   기존 방법 비교 30fps: nice -20 / SCHED_FIFO 50                               약 35분
#   tune30v2  같은 체인 보호 수정(credit_skip_chain) 커널에서 tune30 재실행 → p1_30_int10_v2, p1_30_int10_lat10_v2
#   stages    체인 단계 수 6·8 (10fps, N=12, 정책 0 vs 1) → p0_10_s6, p1_10_s6, p0_10_s8, p1_10_s8   약 1시간 40분
#   realin    실제 입력 경로: KITTI PNG 디코딩 + 원본 촬영 시각 재생 (10fps, N=12, 정책 0 vs 1) → p0_10_png, p1_10_png   약 50분
#
# 환경 변수: ONLY="cmp10 regress tune30 cmp30" (일부만), OUT=results_main, REPS=5, FRAMES=3000, KITTI_DIR=
# 체인 주기·연산량·크레딧 크기는 기존 본 측정(p1_10, p1_30)의 meta.txt에서 그대로 읽어 같은 조건을 맞춘다.
set -euo pipefail
cd "$(dirname "$0")"

[ "$(id -u)" = 0 ] || { echo "sudo -E ./run_extra.sh 로 실행" >&2; exit 1; }
[ -e /proc/sys/kernel/sched_chain_policy ] || { echo "패치 커널(6.1.192-chain+)로 부팅한 뒤 실행 (지금: $(uname -r))" >&2; exit 1; }
[ -x ./chain_run ] && [ -x ./chain_stage ] || { echo "먼저 make" >&2; exit 1; }
grep -q -- '--prio' chain_run.c || { echo "chain_run.c가 옛 버전 (--prio 없음). 새 파일로 바꾸고 make" >&2; exit 1; }

export OUT=${OUT:-results_main}
export REPS=${REPS:-5} FRAMES=${FRAMES:-3000}
export INPUT=kitti LOADS="12 18"
export LOAD_TEMPLATE="--cpu {N} --cpu-load 50 --cpu-load-slice 30"
ONLY=${ONLY:-"cmp10 regress tune30 cmp30"}

# ---- KITTI 폴더 찾기 ----
UHOME=$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)
if [ -z "${KITTI_DIR:-}" ]; then
  found=$(find /srv/chain/data -name meta.txt -path '*kitti*' 2>/dev/null | head -1 || true)
  for d in /srv/chain/data/kitti/rgb_0009 "$UHOME/data/kitti/rgb_0009" ${found:+"$(dirname "$found")"}; do
    [ -s "$d/meta.txt" ] && { KITTI_DIR=$d; break; }
  done
fi
[ -s "${KITTI_DIR:-}/meta.txt" ] || { echo "KITTI 폴더를 못 찾음: KITTI_DIR=... 로 지정" >&2; exit 1; }
export KITTI_DIR

# ---- 기존 본 측정과 같은 조건 읽기 ----
meta() { { grep -h "^$2=" "$OUT/$1"/load12_rep1/meta.txt 2>/dev/null || true; } | head -1 | cut -d= -f2; }
P10=$(meta p1_10 period_ms); W10=$(meta p1_10 work_us); L10=$(meta p1_10 lat_ns)
P30=$(meta p1_30 period_ms); W30=$(meta p1_30 work_us); L30=$(meta p1_30 lat_ns)
: "${P10:=100}" "${W10:=2000,1000,500}" "${L10:=4000000}" "${P30:=33}" "${W30:=8000,6000,4000}" "${L30:=4000000}"
echo "kernel=$(uname -r)  KITTI_DIR=$KITTI_DIR  OUT=$OUT"
echo "10fps: period=${P10}ms work=$W10 lat=$L10 | 30fps: period=${P30}ms work=$W30 lat=$L30"
for f in "$OUT/passes_kitti_${W10//,/-}.txt" "$OUT/passes_kitti_${W30//,/-}.txt"; do
  [ -s "$f" ] || { echo "연산량 파일 $f 이 없음 → 기존 결과와 비교가 안 되므로 중단" >&2; exit 1; }
done

# 끝나거나 끊기면 정책·간격을 기본값으로
trap 'sysctl -q -w kernel.sched_chain_policy=0 kernel.sched_chain_min_interval_ns=50000000; echo "[정리] policy=0, min_interval=50ms"' EXIT

# 단계마다 남은 stress-ng가 없는지 확인한다 (12/3: 일꾼이 살아남아 17시간 돌며 뒤 결과를 오염시킨 적 있음)
step() {
  if pgrep -x stress-ng >/dev/null || pgrep -f '^stress-ng' >/dev/null; then
    echo "[정리] 남아 있던 stress-ng 종료: $(pgrep -fc stress-ng)개"; pkill -INT -f '^stress-ng'; sleep 3; pkill -KILL -f '^stress-ng' 2>/dev/null || true
  fi
  echo; echo "################ $(date '+%m-%d %H:%M')  $*  (부하: $(pgrep -fc stress-ng || echo 0)개 stress-ng, 1분 부하 $(cut -d' ' -f1 /proc/loadavg))"
}
s10=(PERIOD_MS="$P10" WORK_US="$W10" LAT_NS="$L10")
s30=(PERIOD_MS="$P30" WORK_US="$W30" LAT_NS="$L30")

for s in $ONLY; do
  case $s in
    cmp10)
      step "기존 방법 비교 10fps: nice -20"
      env "${s10[@]}" POLICY=0 CHAIN_ID=0 PRIO=nice:-20 ./run_matrix.sh nice_10
      step "기존 방법 비교 10fps: SCHED_FIFO"
      env "${s10[@]}" POLICY=0 CHAIN_ID=0 PRIO=fifo:50 ./run_matrix.sh fifo_10 ;;
    regress)
      step "성능 저하 확인"
      ./regress.sh ;;
    tune30)
      step "30fps 재실험: 간격 10ms, 크레딧 그대로"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 ./run_matrix.sh p1_30_int10
      step "30fps 재실험: 간격 10ms, 크레딧 10ms"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 LAT_NS=10000000 ./run_matrix.sh p1_30_int10_lat10 ;;
    tune30v2)
      grep -q credit_skip_chain /proc/sched_chain_stats || { echo "이 커널엔 같은 체인 보호 수정이 없음 (credit_skip_chain 열 없음)" >&2; exit 1; }
      step "30fps 재실험 v2 (같은 체인 보호): 간격 10ms, 크레딧 4ms"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 ./run_matrix.sh p1_30_int10_v2
      step "30fps 재실험 v2 (같은 체인 보호): 간격 10ms, 크레딧 10ms"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 LAT_NS=10000000 ./run_matrix.sh p1_30_int10_lat10_v2
      step "10fps 확인: 수정 커널 정책 1, N=12 (효과가 유지되는지)"
      env "${s10[@]}" POLICY=1 LOADS="12" ./run_matrix.sh p1_10_v2 ;;
    tune30v3)
      grep -q credit_skip_chain /proc/sched_chain_stats || { echo "credit_skip_chain 열 없음: 수정 커널 아님" >&2; exit 1; }
      step "10fps 확인: 수정 커널 v3 정책 1, N=12 (효과가 돌아왔는지)"
      env "${s10[@]}" POLICY=1 LOADS="12" ./run_matrix.sh p1_10_v3
      step "30fps 재실험 v3: 간격 10ms, 크레딧 4ms"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 ./run_matrix.sh p1_30_int10_v3
      step "30fps 재실험 v3: 간격 10ms, 크레딧 10ms"
      env "${s30[@]}" POLICY=1 MIN_INTERVAL_NS=10000000 LAT_NS=10000000 ./run_matrix.sh p1_30_int10_lat10_v3 ;;
    stages)
      for S in 6 8; do
        for P in 0 1; do
          step "단계 수 $S, 정책 $P (10fps N=12)"
          env "${s10[@]}" POLICY=$P LOADS="12" STAGES=$S ./run_matrix.sh p${P}_10_s$S
        done
      done ;;
    realin)
      RAW=${KITTI_RAW:-$(dirname "$KITTI_DIR")/2011_09_26/2011_09_26_drive_0009_sync}
      [ -s "$RAW/image_02/timestamps.txt" ] || { echo "KITTI 원본 폴더를 못 찾음: KITTI_RAW=... 로 지정 ($RAW)" >&2; exit 1; }
      for P in 0 1; do
        step "실제 입력 경로(PNG 디코딩 + 원본 시각), 정책 $P (N=12)"
        env "${s10[@]}" POLICY=$P LOADS="12" INPUT=png KITTI_DIR="$RAW" ./run_matrix.sh p${P}_10_png
      done ;;
    cmp30fresh)
      step "기존 방법 비교 30fps 다시 (12/3 결과는 숨은 부하로 오염 → 지우고 재측정)"
      rm -rf "$OUT/nice_30" "$OUT/fifo_30"
      env "${s30[@]}" POLICY=0 CHAIN_ID=0 PRIO=nice:-20 ./run_matrix.sh nice_30
      env "${s30[@]}" POLICY=0 CHAIN_ID=0 PRIO=fifo:50 ./run_matrix.sh fifo_30 ;;
    cmp30)
      step "기존 방법 비교 30fps: nice -20"
      env "${s30[@]}" POLICY=0 CHAIN_ID=0 PRIO=nice:-20 ./run_matrix.sh nice_30
      step "기존 방법 비교 30fps: SCHED_FIFO"
      env "${s30[@]}" POLICY=0 CHAIN_ID=0 PRIO=fifo:50 ./run_matrix.sh fifo_30 ;;
    *) echo "모르는 단계: $s" >&2 ;;
  esac
done

step "분석"
echo "stress-ng 남은 것: $(pgrep -fc stress-ng || echo 0)개 (0이어야 정상)"
[ -n "${SUDO_USER:-}" ] && chown -R "$SUDO_USER": "$OUT"
sudo -u "${SUDO_USER:-root}" python3 analyze.py "$OUT" > "$OUT/analyze_extra.log" 2>&1 || echo "analyze.py 실패: $OUT/analyze_extra.log"
python3 - "$OUT/summary.csv" <<'EOF'
import sys, pandas as pd
s = pd.read_csv(sys.argv[1], dtype={"load": str})
want = ["base10","p1_10","p1_10_v3","p3_10","nice_10","fifo_10","p1_10_lat2","p1_10_lat3","p1_10_lat6",
        "p0_10_s6","p1_10_s6","p0_10_s8","p1_10_s8","p0_10_png","p1_10_png",
        "base30","p1_30","p1_30_int10_v3","p1_30_int10_lat10_v3","nice_30","fifo_30"]
s = s[s.label.isin(want) & s.load.isin(["12","18"])]
s["_o"] = s.label.map({k:i for i,k in enumerate(want)})
cols = ["label","load","reps","e2e_p50","e2e_p99","e2e_max","bg_cpu_s_per_s","bg_rd_ms_per_task","cs_credit_issued","cs_credit_preempt","cs_credit_skip_chain"]
print(s.sort_values(["_o","load"])[[c for c in cols if c in s]].to_string(index=False, float_format=lambda v: f"{v:.2f}"))
EOF
echo "끝. 결과: $OUT/summary.csv, results_regress/regress_summary.txt"
