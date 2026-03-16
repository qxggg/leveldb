# MultiDisk LevelDB perf tuning bundle

包含：
- `db_impl.cc`：把 RF>1 的 SST 创建改成“一次构建，多副本同时写入”，避免先写 primary 再整文件 copy 一遍。
- `version_set.cc`：把 `replica_disks` 直接带入迭代器打开路径，减少顺序读/compaction 的 SST 选盘开销。
- `table_cache.cc`：优先使用 MANIFEST 中的精确副本列表；关闭 SST 打开热路径日志。
- `run_compare_raid0_multidisk_tuned.sh`：更适合你当前实验的默认参数。

建议先替换源码中的 3 个 `.cc` 文件，再重新编译 `db_bench`。

## 为什么会更快

1. 原实现里 RF=2/3 的 SST 会经历：
   - 写 primary SST
   - 再把整个 primary SST 重新读一遍
   - 再写到 replica SST

   这个“写 + 读 + 再写”的额外全文件 copy，在 fillseq / compaction 下非常伤。

2. 新实现把 TableBuilder 产生的字节同时写到多个副本文件：
   - primary 写一次
   - replica 直接跟写
   - 不再二次读取 primary SST

3. 读路径和 compaction 输入路径现在会尽量直接命中 `replica_disks`，减少候选磁盘搜索和日志开销。

## 脚本参数建议

默认已经改成：
- `COMPRESSION=1`
- `CACHE_SIZE=-1`
- `WRITE_BUFFER_SIZE=256MB`
- `MAX_FILE_SIZE=256MB`
- `BLOCK_SIZE=16KB`

额外强烈建议：
- `MD_META` 放到独立于 `data_dirs` 的更快设备上；
- 不要让 `MD_META` 和 `d0` 落在同一块盘。
