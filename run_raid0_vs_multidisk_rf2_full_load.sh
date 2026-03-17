#!/usr/bin/env bash
# 五盘满载对比：RAID0 vs MultiDisk(RF=5)
#
# 目标：
#   1) 不再测 readseq cold, threads=1 这种单流场景。
#   2) 改测“真正能把 5 块盘吃起来”的并发顺序扫描（readseqshard）。
#   3) 默认只跑 1 个满载线程配置，避免 5/10/20 扫一大圈。
#
# 默认磁盘布局（按你机器改好）：
#   MultiDisk data dirs: sdb / sdc / sdd / sde / sdk
#   RAID0: /mnt/raid0 (md0 over sdf/sdg/sdh/sdi/sdj)
#
# 关键说明：
#   - MD_META 默认放到 $HOME，避免跟 sdb/sdc/sdd/sde/sdk 抢同一块盘。
#   - 默认只比较 RF=5。
#   - 默认只跑 fillseq + compact + readseqshard(full-load)。
#   - 如需额外跑高并发随机读，把 RUN_RANDOM=1。

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

############################################
# 路径配置（已按你这台机器改好默认值）
############################################
RAID0_BASE=${RAID0_BASE:-/mnt/raid0}
RAID0_DB=${RAID0_DB:-"${RAID0_BASE}/leveldb_raid0_full_load"}

# 把 meta 放到系统盘/家目录，避免和 data_dirs 抢盘。
MD_META=${MD_META:-"${HOME}/leveldb_md_rf2_meta"}

# 只用你这 5 块独立盘。
MD_DATA_DIRS=${MD_DATA_DIRS:-"/mnt/sdb/leveldb_md_rf2/d0,/mnt/sdc/leveldb_md_rf2/d1,/mnt/sdd/leveldb_md_rf2/d2,/mnt/sde/leveldb_md_rf2/d3,/mnt/sdk/leveldb_md_rf2/d4"}
MD_RF=${MD_RF:-2}

############################################
# 规模与并发
############################################
# 建议：让 NUM * VALUE_SIZE 至少大于内存的 1.5x~2x。
# 默认 20,000,000 * 4096 ~= 80GB 用户数据。
NUM=${NUM:-5000000}
VALUE_SIZE=${VALUE_SIZE:-4096}

# 满载分片顺序读：默认 10 线程。
# 这是本次最重要的测试项。总读取条数是 FULL_SCAN_READS，而不是乘以线程数。
FULL_SCAN_THREADS=${FULL_SCAN_THREADS:-10}
FULL_SCAN_READS=${FULL_SCAN_READS:-$NUM}

# 可选：高并发随机读。注意 reads 是“每线程”次数，默认关闭，避免跑太久。
RUN_RANDOM=${RUN_RANDOM:-0}
RANDOM_THREADS=${RANDOM_THREADS:-64}
RANDOM_READS_PER_THREAD=${RANDOM_READS_PER_THREAD:-10000}

############################################
# LevelDB 参数
############################################
COMPRESSION=${COMPRESSION:-1}      # 1=Snappy
CACHE_SIZE=${CACHE_SIZE:--1}       # -1 -> 不配 block cache，避免掩盖磁盘行为
BLOOM_BITS=${BLOOM_BITS:-10}
OPEN_FILES=${OPEN_FILES:-100000}
WRITE_BUFFER_SIZE=${WRITE_BUFFER_SIZE:-536870912}  # 512MB
MAX_FILE_SIZE=${MAX_FILE_SIZE:-536870912}          # 512MB
BLOCK_SIZE=${BLOCK_SIZE:-16384}                    # 16KB
RUN_COMPACT_BEFORE_READ=${RUN_COMPACT_BEFORE_READ:-1}

############################################
# iostat 监控（用于证明“吃满五盘”）
############################################
ENABLE_IOSTAT=${ENABLE_IOSTAT:-1}
MD_IO_DEVICES=${MD_IO_DEVICES:-"sdb sdc sdd sde sdk"}
RAID0_IO_DEVICES=${RAID0_IO_DEVICES:-"md0 sdf sdg sdh sdi sdj"}

############################################
# 输出目录
############################################
TS=$(date +%Y%m%d_%H%M%S)
OUT_DIR=${OUT_DIR:-"logs_rf2_full_load_${TS}"}

log() { echo -e "[$(date '+%F %T')] $*"; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "缺少命令：$1" >&2; exit 1; }; }

need_cmd date
need_cmd tee
need_cmd python3
need_cmd hostname
need_cmd uname
need_cmd sed
need_cmd df
need_cmd mkdir
need_cmd rm
need_cmd lsblk

