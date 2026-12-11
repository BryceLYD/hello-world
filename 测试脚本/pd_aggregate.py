#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""汇总 pd_test.sh batch 的结果：每组运行多次，取平均后对比。

用法：
    python3 pd_aggregate.py <manifest.tsv> <输出目录>

manifest.tsv 由 pd_test.sh 生成，每行是一次运行：
    分支 <制表符> ok 或 failed <制表符> 结果文件夹

每个结果文件夹里读取四个文件：
    extra/summary.csv       压测工具的逐请求结果
    pd_trace_summary.txt    打点汇总表
    extra/run_info.txt      本轮的配置和代码版本
    extra/health.tsv        异常日志的出现次数

在输出目录里生成 汇总.md（报告）和 汇总.csv（明细）。只依赖 Python 标准库。
"""

import csv
import os
import re
import statistics
import sys

# 打点汇总表的一行：侧、角色、记录类型、指标、数量、平均值、中位数、p90、最大值
TRACE_ROW = re.compile(
    r"^(D|P|proxy)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\d+)\s+"
    r"([\d.]+)\s+([\d.]+)\s+([\d.]+)\s+([\d.]+)\s*$"
)
SIDE = {"D": "D 侧", "P": "P 侧", "proxy": "代理"}
ROLE = {"sched": "调度进程", "worker": "工人进程"}


def percentile(values, fraction):
    """就近排名法：排序后取第 round(fraction * n) 个，和 pd_trace_summary.py 一致。"""
    ordered = sorted(values)
    rank = max(1, round(fraction * len(ordered)))
    return ordered[min(rank, len(ordered)) - 1]


def read_ttft(path):
    """压测工具的逐请求 TTFT（秒）。文件不存在或没有有效数据时返回 None。"""
    rows = []
    generated = []
    if not os.path.isfile(path):
        return None
    with open(path, encoding="utf-8", errors="replace", newline="") as handle:
        for row in csv.DictReader(handle):
            try:
                ttft = float(row["ttft"])
                round_no = int(row["question_id"])
                generated.append(int(row["generation_tokens"]))
            except (KeyError, TypeError, ValueError):
                continue  # 没有拿到 TTFT 的请求（出错了），不计入
            rows.append((round_no, ttft))
    if not rows:
        return None
    every = [ttft for _, ttft in rows]
    first = [ttft for no, ttft in rows if no == 1]
    later = [ttft for no, ttft in rows if no >= 2]
    return {
        "requests": len(rows),
        "generated": statistics.fmean(generated) if generated else None,
        "mean": statistics.fmean(every),
        "p50": percentile(every, 0.5),
        "first_mean": statistics.fmean(first) if first else None,
        "later_mean": statistics.fmean(later) if later else None,
        "later_p50": percentile(later, 0.5) if later else None,
    }


def read_trace(path):
    """打点汇总表：{(侧, 角色, 记录类型, 指标): (数量, 平均, 中位, p90, 最大)}。"""
    rows = {}
    if not os.path.isfile(path):
        return rows
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            match = TRACE_ROW.match(line.rstrip("\n"))
            if not match:
                continue
            side, role, kind, metric, count, mean, p50, p90, top = match.groups()
            rows[(side, role, kind, metric)] = (
                int(count),
                float(mean),
                float(p50),
                float(p90),
                float(top),
            )
    return rows


def read_pairs(path, separator):
    """读“名称 分隔符 值”的文件，返回 {名称: 值}。"""
    data = {}
    if not os.path.isfile(path):
        return data
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            line = line.rstrip("\n")
            if separator not in line:
                continue
            name, _, value = line.partition(separator)
            data[name.strip()] = value.strip()
    return data


def load_run(branch, folder):
    """读取一次运行的结果。"""
    folder = folder.strip()
    if not folder or not os.path.isdir(folder):
        return {"branch": branch, "ok": False, "why": "结果文件夹不存在"}
    ttft = read_ttft(os.path.join(folder, "extra", "summary.csv"))
    trace = read_trace(os.path.join(folder, "pd_trace_summary.txt"))
    if ttft is None or not trace:
        return {"branch": branch, "ok": False, "why": "结果文件不完整"}
    health = read_pairs(os.path.join(folder, "extra", "health.tsv"), "\t")
    return {
        "branch": branch,
        "ok": True,
        "name": os.path.basename(folder),
        "ttft": ttft,
        "trace": trace,
        "info": read_pairs(os.path.join(folder, "extra", "run_info.txt"), ": "),
        "health": {k: int(v) for k, v in health.items() if v.isdigit()},
    }


def short_name(run):
    """报告表头用的短名称：分支 + 前缀总长度。"""
    match = re.search(r"共享 (\d+) \+ 用户历史 (\d+)", run["info"].get("前缀长度", ""))
    size = ""
    if match:
        size = f"{(int(match.group(1)) + int(match.group(2))) / 1000:.1f}k".replace(".0k", "k")
    return " ".join(x for x in (run["info"].get("分支", run["branch"]), size) if x)


def mean_of(values):
    values = [v for v in values if v is not None]
    return statistics.fmean(values) if values else None


def table(headers, rows):
    """生成一个 Markdown 表格。"""
    lines = ["| " + " | ".join(headers) + " |"]
    lines.append("|" + "---|" * len(headers))
    for row in rows:
        lines.append("| " + " | ".join(str(cell) for cell in row) + " |")
    return lines


def seconds(value):
    return "—" if value is None else f"{value:.3f}"


def millis(value):
    return "—" if value is None else f"{value:.1f}"


def main(argv):
    # 控制台输出固定用 UTF-8，不受终端编码的影响
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if len(argv) != 3:
        print(__doc__)
        return 2
    manifest_path, out_dir = argv[1], argv[2]

    runs, order = [], []
    with open(manifest_path, encoding="utf-8") as handle:
        for line in handle:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 2:
                continue
            runs.append(load_run(parts[0], parts[2] if len(parts) > 2 else ""))
            if parts[0] not in order:
                order.append(parts[0])

    good = {b: [r for r in runs if r["branch"] == b and r["ok"]] for b in order}
    heads = [short_name(good[b][0]) if good[b] else b for b in order]
    bad = {b: [r for r in runs if r["branch"] == b and not r["ok"]] for b in order}
    csv_rows = []

    def add(section, metric, branch, value, count):
        csv_rows.append((section, metric, branch, "" if value is None else f"{value:.4f}", count))

    # ------------------------------------------------------------ 报告
    out = ["# MP+PD 连续测试汇总", ""]
    out.append("每个数值都是各次运行结果的平均。TTFT 由压测工具在客户端测量，单位是秒；"
               "其余耗时来自打点汇总表，单位是毫秒。")
    out.append("")

    # 各组的配置和运行情况
    rows = []
    for b in order:
        ok_runs = good[b]
        if ok_runs:
            first = ok_runs[0]["info"]
            commits = sorted({r["info"].get("LMCache-Ascend 提交", "") for r in ok_runs})
            same = "一致" if len(commits) == 1 else "不一致，见每次运行的明细"
            rows.append([
                b,
                first.get("代理", "—"),
                first.get("D 侧到货即存", "—"),
                first.get("压测时长（秒）", "—"),
                len(ok_runs),
                len(bad[b]),
                same,
            ])
        else:
            rows.append([b, "—", "—", "—", 0, len(bad[b]), "—"])
    out += table(["分支", "代理", "D 侧到货即存", "压测时长，秒", "成功次数", "失败次数", "代码提交"],
                 rows)
    out.append("")

    # 压测工具的 TTFT
    ttft_metrics = [
        ("每次运行的请求数", "requests", False),
        ("每次请求的平均生成 token 数", "generated", False),
        ("平均 TTFT，全部请求", "mean", True),
        ("中位 TTFT，全部请求", "p50", True),
        ("平均 TTFT，第 1 轮", "first_mean", True),
        ("平均 TTFT，第 2 轮起", "later_mean", True),
        ("中位 TTFT，第 2 轮起", "later_p50", True),
    ]
    rows = []
    for label, key, is_time in ttft_metrics:
        row = [label]
        for b in order:
            values = [r["ttft"][key] for r in good[b]]
            value = mean_of(values)
            row.append(seconds(value) if is_time else (str(int(round(value))) if value else "—"))
            add("压测工具的 TTFT", label, b, value, len([v for v in values if v is not None]))
        rows.append(row)
    row = ["平均 TTFT 的最小值 ~ 最大值"]
    for b in order:
        values = [r["ttft"]["mean"] for r in good[b]]
        row.append(f"{seconds(min(values))} ~ {seconds(max(values))}" if values else "—")
    rows.append(row)
    out += table(["指标，秒"] + heads, rows)
    out.append("")
    out.append("第 1 轮是每个用户的第一次请求，缓存里还没有内容；第 2 轮起才能用到缓存。"
               "最后一行反映各次运行之间的波动：两个分支的差距小于这个波动范围时，不能认为它们有差别。")
    out.append("")

    # 打点汇总表：平均值、中位数
    keys = []
    for b in order:
        for r in good[b]:
            for key in r["trace"]:
                if key not in keys:
                    keys.append(key)
    for section, index, show in (("各次运行平均值的平均", 1, millis), ("各次运行中位数的平均", 2, millis)):
        rows = []
        for key in keys:
            side, role, kind, metric = key
            label = " ".join(x for x in (SIDE[side], ROLE.get(role, ""), kind, metric) if x)
            row = [label]
            for b in order:
                values = [r["trace"][key][index] for r in good[b] if key in r["trace"]]
                value = mean_of(values)
                cell = show(value)
                # 不是每次运行都有这项记录时，注明参与计算的次数
                if value is not None and len(values) != len(good[b]):
                    cell += f"（{len(values)} 次）"
                row.append(cell)
                add(f"打点：{section}", label, b, value, len(values))
            rows.append(row)
        out += table([f"{section}，毫秒"] + heads, rows)
        out.append("")

    # 异常次数
    names = []
    for b in order:
        for r in good[b]:
            for name in r["health"]:
                if name not in names:
                    names.append(name)
    rows = []
    for name in names:
        row = [name]
        for b in order:
            total = sum(r["health"].get(name, 0) for r in good[b])
            row.append(total)
            add("异常次数合计", name, b, float(total), len(good[b]))
        rows.append(row)
    row = ["合计"]
    for b in order:
        total = sum(sum(r["health"].values()) for r in good[b])
        row.append(total)
        add("异常次数合计", "合计", b, float(total), len(good[b]))
    rows.append(row)
    out += table(["异常次数，各次运行合计（应为 0）"] + heads, rows)
    out.append("")
    out.append("异常的含义：引擎崩溃；PD 缓冲区分配失败（长 prompt 并发传输时缓冲区不够）；"
               "D 侧 PD 到货不完整，改为本地重算；D 侧的 PD 落地没有被确认；"
               "D 侧丢弃了 KV 加载完成的信号（请求已经开始计算后信号才到达）；压测工具报错的请求。")
    out.append("")

    # 每次运行的明细
    rows = []
    for r in runs:
        if r["ok"]:
            rows.append([
                r["name"], r["branch"], r["info"].get("LMCache-Ascend 提交", "—"),
                r["ttft"]["requests"], seconds(r["ttft"]["mean"]),
                seconds(r["ttft"]["later_mean"]), sum(r["health"].values()),
            ])
        else:
            rows.append([r.get("why", "失败"), r["branch"], "—", "—", "—", "—", "—"])
    out += table(["运行编号", "分支", "LMCache-Ascend 提交", "请求数", "平均 TTFT，秒",
                  "第 2 轮起的平均 TTFT，秒", "异常合计"], rows)
    out.append("")

    # 读数时要注意的地方（只列与本次运行有关的）
    out.append("## 读数时要注意的地方")
    out.append("")
    concurrent = any("concurrent" in r["name"] for b in order for r in good[b])
    baseline = any("pd-apc-baseline" in b for b in order)
    out.append("- 各组运行都在关闭 APC 的条件下运行。" + (
        "PD+APC 基线分支在代码里固定关闭了 D 侧的 L1 闭环，所以它的 D 侧只使用 PD 传来的数据。"
        if baseline else ""))
    if concurrent:
        out.append("- 代理的两项计时在并发代理的各组里含义不同：`decode_first_ms` 从代理发出请求时开始计时，"
                   "已经包含 P 侧的计算时间；`prefill_leg_ms` 只出现在 `done` 记录里。"
                   "对比不同组时不要看代理的这两项。")
        out.append("- 并发代理的各组 `kv_load_wait_ms` 会明显变大，因为它包含了等待 P 侧计算和传输的时间，"
                   "这段时间与 P 侧的工作是重叠的，数值变大不代表变慢。")
    else:
        out.append("- 压测工具的 TTFT、`done` 记录的 `total_ms` 和两侧引擎内部的各项耗时，各组之间可以直接比较。")
    out.append("- `done` 记录的 `total_ms` 是整个请求的耗时，包含生成回答的时间。各组回答的长度不同时，"
               "不要直接比较这一项。")
    out.append("- `pd_trace_summary.txt` 里各行的数值是所有请求的平均，其中包含每个用户第 1 轮的冷启动请求。"
               "打点没有按轮次拆分，按轮次拆分的只有压测工具的 TTFT。")
    out.append("")

    text = "\n".join(out)
    with open(os.path.join(out_dir, "汇总.md"), "w", encoding="utf-8") as handle:
        handle.write(text)
    with open(os.path.join(out_dir, "汇总.csv"), "w", encoding="utf-8-sig", newline="") as handle:
        writer = csv.writer(handle)
        writer.writerow(["表", "指标", "分支", "数值", "参与计算的运行次数"])
        writer.writerows(csv_rows)
    print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
