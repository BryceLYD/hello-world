# MP+PD 关键路径打点说明

> **代码基线**:`mp-pd-dev` @ `c735e99`。文中的行号对应该版本，函数名在后续版本中更稳定。
> **用途**:说明打点开关怎么用、在哪些位置打了点、每条记录有哪些字段，以及读数时要注意的地方。

## 1. 概述

打点用于统计一个请求在 TTFT 路径上各个环节的耗时。它由三部分组成：

| 部分 | 文件 | 作用 |
|---|---|---|
| 打点工具 | `lmcache_ascend/v1/mp_pd/trace.py` | 记录时间标记、格式化记录行、解析与汇总 |
| 打点位置 | `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py`、`pd_engine.py`、`v1/storage_backend/pd/sender_mixin.py` | 在连接器和传输层的各个钩子中记录时间 |
| 代理打点 | `examples/disagg_prefill/pd_proxy.py` | 记录两条 HTTP 请求各自的耗时 |
| 汇总脚本 | `examples/disagg_prefill/pd_trace_summary.py` | 读取日志，按环节统计 |

打点默认关闭。关闭时所有打点函数都不做任何事，只有少数几处仍会取一次时间，耗时可以忽略。

## 2. 如何开启

### 2.1 引擎(P 和 D)

在启动命令的 `kv_connector_extra_config` 中加入两项：

```json
"pd_trace": true,
"pd_trace_file": "/abs/path/p.trace"
```

- `pd_trace`：打点开关。
- `pd_trace_file`：可选。指定后打点记录写入该文件，不再进入引擎日志；不指定则写入引擎日志。建议使用本地磁盘上的绝对路径。

### 2.2 代理

```bash
python pd_proxy.py --prefill ... --decode ... --port 9100 --trace-file /abs/path/proxy.trace
```

不加 `--trace-file` 时，记录写入代理的日志。

### 2.3 汇总

```bash
python examples/disagg_prefill/pd_trace_summary.py p.trace d.trace proxy.trace > summary.txt
```

加 `--by-rank` 可以把 4 个 TP rank 分开统计。普通的引擎日志也可以直接作为输入。

## 3. 记录的格式

每条记录占一行，以 `PDTRACE` 开头，后面跟若干个 `键=值`，用空格分隔。例如：

```
PDTRACE side=D role=sched kind=request req=chatcmpl-abc lookup_ms=7.750 to_alloc_ms=8.215 kv_load_wait_ms=68.344 queue_ms=1.370 first_step_ms=44.897 ttft_ms=137.247 apc=0 l1=6400 pd=6704 ext=6703
```

取值的约定：

| 取值 | 写法 |
|---|---|
| 缺失 | `-`。表示这一项对该请求不适用，或者对应的时间标记不存在 |
| 耗时 | 浮点数，保留三位小数，单位是毫秒 |
| 数量 | 整数，例如 token 数、chunk 数 |
| 标识 | 文本，例如请求编号 |

每个进程打开打点文件时会先写入一行 `kind=start` 的记录，带有进程号和时间，用来区分不同的运行和进程。汇总脚本会忽略这类记录。

## 4. 打点的方法

### 4.1 三种计时方式

| 方式 | 用在哪里 | 做法 |
|---|---|---|
| 时间标记 | 调度进程 | 在请求经过的各个钩子中记下“到达这一步”的时间。两项标记的时间差就是一个环节的耗时 |
| 前后计时 | 工人进程 | 在一次函数调用前后各取一次时间，差值就是这次调用的耗时 |
| 分层计时 | PD 发送 | 底层函数(收集数据、握手、写入)各自计时，把结果附加到连接器输出的记录上 |

### 4.2 时间标记的规则

- **只记录第一次。** 同一个请求的同一个标记只保留最早的时间，之后的调用不会覆盖它。请求被重置后重新调度时，计时仍然从第一次算起。
- **只在同一个进程内相减。** 每条耗时都来自同一个进程取得的时间。不同进程或不同机器上的时间不做相减，因为它们的时钟不一致。
- **标记缺失时，对应字段写为 `-`。**

### 4.3 涉及的进程

