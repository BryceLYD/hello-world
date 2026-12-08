# LMCache-Ascend `mp-pd-dev-concurrent` 分支实现说明

> **仓库**：`LMCache-Ascend`
> **分支**：`mp-pd-dev-concurrent` @ `5201b10`　**基点**：`mp-pd-dev` @ `5d0831f`
> **范围**：基点之上的 9 个提交（2026-12-03 至 2026-12-07），10 个文件，+1719 / −65
> **整理日期**：2026-12-08
> **配套材料**：《LMCache-Ascend-mp-pd-dev 分支串讲文档》（基点分支的完整设计）；《LMCache-Ascend-mp-pd-dev 分支 TTFT 优化分析》（本分支实现的动机，对应其中的优化点 P0）

**阅读约定**

- `文件:行号` 均对应分支头 `5201b10`。`connector.py` 指 `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py`。
- 标记约定：无标记 = 代码或提交说明中明确记载；**【推断】** = 由代码阅读得出、尚未在节点上验证；**（待确认）** = 需补充节点实测结果。
- 本文只描述基点之上的增量；账本、发货单、传输通道等基础设计见串讲文档，不再重复。
- 全文 8 张图均为 Mermaid 图（1 张类图、3 张时序图、4 张流程图），已在 Mermaid v10 和 v11 下逐张验证可正常渲染。

---

## 0. 概述

### 0.1 一句话

代理把 prefill 和 decode 两路请求由“先后发送”改为“同时发送”，decoder 收到带标记的 decode 请求后，自己等待 P 节点的 KV 传输；同时补上加载指令未被确认时的超时兜底，并提供关键路径的时延追踪。

### 0.2 要解决的问题

基点分支的代理先发 prefill 请求，等它返回后才发 decode 请求。这样做利用了一个现成的信号：prefill 的响应返回，意味着 KV 已经全部到达 decoder。代价是 decoder 侧的全部准备工作（L1 查询、块分配、L1 取回、上报链）都排在 prefill 完成之后，首 token 时延中包含一段纯串行的开销。《TTFT 优化分析》把它列为 P0，是该项分析中预计收益最大的优化点。

### 0.3 九个提交的分类

| 类别 | 提交 | 内容 |
| :-- | :-- | :-- |
| 并发代理 | `5201b10` | decoder 等待已预告的 PD 传输，代理支持 `--concurrent` |
| 健壮性 | `a42f776` | 只在本步调度了该请求的步骤生成发送指令 |
| 健壮性 | `787ed0d` | 从 decoder 自身的覆盖点开始遍历到达集合 |
| 健壮性 | `8b8d2a9` | 加载指令始终未被确认时，把请求转为本地重算 |
| 健壮性 | `c735e99` | 丢弃 vLLM 已不再持有的请求的 `finished_recving` |
| 诊断 | `02200b1`、`27643da`、`4fd560c`、`b697da9` | 关键路径时延追踪（`pd_trace`）及汇总工具 |

### 0.4 关键数字

| 数字 | 含义 |
| :-- | :-- |
| **2 个新模块** | `v1/mp_pd/expected_wait.py`（等待策略，109 行）、`v1/mp_pd/trace.py`（时延追踪，314 行） |
| **2 个超时** | 等待首个 chunk 30 秒；开始到达后无进展 10 秒 |
| **1 个兜底** | 加载指令下发后 10 秒未被确认，转为本地重算 |
| **30 个单元测试** | 等待策略 11 个，时延追踪 19 个 |

---

## 1. 串行与并发的对比

### 1.1 串行代理（基点分支）

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant Px as pd_proxy
    participant P as P 节点
    participant D as D 节点
    C->>Px: 请求
    Px->>P: ① prefill 请求（max_tokens=1）
    P->>D: KV 页面传输
    P-->>Px: prefill 返回
    Note over Px,D: 返回即表示 KV 已全部到达 D
    Px->>D: ② decode 请求
    D->>D: L1 查询、分配块、加载已到达的 chunk
    D-->>Px: 首个 token
    Px-->>C: 响应
    Note over C,D: 首 token 时延 = 完整的 prefill + D 侧准备 + 首个计算步
