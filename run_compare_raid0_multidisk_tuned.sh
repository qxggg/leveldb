#!/usr/bin/env bash
# RAID0 vs MultiDisk(LevelDB 改造版) 性能对比脚本
#
# 用法：
#   1) 先在 leveldb 源码根目录应用补丁（见 db_bench_multidisk_args_fix.patch）并重新编译 db_bench
#   2) 修改下面的目录配置（RAID0_DB / MD_META / MD_DATA_DIRS）
#   3) 运行：
#        bash run_compare_raid0_multidisk.sh
#
# 说明：
#   - 该脚本会在指定目录下创建/清理测试用子目录（不要把目录指到你真实数据目录！）
#   - 为了更接近“磁盘真实性能”，脚本提供了 drop_caches（需要 root 或 sudo）
#   - 输出：
#       logs_<时间戳>/ 目录下：
#         *.log 原始输出
#         summary.md / summary.csv 汇总

set -euo pipefail

############################################
# 你需要改的配置（按你服务器实际挂载点改）
############################################

# RAID0 目录（你已经有：/mnt/raid0）
RAID0_BASE=${RAID0_BASE:-/mnt/raid0}
RAID0_DB=${RAID0_DB:-"${RAID0_BASE}/leveldb_raid0_bench"}

# MultiDisk：META 目录（WAL/MANIFEST/CURRENT）
# 强烈建议放在独立于 data_dirs 的更快设备上；
# 若它和 d0 落在同一块盘，WAL/MANIFEST 会与 SST 争抢同一块盘的带宽。
MD_META=${MD_META:-"/mnt/fastmeta/leveldb_md_bench/meta"}

# MultiDisk：DATA 目录列表（存 SST）。逗号分隔。
# 重要：每个 data_dir 都应是“专门给本次测试用”的子目录。
MD_DATA_DIRS=${MD_DATA_DIRS:-"/mnt/sdb/leveldb_md_bench/d0,/mnt/sdc/leveldb_md_bench/d1,/mnt/sdd/leveldb_md_bench/d2,/mnt/sde/leveldb_md_bench/d3,/mnt/sdk/leveldb_md_bench/d4"}

# MultiDisk：要测的副本数（可以改成 "1 2 3"）
MD_RF_LIST=${MD_RF_LIST:-"1 2"}

############################################
# 负载参数（可按老师要求调大/调小）
############################################

# 数据规模：num * value_size 约等于用户数据量（不含索引/元数据开销）
NUM=${NUM:-5000000}            # 500万条
VALUE_SIZE=${VALUE_SIZE:-1024} # 1KB value -> 约 5GB 用户数据
READS=${READS:-5000000}        # 读次数；一般设成 NUM

# 线程数：读性能看并发扩展性
THREAD_LIST=${THREAD_LIST:-"1 4 16 32"}

# LevelDB 的默认压缩就是 Snappy。对于 db_bench 默认的 0.5 可压缩数据，
# 开启压缩通常会同时降低 compaction 与多副本复制流量，对多盘 RF>1 尤其有利。
# CACHE_SIZE=-1 表示让 LevelDB 走默认内部 block cache，而不是构造一个 0 容量缓存。
COMPRESSION=${COMPRESSION:-1}  # 0=NoCompression, 1=Snappy
CACHE_SIZE=${CACHE_SIZE:--1}   # -1 -> 使用 LevelDB 默认 block cache
BLOOM_BITS=${BLOOM_BITS:-10}
OPEN_FILES=${OPEN_FILES:-50000}

# 写相关参数（优先减少 flush/compaction 次数和 SST 副本创建次数）
WRITE_BUFFER_SIZE=${WRITE_BUFFER_SIZE:-268435456} # 256MB
MAX_FILE_SIZE=${MAX_FILE_SIZE:-268435456}         # 256MB
BLOCK_SIZE=${BLOCK_SIZE:-16384}                   # 16KB

# 结果输出目录
TS=$(date +%Y%m%d_%H%M%S)
OUT_DIR=${OUT_DIR:-"logs_${TS}"}

############################################
# 工具函数
############################################

log() {
  echo -e "[$(date '+%F %T')] $*"
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "缺少命令：$1" >&2
    exit 1
  }
}