一个引擎有 5 个进程会写打点记录：1 个调度进程，4 个工人进程(每个 TP rank 一个)。它们以追加方式写入同一个文件，每条记录写完后立即落盘。

## 5. 打点位置总览

### 5.1 调度进程(P 和 D 使用同一套钩子)

| 钩子函数 | 记录的内容 | 含义 |
|---|---|---|
| `get_num_new_matched_tokens` | 标记 `seen` | 调度器第一次看到这个请求 |
| 同上 | 标记 `lookup_done` | 上游的 L1 查找返回了结果 |
| `update_state_after_alloc` | 标记 `alloc`，保存 `ext` | KV 块已分配，`ext` 是外部提供的 token 数 |
| `build_connector_meta` | 标记 `sched`，保存 `sched_step` | 这个请求第一次被调度计算，`sched_step` 是那一步的序号 |
| `update_connector_output` | 标记 `released` | 工人报告这个请求可以退出“等待远端 KV”的状态 |
| 同上 | 标记 `step1`，输出 D 侧的请求记录 | 这个请求的第一个计算步已经处理完输出。只在 D 侧触发 |
| `request_finished` | 标记 `finish`，输出 P 侧的请求记录 | 请求结束。只在 P 侧输出记录 |

### 5.2 工人进程(每个 TP rank 各记录一份)

| 钩子函数 | 记录 | 计时范围 |
|---|---|---|
| `wait_for_save` | `l1_store_submit` | 上游提交 L1 存储请求所花的时间 |
| `_pd_execute_send_instructions` | `pd_send` | 一次 PD 发送的全程，以及内部的分段计时 |
| `start_load_kv` | `l1_retrieve_submit`，标记 `ret_submit` | 上游提交 L1 取回请求所花的时间 |
| 同上 | `pd_load` | 一次 PD 落地，即把到达的 chunk 拷贝进 KV 池所花的时间 |
| `get_finished` | 标记 `ret_done`，记录 `l1_retrieve_done` | 从提交 L1 取回到 server 完成取回的时间 |

### 5.3 PD 发送内部的分层计时

`pd_send` 记录中的分段耗时由底层函数测得：

| 计时点 | 所在文件和函数 | 测量范围 |
|---|---|---|
| `gather_ms` | `pd_engine.py` 的 `execute_send` | 从准备槽位映射开始，到数据从 KV 池收集到发送缓冲区为止 |
| `alloc_ms` | `sender_mixin.py` 的 `_batched_submit_put_task_push` | 与接收端的分配握手 |
| `write_ms` | 同上 | 网络写入 |

### 5.4 代理

| 记录 | 输出时机 |
|---|---|
| `first_chunk` | 收到 D 侧返回的第一个数据块时。只在流式请求下产生 |
| `done` | 请求结束时。流式和非流式请求都会产生 |

## 6. 时间标记的顺序

下表列出一个请求在各进程中依次留下的标记。相邻标记之间的时间就是中间那个环节的耗时。

**P 侧的调度进程**

```
seen ──> lookup_done ──> alloc ──> released ──> sched ──> finish
  查找      (等外部块)      等待 L1 取回      排队     计算到返回
```

`released` 只出现在等待过 L1 取回的请求上。没有这一项的请求，排队时间从 `alloc` 算起。

**D 侧的调度进程**

```
seen ──> lookup_done ──> alloc ──> released ──> sched ──> step1
  查找      (等外部块)      等待 KV 加载      排队    第一个 decode 步
```

## 7. 各类记录的字段

### 7.1 D 侧调度进程的请求记录

`side=D role=sched kind=request`。每个请求输出一次。

| 字段 | 含义 |
|---|---|
| `lookup_ms` | `seen` 到 `lookup_done`，即 L1 查找的耗时 |
| `to_alloc_ms` | `seen` 到 `alloc` |
| `kv_load_wait_ms` | `alloc` 到 `released`，即等待 KV 加载完成的耗时。包含 L1 取回和 PD 落地 |
| `queue_ms` | `released`(没有则用 `alloc`)到 `sched` |
| `first_step_ms` | `sched` 到 `step1`，即第一个 decode 步的耗时 |
| `ttft_ms` | `seen` 到 `step1`，即引擎内部的 TTFT |
| `apc`、`l1`、`pd` | 账本中三个来源各自覆盖的 token 数 |
| `ext` | 连接器报给 vLLM 的外部 token 数 |