```

*图 1　串行代理。decode 请求在 prefill 返回之后才发出，D 侧的准备无法与 P 侧的计算重叠。*

### 1.2 并发代理（本分支）

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant Px as pd_proxy（--concurrent）
    participant P as P 节点
    participant D as D 节点
    C->>Px: 请求
    par prefill 路
        Px->>P: ① prefill 请求
        P->>P: prefill 计算
        P->>D: KV 页面传输
        P-->>Px: prefill 返回（结果只记录日志）
    and decode 路
        Px->>D: ② decode 请求（带 pd_expected）
        D->>D: 登记等待、保留块、发起 L1 取回
        D->>D: 每个调度步检查到达进度
        D->>D: 到达后加载
        D-->>Px: 首个 token
    end
    Px-->>C: 响应
    Note over C,D: D 侧的准备与 P 侧的计算重叠
```

*图 2　并发代理。两路请求同时发出，decoder 依靠请求上的标记得知“将有一次传输”，从而等待而不是立即重算。*

### 1.3 为什么不能只改代理

decoder 依靠请求的 token 推导 chunk key，在到达集合中查找，据此判断传输是否到达。在没有任何 chunk 到达时，它无法区分“传输尚未开始”和“传输不会发生”，基点分支此时的处理是立即本地重算。如果只让代理并发，decoder 会在 P 节点尚未发出任何 chunk 时判定整段缺失并重算，P 节点的 prefill 随之作废。因此代理必须在 decode 请求上留下标记，连接器据此改变行为。

---

## 2. 类图

蓝色为本分支新增的类，橙色为本分支修改的类，绿色为未改动的类。

```mermaid
classDiagram
    direction TB
    class Proxy["pd_proxy<br/>examples/disagg_prefill/pd_proxy.py"]
    class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>connector.py"]
    class Waiter["ExpectedWaiter<br/>expected_wait.py"]
    class Wait["ExpectedWait<br/>expected_wait.py"]
    class Tracer["RequestTracer<br/>trace.py"]
    class Summary["pd_trace_summary.py<br/>examples/disagg_prefill/"]
    class Instr["PDLoadInstruction<br/>pd_engine.py"]
    class Engine["PDEngine<br/>pd_engine.py"]
    class Sender["AscendPDSenderMixin<br/>pd/sender_mixin.py"]
    class Ledger["RequestLedger<br/>mp_pd/ledger.py"]

    class Proxy {
        +concurrent : bool
        +trace_file : str
        -_handle_disagg_request()
        -_prefill_leg_logged()
        -trace_emit()
    }
    class Conn {
        +_pd_wait : ExpectedWaiter
        +_pd_wait_announced : Set
        +_pd_wait_failed : Dict
        +_pd_wait_local : Set
        +_pd_wait_l1_pending : Set
        +_pd_wait_l1_done : Set
        +_pd_wait_pd_done : Set
        +_pd_load_issued_at : Dict
        +_pd_load_timeout : float
        +_trace : RequestTracer
        +_pd_expected_end()
        +_pd_advance_expected_waits()
        +_pd_expected_fail_orders()
        +_pd_release_announced()
        +_pd_stale_load_orders()
        +_pd_reached()
    }
    class Waiter {
        +start_timeout : float
        +stall_timeout : float
        +register(request_id, now, load_end, base)
        +observe(request_id, reached, now) str
        +pop(request_id)
        +request_ids() list
    }
    class Wait {
        +started : float
        +load_end : int
        +base : int
        +reached : int
        +last_progress : float
        +transfer_started : bool
    }
    class Tracer {
        +enabled : bool
        +mark(request_id, name)
        +ms(request_id, start, end) float
        +set(request_id, name, value)
        +set_once(request_id, name, value) bool
        +emit(fields)
        +drop(request_id)
    }
    class Instr {
        +recompute : bool
    }
    class Engine {
        +last_send_timing : dict
    }
    class Sender {
        +last_push_timing : dict
    }

    Proxy ..> Conn : decode 请求携带 pd_expected
    Conn *-- Waiter : scheduler 侧，每进程 1 个
    Waiter "1" *-- "0..*" Wait
    Conn *-- Tracer : 每进程 1 个
    Conn ..> Ledger : 更新 pd_tokens
    Conn ..> Instr : 生成加载指令与重算指令
    Conn ..> Engine : 读取 last_send_timing
    Engine ..> Sender : 读取 last_push_timing
    Summary ..> Tracer : 解析并汇总记录

    style Waiter fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Wait fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Tracer fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Summary fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Conn fill:#FDE6C8,stroke:#C56A0B,color:#111111
    style Proxy fill:#FDE6C8,stroke:#C56A0B,color:#111111
    style Instr fill:#FDE6C8,stroke:#C56A0B,color:#111111
    style Engine fill:#FDE6C8,stroke:#C56A0B,color:#111111
    style Sender fill:#FDE6C8,stroke:#C56A0B,color:#111111
    style Ledger fill:#DFF2E1,stroke:#2E8B57,color:#111111
```

