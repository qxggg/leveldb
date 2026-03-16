# 满载读优化说明

这份包不是去“硬改”单线程 `readseq` 让它打赢 5 盘 RAID0。
在当前实现里，SST 仍然是**整文件放置 / 整文件复制**，不是块级条带化。
因此：

- `readseq | cold | threads=1` 仍然会天然接近**单盘顺序读**。
- 要让多盘系统“吃满盘”，应改测**并发分片扫描**或**多线程随机读**。

本包做了三件事：

1. `db_bench.cc`
   - 新增 `readseqshard`：按 key range 给每个线程分片，各线程并发顺序扫描自己的区间。
   - `readseq/readreverse` 默认 `fill_cache=false`，减少全表扫描时无意义的 block cache 污染。
   - 合并了更稳妥的 MultiDisk 命令行参数解析。

2. `table_cache.cc/.h`
   - 让长寿命 iterator 也参与 `read_inflight_` 统计，不再只有 point get 才计数。
   - 在等负载副本之间加入轮转 tie-break，避免并发扫描总是偏向低编号磁盘。

3. `run_compare_raid0_multidisk_full_load.sh`
   - 新增 `readseqshard` 冷缓存测试，默认线程数 `5 10 20`。
   - 默认在读测试前先做一次 `compact`，让满载读结果更稳定。

## 预期

- `readseq cold t1`：仍不该拿来硬比 5 盘 RAID0。
- `readseqshard cold t5/t10`：这是这次最值得看的结果。
- `readrandom cold t5/t10/t20`：RF=2 可能比之前更有优势，尤其看尾延迟和抖动。

## 建议命令

```bash
bash run_compare_raid0_multidisk_full_load.sh
```

如果要只看 5 线程和 10 线程：

```bash
THREAD_LIST="5 10" bash run_compare_raid0_multidisk_full_load.sh
```