### 7.2 P 侧调度进程的请求记录

`side=P role=sched kind=request`。每个请求输出一次。

| 字段 | 含义 |
|---|---|
| `lookup_ms` | `seen` 到 `lookup_done` |
| `to_alloc_ms` | `seen` 到 `alloc` |
| `retrieve_wait_ms` | `alloc` 到 `released`，即等待 L1 取回的耗时。没有等待过的请求为 `-` |
| `queue_ms` | `released`(没有则用 `alloc`)到 `sched` |
| `sched_to_finish_ms` | `sched` 到 `finish`，包含 prefill 计算、PD 发送和存储提交 |
| `total_ms` | `seen` 到 `finish`，即引擎内部从收到请求到返回响应的总耗时 |
| `ext` | 外部提供的 token 数 |

### 7.3 PD 发送记录

`side=P role=worker kind=pd_send`。每条发送指令输出一次，每个 rank 各一条。

| 字段 | 含义 |
|---|---|
| `req` | 请求编号 |
| `start`、`end` | 本次发送覆盖的 token 范围 |
| `ms` | 这次发送的总耗时 |
| `chunks` | 发送的 chunk 数 |
| `gather_ms` | 从 KV 池收集数据的耗时 |
| `alloc_ms` | 分配握手的耗时 |
| `write_ms` | 网络写入的耗时 |
| `submit_ms` | 握手与写入之和，另含少量额外开销 |

### 7.4 PD 落地记录

`side=D role=worker kind=pd_load`。每条装载指令输出一次，每个 rank 各一条。

| 字段 | 含义 |
|---|---|
| `req` | 请求编号 |
| `chunks` | 落地的 chunk 数 |
| `tokens` | 落地的 token 数 |
| `landed` | 实际落地的位置。落地失败时小于指令的结束位置 |
| `ms` | 落地的耗时 |

### 7.5 L1 取回的两条记录

| 记录 | 含义 |
|---|---|
| `kind=l1_retrieve_submit` | `ms` 是提交取回请求的耗时，`reqs` 是本步提交的请求编号，多个用逗号分隔 |
| `kind=l1_retrieve_done` | `ms` 是从提交到 server 完成取回的耗时，每个请求、每个 rank 各一条 |

### 7.6 L1 存储提交记录

`kind=l1_store_submit`。`ms` 是提交存储请求的耗时，`reqs` 是本步提交的请求编号。每一步输出一条，同一步内多个请求共用这个时间。

### 7.7 代理的记录

| 记录 | 字段 |
|---|---|
| `first_chunk` | `prefill_leg_ms` 是从发出 prefill 请求到收到响应的时间;`decode_first_ms` 是从收到 prefill 响应到收到 D 侧第一个数据块的时间 |
| `done` | `total_ms` 是从发出 prefill 请求到请求结束的总时间;`stream` 为 1 表示流式请求，为 0 表示非流式;非流式请求另有 `prefill_leg_ms` |

`req` 是代理自己生成的请求编号，与两个引擎内部的编号不同。

## 8. 如何读汇总表

汇总表按“侧、角色、记录类型”分组，对每个耗时字段给出请求数、平均值、中位数、p90 和最大值。

- **请求数的含义。** 调度进程和代理的记录每个请求一条。工人进程的记录每个 rank 各一条，所以 `pd_send`、`pd_load` 等记录的请求数是实际请求数的 4 倍。`l1_store_submit` 是每步一条，请求数与请求数量没有固定比例。
- **先看总量。** 代理的 `prefill_leg_ms` 和 `decode_first_ms` 分别对应 P 侧和 D 侧的总耗时，两者之和再加上代理的转发时间，约等于客户端看到的 TTFT。
- **再看拆分。** 在耗时较长的一侧，找出调度进程请求记录中数值最大的字段，再用工人进程的记录查看它的细节。
- **查某一行的定义。** 汇总表每一行对应的代码位置和计算方式，见第 11 节。

