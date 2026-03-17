# RAID0 vs MultiDisk（LevelDB）性能对比汇总

说明：
- **micros/op 越小越好**；ops/s 越大越好
- p95/p99 为基于 histogram bucket 的**粗粒度上界估计**（仅用于对比趋势）

## compact | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 40906264.000 | 0.0 | - | - | - | - |
| raid0 | 9304814.000 | 0.1 | - | - | - | - |

## fillseq | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 75.679 | 13213.7 | 51.8 | - | - | - |
| raid0 | 15.376 | 65036.4 | 255.0 | - | - | - |

## readseqshard | na | threads=10

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 26.188 | 38185.4 | 1316.9 | 1.0 | 14 | 450 |
| raid0 | 38.533 | 25951.8 | 979.8 | 0.9 | 12 | 16 |

