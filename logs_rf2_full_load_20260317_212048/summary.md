# RAID0 vs MultiDisk（LevelDB）性能对比汇总

说明：
- **micros/op 越小越好**；ops/s 越大越好
- p95/p99 为基于 histogram bucket 的**粗粒度上界估计**（仅用于对比趋势）

## compact | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf2 | 20272981.000 | 0.0 | - | - | - | - |
| raid0 | 9662327.000 | 0.1 | - | - | - | - |

## fillseq | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf2 | 35.502 | 28167.4 | 110.5 | - | - | - |
| raid0 | 18.861 | 53019.5 | 207.9 | - | - | - |

## readseqshard | na | threads=10

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf2 | 28.416 | 35191.4 | 1222.2 | 0.9 | 12 | 450 |
| raid0 | 44.772 | 22335.4 | 823.0 | 0.9 | 12 | 16 |