*图 3　类图。实心菱形 = 拥有；虚线箭头 = 使用。*

读图要点：

- **`ExpectedWaiter` 是纯逻辑**，不持有 vLLM 对象和连接器状态，可以在 CPU 上单独测试。连接器只负责把到达进度喂给它，并执行它的决定。
- **`RequestTracer` 关闭时全部方法为空操作**，开启与否不改变任何行为。
- **重算复用加载指令**。`PDLoadInstruction` 增加一个 `recompute` 标记，带标记的指令不搬数据，只让 worker 把请求的块报为失败。worker 收到后的处理见 `connector.py:600`。

---

## 3. decoder 等待一次预告的传输

### 3.1 整体时序

```mermaid
sequenceDiagram
    autonumber
    participant V as vLLM 调度器
    participant DS as D 调度器进程<br/>连接器
    participant DW as D Worker 进程<br/>连接器
    participant P as P 节点

    V->>DS: get_num_new_matched_tokens
    DS->>DS: 登记等待，上报预告范围为外部命中
    V->>DS: update_state_after_alloc
    V->>DS: build_connector_meta
    DS->>DW: 告知等待中的请求；RETRIEVE 指令
    DW->>DW: 提交 L1 取回，记下该请求在等待
    P->>DW: chunk 陆续到达接收缓冲
    loop 每个调度步
        V->>DS: build_connector_meta
        DS->>DS: 检查到达进度
    end
    Note over DS: 到达末端达到预告末端，等待结束
    DS->>DW: 加载指令
    DW->>DW: 加载到达的 chunk
    DW-->>DS: get_finished：PD 与 L1 均完成后放行
    DS-->>V: finished_recving
    V->>DW: 首个计算步
```

*图 4　decoder 侧一次预告等待的时序。*

### 3.2 第一步：查找时登记等待

vLLM 只在分配前调用一次 `get_num_new_matched_tokens`（`connector.py:1046`）。此时 chunk 尚未到达，连接器不能再按“已到达多少”回答，而要回答“将会到达多少”。

```mermaid
flowchart TD
    A["decode 请求到达 D 调度器<br/>get_num_new_matched_tokens"] --> B{"请求带 pd_expected 标记？"}
    B -->|"否"| S["按基点分支的逻辑处理<br/>按已到达的内容决定"]
    B -->|"是"| C{"等待未禁用且 PD 已配置？"}
    C -->|"否"| S
    C -->|"是"| D{"D 侧自身覆盖<br/>已达到预告末端？"}
    D -->|"是"| S
    D -->|"否"| E["起点 = max(L1 命中, APC 命中)<br/>向下对齐到 chunk"]
    E --> F["账本的 pd_tokens 暂记为起点<br/>向 ExpectedWaiter 登记等待"]
    F --> G["向 vLLM 上报外部命中数<br/>= 预告末端 − 已计算 token 数"]
    G --> H["vLLM 保留块，请求进入等待远端 KV 的状态<br/>上游连接器照常发起 L1 取回"]
```

*图 5　查找时的决定（`_pd_expected_end`，`connector.py:1568`）。*

三个要点：

- **预告末端**：prompt 按 chunk 对齐的长度，再与“prompt 长度减一”取小。最后一个 token 始终由 decoder 本地计算。
- **起点取 L1 命中与 APC 命中的较大者**。P 节点可能跳过自己的 L1 命中部分不发送，接收缓冲里的 chunk 不从 token 0 开始，所以只等待起点之后的部分。
- **立即上报外部命中数**，是为了让 vLLM 马上保留块。请求因此提前进入等待状态，L1 取回得以在 P 节点计算期间并行进行。《TTFT 优化分析》当初的提案是让查找返回 `None`、由 vLLM 下一步重查；那样请求不会分配块，L1 取回也无法提前开始。本分支的实现前进了一步。

### 3.3 第二步：每个调度步推进

