#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""解析 db_bench 输出，生成中文汇总。

用法：
  python3 parse_db_bench_logs.py <log_dir>

会在 <log_dir>/summary.csv 落一份 CSV。
标准输出打印一份 Markdown（可直接保存为 summary.md）。
"""

import csv
import os
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple


RESULT_LINE = re.compile(r"^\s*([A-Za-z0-9]+)\s*: \s*([0-9]+(?:\.[0-9]+)?)\s+micros/op;\s*(.*)$")
MBPS_RE = re.compile(r"([0-9]+(?:\.[0-9]+)?)\s*MB/s")
MIN_MED_MAX_RE = re.compile(
    r"^Min:\s*([0-9]+(?:\.[0-9]+)?)\s+Median:\s*([0-9]+(?:\.[0-9]+)?)\s+Max:\s*([0-9]+(?:\.[0-9]+)?)\s*$"
)
BUCKET_RE = re.compile(
    r"^\[\s*([0-9]+)\s*,\s*([0-9]+)\s*\)\s+([0-9]+)\s+([0-9]+(?:\.[0-9]+)?)%\s+([0-9]+(?:\.[0-9]+)?)%\s+.*$"
)


@dataclass
class Record:
    config: str
    tag: str
    benchmark: str
    mode: str
    threads: int
    micros_per_op: float
    ops_per_sec: float
    mb_per_sec: Optional[float]
    median_us: Optional[float]
    p95_ub_us: Optional[float]
    p99_ub_us: Optional[float]


def parse_tag(tag: str) -> Tuple[str, str, int]:
    """从文件名 tag 推断 (config, mode, threads)。"""
    config = "unknown"
    mode = "na"
    threads = 1

    if tag.startswith("raid0"):
        config = "raid0"
    m = re.match(r"md_rf(\d+)", tag)
    if m:
        config = f"md_rf{m.group(1)}"

    if "_cold" in tag:
        mode = "冷缓存"
    elif "_warm" in tag:
        mode = "热缓存"

    mt = re.search(r"_t(\d+)", tag)
    if mt:
        threads = int(mt.group(1))

    return config, mode, threads


def estimate_quantile_upper_bound_us(bucket_lines: List[Tuple[int, int, float]], q: float) -> Optional[float]:
    """根据 histogram bucket 的累计百分比，估计分位数的上界（粗粒度）。

    bucket_lines: list of (left, right, cum_percent)
    q: 0.95 / 0.99
    """
    target = q * 100.0
    for left, right, cum in bucket_lines:
        if cum >= target:
            return float(right)
    return None


def parse_one_log(path: Path) -> Optional[Record]:
    tag = path.stem
    config, mode, threads = parse_tag(tag)

    benchmark = None
    micros = None
    extra = ""

    median = None
    p95 = None
    p99 = None
    mbps = None

    bucket_lines: List[Tuple[int, int, float]] = []

    lines = path.read_text(errors="replace").splitlines()
    for i, line in enumerate(lines):
        m = RESULT_LINE.match(line)
        if m and benchmark is None:
            benchmark = m.group(1)
            micros = float(m.group(2))
            extra = m.group(3).strip()
            m2 = MBPS_RE.search(extra)
            if m2:
                mbps = float(m2.group(1))
            continue

        mmm = MIN_MED_MAX_RE.match(line)
        if mmm:
            median = float(mmm.group(2))
            continue

        bm = BUCKET_RE.match(line)
        if bm:
            left = int(bm.group(1))
            right = int(bm.group(2))
            cum = float(bm.group(5))
            bucket_lines.append((left, right, cum))

    if benchmark is None or micros is None:
        return None

    if bucket_lines:
        p95 = estimate_quantile_upper_bound_us(bucket_lines, 0.95)
        p99 = estimate_quantile_upper_bound_us(bucket_lines, 0.99)

    ops_per_sec = 1e6 / micros if micros > 0 else 0.0

    return Record(
        config=config,
        tag=tag,
        benchmark=benchmark,
        mode=mode,
        threads=threads,
        micros_per_op=micros,
        ops_per_sec=ops_per_sec,
        mb_per_sec=mbps,
        median_us=median,
        p95_ub_us=p95,
        p99_ub_us=p99,
    )


def load_records(log_dir: Path) -> List[Record]:
    recs: List[Record] = []
    for p in sorted(log_dir.glob("*.log")):
        r = parse_one_log(p)
        if r:
            recs.append(r)
    return recs


def write_csv(log_dir: Path, recs: List[Record]) -> Path:
    out = log_dir / "summary.csv"
    with out.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow([
            "config",
            "tag",
            "benchmark",
            "mode",
            "threads",
            "micros_per_op",
            "ops_per_sec",
            "mb_per_sec",
            "median_us",
            "p95_ub_us",
            "p99_ub_us",
        ])
        for r in recs:
            w.writerow([
                r.config,
                r.tag,
                r.benchmark,
                r.mode,
                r.threads,
                f"{r.micros_per_op:.3f}",
                f"{r.ops_per_sec:.1f}",
                "" if r.mb_per_sec is None else f"{r.mb_per_sec:.1f}",
                "" if r.median_us is None else f"{r.median_us:.1f}",
                "" if r.p95_ub_us is None else f"{r.p95_ub_us:.0f}",
                "" if r.p99_ub_us is None else f"{r.p99_ub_us:.0f}",
            ])
    return out


def md_table(recs: List[Record]) -> str:
    # 分组：benchmark + mode + threads
    groups: Dict[Tuple[str, str, int], List[Record]] = {}
    for r in recs:
        key = (r.benchmark, r.mode, r.threads)
        groups.setdefault(key, []).append(r)

    def fmt(x: Optional[float], nd: int = 1) -> str:
        if x is None:
            return "-"
        return f"{x:.{nd}f}"

    lines: List[str] = []
    lines.append("# RAID0 vs MultiDisk（LevelDB）性能对比汇总")
    lines.append("")
    lines.append("说明：")
    lines.append("- **micros/op 越小越好**；ops/s 越大越好")
    lines.append("- p95/p99 为基于 histogram bucket 的**粗粒度上界估计**（仅用于对比趋势）")
    lines.append("")

    # 输出按 benchmark 排序
    for (bench, mode, th) in sorted(groups.keys()):
        rs = sorted(groups[(bench, mode, th)], key=lambda r: r.config)
        lines.append(f"## {bench} | {mode} | threads={th}")
        lines.append("")
        lines.append("| 方案 | micros/op | ops/s | MB/s | Median(us) | p95上界(us) | p99上界(us) |")
        lines.append("|---|---:|---:|---:|---:|---:|---:|")
        for r in rs:
            lines.append(
                "| {cfg} | {mic:.3f} | {ops:.1f} | {mb} | {med} | {p95} | {p99} |".format(
                    cfg=r.config,
                    mic=r.micros_per_op,
                    ops=r.ops_per_sec,
                    mb="-" if r.mb_per_sec is None else f"{r.mb_per_sec:.1f}",
                    med="-" if r.median_us is None else f"{r.median_us:.1f}",
                    p95="-" if r.p95_ub_us is None else f"{r.p95_ub_us:.0f}",
                    p99="-" if r.p99_ub_us is None else f"{r.p99_ub_us:.0f}",
                )
            )
        lines.append("")

    return "\n".join(lines)


def main() -> int:
    if len(sys.argv) != 2:
        print("用法：python3 parse_db_bench_logs.py <log_dir>", file=sys.stderr)
        return 2

    log_dir = Path(sys.argv[1])
    if not log_dir.exists() or not log_dir.is_dir():
        print(f"目录不存在：{log_dir}", file=sys.stderr)
        return 2

    recs = load_records(log_dir)
    if not recs:
        print("未在目录中找到可解析的 *.log 结果", file=sys.stderr)
        return 1

    out_csv = write_csv(log_dir, recs)
    # 打印 Markdown 到 stdout
    print(md_table(recs))
    # 在 stderr 提示 csv 路径
    print(f"\n[已生成] {out_csv}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