drop_caches() {
  # 冷缓存测试：清 page cache
  # 需要 root；如果不是 root 尝试 sudo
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

reset_dir() {
  local d="$1"
  rm -rf "$d"
  mkdir -p "$d"
}

ensure_dir() {
  local d="$1"
  mkdir -p "$d"
}

# 运行一次 db_bench 并把输出落盘
run_db_bench() {
  local tag="$1"
  shift
  local logfile="$OUT_DIR/${tag}.log"
  log "运行：$tag"
  "$DB_BENCH" "$@" 2>&1 | tee "$logfile"
}

############################################
# 前置检查
############################################

need_cmd date
need_cmd tee
need_cmd python3
need_cmd hostname
need_cmd uname
need_cmd sed
need_cmd df
need_cmd mkdir
need_cmd rm

# 允许用户通过 DB_BENCH 指定已编译好的二进制
DB_BENCH=${DB_BENCH:-"./build/db_bench"}
if [[ ! -x "$DB_BENCH" ]]; then
  # 兼容 cmake-build-debug
  if [[ -x "./cmake-build-debug/db_bench" ]]; then
    DB_BENCH="./cmake-build-debug/db_bench"
  fi
fi

if [[ ! -x "$DB_BENCH" ]]; then
  echo "找不到 db_bench 可执行文件：$DB_BENCH" >&2
  echo "你可以：" >&2
  echo "  - export DB_BENCH=/path/to/db_bench" >&2
  echo "  - 或在源码根目录先编译：mkdir -p build && cd build && cmake .. -DCMAKE_BUILD_TYPE=Release && cmake --build . -j" >&2
  exit 1
fi

mkdir -p "$OUT_DIR"
log "输出目录：$OUT_DIR"

# 环境信息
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

log "建议：若 MultiDisk 仍偏慢，优先检查 MD_META 是否与某个 data_dir 落在同一块盘上。"

# 解析 data_dirs（用于创建目录）
IFS=',' read -r -a MD_DIR_ARR <<< "$MD_DATA_DIRS"

# 创建/清理测试目录
reset_dir "$RAID0_DB"
reset_dir "$MD_META"
for d in "${MD_DIR_ARR[@]}"; do
  reset_dir "$d"
done

############################################
# 基准参数（统一）
############################################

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

############################################
# 运行 RAID0
############################################

run_suite_raid0() {
  local suite="raid0"
  log "=============================="
  log "开始测试：RAID0（目录：$RAID0_DB）"
  log "=============================="

  # 1) 建库 + 写
  run_db_bench "${suite}_01_fillseq" \
    "--db=${RAID0_DB}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1" \
    "${COMMON_OPTS[@]}" "--histogram=0"

#   # 2) 强制全库 compact（让读测试更稳定）
#   run_db_bench "${suite}_02_compact" \
#     "--db=${RAID0_DB}" "--use_existing_db=1" "--benchmarks=compact" "--threads=1" \
#     "${COMMON_OPTS[@]}" "--histogram=0"

#   # 3) stats
#   run_db_bench "${suite}_03_stats" \
#     "--db=${RAID0_DB}" "--use_existing_db=1" "--benchmarks=stats" "--threads=1" \
#     "${COMMON_OPTS[@]}" "--histogram=0"

#   # 4) 冷缓存随机读（不同线程）
#   for th in ${THREAD_LIST}; do
#     drop_caches
#     run_db_bench "${suite}_04_readrandom_cold_t${th}" \
#       "--db=${RAID0_DB}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${th}" \
#       "${COMMON_OPTS[@]}" "--histogram=1"
#   done

#   # 5) 热缓存随机读（不同线程）
#   for th in ${THREAD_LIST}; do
#     run_db_bench "${suite}_05_readrandom_warm_t${th}" \
#       "--db=${RAID0_DB}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${th}" \
#       "${COMMON_OPTS[@]}" "--histogram=1"
#   done

  # 6) 冷缓存顺序读（单线程）
  drop_caches
  run_db_bench "${suite}_06_readseq_cold" \
    "--db=${RAID0_DB}" "--use_existing_db=1" "--benchmarks=readseq" "--threads=1" \
    "${COMMON_OPTS[@]}" "--histogram=1"
}

############################################
# 运行 MultiDisk
############################################

run_suite_multidisk() {
  local rf="$1"
  local suite="md_rf${rf}"

  log "=============================="
  log "开始测试：MultiDisk（RF=${rf}）"
  log "META：$MD_META"
  log "DATA_DIRS：$MD_DATA_DIRS"
  log "=============================="

  local MD_OPTS=(
    "--enable_multi_disk=1"
    "--replication_factor=${rf}"
    "--data_dirs=${MD_DATA_DIRS}"
  )

  # 1) 建库 + 写
  run_db_bench "${suite}_01_fillseq" \
    "--db=${MD_META}" "--use_existing_db=0" "--benchmarks=fillseq" "--threads=1" \
    "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=0"

  # # 2) 强制全库 compact
  # run_db_bench "${suite}_02_compact" \
  #   "--db=${MD_META}" "--use_existing_db=1" "--benchmarks=compact" "--threads=1" \
  #   "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=0"

  # # 3) stats
  # run_db_bench "${suite}_03_stats" \
  #   "--db=${MD_META}" "--use_existing_db=1" "--benchmarks=stats" "--threads=1" \
  #   "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=0"

  # # 4) 冷缓存随机读（不同线程）
  # for th in ${THREAD_LIST}; do
  #   drop_caches
  #   run_db_bench "${suite}_04_readrandom_cold_t${th}" \
  #     "--db=${MD_META}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${th}" \
  #     "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=1"
  # done

  # # 5) 热缓存随机读（不同线程）
  # for th in ${THREAD_LIST}; do
  #   run_db_bench "${suite}_05_readrandom_warm_t${th}" \
  #     "--db=${MD_META}" "--use_existing_db=1" "--benchmarks=readrandom" "--threads=${th}" \
  #     "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=1"
  # done

  # 6) 冷缓存顺序读（单线程）
  drop_caches
  run_db_bench "${suite}_06_readseq_cold" \
    "--db=${MD_META}" "--use_existing_db=1" "--benchmarks=readseq" "--threads=1" \
    "${COMMON_OPTS[@]}" "${MD_OPTS[@]}" "--histogram=1"
}

############################################
# 主流程
############################################

run_suite_raid0

for rf in ${MD_RF_LIST}; do
  run_suite_multidisk "$rf"
done

# 汇总
log "=============================="
log "解析结果并生成汇总（summary.md / summary.csv）"
log "=============================="
python3 "$(dirname "$0")/parse_db_bench_logs.py" "$OUT_DIR" | tee "$OUT_DIR/summary.md"

log "完成 ✅ 结果在：$OUT_DIR"
