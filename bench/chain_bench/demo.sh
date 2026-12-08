#!/usr/bin/env bash
# demo.sh — 발표용 시연: 같은 커널에서 정책 0 → 1 → 0 으로 바꾸며 프레임별 지연을 실시간으로 보여준다
#
#   cd /srv/chain/bench2 && sudo -E ./demo.sh            (약 3분. 화면 녹화 권장)
#
# 진행 (10 fps, 배경 부하 N=12):
#   0~60 s    정책 0 (기존 CFS와 같음)  → 가끔 e2e 막대가 10 ms 넘게 튄다
#   60~120 s  정책 1 (정책 A 켬)        → 막대가 4 ms 근처로 붙는다
#   120~180 s 정책 0                    → 다시 튄다
# 끝나면 구간별 p50/p99/최대와 /proc/sched_chain_stats 증가분을 요약한다.
#
# 환경 변수: LOAD=12  FRAMES=1800  SEG=60(초)  OUT=results_demo/<시각>  PHASES="0 1 0"
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "sudo -E ./demo.sh 로 실행" >&2; exit 1; }
POL=/proc/sys/kernel/sched_chain_policy
[ -e "$POL" ] || { echo "패치 커널이 아님 ($(uname -r))" >&2; exit 1; }
[ -x ./chain_run ] || make

LOAD=${LOAD:-12}; FRAMES=${FRAMES:-1800}; SEG=${SEG:-60}; PHASES=${PHASES:-"0 1 0"}
OUT=${OUT:-results_demo/$(date +%m%d_%H%M)}
UHOME=$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)
KITTI_DIR=${KITTI_DIR:-/srv/chain/data/kitti/rgb_0009}
[ -s "$KITTI_DIR/meta.txt" ] || KITTI_DIR=$UHOME/data/kitti/rgb_0009
PF=results_main/passes_kitti_2000-1000-500.txt
[ -s "$PF" ] || { echo "연산량 보정 파일이 없음: $PF (본 측정과 같은 조건이어야 하므로 중단)" >&2; exit 1; }
PASSES=$(cat "$PF")

for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g"; done
sysctl -q -w kernel.sched_autogroup_enabled=0 2>/dev/null || true
pkill -INT -f '^stress-ng' 2>/dev/null || true
mkdir -p "$OUT"
echo 0 > "$POL"
cat /proc/sched_chain_stats > "$OUT/stats_0.txt"
trap 'echo 0 > "$POL"; pkill -INT -f "^stress-ng" 2>/dev/null || true' EXIT

clear
echo "=============================================================="
echo " Task Chain 인식 CFS 시연   커널 $(uname -r)   배경 부하 N=$LOAD"
echo " 체인: 센서 → 인지 → 판단 → 제어 (10 fps, KITTI 프레임)"
echo " 막대 = 프레임의 종단 간 지연 (1칸 = 0.5 ms).  wait = 단계별 깨어난 뒤 대기"
echo "=============================================================="
echo " 정책 0 (기존 CFS와 동일) 으로 시작"
echo

./chain_run --out "$OUT" --label demo --load "$LOAD" \
  --load-args "--cpu $LOAD --cpu-load 50 --cpu-load-slice 30" \
  --frames "$FRAMES" --period-ms 100 --work-us 2000,1000,500 --passes "$PASSES" \
  --lat-ns 4000000 --input kitti --kitti-dir "$KITTI_DIR" --live 2>&1 | tee "$OUT/live.log" &
RUN=$!

i=0; marks=""
for p in $PHASES; do
  if [ $i -gt 0 ]; then
    sleep "$SEG"
    echo "$p" > "$POL"
    frame=$(grep -c ' e2e ' "$OUT/live.log" || true)
    marks="$marks $frame:$p"
    cat /proc/sched_chain_stats > "$OUT/stats_$i.txt"
    echo; echo "##############  sysctl kernel.sched_chain_policy = $p   (프레임 $frame 부터)  ##############"; echo
  fi
  i=$((i+1))
done
wait $RUN || { echo "chain_run이 비정상 종료 (위 출력 확인)"; exit 1; }
grep -q '^exit_ok=1' "$OUT/meta.txt" || { echo "실행이 정상 종료되지 않음 (meta.txt exit_ok)"; exit 1; }
nrows=$(($(wc -l < "$OUT/frames.csv") - 1))
[ "$nrows" = "$FRAMES" ] || { echo "프레임 수 불일치: $nrows / $FRAMES"; exit 1; }
echo "정상 종료, 프레임 $nrows개"
echo "$marks" > "$OUT/marks.txt"
cat /proc/sched_chain_stats > "$OUT/stats_end.txt"
echo 0 > "$POL"

python3 demo_summary.py "$OUT" | tee "$OUT/summary.txt"
chown -R "${SUDO_USER:-root}": "$OUT" 2>/dev/null || true