DB_BENCH=${DB_BENCH:-"./build/db_bench"}
if [[ ! -x "$DB_BENCH" && -x "./cmake-build-debug/db_bench" ]]; then
  DB_BENCH="./cmake-build-debug/db_bench"
fi
if [[ ! -x "$DB_BENCH" ]]; then
  echo "找不到 db_bench：$DB_BENCH" >&2
  echo "请先重新编译，或 export DB_BENCH=/path/to/db_bench" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
log "输出目录：$OUT_DIR"

# 可选 drop_caches

drop_caches() {
  if [[ "${SKIP_DROP_CACHES:-0}" == "1" ]]; then
    log "已设置 SKIP_DROP_CACHES=1，跳过 drop_caches"
    return 0
  fi
  if [[ $EUID -eq 0 ]]; then
    sync
    echo 3 > /proc/sys/vm/drop_caches
    log "已 drop_caches（root）"
  else
    if command -v sudo >/dev/null 2>&1; then
      sudo sh -c 'sync; echo 3 > /proc/sys/vm/drop_caches'
      log "已 drop_caches（sudo）"
    else
      log "警告：无法 drop_caches（需要 root 或 sudo），冷缓存结果可能偏高。"
    fi
  fi
}

reset_dir() {
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"
}

run_db_bench() {
  local tag="$1"
  shift
  local logfile="$OUT_DIR/${tag}.log"
  log "运行：$tag"
  "$DB_BENCH" "$@" 2>&1 | tee "$logfile"
}

IOSTAT_PID=""
start_iostat() {
  local tag="$1"
  local devs="$2"
  if [[ "$ENABLE_IOSTAT" != "1" ]]; then
    return 0
  fi
  if ! command -v iostat >/dev/null 2>&1; then
    log "提示：未找到 iostat，跳过磁盘利用率采样。若要证明吃满五盘，请安装 sysstat。"
    return 0
  fi
  local outfile="$OUT_DIR/${tag}.iostat.log"
  log "启动 iostat 采样：$outfile | devices=[$devs]"
  # shellcheck disable=SC2086
  iostat -x 1 $devs > "$outfile" 2>&1 &
  IOSTAT_PID=$!
  # 给采样器一点启动时间
  sleep 1
}

stop_iostat() {
  if [[ -n "${IOSTAT_PID:-}" ]]; then
    kill "$IOSTAT_PID" >/dev/null 2>&1 || true
    wait "$IOSTAT_PID" 2>/dev/null || true
    IOSTAT_PID=""
  fi
}

trap stop_iostat EXIT

{
  echo "========== 环境信息 =========="
  echo "主机：$(hostname)"
  echo "时间：$(date)"
  echo "内核：$(uname -a)"
  echo "CPU：$(lscpu | grep -E 'Model name|Socket\(s\)|CPU\(s\)' | tr '\n' '; ' 2>/dev/null || true)"
  echo "内存：$(free -h 2>/dev/null | head -n 2 | tr '\n' '; ' || true)"
  echo "磁盘："
  lsblk -o NAME,SIZE,TYPE,MOUNTPOINT | sed 's/^/  /'
  echo "文件系统："
  df -h | sed 's/^/  /'
  echo "db_bench：$DB_BENCH"
  echo "RAID0_DB：$RAID0_DB"
  echo "MD_META：$MD_META"
  echo "MD_DATA_DIRS：$MD_DATA_DIRS"
  echo "MD_RF：$MD_RF"
  echo "NUM：$NUM"
  echo "VALUE_SIZE：$VALUE_SIZE"
  echo "FULL_SCAN_THREADS：$FULL_SCAN_THREADS"
  echo "FULL_SCAN_READS：$FULL_SCAN_READS"
  echo "RUN_RANDOM：$RUN_RANDOM"
  echo "RANDOM_THREADS：$RANDOM_THREADS"
  echo "RANDOM_READS_PER_THREAD：$RANDOM_READS_PER_THREAD"
} | tee "$OUT_DIR/环境信息.txt"