## 9. 读数时要注意的地方

- **`gather_ms` 不是纯粹的拷贝时间。** 计时从计算任务提交之后开始，而收集数据必须等计算产出 KV 之后才能进行。所以冷启动请求的数值里包含了等待计算的时间，会明显偏大。
- **`first_step_ms` 是近似值。** 调度进程用“已处理完该步的输出”来判断这一步结束，如果 vLLM 对某些步不调用连接器的输出处理，这个值会偏大。
- **不同进程的记录不能拼成单条时间线。** 每条记录只包含同一进程内测得的耗时。P 和 D 上的同一个请求编号不同，无法逐请求对应。
- **`l1_store_submit` 的时间是多个请求共用的。** 同一步里为多个请求提交存储时，每个请求的记录都带有相同的总时间。
- **`b697da9` 之前的版本有一处缺陷。** D 侧的请求记录在每个 decode 步都会重复输出，`first_step_ms` 的请求数会远大于实际请求数。分析旧的打点文件时需要注意这一点。
- **lmcache server 内部没有打点。** 引擎一侧测到的是一次请求往返的总时间。
- **打点自身的开销还没有实测。** 估计每个请求不到 1 毫秒，但需要通过开关打点的对比测试来确认。

## 10. 代码索引

| 内容 | 位置 |
|---|---|
| 打点开关与文件配置 | `trace.py` 的 `RequestTracer` |
| 记录格式、解析、汇总 | `trace.py` 的 `trace_line`、`parse_trace_line`、`summarize`、`format_summary` |
| 调度进程的打点 | `lmcache_ascend_mp_pd_connector.py` 的 `get_num_new_matched_tokens`(第 939、945 行)、`update_state_after_alloc`(第 780 行)、`build_connector_meta`(第 823 行)、`_trace_on_output`(第 1061 行) |
| D 侧请求记录 | `lmcache_ascend_mp_pd_connector.py` 的 `_trace_emit_decoder`(第 1092 行) |
| P 侧请求记录 | `lmcache_ascend_mp_pd_connector.py` 的 `_trace_emit_producer`(第 1115 行)，由 `request_finished` 调用 |
| PD 发送记录 | `lmcache_ascend_mp_pd_connector.py` 的 `_pd_execute_send_instructions`(第 436 行) |
| PD 落地记录 | `lmcache_ascend_mp_pd_connector.py` 的 `start_load_kv`(第 580 行附近) |
| L1 取回与存储提交 | `lmcache_ascend_mp_pd_connector.py` 的 `start_load_kv`(第 513 行)、`get_finished`(第 670 行)、`wait_for_save`(第 431 行) |
| 发送内部分层计时 | `pd_engine.py` 第 787、837、860 行;`sender_mixin.py` 第 491、542 行 |
| 代理打点 | `pd_proxy.py` 的 `trace_emit`(第 247 行)及第 311、320、334 行的三处调用 |

## 11. 汇总表逐行对照：代码位置与计算方式

本节按 `pd_trace_summary.py` 输出的每一行，说明打点在代码里的位置和耗时的计算方法。行号对应 `mp-pd-dev` @ `c735e99`。下文说的“连接器”指 `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py`。

引擎里的耗时都用 `time.perf_counter()` 取时间。它在同一个进程内单调递增，所以每个耗时都是同一个进程里两个时刻的差，再乘以 1000 换算成毫秒。

### 11.1 时间标记在哪里记录

调度进程的请求记录由若干个时间标记两两相减得到。各标记的记录位置如下：