请求已经分配了块，vLLM 不会再调用它的查找，所以到达进度必须由调度器每步主动检查。检查位于 `build_connector_meta`（`connector.py:911`），调用 `_pd_advance_expected_waits`（`connector.py:1594`）。

```mermaid
flowchart TD
    A["每个调度步<br/>build_connector_meta"] --> B{"有等待中的请求？"}
    B -->|"否"| Z["结束"]
    B -->|"是"| C["用该请求的 token 推导 chunk key<br/>从起点起数连续到达的 chunk"]
    C --> D{"到达末端达到预告末端？"}
    D -->|"是"| E["就绪：账本 pd_tokens 更新为到达末端<br/>随后照常生成加载指令"]
    D -->|"否"| F{"尚无任何 chunk 到达<br/>且已超过 pd_expected_timeout？"}
    F -->|"是"| G["失败：生成重算指令<br/>范围为本请求预告的区间"]
    F -->|"否"| H{"已有 chunk 到达<br/>且超过 pd_expected_stall_timeout 无进展？"}
    H -->|"是"| G
    H -->|"否"| W["继续等待：本步不生成加载指令<br/>下一步再检查"]
```

*图 6　每步推进的决定（`ExpectedWaiter.observe`，`expected_wait.py:81`）。*

| 结果 | 条件 | 后续动作 |
| :-- | :-- | :-- |
| 就绪 | 到达末端不小于预告末端 | 更新账本；加载指令由原有逻辑生成（`connector.py:1827`） |
| 继续等待 | 未就绪且未超时 | 本步不生成加载指令 |
| 失败 | 等待首个 chunk 超过 30 秒，或开始到达后 10 秒无进展 | `_pd_expected_fail_orders` 生成一条重算指令（`connector.py:1650`） |

等待中的请求不生成加载指令（`connector.py:1847`）。重复登记保留第一次的开始时间，vLLM 再次查找同一请求时不会重新获得等待预算。

### 3.4 第三步：worker 放行

带标记的请求有一个新的风险：它的 L1 取回可能先于 PD 传输完成。上游连接器会把“L1 取回完成”作为 `finished_recving` 上报，vLLM 收到后即认为可以计算，而此时预告范围内的块还是空的。因此 worker 侧改为：**对带标记的请求，PD 加载和 L1 取回都完成后才放行。**

```mermaid
flowchart TD
    A["worker 的 get_finished"] --> B["得到上游连接器的 recving 集合"]
    B --> C{"本进程有带标记的请求？"}
    C -->|"否"| K["recving 原样返回"]
    C -->|"是"| D["recving 中的带标记请求：<br/>记为 L1 取回完成，并从 recving 移除"]
    D --> E{"该请求的 PD 加载已完成？"}
    E -->|"否"| W["本步不放行"]
    E -->|"是"| F{"有 L1 取回尚未完成？"}
    F -->|"是"| W
    F -->|"否"| G["放行：加入 recving<br/>每个请求至多一次，随后清理 worker 侧状态"]
```

*图 7　worker 侧的放行逻辑（`_pd_release_announced`，`connector.py:757`）。*

配套的两处改动：

- 调度器通过 `metadata.pd_wait_requests` 告诉 worker 哪些请求在等待，每个请求只告知一次（`connector.py:951-955`）。worker 在 `start_load_kv` 中把它们记入 `_pd_wait_local`（`connector.py:558`）。
- `_pd_note_load_done` 对带标记的请求只记录“PD 加载完成”，不再直接加入放行集合（`connector.py:671`）。

### 3.5 重算指令

失败和兜底都通过同一种指令完成：`PDLoadInstruction` 带 `recompute=True`。worker 收到后不搬运数据，而是把请求的块标记为加载失败并记为加载完成（`connector.py:600`），由 vLLM 重算这些块。

| 来源 | 范围 | 失败的块 |
| :-- | :-- | :-- |
| 等待超时 | 预告的区间 | 覆盖该区间的块 |
| 加载指令未被确认 | 空范围 | 请求的全部块 |

---

## 4. 健壮性修复

