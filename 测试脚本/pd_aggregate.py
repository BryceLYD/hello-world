#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""汇总 pd_test.sh batch 的结果：每组运行多次，取平均后对比。

用法：
    python3 pd_aggregate.py <manifest.tsv> <输出目录>

manifest.tsv 由 pd_test.sh 生成，每行是一次运行：
    分支 <制表符> ok 或 failed <制表符> 结果文件夹

每个结果文件夹里读取这些文件：
    extra/summary.csv       压测工具的逐请求结果，来自 multi-round-qa.py
    extra/vllm_bench.json   压测工具的逐请求结果，来自 vllm bench serve。一次运行只会有其中一种
    pd_trace_summary.txt    打点汇总表
    extra/run_info.txt      本轮的配置和代码版本，其中“压测工具”一项说明用的是哪种压测工具
    extra/health.tsv        异常日志的出现次数

在输出目录里生成 汇总.md（报告）和 汇总.csv（明细）。只依赖 Python 标准库。
"""

import csv
import json
import math
import os
import re
import statistics
import sys

# run_info.txt 里“压测工具”一项的两种取值
TOOL_QA = "multi-round-qa.py"
TOOL_BENCH = "vllm bench serve"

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


def spread(values, fraction):
    """分位数（线性插值），算法和 vllm bench serve 相同。"""
    ordered = sorted(values)
    pos = fraction * (len(ordered) - 1)
    low = math.floor(pos)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (pos - low)


def read_bench(path):
    """vllm bench serve 的结果文件（JSON），各项时间统一换算成毫秒。

    文件不存在、不是 JSON 或没有成功的请求时返回 None。
    算法和 vllm bench serve 相同，只统计成功的请求：
    TPOT =（整条请求的耗时 - TTFT）÷（生成的 token 数 - 1），ITL 是相邻两个 token 的间隔。
    """
    if not os.path.isfile(path):
        return None
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError):
        return None
    ttfts = data.get("ttfts") if isinstance(data, dict) else None
    if not ttfts:
        return None
    itls = data.get("itls") or []
    inputs = data.get("input_lens") or []
    outputs = data.get("output_lens") or []
    errors = data.get("errors")

    def take(name):
        """结果文件里的一项汇总值；它不是数字时返回 None。"""
        value = data.get(name)
        return value if isinstance(value, (int, float)) else None

    # 失败的请求：结果里有 errors 时看它，没有时（旧版本的 vllm）看 TTFT 是否为 0
    done = []
    for i, ttft in enumerate(ttfts):
        failed = errors[i] if isinstance(errors, list) and i < len(errors) else ttft <= 0
        if not failed:
            done.append(i)
    if not done:
        return None

    ttft_ms = [ttfts[i] * 1000 for i in done]
    gaps, tpots, totals, sizes = [], [], [], []
    for i in done:
        # 整条请求的耗时 = TTFT + 各个 token 间隔之和
        gap = itls[i] if i < len(itls) else []
        total = ttfts[i] + sum(gap)
        size = outputs[i] if i < len(outputs) else 0
        gaps.extend(x * 1000 for x in gap)
        totals.append(total * 1000)
        sizes.append(size)
        if size > 1:
            tpots.append((total - ttfts[i]) * 1000 / (size - 1))

    def stat(values, fraction=None):
        """平均值或分位数，单位是毫秒。没有数据时返回 None。"""
        if not values:
            return None
        return statistics.fmean(values) if fraction is None else spread(values, fraction)

    duration = take("duration")
    rate = take("request_throughput")
    speed = take("output_throughput")
    if rate is None and duration:
        rate = len(done) / duration
    if speed is None and duration:
        speed = sum(sizes) / duration
    own_inputs = [inputs[i] for i in done if i < len(inputs)]
    return {
        "requests": len(done),
        "failed": len(ttfts) - len(done),
        "input": statistics.fmean(own_inputs) if own_inputs else None,
        "output": statistics.fmean(sizes),
        "ttft_mean": stat(ttft_ms),
        "ttft_p50": stat(ttft_ms, 0.5),
        "ttft_p90": stat(ttft_ms, 0.9),
        "ttft_p99": stat(ttft_ms, 0.99),
        "tpot_mean": stat(tpots),
        "tpot_p50": stat(tpots, 0.5),
        "tpot_p99": stat(tpots, 0.99),
        "itl_mean": stat(gaps),
        "itl_p99": stat(gaps, 0.99),
        "e2el_mean": stat(totals),
        "e2el_p50": stat(totals, 0.5),
        "e2el_p99": stat(totals, 0.99),
        "rps": rate,
        "tps": speed,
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
    extra = os.path.join(folder, "extra")
    info = read_pairs(os.path.join(extra, "run_info.txt"), ": ")
    # run_info.txt 里没有“压测工具”这一项的，是以前用 multi-round-qa.py 跑出的结果
    tool = info.get("压测工具", TOOL_QA)
    bench = ttft = None
    if tool == TOOL_BENCH:
        bench = read_bench(os.path.join(extra, "vllm_bench.json"))
    else:
        ttft = read_ttft(os.path.join(extra, "summary.csv"))
    trace = read_trace(os.path.join(folder, "pd_trace_summary.txt"))
    if (bench is None and ttft is None) or not trace:
        return {"branch": branch, "ok": False, "why": "结果文件不完整"}
    health = read_pairs(os.path.join(extra, "health.tsv"), "\t")
    return {
        "branch": branch,
        "ok": True,
        "name": os.path.basename(folder),
        "tool": tool,
        # ttft 是 multi-round-qa.py 的结果，bench 是 vllm bench serve 的结果，每次运行只有其中一项
        "ttft": ttft,
        "bench": bench,
        "trace": trace,
        "info": info,
        "health": {k: int(v) for k, v in health.items() if v.isdigit()},
    }


def short_name(run):
    """报告表头用的短名称：分支 + 前缀总长度。"""
    match = re.search(r"共享 (\d+) \+ 用户历史 (\d+)", run["info"].get("前缀长度", ""))
    size = ""
    if match:
        size = f"{(int(match.group(1)) + int(match.group(2))) / 1000:.1f}k".replace(".0k", "k")
    name = " ".join(x for x in (run["info"].get("分支", run["branch"]), size) if x)
    if run.get("tool") == TOOL_BENCH:
        name += "（vllm bench）"
    return name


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


def amount(value, kind):
    """vllm bench serve 的一项指标：时间保留一位小数，速率保留两位小数，数量取整。"""
    if value is None:
        return "—"
    if kind == "ms":
        return f"{value:.1f}"
    if kind == "rate":
        return f"{value:.2f}"
    return f"{value:.0f}" if value == int(value) else f"{value:.1f}"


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
    head = {b: (short_name(good[b][0]) if good[b] else b) for b in order}
    heads = [head[b] for b in order]
    bad = {b: [r for r in runs if r["branch"] == b and not r["ok"]] for b in order}
    # 各组用的是哪种压测工具。同一组里的运行用的是同一种
    tool = {b: good[b][0]["tool"] for b in order if good[b]}
    qa = [b for b in order if tool.get(b) == TOOL_QA]
    vb = [b for b in order if tool.get(b) == TOOL_BENCH]
    csv_rows = []

    def add(section, metric, branch, value, count):
        csv_rows.append((section, metric, branch, "" if value is None else f"{value:.4f}", count))

    # ------------------------------------------------------------ 报告
    out = ["# MP+PD 连续测试汇总", ""]
    out.append("每个数值都是各次运行结果的平均。"
               + ("vllm bench serve 的各项时间由压测工具在客户端测量，单位是毫秒；" if vb else "")
               + ("TTFT 由压测工具在客户端测量，单位是秒；" if qa else "")
               + "其余耗时来自打点汇总表，单位是毫秒。")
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

    # 压测工具的 TTFT（multi-round-qa.py）
    ttft_metrics = [
        ("每次运行的请求数", "requests", False),
        ("每次请求的平均生成 token 数", "generated", False),
        ("平均 TTFT，全部请求", "mean", True),
        ("中位 TTFT，全部请求", "p50", True),
        ("平均 TTFT，第 1 轮", "first_mean", True),
        ("平均 TTFT，第 2 轮起", "later_mean", True),
        ("中位 TTFT，第 2 轮起", "later_p50", True),
    ]
    if qa:
        rows = []
        for label, key, is_time in ttft_metrics:
            row = [label]
            for b in qa:
                values = [r["ttft"][key] for r in good[b]]
                value = mean_of(values)
                row.append(seconds(value) if is_time else (str(int(round(value))) if value else "—"))
                add("压测工具的 TTFT", label, b, value, len([v for v in values if v is not None]))
            rows.append(row)
        row = ["平均 TTFT 的最小值 ~ 最大值"]
        for b in qa:
            values = [r["ttft"]["mean"] for r in good[b]]
            row.append(f"{seconds(min(values))} ~ {seconds(max(values))}" if values else "—")
        rows.append(row)
        out += table(["指标，秒"] + [head[b] for b in qa], rows)
        out.append("")
        out.append("第 1 轮是每个用户的第一次请求，缓存里还没有内容；第 2 轮起才能用到缓存。"
                   "最后一行反映各次运行之间的波动：两个分支的差距小于这个波动范围时，不能认为它们有差别。")
        out.append("")

    # vllm bench serve 的指标。时间单位是毫秒；其余几项的单位写在名称里
    bench_metrics = [
        ("完成的请求数", "requests", "count"),
        ("失败的请求数", "failed", "count"),
        ("平均输入 token 数", "input", "count"),
        ("平均输出 token 数", "output", "count"),
        ("平均 TTFT，毫秒", "ttft_mean", "ms"),
        ("中位 TTFT，毫秒", "ttft_p50", "ms"),
        ("P90 TTFT，毫秒", "ttft_p90", "ms"),
        ("P99 TTFT，毫秒", "ttft_p99", "ms"),
        ("平均 TPOT，毫秒", "tpot_mean", "ms"),
        ("中位 TPOT，毫秒", "tpot_p50", "ms"),
        ("P99 TPOT，毫秒", "tpot_p99", "ms"),
        ("平均 ITL，毫秒", "itl_mean", "ms"),
        ("P99 ITL，毫秒", "itl_p99", "ms"),
        ("平均整条请求耗时，毫秒", "e2el_mean", "ms"),
        ("中位整条请求耗时，毫秒", "e2el_p50", "ms"),
        ("P99 整条请求耗时，毫秒", "e2el_p99", "ms"),
        ("请求吞吐，请求/秒", "rps", "rate"),
        ("输出吞吐，token/秒", "tps", "rate"),
    ]
    if vb:
        rows = []
        for label, key, kind in bench_metrics:
            row = [label]
            for b in vb:
                values = [r["bench"][key] for r in good[b]]
                value = mean_of(values)
                row.append(amount(value, kind))
                add("vllm bench serve 的指标", label, b, value, len([v for v in values if v is not None]))
            rows.append(row)
        row = ["平均 TTFT 的最小值 ~ 最大值，毫秒"]
        for b in vb:
            values = [r["bench"]["ttft_mean"] for r in good[b]]
            row.append(f"{millis(min(values))} ~ {millis(max(values))}" if values else "—")
        rows.append(row)
        out += table(["指标"] + [head[b] for b in vb], rows)
        out.append("")
        out.append("TTFT 是从发出请求到收到第一个 token 的时间，请求同样经过代理，包含 P、D 两段。"
                   "TPOT 是收到第一个 token 之后，平均每个 token 用的时间；"
                   "ITL 是相邻两个 token 之间的间隔；"
                   "整条请求耗时是从发出请求到收到最后一个 token 的时间。")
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
        if not r["ok"]:
            rows.append([r.get("why", "失败"), r["branch"], "—", "—", "—", "—", "—"])
            continue
        if r["tool"] == TOOL_BENCH:
            # vllm bench serve 没有轮次，"第 2 轮起"一栏留空
            count, mean, later = r["bench"]["requests"], r["bench"]["ttft_mean"] / 1000, None
        else:
            count, mean, later = r["ttft"]["requests"], r["ttft"]["mean"], r["ttft"]["later_mean"]
        rows.append([
            r["name"], r["branch"], r["info"].get("LMCache-Ascend 提交", "—"),
            count, seconds(mean), seconds(later), sum(r["health"].values()),
        ])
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
    if qa:
        out.append("- `pd_trace_summary.txt` 里各行的数值是所有请求的平均，其中包含每个用户第 1 轮的冷启动请求。"
                   "打点没有按轮次拆分，按轮次拆分的只有压测工具的 TTFT。")
    if vb:
        out.append("- vllm bench serve 发的是一批互相独立的单轮请求。每条请求由共用前缀和一段只属于这条请求的内容组成，"
                   "相当于 multi-round-qa.py 里每个用户第 1 轮的请求。它的 TTFT 应该和 multi-round-qa.py 的"
                   "“第 1 轮”TTFT 接近，不要和“第 2 轮起”的数值比较。")
        out.append("- vllm bench serve 开始压测前会先发一条请求确认服务可用。这条请求不计入压测结果，"
                   "但它的打点记录留在打点文件里。其余请求都是同一种请求，"
                   "所以 vllm bench serve 各组的打点汇总表和 TTFT 对应的是同一批请求。")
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