| 标记 | 记录位置 | 记录时机 |
|---|---|---|
| `seen` | 连接器第 939 行，`get_num_new_matched_tokens` | 调度器第一次为这个请求调用查找函数 |
| `lookup_done` | 连接器第 945 行，同一个函数 | 上游的 L1 查找返回了结果。结果还没出来时，vLLM 会在后面的调度步再次调用这个函数，所以这个标记可能比 `seen` 晚若干个调度步 |
| `alloc` | 连接器第 780 行，`update_state_after_alloc` | KV 块分配完成 |
| `sched` | 连接器第 825 行，`build_connector_meta` | 这个请求第一次被安排计算。同一处的第 823 行记下这一步的序号 `sched_step` |
| `released` | 连接器第 1074 行，`_trace_on_output` | 工人进程报告这个请求的 KV 已经加载完成。这个函数由第 848 行的 `update_connector_output` 调用，调度器每处理完一个计算步的输出就调用一次 |
| `step1` | 连接器第 1086 行，`_trace_on_output` | 这个请求第一个计算步的输出已经被调度器处理完。判断方法是：第 1075 行统计已经处理过的输出数，达到 `sched_step` 时记录 |
| `finish` | 连接器第 1118 行，`_trace_emit_producer` | P 侧请求结束。这个函数由第 1009 行的 `request_finished` 调用 |

同一个标记只保留第一次记录的时间，规则在 `trace.py` 第 106 到 113 行的 `mark` 函数里。两个标记相减由 `trace.py` 第 123 到 141 行的 `ms` 函数完成，缺少任何一个标记时结果写为 `-`。

### 11.2 调度进程的请求记录

| 汇总表中的行 | 计算 | 相减的代码位置 |
|---|---|---|
| `lookup_ms` | `seen` 到 `lookup_done` | 第 1102 行(D 侧)，第 1125 行(P 侧) |
| `to_alloc_ms` | `seen` 到 `alloc` | 第 1103 行(D 侧)，第 1126 行(P 侧) |
| `kv_load_wait_ms`，只有 D 侧 | `alloc` 到 `released` | 第 1104 行 |
| `retrieve_wait_ms`，只有 P 侧 | `alloc` 到 `released` | 第 1127 行 |
| `queue_ms` | `released` 到 `sched`；没有 `released` 时从 `alloc` 算起 | 第 1105 行(D 侧)，第 1128 行(P 侧)。起点在第 1096 行和第 1119 行选择 |
| `first_step_ms`，只有 D 侧 | `sched` 到 `step1` | 第 1106 行 |
| `ttft_ms`，只有 D 侧 | `seen` 到 `step1` | 第 1107 行 |
| `sched_to_finish_ms`，只有 P 侧 | `sched` 到 `finish` | 第 1129 行 |
| `total_ms`，只有 P 侧 | `seen` 到 `finish` | 第 1130 行 |

D 侧的请求记录在第 1097 到 1112 行输出，每个请求一次，输出时机是第一个 token 生成的时候。P 侧的请求记录在第 1120 到 1132 行输出，时机是请求结束。

### 11.3 工人进程的记录

工人进程不用时间标记，而是在一次操作的前后各取一次时间。

| 汇总表中的行 | 计时范围 | 代码位置 |
|---|---|---|
| `pd_send` 的 `ms` | 调用 `execute_send` 的全程 | 连接器第 439 行开始，第 450 行计算，第 442 到 452 行输出记录 |
| `pd_send` 的 `gather_ms` | 从准备槽位映射开始，到数据从 KV 池拷贝进发送缓冲区为止 | `pd_engine.py` 第 787 行开始，第 837 行计算 |
| `pd_send` 的 `alloc_ms` | 一次分配握手：把本次要发送的 chunk 的键发给 D，等 D 回复 | `sender_mixin.py` 第 492 行开始，第 496 行计算。握手本身是第 493 行的 `_remote_allocate` |
| `pd_send` 的 `write_ms` | 一次网络写入 | `sender_mixin.py` 第 542 行开始，第 548 行计算。写入本身是第 543 行的 `batched_write`。没有数据需要写时为 `-` |
| `pd_send` 的 `submit_ms` | 调用 `batched_submit_put_task` 的全程 | `pd_engine.py` 第 853 行开始，第 867 行计算。调用在第 855 行 |
| `pd_load` 的 `ms` | 调用 `execute_pd_load` 的全程，即把到达的 chunk 拷贝进 KV 池 | 连接器第 575 行开始，第 594 行计算，第 580 到 595 行输出记录 |
| `l1_retrieve_submit` 的 `ms` | 调用上游 `start_load_kv` 的全程 | 连接器第 510 行开始，第 513 行输出记录 |
| `l1_retrieve_done` 的 `ms` | 从提交 L1 取回，到上游报告取回完成 | 开始时间取自第 515 行的标记 `ret_submit`，结束时间取自第 670 行的标记 `ret_done`，第 677 行相减 |
| `l1_store_submit` 的 `ms` | 调用上游 `wait_for_save` 的全程 | 连接器第 425 行开始，第 431 行输出记录 |