IFS=',' read -r -a MD_DIR_ARR <<< "$MD_DATA_DIRS"
if [[ ${#MD_DIR_ARR[@]} -ne 5 ]]; then
  echo "当前脚本默认是五盘实验，MD_DATA_DIRS 必须正好是 5 个目录。现在是 ${#MD_DIR_ARR[@]} 个。" >&2
  exit 1
fi
if [[ "$MD_RF" != "2" ]]; then
  echo "当前脚本默认目标是 RF=2；你也可以改 MD_RF，但这次建议就固定 2。" >&2
  exit 1
fi

reset_dir "$RAID0_DB"
reset_dir "$MD_META"
for d in "${MD_DIR_ARR[@]}"; do
  reset_dir "$d"
done

COMMON_OPTS=(
  "--num=${NUM}"
  "--value_size=${VALUE_SIZE}"
  "--compression=${COMPRESSION}"
  "--cache_size=${CACHE_SIZE}"
  "--bloom_bits=${BLOOM_BITS}"
  "--open_files=${OPEN_FILES}"
  "--write_buffer_size=${WRITE_BUFFER_SIZE}"
  "--max_file_size=${MAX_FILE_SIZE}"
  "--block_size=${BLOCK_SIZE}"
)

maybe_compact() {
  local suite="$1"
  local dbpath="$2"
  shift 2
  if [[ "$RUN_COMPACT_BEFORE_READ" == "1" ]]; then
    run_db_bench "${suite}_02_compact" \
      "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=compact" "--threads=1" \
      "$@" "${COMMON_OPTS[@]}" "--histogram=0"
  fi
}

run_full_scan() {
  local suite="$1"
  local dbpath="$2"
  local io_devs="$3"
  shift 3
  local extra=("$@")

  drop_caches
  start_iostat "${suite}_03_readseqshard_full_t${FULL_SCAN_THREADS}" "$io_devs"
  run_db_bench "${suite}_03_readseqshard_full_t${FULL_SCAN_THREADS}" \
    "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=readseqshard" "--threads=${FULL_SCAN_THREADS}" \
    "--reads=${FULL_SCAN_READS}" \
    "${extra[@]}" "${COMMON_OPTS[@]}" "--histogram=1"
  stop_iostat
}

run_optional_random() {
  local suite="$1"
  local dbpath="$2"
  local io_devs="$3"
  shift 3
  local extra=("$@")

  if [[ "$RUN_RANDOM" != "1" ]]; then
    return 0
  fi

  drop_caches
  start_iostat "${suite}_04_readrandom_full_t${RANDOM_THREADS}" "$io_devs"
  run_db_bench "${suite}_04_readrandom_full_t${RANDOM_THREADS}" \
    "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${RANDOM_THREADS}" \
    "--reads=${RANDOM_READS_PER_THREAD}" \
    "${extra[@]}" "${COMMON_OPTS[@]}" "--histogram=1"
  stop_iostat
}

run_suite_raid0() {
  local suite="raid0"
  log "=============================="
  log "开始测试：RAID0（$RAID0_DB）"
  log "=============================="

  run_db_bench "${suite}_01_fillseq" \
    "--db=${RAID0_DB}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1" \
    "${COMMON_OPTS[@]}" "--histogram=0"

  maybe_compact "$suite" "$RAID0_DB"
  run_full_scan "$suite" "$RAID0_DB" "$RAID0_IO_DEVICES"
  run_optional_random "$suite" "$RAID0_DB" "$RAID0_IO_DEVICES"
}

run_suite_md() {
  local suite="md_rf${MD_RF}"
  local md_extra=("--enable_multi_disk=1" "--data_dirs=${MD_DATA_DIRS}" "--replication_factor=${MD_RF}")

  log "=============================="
  log "开始测试：MultiDisk RF=${MD_RF}"
  log "META：$MD_META"
  log "DATA_DIRS：$MD_DATA_DIRS"
  log "=============================="

  reset_dir "$MD_META"
  for d in "${MD_DIR_ARR[@]}"; do
    reset_dir "$d"
  done

  run_db_bench "${suite}_01_fillseq" \
    "--db=${MD_META}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1" \
    "${md_extra[@]}" "${COMMON_OPTS[@]}" "--histogram=0"

  maybe_compact "$suite" "$MD_META" "${md_extra[@]}"
  run_full_scan "$suite" "$MD_META" "$MD_IO_DEVICES" "${md_extra[@]}"
  run_optional_random "$suite" "$MD_META" "$MD_IO_DEVICES" "${md_extra[@]}"
}

run_suite_raid0
run_suite_md

python3 "$SCRIPT_DIR/parse_db_bench_logs.py" "$OUT_DIR" > "$OUT_DIR/summary.md"
log "已生成：$OUT_DIR/summary.md"
log "如果启用了 iostat，请重点看 *.iostat.log 里 sdb/sdc/sdd/sde/sdk 或 md0 的 %util、r/s、rkB/s。"
