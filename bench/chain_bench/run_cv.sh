#!/usr/bin/env bash
# run_cv.sh — 실제 영상 전처리 체인 (OpenCV) 예비 실험
#   1) 부하 없이 300프레임: 동작·결과 이미지·단계별 계산 시간 확인   → results_main/cv_check
#   2) N=12, 정책 0 / A 교대 × REPS회, FRAMES 프레임               → results_main/cv_p0, cv_p1
#   sudo -E ./run_cv.sh          (기본 REPS=3 FRAMES=600 → 약 8분)
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "sudo -E ./run_cv.sh" >&2; exit 1; }
[ -x ./chain_stage_cv ] || { echo "먼저 make CV=1" >&2; exit 1; }
RAW=${KITTI_RAW:-/srv/chain/data/kitti/2011_09_26/2011_09_26_drive_0009_sync}
[ -s "$RAW/image_02/timestamps.txt" ] || { echo "KITTI 원본 폴더 없음: $RAW" >&2; exit 1; }
OUT=${OUT:-results_main}; REPS=${REPS:-3}; FRAMES=${FRAMES:-600}; N=${N:-12}
for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g"; done
pkill -INT -f '^stress-ng' 2>/dev/null || true
trap 'sysctl -q -w kernel.sched_chain_policy=0; pkill -INT -f "^stress-ng" 2>/dev/null || true' EXIT

sysctl -q -w kernel.sched_chain_policy=0
echo "== 동작 확인: 부하 없음, 300프레임 =="
rm -rf "$OUT/cv_check"; mkdir -p "$OUT/cv_check"
./chain_run --out "$OUT/cv_check" --label cv_check --input png --kitti-dir "$RAW" --cv --frames 300 --lat-ns 4000000
ls "$OUT/cv_check"/frame100_*.png

for rep in $(seq 1 "$REPS"); do
  for P in 0 1; do        # 교대 실행
    d="$OUT/cv_p$P/load${N}_rep$rep"
    [ -s "$d/frames.csv" ] && { echo "skip $d"; continue; }
    mkdir -p "$d"
    sysctl -q -w kernel.sched_chain_policy=$P
    echo "== cv_p$P rep $rep (N=$N) =="
    ./chain_run --out "$d" --label cv_p$P --load "$N" --load-args "--cpu $N --cpu-load 50 --cpu-load-slice 30" \
      --input png --kitti-dir "$RAW" --cv --frames "$FRAMES" --lat-ns 4000000
  done
done
sysctl -q -w kernel.sched_chain_policy=0
chown -R "${SUDO_USER:-root}": "$OUT/cv_check" "$OUT/cv_p0" "$OUT/cv_p1" 2>/dev/null || true
python3 cv_compare.py "$OUT/cv_p0" "$OUT/cv_p1" | tee "$OUT/cv_summary.txt"
