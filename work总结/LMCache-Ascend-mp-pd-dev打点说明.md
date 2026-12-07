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