| 提交 | 问题 | 处理 | 位置 |
| :-- | :-- | :-- | :-- |
| `a42f776` | 请求等待异步 L1 加载时，有的调度步不会把该请求下发给 worker。这些步骤仍然生成了发送指令并推进了发货单的 `sent_end`，但指令随步骤一起被丢弃，对应区间的 KV 永远不会发送 | 只在本步调度了该请求时才生成发送指令 | `connector.py:1402` |
| `787ed0d` | 遍历到达集合时固定从 L1 命中位置开始。decoder 的 APC 命中更长，或起点处的 chunk 尚未到达时，判断不准确 | 从 max(L1 命中, APC 命中) 所在的 chunk 开始数连续到达的 chunk；起点处的 chunk 未到达则结果为 0 | `connector.py:1544` |
| `8b8d2a9` | 加载指令只下发一次。如果 worker 从未执行它，就没有任何上报，请求永久停在等待远端 KV 的状态 | 加载指令下发后 10 秒内没有 worker 上报、没有确认落地、请求也未被调度，则重发一条重算指令 | `connector.py:1881` |
| `c735e99` | 请求在传输或 L1 取回进行中结束或被中止后，worker 仍会报告它接收完成，此时 vLLM 的请求表中已经没有它，会触发断言 | 在原有过滤（已开始计算的请求）之外，再丢弃 vLLM 已不再持有的请求的上报。判断依据是请求是否还有上游的 tracker | `connector.py:959` |

加载指令未被确认时的处理流程：

```mermaid
flowchart LR
    A["下发加载指令<br/>记下下发时间"] --> B{"pd_load_timeout 内出现<br/>worker 上报、确认落地或请求被调度？"}
    B -->|"是"| C["结束计时"]
    B -->|"否，已超时"| D["重发重算指令<br/>范围为空"]
    D --> E["worker 把请求的全部块标记为失败<br/>并记为加载完成"]
    E --> F["vLLM 重算这些块"]
```

*图 8　加载指令未被确认时的兜底（`_pd_stale_load_orders`）。*

---

## 5. 时延追踪

### 5.1 开关与输出

| 配置项 | 默认值 | 作用 |
| :-- | :-- | :-- |
| `pd_trace` | `False` | 开启后各进程输出 `PDTRACE` 记录；关闭时所有追踪方法为空操作 |
| `pd_trace_file` | 空 | 记录追加写入该文件；为空时写入引擎日志 |

每个进程启动时向文件写入一条 `kind=start` 记录，文件只追加不截断。文件打不开或写入失败时，记录改写入引擎日志，追踪不会影响引擎运行。

### 5.2 记录的种类

| 进程 | 角色 | 记录 | 内容 |
| :-- | :-- | :-- | :-- |
| P 调度器 | sched | `request` | L1 查询、到分配的等待、L1 取回等待、排队、计算到响应、总时延 |
| D 调度器 | sched | `request` | L1 查询、到分配的等待、等待 KV 加载、排队、首个计算步、首 token 时延，以及账本的 APC、L1、PD 三段长度 |
| P / D worker | worker | `l1_retrieve_submit`、`l1_retrieve_done` | 提交 L1 取回的耗时；从提交到上游报告完成 |
| P / D worker | worker | `l1_store_submit` | 提交 L1 存储的耗时 |
| P worker | worker | `pd_send` | 整个发送的耗时，以及聚合、远端分配握手、网络写入三段的耗时 |
| D worker | worker | `pd_load` | 加载的耗时、chunk 数、token 数、落地末端 |
| 代理 | proxy | `first_chunk`、`done` | prefill 路耗时、decoder 首 chunk 的延迟、总耗时 |

### 5.3 使用约束

- 每个进程只在自己内部做时间相减，不同进程、不同节点的记录不按时间拼接。
- P 和 D 对同一个请求使用不同的引擎请求 ID，汇总时按阶段统计，不跨节点关联。
- decoder 的请求记录在该请求首个计算步的输出被处理时写出，每个请求只写一次。

### 5.4 汇总

`examples/disagg_prefill/pd_trace_summary.py` 读取一个或多个日志文件，按进程侧、角色、记录种类分组，输出每个耗时字段的样本数、平均值、p50、p90 和最大值。

```bash
python pd_trace_summary.py p.trace d.trace proxy.trace
cat d.log | python pd_trace_summary.py --by-rank
```

`--by-rank` 让各个 TP rank 的记录分开统计，不加时合并。

---

## 6. 配置项与启动方式

