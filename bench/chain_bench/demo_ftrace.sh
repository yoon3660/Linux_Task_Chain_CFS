#!/usr/bin/env bash
# demo_ftrace.sh — "정말 선점이 일어나나?"를 커널 트레이스로 보여준다
#
#   cd /srv/chain/bench2 && sudo -E ./demo_ftrace.sh      (약 1분)
#
# 정책 0과 1에서 각각 20초씩 체인을 돌리며 sched_wakeup / sched_switch 이벤트를 기록하고,
# 판단(ch_plan)·제어(ch_ctrl) 단계가 "깨어난 시각 → 실제로 CPU를 받은 시각" 간격을 비교한다.
# 결과: results_demo/ftrace_<시각>/{trace_p0.txt, trace_p1.txt, summary.txt}
set -euo pipefail
cd "$(dirname "$0")"
[ "$(id -u)" = 0 ] || { echo "sudo -E ./demo_ftrace.sh 로 실행" >&2; exit 1; }
POL=/proc/sys/kernel/sched_chain_policy
[ -e "$POL" ] || { echo "패치 커널이 아님" >&2; exit 1; }
T=/sys/kernel/tracing; [ -d "$T/events" ] || T=/sys/kernel/debug/tracing
[ -d "$T/events" ] || { echo "tracefs 없음: mount -t tracefs nodev /sys/kernel/tracing" >&2; exit 1; }

LOAD=${LOAD:-12}; SECS=${SECS:-20}
OUT=${OUT:-results_demo/ftrace_$(date +%m%d_%H%M)}; mkdir -p "$OUT"
KITTI_DIR=${KITTI_DIR:-/srv/chain/data/kitti/rgb_0009}
PF=results_main/passes_kitti_2000-1000-500.txt; PASSES=$( [ -s "$PF" ] && cat "$PF" || echo 11,6,3 )
for g in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do echo performance > "$g"; done
trap 'echo 0 > "$T/tracing_on"; echo 0 > "$POL"; pkill -INT -f "^stress-ng" 2>/dev/null || true' EXIT

for P in 0 1; do
  echo "$P" > "$POL"
  echo "== 정책 $P: ${SECS}초 기록 중 =="
  echo > "$T/trace"; echo 0 > "$T/tracing_on"
  echo 'comm ~ "ch_*" || next_comm ~ "ch_*" || prev_comm ~ "ch_*"' > "$T/events/sched/sched_switch/filter"
  echo 'comm ~ "ch_*"' > "$T/events/sched/sched_wakeup/filter"
  echo 1 > "$T/events/sched/sched_wakeup/enable"; echo 1 > "$T/events/sched/sched_switch/enable"
  echo 65536 > "$T/buffer_size_kb"
  echo 1 > "$T/tracing_on"
  ./chain_run --out "$OUT/run_p$P" --label ftrace_p$P --load "$LOAD" --load-args "--cpu $LOAD --cpu-load 50 --cpu-load-slice 30" \
     --frames $((SECS*10)) --period-ms 100 --work-us 2000,1000,500 --passes "$PASSES" --lat-ns 4000000 \
     --input kitti --kitti-dir "$KITTI_DIR" >/dev/null 2>&1
  echo 0 > "$T/tracing_on"
  cat "$T/trace" > "$OUT/trace_p$P.txt"
  echo 0 > "$T/events/sched/sched_wakeup/enable"; echo 0 > "$T/events/sched/sched_switch/enable"
  echo 0 > "$T/events/sched/sched_switch/filter"; echo 0 > "$T/events/sched/sched_wakeup/filter"
done
echo 0 > "$POL"
python3 demo_ftrace_summary.py "$OUT" | tee "$OUT/summary.txt"
chown -R "${SUDO_USER:-root}": "$OUT" 2>/dev/null || true
