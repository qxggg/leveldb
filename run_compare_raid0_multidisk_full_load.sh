#!/usr/bin/env bash
# RAID0 vs MultiDisk(LevelDB 改造版) 满载读性能对比脚本
#
# 目标：避免只盯着 cold readseq, threads=1 这种“单流顺序读”场景。
# 在 SSTable 级多盘放置设计里，这类场景天然更像“单盘读”，不公平。
# 该脚本增加 readseqshard（按 key range 分片的并发顺序扫描），
# 更适合测多盘系统的满载读吞吐。

set -euo pipefail

RAID0_BASE=${RAID0_BASE:-/mnt/raid0}
RAID0_DB=${RAID0_DB:-"${RAID0_BASE}/leveldb_raid0_bench"}

MD_META=${MD_META:-"/mnt/fastmeta/leveldb_md_bench/meta"}
MD_DATA_DIRS=${MD_DATA_DIRS:-"/mnt/sdb/leveldb_md_bench/d0,/mnt/sdc/leveldb_md_bench/d1,/mnt/sdd/leveldb_md_bench/d2,/mnt/sde/leveldb_md_bench/d3,/mnt/sdk/leveldb_md_bench/d4"}
MD_RF_LIST=${MD_RF_LIST:-"1 2"}

NUM=${NUM:-5000000}
VALUE_SIZE=${VALUE_SIZE:-1024}
READS=${READS:-5000000}

# 五盘环境下，优先测 5 / 10 / 20 线程满载。
THREAD_LIST=${THREAD_LIST:-"5 10 20"}

COMPRESSION=${COMPRESSION:-1}
CACHE_SIZE=${CACHE_SIZE:--1}
BLOOM_BITS=${BLOOM_BITS:-10}
OPEN_FILES=${OPEN_FILES:-50000}
WRITE_BUFFER_SIZE=${WRITE_BUFFER_SIZE:-536870912}
MAX_FILE_SIZE=${MAX_FILE_SIZE:-536870912}
BLOCK_SIZE=${BLOCK_SIZE:-16384}
RUN_COMPACT_BEFORE_READ=${RUN_COMPACT_BEFORE_READ:-1}

TS=$(date +%Y%m%d_%H%M%S)
OUT_DIR=${OUT_DIR:-"logs_full_load_${TS}"}

log() { echo -e "[$(date '+%F %T')] $*"; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "缺少命令：$1" >&2; exit 1; }; }

drop_caches() {
  if [[ "${SKIP_DROP_CACHES:-0}" == "1" ]]; then
    log "提示：已设置 SKIP_DROP_CACHES=1，跳过 drop_caches"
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
      log "警告：无法 drop_caches（需要 root 或 sudo）。冷缓存结果可能不准。"
    fi
  fi
}

reset_dir() { rm -rf "$1"; mkdir -p "$1"; }
run_db_bench() {
  local tag="$1"; shift
  local logfile="$OUT_DIR/${tag}.log"
  log "运行：$tag"
  "$DB_BENCH" "$@" 2>&1 | tee "$logfile"
}

need_cmd date; need_cmd tee; need_cmd python3; need_cmd hostname; need_cmd uname; need_cmd sed; need_cmd df; need_cmd mkdir; need_cmd rm
DB_BENCH=${DB_BENCH:-"./build/db_bench"}
if [[ ! -x "$DB_BENCH" && -x "./cmake-build-debug/db_bench" ]]; then DB_BENCH="./cmake-build-debug/db_bench"; fi
if [[ ! -x "$DB_BENCH" ]]; then
  echo "找不到 db_bench 可执行文件：$DB_BENCH" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
log "输出目录：$OUT_DIR"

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
} | tee "$OUT_DIR/环境信息.txt"

IFS=',' read -r -a MD_DIR_ARR <<< "$MD_DATA_DIRS"
reset_dir "$RAID0_DB"
reset_dir "$MD_META"
for d in "${MD_DIR_ARR[@]}"; do reset_dir "$d"; done

COMMON_OPTS=(
  "--num=${NUM}"
  "--reads=${READS}"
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
  local suite="$1"; local dbpath="$2"; shift 2
  if [[ "$RUN_COMPACT_BEFORE_READ" == "1" ]]; then
    run_db_bench "${suite}_02_compact"       "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=compact" "--threads=1"       "$@" "${COMMON_OPTS[@]}" "--histogram=0"
  fi
}

run_read_suites() {
  local suite="$1"; local dbpath="$2"; shift 2
  local extra=("$@")

  drop_caches
  run_db_bench "${suite}_06_readseq_cold_t1"     "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=readseq" "--threads=1"     "${extra[@]}" "${COMMON_OPTS[@]}" "--histogram=1"

  for th in ${THREAD_LIST}; do
    drop_caches
    run_db_bench "${suite}_07_readseqshard_cold_t${th}"       "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=readseqshard" "--threads=${th}"       "${extra[@]}" "${COMMON_OPTS[@]}" "--histogram=1"
  done

  for th in ${THREAD_LIST}; do
    drop_caches
    run_db_bench "${suite}_08_readrandom_cold_t${th}"       "--db=${dbpath}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${th}"       "${extra[@]}" "${COMMON_OPTS[@]}" "--histogram=1"
  done
}

run_suite_raid0() {
  local suite="raid0"
  log "=============================="
  log "开始测试：RAID0（目录：$RAID0_DB）"
  log "=============================="
  run_db_bench "${suite}_01_fillseq"     "--db=${RAID0_DB}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1"     "${COMMON_OPTS[@]}" "--histogram=0"
  maybe_compact "$suite" "$RAID0_DB"
  run_read_suites "$suite" "$RAID0_DB"
}

run_suite_md() {
  local rf="$1"
  local suite="md_rf${rf}"
  log "=============================="
  log "开始测试：MultiDisk RF=${rf}（meta：$MD_META | data_dirs：$MD_DATA_DIRS）"
  log "=============================="
  reset_dir "$MD_META"
  for d in "${MD_DIR_ARR[@]}"; do reset_dir "$d"; done

  local md_extra=("--enable_multi_disk=1" "--data_dirs=${MD_DATA_DIRS}" "--replication_factor=${rf}")
  run_db_bench "${suite}_01_fillseq"     "--db=${MD_META}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1"     "${md_extra[@]}" "${COMMON_OPTS[@]}" "--histogram=0"
  maybe_compact "$suite" "$MD_META" "${md_extra[@]}"
  run_read_suites "$suite" "$MD_META" "${md_extra[@]}"
}

run_suite_raid0
for rf in ${MD_RF_LIST}; do run_suite_md "$rf"; done

python3 ./parse_db_bench_logs.py "$OUT_DIR" > "$OUT_DIR/summary.md"
log "已生成：$OUT_DIR/summary.md"