| 键 | 默认值 | 作用 |
| :-- | :-- | :-- |
| `pd_expected_timeout` | `30.0` | 等待首个 chunk 的上限（秒）。P 节点需要先完成 prefill，这段时间可能较长。设为 0 关闭等待，此时按已到达的内容决定，与串行代理一致 |
| `pd_expected_stall_timeout` | `10.0` | 已有 chunk 到达后，无进展的上限（秒） |
| `pd_load_timeout` | `10.0` | 加载指令下发后未被确认的上限（秒）。设为 0 关闭 |
| `pd_trace` | `False` | 是否开启时延追踪 |
| `pd_trace_file` | 空 | 追踪记录的输出文件 |

以上键放在 `kv_connector_extra_config` 中。代理的新参数：

```bash
python pd_proxy.py --concurrent --trace-file proxy.trace \
    --prefiller-hosts <P 的地址> --prefiller-ports 8100 \
    --decoder-hosts <D 的地址> --decoder-ports 8200
```

不带 `--concurrent` 时代理的行为与基点分支一致。

---

## 7. 测试

| 文件 | 用例数 | 覆盖 |
| :-- | :-: | :-- |
| `tests/v1/test_pd_expected_wait.py` | 11 | 无到达、部分到达、到达不回退、达到或超过预告末端即就绪、两种超时的计时起点、就绪后不再判失败、重复登记、成员查询、未登记的请求不被持有 |
| `tests/v1/test_pd_trace.py` | 19 | 关闭时不保留任何数据、时间戳只在本进程内测量、同名标记只记第一次、缺失标记时不给出时长、记录的格式与解析、分组统计、按 rank 统计、输出到文件或日志、文件不可用时回退 |

两个被测模块都不依赖 vLLM 和 lmcache，用例在 CPU 上运行。本机未安装 lmcache，用例尚未在本地执行（待确认）。

---

## 8. 与基点分支的差异

| 方面 | `mp-pd-dev` | `mp-pd-dev-concurrent` |
| :-- | :-- | :-- |
| 代理发送方式 | prefill 返回后发 decode | 可选同时发送，decode 请求带 `pd_expected` |
| decode 请求何时到达 D | KV 已全部到达之后 | P 节点计算期间 |
| D 侧等待的依据 | 已到达的 chunk | 请求上的标记，加上每步检查的到达进度 |
| D 侧 L1 取回 | decode 请求到达后开始 | 与 P 节点的 prefill 重叠 |
| 等待超时 | `pd_pending_timeout` 3 秒 | 等待首个 chunk 30 秒，之后无进展 10 秒 |
| 加载指令未被确认 | 请求一直等待 | 10 秒后转为本地重算 |
| 发送指令的生成 | 每个调度步 | 只在本步调度了该请求时 |
| 到达集合的遍历起点 | L1 命中位置 | max(L1 命中, APC 命中) |
| 时延追踪 | 无 | `pd_trace`，覆盖调度器、worker 和代理 |

---

## 9. 注意事项与待确认事项

- **性能收益尚未量化**（待确认）。并发代理缩短的是 D 侧准备与 P 侧计算之间的串行段，收益取决于 prefill 时长和 D 侧准备时长。第 5 节的追踪工具即为量化这一收益而加入，建议在节点上对比两种代理方式下 decoder 的 `kv_load_wait_ms`、`queue_ms`、`ttft_ms`，以及代理的 `decode_first_ms`。
- **prefill 失败时的等待变长**。串行方式下 prefill 失败后 decode 请求不会发出；并发方式下 decode 请求已经到达 decoder，需要等到 `pd_expected_timeout` 才转为重算。该值应与代理的 prefill 超时统筹设置。
- **带标记的请求依赖调度器与 worker 之间的新字段**。`metadata.pd_wait_requests` 是在 scheduler 进程的 metadata 对象上动态添加的属性【推断：依赖上游 metadata 类允许动态添加属性】。
- **重算路径沿用块级的失败上报**。worker 通过 `get_block_ids_with_load_errors` 上报失败块。若所用 vLLM 版本对多 KV 组模型禁止这一路径（要求改为按请求上报），该限制同样适用于这里的重算指令，合并前需核对。
- **设计文档未同步**。`docs/mp_mode/mp_pd_dev_port.md` 在本分支上没有更新，仍描述串行代理。
- **本地文件**。工作区中有一个未纳入版本控制的 `lmcache_ascend/c_ops.py`，文件头注明它只是编译算子的本地占位文件，不应提交。
