#!/usr/bin/env bash
# regress.sh — 체인이 아닌 일반 프로그램이 느려지지 않는지 확인 (성능 저하 확인)
#
#   sudo -E ./regress.sh
#
# 패치 커널: POLICIES의 각 정책(기본 0, 3)으로 sysctl을 바꿔 가며 같은 벤치를 반복한다.
# 기존 커널(vanilla): 정책 없이 한 번 돌려 같은 CSV에 덧붙인다 → 훅 자체의 비용까지 비교 가능.
# 체인으로 등록된 태스크가 하나도 없으므로, 여기서 보이는 차이는 "검사 코드가 추가된 비용"이다.
#
# 환경 변수 (기본값):
#   REG_REPS=10  POLICIES="0 3"  REG_OUT=results_regress  KSRC=/srv/chain/linux
#   PERF=    비우면 시스템 perf → $KSRC/tools/perf/perf 순으로 찾고, 없으면 사용자 권한으로 빌드 시도
#
# 벤치 (모두 "끝날 때까지 걸린 시간(s)", 작을수록 좋음):
#   hb_proc_sock   hackbench -g 10 -l 2000         (프로세스 400개, 소켓)
#   hb_proc_pipe   hackbench -p -g 10 -l 2000      (프로세스, 파이프)
#   hb_thr_pipe    hackbench -T -p -g 10 -l 2000   (스레드, 파이프)
#   perf_msg       perf bench sched messaging -g 10 -l 2000
#   perf_pipe      perf bench sched pipe -l 500000 (두 태스크 핑퐁 = 깨우기 경로를 가장 많이 탐)
set -euo pipefail
cd "$(dirname "$0")"

[ "$(id -u)" = 0 ] || { echo "sudo -E ./regress.sh 로 실행 (sysctl 변경에 root 필요)" >&2; exit 1; }
RUSER=${SUDO_USER:-$(id -un)}
REPS=${REG_REPS:-10}   # run_extra가 내보내는 REPS(=5)와 분리
POLICIES=${POLICIES:-"0 3"}
OUT=${REG_OUT:-results_regress}   # OUT은 run_extra가 체인 결과 폴더로 쓰므로 따로 받는다
KSRC=${KSRC:-/srv/chain/linux}
PERF=${PERF:-}
POL=/proc/sys/kernel/sched_chain_policy

command -v hackbench >/dev/null || { echo "hackbench 없음: sudo apt install -y rt-tests" >&2; exit 1; }

# ---- perf 찾기 (없으면 커널 소스에서 사용자 권한으로 빌드) ----
perf_ok() { "$1" bench sched pipe -l 1000 >/dev/null 2>&1; }
if [ -z "$PERF" ]; then
  if command -v perf >/dev/null && perf_ok perf; then PERF=perf
  elif [ -x "$KSRC/tools/perf/perf" ] && perf_ok "$KSRC/tools/perf/perf"; then PERF="$KSRC/tools/perf/perf"
  elif [ -d "$KSRC/tools/perf" ]; then
    echo "perf 빌드 중 (몇 분, 로그: $OUT/perf_build.log)"
    mkdir -p "$OUT"; chown "$RUSER": "$OUT"
    if sudo -u "$RUSER" make -C "$KSRC/tools/perf" -j"$(nproc)" NO_LIBTRACEEVENT=1 NO_JEVENTS=1 \
         > "$OUT/perf_build.log" 2>&1 && perf_ok "$KSRC/tools/perf/perf"; then
      PERF="$KSRC/tools/perf/perf"
    fi
  fi
fi
[ -n "$PERF" ] && echo "perf = $PERF" || echo "[점검] perf를 못 찾음/빌드 실패 → perf 벤치 2개는 건너뜀 ($OUT/perf_build.log 확인)"

BENCH=(hb_proc_sock hb_proc_pipe hb_thr_pipe)
[ -n "$PERF" ] && BENCH+=(perf_msg perf_pipe)

run_bench() {   # 걸린 시간(초)만 출력
  case $1 in
    hb_proc_sock) hackbench -g 10 -l 2000        | awk '/^Time:/{print $2}' ;;
    hb_proc_pipe) hackbench -p -g 10 -l 2000     | awk '/^Time:/{print $2}' ;;
    hb_thr_pipe)  hackbench -T -p -g 10 -l 2000  | awk '/^Time:/{print $2}' ;;
    perf_msg)     "$PERF" bench sched messaging -g 10 -l 2000 2>&1 | awk '/Total time:/{print $3}' ;;
    perf_pipe)    "$PERF" bench sched pipe -l 500000          2>&1 | awk '/Total time:/{print $3}' ;;
  esac
}

if [ -e "$POL" ]; then OLD_POL=$(cat "$POL"); trap 'echo "$OLD_POL" > "$POL"' EXIT
else POLICIES="vanilla"; fi

mkdir -p "$OUT"
CSV="$OUT/regress.csv"
[ -s "$CSV" ] || echo "kernel,policy,bench,rep,seconds" > "$CSV"
KER=$(uname -r)
echo "kernel=$KER policies=$POLICIES reps=$REPS bench=${BENCH[*]}"

# 반복마다 정책·벤치 순서를 섞어서 시간에 따른 변화가 한쪽에 몰리지 않게 한다
for rep in $(seq 1 "$REPS"); do
  for pol in $(printf '%s\n' $POLICIES | shuf); do
    [ "$pol" != vanilla ] && echo "$pol" > "$POL"
    for b in $(printf '%s\n' "${BENCH[@]}" | shuf); do
      t=$(run_bench "$b" || true)
      [ -n "$t" ] || { echo "!! $b 실패 (rep $rep, policy $pol)"; continue; }
      echo "$KER,$pol,$b,$rep,$t" >> "$CSV"
      printf 'rep %2d  policy %-7s %-13s %8s s\n' "$rep" "$pol" "$b" "$t"
      sleep 1
    done
  done
done

chown -R "$RUSER": "$OUT"
python3 regress_summary.py "$CSV" | tee "$OUT/regress_summary.txt"
