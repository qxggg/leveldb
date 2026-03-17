# RAID0 vs MultiDisk（LevelDB）性能对比汇总

说明：
- **micros/op 越小越好**；ops/s 越大越好
- p95/p99 为基于 histogram bucket 的**粗粒度上界估计**（仅用于对比趋势）

## compact | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 39902719.000 | 0.0 | - | - | - | - |
| raid0 | 10493342.000 | 0.1 | - | - | - | - |

## fillseq | na | threads=1

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 77.066 | 12975.9 | 50.9 | - | - | - |
| raid0 | 14.364 | 69618.5 | 273.0 | - | - | - |

## readseqshard | na | threads=10

| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |
|---|---:|---:|---:|---:|---:|---:|
| md_rf5 | 26.916 | 37152.6 | 1335.5 | 1.0 | 12 | 500 |
| raid0 | 33.718 | 29657.7 | 1138.8 | 1.0 | 12 | 16 |