握手期间 D 侧所做的工作在 `receiver_mixin.py` 第 176 行的 `_allocate_and_put` 里：检查哪些 chunk 已经在接收缓冲区或 D 侧的 L1 里，再为其余的 chunk 分配接收缓冲区。所以 `alloc_ms` 里包含 D 侧查询 L1 的时间。

`pd_send` 的分段耗时不是在连接器里测的：

- 开关 `pd_trace` 在 `pd_engine.py` 第 464 行读取，第 852 行传给传输层。
- `pd_engine.py` 第 862 到 869 行把 `gather_ms`、`alloc_ms`、`write_ms`、`submit_ms` 和 chunk 数放进 `last_send_timing`。
- 连接器第 451 行把它们合并进 `pd_send` 记录。

几个不是耗时的字段：

| 字段 | 计算 | 代码位置 |
|---|---|---|
| `pd_send` 的 `start`、`end` | 这次发送覆盖的 token 范围，来自发送指令 | 连接器第 448、449 行 |
| `pd_send` 的 `chunks` | 发送的 chunk 数 | `pd_engine.py` 第 863 行 |
| `pd_load` 的 `chunks` | 发送范围按 chunk 大小向上取整 | 连接器第 586 到 591 行 |
| `pd_load` 的 `tokens` | `end - start` | 连接器第 592 行 |
| `pd_load` 的 `landed` | 实际落地的位置 | 连接器第 593 行 |

### 11.4 代理的记录

代理用 `time.monotonic()` 取时间，位置都在 `pd_proxy.py`。

| 汇总表中的行 | 计算 | 代码位置 |
|---|---|---|
| `first_chunk` 的 `prefill_leg_ms` | 从发出 prefill 请求，到收到 P 的响应 | 第 278 行记录发出时间，第 289 行记录收到响应的时间，第 315 行计算 |
| `first_chunk` 的 `decode_first_ms` | 从收到 P 的响应，到收到 D 返回的第一个数据块 | 第 304 行记录收到第一个数据块的时间，第 316 行计算 |
| `done` 的 `total_ms` | 从发出 prefill 请求，到请求结束 | 流式请求在第 325 行计算，非流式请求在第 340 行计算 |

`first_chunk` 只在流式请求下产生，在第 311 到 317 行输出。`done` 在第 320 到 326 行(流式)和第 334 到 340 行(非流式)输出。

汇总表里代理这一组的角色一栏显示为 `None`，因为代理的记录没有 `role` 字段。

### 11.5 汇总表里的数值是怎么统计的

`pd_trace_summary.py` 读入三个文件里的全部记录，按“侧、角色、记录类型”分组，对每个以 `_ms` 结尾的字段(以及名为 `ms` 的字段)统计数量、平均值、中位数、p90 和最大值。这部分在 `trace.py` 第 255 行的 `summarize` 函数里。

- **p90 的取法。** 把数值从小到大排序，取第 `round(0.9 × n)` 个，见 `trace.py` 第 249 到 252 行。
- **平均值可以相加，中位数不能。** 同一条记录里的几个耗时，各自的平均值相加约等于总耗时的平均值；中位数来自不同的记录，相加没有意义。以 2026 年 12 月 9 日的运行为例，`pd_send` 的 `gather_ms` 平均值 67.8 毫秒加上 `submit_ms` 平均值 73.9 毫秒，等于 141.7 毫秒，与 `ms` 的平均值 142.7 毫秒接近。两者的中位数相加是 64.2 毫秒，与 `ms` 的中位数 90.5 毫秒相差较大。
