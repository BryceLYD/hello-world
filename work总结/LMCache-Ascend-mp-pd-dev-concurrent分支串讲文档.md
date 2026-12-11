# LMCache-Ascend `mp-pd-dev-concurrent` 分支串讲文档（类图版）

> **仓库**：`LMCache-Ascend`
> **分支**：`mp-pd-dev-concurrent` @ `4416b1f`　**基点**：`mp-pd-dev` @ `5d0831f`（其基点为 `origin/main` @ `bd67db0`）
> **范围**：相对 `mp-pd-dev` 为 10 个提交，10 个文件，+1871 / −66；相对 `origin/main` 共 17 个提交，51 个文件，+11709 / −1686
> **整理日期**：2026-12-11　**文中行号**：均对应分支头 `4416b1f`
> **配套材料**：《LMCache-Ascend-mp-pd-dev-concurrent 分支完整代码流程串讲》（按阶段逐步走读代码的并发代理流程）；《LMCache-Ascend-mp-pd-dev 分支串讲文档》；基点分支的设计文档 `docs/mp_mode/mp_pd_dev_port.md`（本分支未更新）

**阅读约定**

- `文件:行号` 均对应分支 `4416b1f` 上的实际位置。只写 `:行号` 时，指同一句或同一表中最近出现的那个文件。
- 标记约定：无标记 = 代码或提交说明中明确记载；**【推断】** = 由代码阅读得出、尚未在节点上验证；**（待确认）** = 需补充节点上的验证结果或数据。
- 每节开头的 **定位** 说明本节内容在类图中的位置。整体组织遵循：**整体 → 局部，静态 → 动态，图 → 代码**。
- 全文 24 张图均为 Mermaid 图（9 张类图、7 张时序图、8 张流程图），已在 Mermaid v10 和 v11 下逐张验证可正常渲染。
- 本文是 `mp-pd-dev` 串讲文档在本分支上的对应版本，覆盖全部 17 个提交。前 7 个提交的设计与该文档一致，行号已按本分支头重新核对；后 10 个提交的内容集中在 §1.4、§3.1 至 §3.4、§4.1、§4.3、§4.8、§4.9、§5.6 至 §5.9。

---

## 0. 概述

### 0.1 概要

1. **背景**：上游 lmcache dev 删除了进程内 v1 运行时，原有的 PD 直传实现依赖该运行时，无法继续使用。基点分支 `mp-pd-dev` 以冻结快照的方式解决了这个问题，并实现了 MP + PD 一体化连接器。
2. **基点分支遗留的问题**：《TTFT 优化分析》指出，代理先发 prefill 请求、等它返回后才发 decode 请求，decoder 侧的全部准备工作因此排在 prefill 完成之后，首 token 时延中含有一段纯串行的开销。
3. **主要工作**：本分支在基点之上完成三项工作。
   - **并发代理**：代理同时发出 prefill 和 decode 两路请求，decode 请求携带 `pd_expected` 标记。decoder 凭该标记登记一次等待，在 vLLM 中提前分配块、提前发起 L1 取回，并在每个调度步检查 KV 的到达进度，到达后再加载和放行。
   - **健壮性修复**：修正发送指令的生成条件、到达集合的遍历起点和 `finished_recving` 的过滤条件；为始终未被确认的加载指令增加超时兜底。
   - **时延追踪**：`pd_trace` 开关，按请求记录 PD 关键路径上各阶段的耗时，并提供汇总工具。
4. **现状**：上述改动均已完成实现并附有单元测试；并发代理带来的性能收益尚未在节点上量化（待确认）。

### 0.2 关键数字

| 数字 | 含义 |
| :-- | :-- |
| **17** | 17 个提交：基点分支的 7 个，加本分支的 10 个（1 个并发代理特性、4 个健壮性修复、5 个时延追踪） |
| **3** | 3 类代码并存：lmcache dev 活代码 / `lmcache_v056` 冻结快照 / 本仓库自研代码 |
| **2 + 1** | 2 条路径（L1、PD），由 1 个账本（`RequestLedger`）统一合并 |
| **2 + 2** | 入口代理的 2 种工作方式（串行、并发）；decoder 等待 KV 的 2 个上限（等待首个 chunk 30 秒，开始到达后无进展 10 秒） |

### 0.3 建议时间分配

| 环节 | 60 分钟版 | 30 分钟版 |
| :-- | --: | --: |
| 背景与 17 个提交概览 | 6 | 3 |
| 代码构成、IP 线处理与继承主干（图 2、图 9、图 12） | 5 | 3 |
| 类图详解：连接器、账本与等待策略、后端 Mixin（图 4、图 5、图 7） | 12 | 6 |
| 时序：单个请求的端到端流程（图 13 → 14 → 15 → 20） | 15 | 8 |
| 代码走读：ledger、expected_wait、union walk、execute_pd_load | 10 | 4 |
| 健壮性修复与时延追踪 | 5 | 2 |
| 设计决策与注意事项 | 4 | 2 |
| Q&A | 3 | 2 |

### 0.4 前提与说明

- 代码基线：`origin/main..mp-pd-dev-concurrent` 共 17 个提交，分支头为 `4416b1f`。
- 上游基线：设计文档记录的验证基线为 lmcache dev @ `61faa902`（2026-11-16）；dev 更新频繁（每日数十个提交），部署前需确认基线未变化。
- 单元测试需在部署节点执行（Windows 工作站未安装 lmcache，详见 §10）。
- 并发代理的性能收益以节点实测结果为准（待确认）；基点分支记录的性能数据不适用于本分支。

---

## 1. 分支概述

### 1.1 术语说明

| 名词 | 说明 |
| :-- | :-- |
| **PD 分离** | P 节点（prefiller）计算 prompt 的 KV，D 节点（decoder）逐 token 生成；P 节点计算得到的 KV 需传输至 D 节点，D 节点方可避免重复计算 |
| **MP 模式** | LMCache 的多进程部署方式：KV 缓存由独立的 `lmcache server` 进程管理，vLLM 通过 `LMCacheMPConnector` 接入。本文中的"L1"指该服务器 |
| **本分支的目标** | 使 vLLM 的单个连接器**同时**具备 L1 缓存能力与 P→D 直传能力，直传使用昇腾的 hccl / hixl / mooncake 通道 |
| **串行代理 / 并发代理** | 入口代理的两种工作方式。串行：prefill 请求返回后再发 decode 请求。并发（`--concurrent`）：两路请求同时发出，decode 请求携带 `pd_expected` 标记 |
| **预告（`pd_expected`）** | 并发代理写入 decode 请求 `kv_transfer_params` 的标记，含义是“这个请求将有一次 P 到 D 的 KV 传输，请等待它到达” |

### 1.2 分支背景

原有的 PD 直传实现构建于 lmcache **v0.5.6** 的进程内运行时之上，继承 `lmcache/v1/storage_backend/pd_backend.py` 中的 `PDBackend`。此后上游发生以下变化：

1. 上游 dev 将整个进程内 v1 运行时迁移至 `lmcache/inprocess/`（v0.5.7），随后**整体删除**（#6254）：`pd_backend`、`metadata`、`token_database`、GPU 连接器实现、传输通道基类均已不存在。
2. dev **没有原生的 P→D 直传**（其支持的 disagg 路径为经共享 MP server 中转，且仅支持 1p1d），没有可直接迁移的目标。
3. dev 是上游 lmcache-ascend `main` 持续跟踪的版本（nightly 910B3 CI），也是唯一包含 hybrid 模型所需 mamba 布局修复（#5702）的版本。

综上：继续停留在 v0.5.6 不可行；从头重写则会舍弃一套经过压力测试的实现。基点分支选择的技术路线是——**冻结已删除的模块，将仅迁移了路径的模块指向新位置**。这是整个分支全部设计决策的出发点。

### 1.3 十七个提交概览

| # | 提交 | 主题 | 规模 | 说明 |
| :-: | :-- | :-- | :-- | :-- |
| 1 | `9f695f7` | Vendor | 13 文件 +3673 | 将已删除的 v0.5.6 模块复制至 `lmcache_v056/`，仅修改 import |
| 2 | `967220a` | Refactor | 18 文件 +134 / −1601 | 现有 PD/NPU 代码的 import 迁移至冻结快照与 dev 新路径；移除进程内专用的连接器家族与存储管理器 |
| 3 | `450ebc1` | Feature | 3 文件 +750 / −2 | 新增 Mooncake TE 通道 |
| 4 | `b13955f` | Feature | 4 文件 +290 / −39 | PD 后端扩展为传输层：push/pull、背压、熔断、alloc 消息携带 token 上下文、CPU+NPU 双分配器 |
| 5 | `9970e06` | Feature | 8 文件 +2522 / −14 | 对 vLLM 的入口：连接器 + 账本 + PD 引擎 + 入口代理 |
| 6 | `ceb3484` | Feature | 10 文件 +2338 / −115 | 多组 KV 传输（hybrid Mamba、MLA/DSA）+ 调度器侧 `finished_recving` 过滤 |
| 7 | `5d0831f` | Docs | 3 文件 +282 | 设计文档 + 文档守卫测试 |
| 8 | `a42f776` | Fix | 1 文件 +15 / −2 | 只在本步调度了该请求的步骤生成发送指令 |
| 9 | `787ed0d` | Robustness | 1 文件 +24 / −18 | 到达集合从 decoder 自身覆盖点（L1 与 APC 命中的较大者）开始遍历 |
| 10 | `02200b1` | Diagnostics | 2 文件 +34 / −1 | 追踪 decoder 的 PD 接收流水线 |
| 11 | `8b8d2a9` | Fix | 2 文件 +93 | 加载指令始终未被确认时，请求转为本地重算 |
| 12 | `27643da` | Diagnostics | 7 文件 +789 / −1 | 追踪每个请求在 PD 关键路径上的时延 |
| 13 | `4fd560c` | Diagnostics | 5 文件 +272 / −113 | 追踪记录可写入 `pd_trace_file` 指定的文件 |
| 14 | `b697da9` | Diagnostics | 1 文件 +9 / −1 | decoder 的请求追踪记录只写一次 |
| 15 | `c735e99` | Fix | 1 文件 +36 / −21 | 丢弃 vLLM 已不再持有的请求的 `finished_recving` |
| 16 | `5201b10` | Feature | 4 文件 +570 / −31 | decoder 等待已预告的 PD 传输；代理支持 `--concurrent` |
| 17 | `4416b1f` | Diagnostics | 6 文件 +163 / −12 | 追踪预告等待的起止，以及并发代理的 prefill 路耗时 |

前 7 个提交构成基点分支：2 个基础调整不改变运行行为，4 个功能提交自底向上构建功能，1 个文档提交。后 10 个提交是本分支的增量：第 8 至 15 个提交为健壮性修复和时延追踪，第 16 个提交实现并发代理，最后一个提交补充与并发代理相关的追踪记录。按时间看，追踪工作先于并发代理完成，因此追踪工具可以直接用来量化并发代理的收益。

### 1.4 部署上下文

**定位**：本节为全文的总览图，后续各张类图均为其局部展开。

```mermaid
flowchart LR
    Client["客户端"] --> Proxy["pd_proxy.py<br/>入口代理 · 独立 venv"]
    subgraph PProc["P 节点 · vLLM · kv_producer"]
        PS["Scheduler 进程<br/>connector scheduler 侧"]
        PW["Worker 进程<br/>connector worker 半边 + PDEngine"]
        PS -->|"metadata.pd_send_instructions"| PW
    end
    subgraph DProc["D 节点 · vLLM · kv_consumer"]
        DS["Scheduler 进程<br/>connector scheduler 侧 + 账本"]
        DW["Worker 进程<br/>connector worker 半边 + PDEngine"]
        DS -->|"pd_load_instructions + STORE 指令"| DW
        DW -->|"MPPDWorkerMetadata"| DS
    end
    Proxy -->|"① prefill 请求 max_tokens=1"| PS
    Proxy -->|"② decode 请求原样转发<br/>并发时带 pd_expected 标记"| DS
    PW ==>|"KV 页面直传<br/>hccl / hixl / mooncake"| DW
    Srv["lmcache server<br/>独立进程 · L1"]
    PS -.->|"lookup"| Srv
    PW -.->|"store"| Srv
    DS -.->|"lookup"| Srv
    DW -.->|"store（store-through）"| Srv

    classDef px fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    classDef dx fill:#FDE6C8,stroke:#C56A0B,color:#111111
    classDef sx fill:#DFF2E1,stroke:#2E8B57,color:#111111
    class PS,PW px
    class DS,DW dx
    class Srv sx
```

*图 1　部署上下文。同一个连接器类在 4 个进程里各有一个实例，彼此不共享内存，只靠 vLLM 下发的 metadata 和上报的 worker meta 通信。*

三个要点：

1. **连接器跨进程**：`LMCacheAscendMPPDConnectorV1Dynamic` 在 scheduler 进程和 worker 进程各有一个实例，分工不同。`PDEngine` 仅存在于 worker 侧，账本仅存在于 scheduler 侧。
2. **数据面与控制面分离**：KV 页面经通道直传（图中最粗的箭头）；传输对象与范围经 vLLM 的 metadata 下发；alloc 握手经 ZMQ 完成。
3. **入口代理的两种工作方式**：默认是串行方式，先发送 prefill 请求（`max_tokens=1`，输出丢弃），返回后再发送 decode 请求；prefill 请求失败或超时只记录日志，D 节点将自行重算，服务不中断。加上 `--concurrent` 后两路请求同时发出，decode 请求带 `pd_expected` 标记，由 decoder 自己等待 KV 传输（§4.8）；代理在两路请求都结束后才向客户端返回响应。\n\n### 1.5 粒度单位：token、block、chunk、页与缓冲区

本分支涉及四个长度单位和三块内存区域，分别属于不同的系统。

**四个单位，从小到大：**

| 单位 | 所属系统 | 大小 | 含义 |
| :-- | :-- | :-- | :-- |
| token | 模型 | 1 | 输入的基本单位。每个 token 在每一层对应一对 K、V 向量 |
| block（块） | vLLM | `block_size` 个 token（示例 128） | vLLM 分页池的分配单位。一个请求的块分散在池中，通过块表索引 |
| chunk | LMCache / PD | `chunk_size` 个 token（示例 256） | 传输与命中的单位，以 chunk key 命名 |
| 页（page） | PD 传输缓冲 | 恰好容纳一个 chunk 的全部层（示例 36 MB） | 传输缓冲的分配单位，也是 RDMA 的传输单位 |

换算关系：一个 chunk 等于 `chunk_size / block_size` 个 block（示例为 2 个）；一页等于一个 chunk。chunk 的边界是固定算术，第 `pos` 个 token 属于第 `pos // chunk_size` 个 chunk；block 的位置则由块表决定，不连续。

**三块内存区域：**

| 内存区域 | 所属 | 内部划分 | 存放内容 |
| :-- | :-- | :-- | :-- |
| vLLM 分页池 | vLLM | block | 服务期间的 KV。按请求分配，可被前缀缓存共享 |
| PD 传输缓冲 | `AscendPDBackend` | 页 | 待发送或已到达待加载的 chunk，向传输通道注册 |
| lmcache server L1 | lmcache server | server chunk | 持久化的 KV 缓存 |

PD 直传的核心动作，就是在前两块内存之间搬运：P 侧把分散在分页池各块中的 KV **聚合**到连续的页，整页传给 D；D 侧再按自己的块表把页里的内容**写回**分页池。

```text
P 侧 vLLM 分页池（按块，块可分散）          PD 传输缓冲（按页，一页一个 chunk）
 每层一张量 [块数, 128, 8, 128]
   块 17 → token   0..127  ┐
   块 42 → token 128..255  ┘─ 聚合 ─▶ 页 5：[2, 36, 256, 1024]，即 K0 的全部层
   块  3 → token 256..383  ┐
   块 88 → token 384..511  ┘─ 聚合 ─▶ 页 9：[2, 36, 256, 1024]，即 K1 的全部层
                                             │  RDMA，整页 36 MB
                                             ▼
                                  D 侧 PD 传输缓冲：页 12、页 13
                                             │  写回（D 侧块表）
                                             ▼
                                  D 侧 vLLM 分页池：块 61、7、22、90
```

**三个换算公式：**

| 问题 | 公式 | 位置 |
| :-- | :-- | :-- |
| token 属于哪个 chunk | `pos // chunk_size` | `token_database` |
| token 在分页池中的槽位 | `block_ids[pos // block_size] * block_size + pos % block_size` | `pd_engine.py:793` |
| 页的地址 | `缓冲基址 + 页号 × 页大小` | `buffer_config.py:91` |

**各参数的来源：**

| 参数 | 来源 |
| :-- | :-- |
| `block_size` | vLLM 配置 `cache_config.block_size`（`connector.py:1445`） |
| `chunk_size` | `kv_connector_extra_config`，默认 256（`pd_engine.py:448`） |
| 页大小 | 所有 KV 组的形状与 dtype 求和，`get_size_bytes`（`backend.py:226`） |
| 页数 | `pd_buffer_size // 页大小`（`backend.py:231-234`） |

示例数值：每个 token 每层 K、V 各 8 × 128 × 2 字节 = 2 KB，合计 4 KB；36 层共 144 KB。一个 block（128 token）为 18 MB，一个 chunk（256 token）即一页为 36 MB；`pd_buffer_size` 为 2 GB 时约容纳 55 页。

**四条约束：**

- 发送范围不能超出已分配的块：`end = min(end, len(block_ids) * block_size)`（`connector.py:1493`）。
- PD chunk 必须整除 server chunk，否则账本分段与 L1 查询边界无法对齐（`connector.py:293`）。
- 尾部不满一个 chunk 时，仍按整页分配，仅有效部分的形状收窄。
- 混合模型的一页由注意力切片与状态槽两部分组成，其中状态槽仅在一批页的最后一页有效。

---

## 2. 代码构成

### 2.1 三类代码与图例

| 类别 | 含义 | 规则 | 本文类图配色 |
| :-- | :-- | :-- | :-- |
| **lmcache dev 活代码（MP 线）** | 仅迁移了路径的模块（`common.kv_format`、`common.token_hasher`、`client.transport` 等） | 从新路径 import，**不冻结副本** | 绿色 |
| **本分支新增** | 本分支新开发的代码（连接器、PD 引擎、账本、几何、等待策略、时延追踪、Mooncake 通道） | 基于 dev API 实现 | 蓝色 |
| **IP 线死代码 · 冻结拷贝** | LMCache 已删除、但 PD 协议仍依赖的 v0.5.6 模块 | 置于 `lmcache_ascend/v1/lmcache_v056/`，行为不变 | 灰色虚线框 |
| **IP 线死代码 · 接管** | LMCache-Ascend 的进程内代码，PD 路径仍需使用（PD 后端、传输通道、NPU 连接器） | 保留并修改 import，后续由本仓库自行维护。**该部分代码仅因 PD 路径依赖而保留** | 灰色虚线框；本分支修改过的加红色边框 |
| **IP 线死代码 · 应删除** | 上游进程内代码：已停止维护，在 dev 上 import 即报错 | 不再使用。本分支已删除一部分，另有 21 个文件约 1 万行尚未删除（§3.9） | 灰色虚线框 |

类图配色共 3 种，外加 1 个标记：蓝色 = 本分支新增；绿色 = 上游仍在维护、本分支未改动的代码（lmcache dev 和 vLLM）；灰色虚线框 = IP 线死代码（冻结拷贝、接管、应删除均在此列）。灰色虚线框加红色边框 = 其中本分支修改过的类。

**灰色虚线框的含义：这部分代码上游已不再维护，仅因 PD 路径依赖而保留；不再使用的部分应予删除。**

"IP 线"指上游 LMCache-Ascend 的进程内（In-Process）代码线。它与仍在维护的 MP 线相互独立，§3.9 以一张图说明其处理方式。

冻结快照的四条规则（见 `lmcache_v056/__init__.py`）：

1. 每个文件从 v0.5.6 tag 原样拷贝，**只改 import 路径**。
2. 冻结副本里不加新功能；新代码面向 dev API 写。
3. dev 提供某个模块的原生替代时，**换回 fork import 并在同一次改动中删除冻结副本**——此为退出机制。
4. 文件裁剪至本仓库运行时实际使用的部分，被裁剪的类列于文件头。

### 2.2 包结构

```mermaid
flowchart LR
    subgraph LIVE["① lmcache dev · 活代码（只 import，不冻结）"]
        L1["integration.vllm<br/>LMCacheMPConnector / MP metadata / LoadStoreOp"]
        L2["v1.common<br/>kv_format · token_hasher · token_codec · group_view"]
        L3["v1.client.transport<br/>RequestClientFactory"]
        L4["v1.distributed.api<br/>ObjectKey / MemoryLayoutDesc"]
        L5["v1.memory_management<br/>MemoryObj / MemoryFormat / TensorMemoryObj"]
    end
    subgraph FROZEN["② lmcache_ascend/v1/lmcache_v056 · 冻结快照"]
        F1["pd_backend.py<br/>PDBackend / PDConfig / Alloc 消息"]
        F2["channel_abstract.py + transfer_utils.py<br/>通道基类 + 握手消息"]
        F3["cache_key.py / token_database.py / metadata.py<br/>CacheEngineKey / ChunkedTokenDatabase / LMCacheMetadata"]
        F4["paged_*_allocator.py<br/>分页内存分配器"]
        F5["gpu_connectors.py + gpu_connector_utils.py<br/>VLLMPagedMemGPUConnectorV2"]
        F6["abstract_backend.py / observability.py<br/>空存根"]
    end
    subgraph FORK["③ fork 自研（新增 / 修改 / 既有）"]
        K1["v1.mp_pd<br/>ledger.py / group_geometry.py<br/>expected_wait.py / trace.py"]
        K2["v1.storage_backend.pd<br/>backend / sender_mixin / receiver_mixin / messages"]
        K3["v1.transfer_channel<br/>base / hccl / hixl / mooncake"]
        K4["v1.npu_connector<br/>VLLMPagedMemNPUConnectorV2"]
        K5["integration.vllm<br/>pd_engine.py / lmcache_ascend_mp_pd_connector.py"]
        K6["examples/disagg_prefill<br/>pd_proxy.py / pd_trace_summary.py"]
    end
    K5 --> K1
    K5 --> K2
    K5 --> K4
    K5 --> K3
    K2 --> K3
    K2 --> F1
    K2 --> F3
    K2 --> F4
    K3 --> F2
    K4 --> F5
    K5 --> L1
    K5 --> L2
    K5 --> L4
    F5 --> L2
    F3 --> L5
```

*图 2　包结构。箭头是 import 方向（从使用方指向被使用方）。*

其中 ① 随上游演进，② 保持不变，③ 由本仓库维护。相对基点分支，③ 中新增了 `expected_wait.py`（等待策略）和 `trace.py`（时延追踪）两个模块，它们只依赖 Python 标准库；`pd_trace_summary.py` 是读取追踪记录的汇总工具。

### 2.3 import 迁移表

| v0.5.6 的 import | 现在 |
| :-- | :-- |
| `lmcache.v1.storage_backend.pd_backend` | `lmcache_ascend.v1.lmcache_v056.pd_backend`（冻结） |
| `lmcache.v1.metadata` / `token_database` | `lmcache_ascend.v1.lmcache_v056.*`（冻结） |
| `lmcache.utils.CacheEngineKey` | `lmcache_v056.cache_key`（冻结；dev 换成了 `ObjectKey` 哈希） |
| `lmcache.v1.transfer_channel.abstract` / `transfer_utils` | `lmcache_v056.channel_abstract` / `transfer_utils`（冻结） |
| `lmcache.v1.gpu_connector.gpu_connectors` / `.utils` | `lmcache_v056.gpu_connectors` / `gpu_connector_utils`（冻结） |
| `lmcache.v1.memory_allocators.paged_cpu_gpu_…` | `lmcache_v056.paged_cpu_gpu_memory_allocator`（冻结） |
| `lmcache.v1.multiprocess.token_hasher` | `lmcache.v1.common.token_hasher`（dev 活代码） |
| `…multiprocess.transport.factory.RequestClientFactory` | `lmcache.v1.client.transport.factory`（dev 活代码） |
| `lmcache.v1.gpu_connector.kv_format.*` | `lmcache.v1.common.kv_format.*`（dev 活代码） |
| `lmcache.v1.rpc_utils.get_zmq_context / get_zmq_socket` | `lmcache_ascend.v1.rpc_utils`（本仓库，自 v0.5.6 原样迁入） |
| `lmcache.v1.config.LMCacheEngineConfig` | 不再使用，改为鸭子类型的 `SimpleNamespace` 配置适配层 |

---

## 3. 类图（静态结构）

### 3.1 总览类图

**定位**：本节建立整体结构，后续各张局部类图均可在此找到对应位置。

```mermaid
classDiagram
    direction TB
    namespace 连接器与PD引擎 {
        class vLLM["vLLM 引擎<br/>分 Scheduler 进程和 Worker 进程"]
        class MPC["LMCacheMPConnector<br/>上游的连接器，单MP"]
        class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>新连接器，MP+PD"]
        class Ledger["RequestLedger<br/>每请求一个账本实例，记录 KV 来源"]
        class Engine["PDEngine<br/>装配 PD 路径，负责收发"]
    }
    class Geo["KVGroupGeometry<br/>一个 KV 组的形状"]
    class NPU["VLLMPagedMemNPUConnectorV2<br/>在分页 KV 池与传输页之间拷贝数据"]
    class Backend["AscendPDBackend<br/>分配页、去重、发起传输"]
    class Oracle["L1QueryOracle<br/>查询 chunk 是否在 L1 中"]
    class BTC["BaseTransferChannel<br/>IP 线 · 冻结的 v0.5.6 通道基类"]
    class BMBC["BaseMultiBufferChannel<br/>三种通道的公共父类"]
    class HC["HcclChannel<br/>IP 线 · 未修改"]
    class HX["HixlChannel<br/>IP 线 · 未修改"]
    class MC["MooncakeChannel"]
    class Srv["lmcache server<br/>独立进程"]
    class Waiter["ExpectedWaiter<br/>登记并推进每个请求对 KV 传输的等待"]
    class Tracer["RequestTracer<br/>按请求记录时间戳，输出追踪记录"]
    class Proxy["pd_proxy<br/>入口代理：串行或并发"]

    vLLM ..> MPC : 动态加载 kv_connector
    vLLM ..> Conn : 动态加载 kv_connector
    MPC <|-- Conn : 继承
    Conn *-- Engine : 只在 Worker 进程，1 个
    Conn *-- Ledger : 仅在 Scheduler 进程，每请求 1 个实例
    Engine *-- Backend : 1 个
    Engine *-- NPU : 每个注意力组 1 个
    Engine *-- Geo : 装配时计算，每个 KV 组 1 份
    Backend ..> Oracle : 只在 D 侧，分配页时调用
    Backend *-- BTC : 1 个，hccl、hixl、mooncake 三选一
    BTC <|-- BMBC
    BMBC <|-- HC
    BMBC <|-- HX
    BMBC <|-- MC
    Oracle ..> Srv : 发 RPC 查询
    Conn ..> Srv : L1 路径的查询与存储
    Conn *-- Waiter : 仅在 Scheduler 进程，每进程 1 个
    Conn *-- Tracer : 每进程 1 个
    Proxy ..> Conn : decode 请求携带 pd_expected

    style Conn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Engine fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Ledger fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Geo fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Oracle fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MC fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Waiter fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Tracer fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Proxy fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style NPU fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style Backend fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style BTC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style BMBC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HX fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style MPC fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style vLLM fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style Srv fill:#DFF2E1,stroke:#2E8B57,color:#111111
```

*图 3　总览类图。外框 = 连接器及其直接持有的账本与 PD 引擎，框外为 PD 后端、传输通道与 lmcache server。三角箭头 = 继承；实心菱形 = 拥有，菱形一端的类持有另一端的对象；虚线箭头 = 使用或调用。颜色：蓝色 = 本分支新增；绿色 = 上游仍在维护、本分支未改动的代码；灰色虚线框 = IP 线死代码（仅因 PD 路径依赖而保留；红色边框表示本分支修改过）。*

四条主线：

1. **继承主干**：vLLM 通过同一机制动态加载 kv_connector，`LMCacheMPConnector`（仅 L1 路径）与 `Conn`（L1 路径 + PD 路径）为并列的两个入口；`Conn` 继承 dev 的 `LMCacheMPConnector`，L1 路径的能力全部直接复用。
2. **组合主干**：`Conn` 拥有 `PDEngine`（worker 侧），`PDEngine` 拥有 `AscendPDBackend` + 若干 NPU 连接器，后端持有一个传输通道。
3. **记账主干**：`Conn` 为每个请求维护一个 `RequestLedger`（scheduler 侧），用于确定各段 token 的 KV 来源。
4. **等待主线**（后 10 个提交）：`Conn` 拥有 `ExpectedWaiter`（scheduler 侧），为每个带 `pd_expected` 标记的请求登记一次等待并逐步推进；`RequestTracer` 只记录时间，不参与任何决策。

### 3.2 vLLM 连接器

**定位**：图 3 外框中的 `LMCacheAscendMPPDConnectorV1Dynamic`。它是本分支对外的唯一入口，vLLM 通过其钩子方法调用本分支功能。

```mermaid
classDiagram
    direction TB
    class KW["KVConnectorBase_V1<br/>vLLM"]
    class MPC["LMCacheMPConnector<br/>lmcache dev · 提供 L1 路径全部能力"]
    class Tracker["LMCacheMPRequestTracker<br/>lmcache dev · 继承自上游的请求跟踪器"]
    class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>新增 · lmcache_ascend_mp_pd_connector.py"] {
        〔scheduler 侧状态〕
        +_ledgers : dict of req_id to RequestLedger
        +_pd_specs : dict of req_id to PDTransferSpec
        +_pd_key_db : ChunkedTokenDatabase
        +_pd_arrived : Set~str~
        +_pd_landed : dict of req_id to int
        +_pd_scheduled_reqs : Set~str~
        +_pd_load_issued : Set~str~
        +_pd_load_issued_at : dict of req_id to float
        +_pd_load_timeout : float
        +_pd_wait : ExpectedWaiter
        +_pd_wait_announced : Set~str~
        +_pd_wait_failed : dict of req_id to ExpectedWait
        +_pd_null_block_id : int
        〔worker 侧状态〕
        +_pd_engine : PDEngine
        +_pd_kv_caches : list
        +_pd_received : dict of req_id to int
        +_pd_arrived_pending : list
        +_pd_removed_pending : list
        +_pd_loaded_pending : dict of req_id to int
        +_pd_failed_blocks : Set~int~
        +_pd_load_done : Set~str~
        +_pd_recv_reported : Set~str~
        +_pd_wait_local : Set~str~
        +_pd_wait_l1_pending : Set~str~
        +_pd_wait_l1_done : Set~str~
        +_pd_wait_pd_done : Set~str~
        〔时延追踪〕
        +_trace : RequestTracer
        +_trace_step_seq : int
        +_trace_steps_done : int
        +_trace_emitted : Set~str~
        〔配置开关〕
        +_pd_save_policy : str
        +_pd_store_through : bool
        +_pd_alloc_check_l1 : bool
        +_pd_pending_timeout : float
        +_pd_peer_host : str
        +_pd_peer_init_port : list
        +_pd_peer_alloc_port : list
        〔worker 钩子 7 个〕
        +register_kv_caches(kv_caches)
        +wait_for_save()
        +start_load_kv(forward_context)
        +get_finished(finished_req_ids)
        +get_block_ids_with_load_errors() Set~int~
        +build_connector_worker_meta() MPPDWorkerMetadata
        +shutdown()
        〔scheduler 钩子 5 个〕
        +update_state_after_alloc(request, blocks, num_external_tokens)
        +build_connector_meta(scheduler_output)
        +update_connector_output(connector_output)
        +get_num_new_matched_tokens(request, num_computed_tokens)
        +request_finished(request, block_ids)
    }
    KW <|-- MPC
    MPC <|-- Conn
    Conn ..> Tracker : 读取 num_lmcache_hit_tokens 等
    Conn ..> PDEngine : worker 侧
    Conn ..> RequestLedger : scheduler 侧
    Conn ..> ExpectedWaiter : scheduler 侧，推进等待
    Conn ..> RequestTracer : 记录时间戳

    style Conn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MPC fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style KW fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style Tracker fill:#DFF2E1,stroke:#2E8B57,color:#111111
```

*图 4　vLLM 连接器。12 个公开钩子 = worker 侧 7 个 + scheduler 侧 5 个。相对基点分支新增的状态见“等待”“时延追踪”相关的各行。*

**12 个钩子一览**

| 钩子 | 进程 | 行号 | 做了什么 |
| :-- | :-- | :-: | :-- |
| `register_kv_caches` | worker | 362 | 保存 KV 张量 → `engine.assemble()` → 附加 L1 探针 |
| `wait_for_save` | worker | 453 | 先执行上游 L1 存储（`pd_only` 时临时移除 PD 请求的 STORE），再执行 `pd_send_instructions` |
| `start_load_kv` | worker | 539 | 先执行上游 L1 取回；再提取到达 key、登记等待中的请求、执行 `pd_load_instructions`（含重算指令） |
| `get_finished` | worker | 713 | 把 PD 加载完成的请求并入 `recving` 上报；对等待中的请求，PD 加载与 L1 取回都完成后才放行 |
| `get_block_ids_with_load_errors` | worker | 822 | 把 PD 加载失败的块报给 vLLM 重算 |
| `build_connector_worker_meta` | worker | 829 | 封装为 `MPPDWorkerMetadata` 上报；兼容 dev 返回 `None` 的情况 |
| `shutdown` | worker | 861 | 关闭 `PDEngine` |
| `update_state_after_alloc` | scheduler | 871 | 记录 null block id；构建发货单 |
| `build_connector_meta` | scheduler | 912 | 记录已调度的请求；producer 生成发送指令；consumer 推进等待、生成加载指令和重算指令、告知 worker 等待中的请求、注入 store-through |
| `update_connector_output` | scheduler | 960 | 处理 worker 上报：到达集合、landed 前缀、`pd_tokens` 记入账本；维护加载指令的计时；过滤不应上报的 `finished_recving` |
| `get_num_new_matched_tokens` | scheduler | 1047 | **合并查询**：带 `pd_expected` 的请求登记等待并上报预告范围；其余请求按上游 L1 结果与 PD 到达情况，经账本得到 `external_tokens` |
| `request_finished` | scheduler | 1157 | 清理账本、发货单、等待记录及各类集合 |

### 3.3 纯逻辑层：账本、几何、等待策略与追踪

**定位**：图 3 的 `RequestLedger`、`KVGroupGeometry`、`ExpectedWaiter` 和 `RequestTracer`。这四个模块**仅依赖 torch（几何）或只依赖 Python 标准库（账本、等待策略、追踪）**，便于单元测试，也适合先行说明规则，再介绍其使用方。

```mermaid
classDiagram
    direction TB
    class KVSource {
        <<enumeration>>
        APC
        L1
        PD_IN
    }
    class Segment {
        +start : int
        +end : int 左闭右开
        +source : KVSource
        +__post_init__() end 小于 start 时抛出异常
    }
    class RequestLedger {
        +request_id : str
        +apc_tokens : int 引擎前缀缓存覆盖
        +l1_tokens : int 本地 L1 命中
        +pd_tokens : int L1 与 PD 到达范围的并集到达点
        +segments : List~Segment~
        +update_coverage(apc_tokens, l1_tokens, pd_tokens)
        -_resolve_segments() 整体重新计算分段
        +external_tokens : int 上报给引擎的外部命中数
        +segments_for_source(source) List~Segment~
        +pd_receive_segments() List~Segment~
        +describe() str 日志用
    }
    class KGG["KVGroupGeometry<br/>frozen dataclass"] {
        +layer_indices : Tuple~int~
        +layer_names : Tuple~str~
        +shape : torch.Size
        +dtype : torch.dtype
        +recurrent : bool
        +mla : bool
        +page_size_bytes : int
        +num_layers : int
    }
    class GFn["group_geometry.py 模块级函数"] {
        +build_group_geometries(kv_caches, kv_dtype, chunk_size) List 或 None
        +flat_state_page_view(entry, region_bytes) List
        -_raw_page_view_bytes(entry)
        -_attention_geometry(entry)
        -_mla_plane_geometry(entry)
        -_state_list_page_bytes(entry, name)
    }
    class ExpectedWait {
        +started : float 开始等待的时刻
        +load_end : int 传输必须到达的 token 位置
        +base : int 需要经 PD 到达的第一段起点
        +reached : int 已到达 chunk 的末端
        +last_progress : float 最近一次有进展的时刻
        +transfer_started : bool 是否已有 chunk 到达
        +first_arrival : float 首个 chunk 到达的时刻
    }
    class ExpectedWaiter {
        +start_timeout : float 等待首个 chunk 的上限
        +stall_timeout : float 无进展的上限
        +register(request_id, now, load_end, base)
        +observe(request_id, reached, now) str
        +pop(request_id) ExpectedWait
        +request_ids() List~str~
    }
    class WFn["expected_wait.py 模块级函数"] {
        +wait_record(wait, state, now) dict
    }
    class RequestTracer {
        +enabled : bool
        +mark(request_id, name)
        +ms(request_id, start, end) float
        +set(request_id, name, value)
        +set_once(request_id, name, value) bool
        +emit(fields)
        +drop(request_id)
    }
    KVSource --> Segment : source
    Segment "0..*" --> "1" RequestLedger : segments
    GFn ..> KGG : 产出
    RequestLedger ..> KVSource : 优先级
    ExpectedWaiter "1" *-- "0..*" ExpectedWait : 每个等待中的请求 1 个
    WFn ..> ExpectedWait : 生成等待结束时的记录字段

    style KVSource fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Segment fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style RequestLedger fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style KGG fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style GFn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style ExpectedWait fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style ExpectedWaiter fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style WFn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style RequestTracer fill:#DCEBFA,stroke:#1F6FB2,color:#111111
```

*图 5　纯逻辑层。左侧三项为基点分支的内容，右侧三项为后 10 个提交新增的内容。*

- **`RequestLedger`**：将三个"从 token 0 起累计的覆盖长度"转换为一组互不重叠的分段，固定优先级 **APC > L1 > PD_IN**（开销更低的来源优先，且每段 token 仅归属一个来源）。它是 scheduler 侧状态，本身不搬运任何 KV。
- **`KVGroupGeometry`**：一个引擎 KV 组的存储几何。注意力组每个 chunk 一个对象，形状 `[layers, 2, chunk, H, D]`；recurrent 组每个状态页一个对象，形状 `[layers, page_size_bytes]` 的 `uint8` 不透明字节。
- **几何模块是纯函数分类器**：输入 vLLM 注册的 KV 张量，输出每个组一份几何信息；任何无法分类的条目 → 整体返回 `None`，调用方回退至旧的按模型配置推导的路径。**该模块不做任何推测。**
- **`ExpectedWaiter` 与 `ExpectedWait`**：等待策略。`ExpectedWait` 保存一个请求的等待进度；`ExpectedWaiter` 保存全部等待中的请求，根据已到达的范围返回“继续等待”“就绪”“失败”三种结果之一。它只做数值比较，不含 vLLM 对象和连接器状态（§4.8）。
- **`RequestTracer`**：按请求记录时间戳和命名值，输出 `PDTRACE` 记录；关闭时全部方法为空操作（§5.9）。

### 3.4 PD 引擎层

**定位**：图 3 的 `PDEngine`——它把后端、NPU 连接器、chunk 数据库装配起来，并承接连接器的两个入口：`execute_send`（P 侧）和 `execute_pd_load`（D 侧）。

```mermaid
classDiagram
    direction TB
    class Engine["PDEngine<br/>新增 · pd_engine.py"] {
        +pd_role : str
        +chunk_size : int
        +save_unfull_chunk : bool
        +save_policy : str
        +_config : SimpleNamespace
        +backend : AscendPDBackend
        +metadata : LMCacheMetadata
        +token_db : ChunkedTokenDatabase
        +fmt : MemoryFormat
        +kv_group_geometries : List~KVGroupGeometry~
        +npu_connector : VLLMPagedMemNPUConnectorV2
        +npu_connectors : List~VLLMPagedMemNPUConnectorV2~
        +assembled : bool
        +_l1_oracle : L1QueryOracle
        +_reported_keys : Set~str~
        +_removed_pending : Set~str~
        +trace_enabled : bool
        +last_send_timing : dict
        +maybe_create(vllm_config, role) PDEngine
        -_build_config_shim() SimpleNamespace
        +assemble(kv_caches)
        +execute_send(instr, kvcaches) P 侧
        +_resolve_group_layout(req_id, group_block_ids)
        +_gather_multi_attn(...)
        +_scatter_multi_attn(...)
        +_gather_state_pages(...)
        +_scatter_state_pages(...)
        +received_prefix_tokens(token_ids) int
        +expected_prefix_tokens(num_tokens) int
        +drain_arrived_keys() List~str~
        +drain_removed_keys() List~str~
        +execute_pd_load(instr, kvcaches) D 侧
        +attach_l1_oracle(oracle)
        +close()
    }
    class Spec["PDTransferSpec<br/>发货单 · dataclass"] {
        +req_id : str
        +receiver_host : str
        +receiver_init_port : list
        +receiver_alloc_port : list
        +num_prompt_tokens : int
        +sent_end : int
    }
    class Send["PDSendInstruction<br/>发送指令 · dataclass"] {
        +req_id, receiver_host
        +receiver_init_port, receiver_alloc_port
        +token_ids, block_ids, group_block_ids
        +block_size, start, end
        +is_last_prefill : bool
    }
    class Load["PDLoadInstruction<br/>加载指令 · dataclass"] {
        +request_id, token_ids
        +block_ids, group_block_ids
        +block_size, start, end
        +null_block_id
        +recompute : bool 为真时不搬运数据
    }
    class MMW["MPPDWorkerMetadata<br/>worker 上报 · dataclass"] {
        +pd_received : dict
        +pd_arrived_keys : list
        +pd_loaded : dict
        +pd_removed_keys : list
        +aggregate(other) MPPDWorkerMetadata
    }
    class Oracle["L1QueryOracle"]
    class View["_ObjTensorView<br/>组合对象中单组切片的最小接口封装"]
    class Fn["build_pd_chunk_db(vllm_config, extra)<br/>模块级函数 · 三处共用"]
    class Backend["AscendPDBackend"]
    class NPU["VLLMPagedMemNPUConnectorV2"]
    class TD["ChunkedTokenDatabase<br/>IP 线 · 冻结"]

    Spec ..> Send : 派生
    Engine ..> Send : 执行
    Engine ..> Load : 执行或按重算处理
    Engine ..> View : 多注意力组时使用
    Engine ..> Fn : assemble 时调用
    Engine *-- Backend
    Engine *-- NPU
    Engine *-- TD
    Engine o-- Oracle : 可选
    class Conn2["LMCacheAscendMPPDConnectorV1Dynamic"]
    Conn2 ..> Fn : scheduler 侧同样用于计算 key
    Conn2 ..> Load : 生成加载指令与重算指令

    style Engine fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Spec fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Send fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Load fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MMW fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Oracle fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style View fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Fn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
```

*图 6　PD 引擎与其 5 个数据类。*

读图要点：

- **三个 dataclass 即两个进程之间传递的指令**。`PDSendInstruction` / `PDLoadInstruction` 由 scheduler 进程生成，随 vLLM metadata 下发到 worker 进程。
- **`PDSendInstruction` 复用为传输参数**：它同时作为 sender mixin 的 `transfer_spec`——后者通过 `getattr(transfer_spec, "token_ids")`、`transfer_spec.receiver_init_port[self.tp_rank]` 等**属性名**读取（`sender_mixin.py:369-379, 416-417`）。修改字段名时两侧必须同步修改。
- **`build_pd_chunk_db` 是 key 的唯一来源**：P 侧 worker 计算发送 key、D 侧 worker 记录到达、D 侧 scheduler 遍历到达集合，三处必须对相同 token 计算出逐字节一致的 `CacheEngineKey`，因此均通过该函数、基于同一份配置构建。
- **一个注意力组一个 NPU 连接器实例**（`npu_connectors` 列表），因为各实例缓存独立的 KV 指针表；recurrent 组仅拷贝不透明字节，不需要实例。
- **加载指令可以兼作重算指令**（后 10 个提交）：`PDLoadInstruction.recompute` 为真时，worker 不搬运数据，而是把该指令覆盖的块报为加载失败，由 vLLM 重算。等待超时和加载指令未被确认这两种情况都通过它处理（§4.8、§4.9）。

### 3.5 PD 后端层：Mixin + MRO

**定位**：图 3 中 `AscendPDBackend` 的展开，共四个类。

```mermaid
classDiagram
direction TB
    class ABI["AllocatorBackendInterface<br/>IP 线 · 冻结空存根 · abstract_backend.py"]
    class PDB["PDBackend<br/>IP 线 · 冻结 v0.5.6 · pd_backend.py"] {
        +__init__(config, metadata)
        +initialize_allocator(config, metadata)
        +allocate(shape, dtype, fmt) MemoryObj
        +batched_allocate(...) MemoryObj
        +contains(key, pin) bool
        +exists_in_put_tasks(key) bool
        +_init_sender() 连 proxy 通知通道
        +_ensure_peer_connection(...) nixl 版
        +_remote_allocate(receiver_id, req) AllocResponse
        +_get_remote_alloc_request(keys, mem_objs) AllocRequest
        +batched_submit_put_task(keys, mem_objs, spec)
        +_nixl_worker_loop()
        +_init_receiver() 绑定 alloc REP 并启动线程
        +_allocate_and_put(req) AllocResponse
        +_mem_alloc_loop()
        +put(key, mem_obj)
        +get_blocking(key) MemoryObj
        +remove(key)
        +pin(key) bool
        +unpin(key) bool
        +close()
    }
    class SM["AscendPDSenderMixin<br/>IP 线 · 已修改 · sender_mixin.py"] {
        +_init_sender() 在 super 基础上增加 pull 监听与背压
        +_pull_done_listener_loop()
        +_sweep_expired_pull_pending()
        +_wait_for_backpressure(num_new_pages)
        +_handle_pull_done(pull_id)
        +_ensure_peer_connection(...) 覆盖：通道握手并建立 alloc REQ
        +_remote_allocate(receiver_id, req) AscendAllocResponse
        +_get_remote_alloc_request(keys, mem_objs, spec) AllocRequest
        +batched_submit_put_task(keys, mem_objs, spec) 熔断检查后分流至 push 或 pull
        +_teardown_peer_connection(receiver_id)
        +_batched_submit_put_task_push(keys, mem_objs, spec)
        +_batched_submit_put_task_pull(keys, mem_objs, spec)
    }
    class RM["AscendPDReceiverMixin<br/>IP 线 · 已修改 · receiver_mixin.py"] {
        +_init_receiver() 在 super 基础上记录 pull done URL
        +_l1_covered_key_indexes(msg) Set~int~
        +_allocate_and_put(req) AscendAllocResponse
        +_handle_pull_ready(msg, sender_id)
        +_handle_pull_eager(msg, sender_id)
        +_handle_pull_delay(msg, sender_id)
        +_send_pull_done_to_sender(sender_id, pull_id)
        +_mem_alloc_loop() 同时处理 AllocRequest 与 PullReadyNotif
    }
    class APDB["AscendPDBackend<br/>IP 线 · 已修改 · backend.py"] {
        +group_geometries : List~KVGroupGeometry~
        +l1_oracle : L1QueryOracle
        +data : Dict of CacheEngineKey to MemoryObj
        +data_lock : Lock
        +memory_allocator : PagedCpuGpuMemoryAllocator
        +transfer_channel : BaseMultiBufferChannel
        +pull_mode : bool
        +delay_pull : bool
        +_peer_alloc_backoff : Dict of str to float
        +__init__(config, metadata, group_geometries)
        +initialize_allocator(config, metadata) 2MB 对齐
        +allocate(shapes, dtypes, fmt) MemoryObj
        +_evict_oldest_landed() bool
        +_lookup(key, pin) MemoryObj
        +contains(key, pin) bool
        +_contains_and_pin(key) MemoryObj
        +_partition_keys(keys)
        +release(key) bool
    }
    class RH["receiver_mixin.py 模块级函数"] {
        +_msg_group_geometry(msg)
        +_adjusted_group_shapes(shapes, idx, total, fmt, last_toks)
    }
    class Alloc["PagedCpuGpuMemoryAllocator<br/>IP 线 · 冻结"]
    class Chan["BaseMultiBufferChannel"]
    class Oracle["L1QueryOracle"]

    ABI <|-- PDB
    SM <|-- APDB : MRO 1
    RM <|-- APDB : MRO 2
    PDB <|-- APDB : MRO 3
    APDB --> RH : 使用
    APDB o-- Alloc : memory_allocator
    APDB o-- Chan : transfer_channel
    APDB ..> Oracle : l1_oracle 可为空

    style SM fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style RM fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style APDB fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style RH fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Oracle fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style PDB fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style ABI fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style Alloc fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
```

*图 7　PD 后端：Mixin 组合。三个基类的顺序就是 MRO 顺序。*

#### 方法覆盖关系

| 方法 | 冻结 `PDBackend` 的做法 | 本分支的做法 | 归属 |
| :-- | :-- | :-- | :-- |
| `_init_sender` | 按 `skip_proxy_notification` 决定是否连 proxy | 调 `super()` 后，pull 模式再起 done 监听线程、算背压高水位 | SenderMixin（:53） |
| `_ensure_peer_connection` | 走 nixl agent | 通道握手 + 建 ZMQ REQ alloc 套接字，带超时 | SenderMixin（:256）覆盖 |
| `_remote_allocate` | 直接 send/recv | 超时返回 `alloc_failed` 并关闭 REQ 套接字 | SenderMixin（:311）覆盖 |
| `_get_remote_alloc_request` | 生成 `AllocRequest` | 带 token 上下文时生成 `AscendAllocRequest` | SenderMixin（:344）覆盖 |
| `batched_submit_put_task` | 单一 push 路径 | 先检查按对端的熔断状态，再分流至 push / pull | SenderMixin（:393）覆盖 |
| `_init_receiver` | bind alloc REP + 起线程 | 调 `super()` 后，pull 模式记录各 sender 的 done URL | ReceiverMixin（:111） |
| `_allocate_and_put` | 逐个分配，分配失败时循环重试 | 去重（缓冲 + L1）→ 按组形状分配（带超时）→ 返回 UUID 引用 | ReceiverMixin（:176）覆盖 |
| `_mem_alloc_loop` | 仅处理 `AllocRequest` | 同时处理 `AllocRequest` 与 `PullReadyNotif`；异常也必须回包 | ReceiverMixin（:523）覆盖 |
| `initialize_allocator` | 单设备分配器 | 2MB 对齐的 NPU 缓冲 + 可选 CPU 分配器 | `AscendPDBackend`（:211）覆盖 |
| `allocate` | 不分角色 | 发送端可落 CPU、接收端落 NPU；不足时逐出最早的已到达 chunk | `AscendPDBackend`（:290）覆盖 |
| `put` / `get_blocking` / `remove` / `pin` / `unpin` / `close` | — | 原样继承 | 冻结基类 |

#### MRO 解析顺序

```python
# backend.py:49 —— PD 后端的组合关系
class AscendPDBackend(AscendPDSenderMixin, AscendPDReceiverMixin, PDBackend):
```

MRO：`AscendPDBackend → AscendPDSenderMixin → AscendPDReceiverMixin → PDBackend → AllocatorBackendInterface → object`

以 `self._init_sender()` 为例：

1. `AscendPDBackend` 没有 → 找到 `AscendPDSenderMixin._init_sender`；
2. 其内部调用 `super()._init_sender()` → MRO 里下一个是 `AscendPDReceiverMixin`，它没有 `_init_sender` → 跳过，到 `PDBackend._init_sender`；
3. 实际执行顺序为：先执行 `PDBackend._init_sender()`（经 `super()` 调用），再回到 `AscendPDSenderMixin._init_sender()` 执行其扩展逻辑（pull 模式的 done 监听与背压）。源码中先调用 `super()._init_sender()` 再实现扩展，即先完成基础初始化再增加功能。

两点需要注意：

- **`AscendPDBackend.__init__` 未调用 `PDBackend.__init__`**。其自行完成 `running / tp_rank / pd_config / data / data_lock / memory_allocator / zmq_context` 等全部状态的初始化（`backend.py:69-209`），随后按角色调用 `_init_sender()` 或 `_init_receiver()`。阅读时需注意父类构造函数并未执行。
- **`_init_receiver` 中启动的线程执行的是 mixin 的 `_mem_alloc_loop`**。因为 `threading.Thread(target=self._mem_alloc_loop)` 中的 `self._mem_alloc_loop` 按整个对象的 MRO 解析，而非按定义所在的类。

### 3.6 传输通道层

**定位**：图 3 右下角部分。

```mermaid
classDiagram
direction TB
    class BTC["BaseTransferChannel<br/>IP 线 · 冻结 v0.5.6 · channel_abstract.py"] {
        +lazy_init_peer_connection(local_id, peer_id, peer_init_url, init_side_msg) InitSideRetMsgBase
        +async_lazy_init_peer_connection(local_id, peer_id, peer_init_url, init_side_msg) InitSideRetMsgBase
        +remote_xfer_handler_exists(peer_id) bool
        +handle_init_side_msg(req) InitSideRetMsgBase
        +send_init_side_msg(sock, msg) InitSideRetMsgBase
        +get_local_mem_indices(objects) List~int~
        +batched_write(objects, transfer_spec) int
        +batched_read(buffers, transfer_spec) int
        +close()
    }
    class BMBC["BaseMultiBufferChannel<br/>IP 线 · 只改 import · base_channel.py"] {
        +role : str
        +page_size : int
        +peer_init_url : str
        +zmq_context
        +mem_handles : List~MemHandleMeta~
        +side_channels : List of sockets
        +running_threads : List of threads
        +_register_buffers(buffers)*
        +_handle_init_msg(req)*
        +_make_error_response()*
        +get_local_buffer_refs(objects) uuids and indexes
        +_init_side_channels() 启动守护线程
        +_init_loop() REP 循环，处理握手请求
        +_resolve_transfer_addrs(remote_buffers, transfer_spec) List~int~
    }
    class HC["HcclChannel<br/>IP 线 · 只改 import · hccl_channel.py"] {
        +_register_buffers(buffers)
        +lazy_init_peer_connection(...)
        +_handle_init_msg(req)
        +batched_write(objects, spec) int
        +batched_read(buffers, spec) int
        +submit_batched_read(...)
        +use_host_staging : bool
    }
    class HX["HixlChannel<br/>IP 线 · 只改 import · hixl_channel.py"] {
        +_register_buffers(buffers)
        +lazy_init_peer_connection(...)
        +_handle_init_msg(req)
        +batched_write(objects, spec) int
        +batched_read(buffers, spec) int
    }
    class MC["MooncakeChannel<br/>新增 · mooncake_channel.py"] {
        +remote_engine_dict : peer_id to engine_name
        +remote_peer_buffers : peer_id to RemotePeerBufferList
        +engine
        +engine_name : str
        +_register_buffers(buffers)
        +_connect_to_peer(peer_id, engine_name)
        +_store_remote_mem_info(peer_id, buffers)
        +_make_buffer_infos() List~PeerBufferInfo~
        +lazy_init_peer_connection(...)
        +_handle_init_msg(req)
        +_build_transfer_args(items, spec)
        +batched_write(objects, spec) int
        +batched_read(buffers, spec) int
        +async_batched_read(buffers, spec) int
        +async_batched_write(objects, spec) 未实现，抛出 NotImplementedError
        +close()
    }
    class Buffers["buffer_config.py · 既有"] {
        +BufferConfig
        +BufferType
        +MemHandleMeta
        +PeerBufferInfo
        +RemotePeerBufferList
    }
    BTC <|-- BMBC
    BMBC <|-- HC
    BMBC <|-- HX
    BMBC <|-- MC
    BMBC o-- Buffers : buffers 注册表
    MC o-- Buffers : mem_handles 与对端缓冲表

    style MC fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style BTC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style BMBC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HX fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style Buffers fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
```

*图 8　传输通道层。带 `*` 的是抽象方法，子类必须实现。*

要点：

- **模板方法模式**：`BaseMultiBufferChannel.__init__` 固定了流程——注册缓冲区 → 启动 init 侧信道线程；三个具体通道实现其中的抽象方法（`_register_buffers`、`_handle_init_msg`、`_make_error_response`、`lazy_init_peer_connection`）。
- **多缓冲区**：一条通道上同时注册 CPU 和 NPU 两块缓冲。这样发送端可以从主机内存发（`pd_use_cpu_offload`），接收端直接落到设备内存。
- **地址以 `(uuid, 页号)` 定位，而非直接使用裸地址**：对端缓冲表中每块缓冲有独立的 uuid 和页大小，发送端通过 `RemotePeerBufferList.resolve_addr(uuid, page_index)` 解析远端地址（`base_channel.py:230-256`）。这是一条通道挂载多块缓冲的前提，PD 协议中的 `AscendAllocResponse.remote_buffer_uuids`（既有字段）即为此设计。
- **Mooncake 通道的约束**：仅实现同步的 `batched_write / batched_read`（`async_batched_read` 内部为同步实现），`async_batched_write` 未实现、调用即抛出异常。因此该通道仅适用于 PD 的 push/pull，**不能用于 P2P KV 共享**。

### 3.7 继承主干全图

**定位**：汇总分支内全部 `class X(Y)` 关系。左侧为基类，右侧为子类。

```mermaid
classDiagram
direction LR
    class ABI["AllocatorBackendInterface<br/>IP 线 · 冻结 · 空存根"]
    class PDB["PDBackend<br/>IP 线 · 冻结"]
    class SM["AscendPDSenderMixin<br/>IP 线 · 已修改"]
    class RM["AscendPDReceiverMixin<br/>IP 线 · 已修改"]
    class APDB["AscendPDBackend<br/>IP 线 · 已修改"]
    class BTC["BaseTransferChannel<br/>IP 线 · 冻结 · ABC"]
    class BMBC["BaseMultiBufferChannel<br/>IP 线 · 未修改"]
    class HC["HcclChannel<br/>IP 线 · 未修改"]
    class HX["HixlChannel<br/>IP 线 · 未修改"]
    class MC["MooncakeChannel<br/>新增"]
    class GCI["GPUConnectorInterface<br/>IP 线 · 冻结 · ABC"]
    class V2G["VLLMPagedMemGPUConnectorV2<br/>IP 线 · 冻结"]
    class V2N["VLLMPagedMemNPUConnectorV2<br/>IP 线 · 未修改"]
    class TD["TokenDatabase<br/>IP 线 · 冻结 · ABC"]
    class CTD["ChunkedTokenDatabase<br/>IP 线 · 冻结"]
    class MAI["MemoryAllocatorInterface<br/>dev"]
    class PCG["PagedCpuGpuMemoryAllocator<br/>IP 线 · 冻结"]
    class PTM["PagedTensorMemoryAllocator<br/>IP 线 · 冻结"]
    class MO["MemoryObj<br/>dev · ABC"]
    class TMO["TensorMemoryObj<br/>dev"]
    class PMO["ProxyMemoryObj<br/>IP 线 · 未修改"]
    class KW["KVConnectorBase_V1<br/>vLLM"]
    class MPC["LMCacheMPConnector<br/>dev"]
    class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>新增"]
    class MWM["LMCacheMPWorkerMetadata<br/>dev"]
    class MMW["MPPDWorkerMetadata<br/>新增"]
    class CEK["CacheEngineKey<br/>IP 线 · 冻结"]
    class LCEK["LayerCacheEngineKey<br/>IP 线 · 冻结"]
    class PMB["PDMsgBase<br/>IP 线 · 冻结"]
    class AR["AllocRequest<br/>IP 线 · 冻结"]
    class ARsp["AllocResponse<br/>IP 线 · 冻结"]
    class AAR["AscendAllocRequest<br/>新增"]
    class AARsp["AscendAllocResponse<br/>IP 线 · 未修改"]

    ABI <|-- PDB
    SM <|-- APDB : MRO 1
    RM <|-- APDB : MRO 2
    PDB <|-- APDB : MRO 3
    BTC <|-- BMBC
    BMBC <|-- HC
    BMBC <|-- HX
    BMBC <|-- MC
    GCI <|-- V2G
    V2G <|-- V2N
    TD <|-- CTD
    MAI <|-- PCG
    MAI <|-- PTM
    MO <|-- TMO
    MO <|-- PMO
    KW <|-- MPC
    MPC <|-- Conn
    MWM <|-- MMW
    CEK <|-- LCEK
    PMB <|-- AR
    PMB <|-- ARsp
    AR <|-- AAR
    ARsp <|-- AARsp

    style SM fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style RM fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style APDB fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style MC fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style AAR fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Conn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MMW fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style ABI fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PDB fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style BTC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style GCI fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style V2G fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style TD fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style CTD fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PCG fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PTM fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style CEK fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style LCEK fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PMB fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style AR fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style ARsp fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style MAI fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style MO fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style TMO fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style KW fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style MPC fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style MWM fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style BMBC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HC fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style HX fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style V2N fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PMO fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style AARsp fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
```

*图 9　继承主干。*

这张图有两点值得注意：

- **子类最多的两个基类均来自冻结快照**：`PDBackend` 和 `BaseTransferChannel`，即冻结快照是整个实现的基础。
- **本分支新增的继承仅三处**：`MooncakeChannel`（新增通道实现）、`AscendAllocRequest`（为冻结的 alloc 请求增加字段）、`MPPDWorkerMetadata`（为 dev 的 worker 上报增加字段）。其余均是将已有类的基类指向新的位置。

### 3.8 线上消息

**定位**：不在图 3 中。消息为进程间传递的数据结构，单独成图。

```mermaid
classDiagram
direction LR
    class PMB["PDMsgBase<br/>IP 线 · 冻结 · msgspec.Struct tag=True"]
    class AR["AllocRequest<br/>IP 线 · 冻结"] {
        +keys : List~str~
        +fmt : int
        +shape : List~int~
        +dtype : str
        +last_chunk_toks : int
    }
    class ARsp["AllocResponse<br/>IP 线 · 冻结"] {
        +already_sent_indexes : List~int~
        +remote_indexes : List~int~
    }
    class AAR["AscendAllocRequest<br/>新增"] {
        +token_ids : List~int~ 完整 prompt
        +token_start : int
        +shapes : 每组一个 shape
        +dtypes : List~str~
    }
    class AARsp["AscendAllocResponse<br/>IP 线 · 未修改"] {
        +remote_buffer_uuids : List~str~
        +alloc_failed : bool
    }
    class PRN["PullReadyNotif<br/>IP 线 · 已修改：本分支新增 4 个字段"] {
        +pull_id : str
        +keys : List~str~
        +sender_buffer_uuids : List~str~
        +sender_mem_indexes : List~int~
        +sender_id : str
        +sender_done_url : str
        +fmt : int
        +shape : List~int~
        +dtype : str
        +last_chunk_toks : int
        +token_ids : List~int~
        +token_start : int
        +shapes : list
        +dtypes : List~str~
    }
    class PRDA["PullReadyDoneAck<br/>IP 线 · 未修改"] {
        +already_sent_indexes : List~int~
        +alloc_failed : bool
    }
    class PDS["PullDoneSignal<br/>IP 线 · 未修改"] {
        +pull_id : str
    }
    class APU["AscendPDMsg<br/>IP 线 · 已修改的 Union 类型 · 解码入口"]

    PMB <|-- AR
    PMB <|-- ARsp
    AR <|-- AAR
    ARsp <|-- AARsp
    APU ..> AR : 解码为
    APU ..> AAR
    APU ..> AARsp
    APU ..> PRN
    APU ..> PRDA
    APU ..> PDS

    style AAR fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style PRN fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    style PMB fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style AR fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style ARsp fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style AARsp fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PRDA fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style PDS fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    style APU fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
```

*图 10　PD 协议消息。新增字段均带默认值，旧版发送端不发送这些字段时仍可正常解码。*

- **`AscendAllocRequest` 的 4 个新字段均有默认值**：无 token 时跳过 L1 检查（fail-open，行为与此前一致）；`shapes/dtypes` 为空时使用旧的单形状字段。
- **为何需要传输完整的 prompt token？** 接收端按 PD chunk key 去重依据字符串相等；而 lmcache server 识别 chunk 依据"从 token 0 起滚动的内容哈希 + 模型/rank"，因此 token 序列本身必须随请求传输（`messages.py:22-34`）。

Mooncake 的握手消息单独成组：

```mermaid
classDiagram
direction LR
    class MMB["MooncakeMsgBase<br/>新增 · msgspec.Struct tag=True"]
    class MIR["MooncakeInitRequest"] {
        +local_id : str
        +engine_name : str
    }
    class MIRsp["MooncakeInitResponse"] {
        +engine_name : str
    }
    class MMI["MooncakeMemInfoRequest"] {
        +local_id : str
        +buffers : List~PeerBufferInfo~
    }
    class MMIR["MooncakeMemInfoResponse"] {
        +buffers : List~PeerBufferInfo~
    }
    class MER["MooncakeErrorResponse"] {
        +ok : bool = False
    }
    MMB <|-- MIR
    MMB <|-- MIRsp
    MMB <|-- MMI
    MMB <|-- MMIR
    MMB <|-- MER
```

*图 11　Mooncake 握手消息。Mooncake TE 不需要显式 connect，握手只交换 engine 名和缓冲布局表。*

### 3.9 IP 线死代码的处理

**定位**：图 2 的 ②③ 两部分中各有一部分来自上游的 IP 线，对应类图中所有的灰色虚线框。

背景：上游 LMCache-Ascend 的 main 中同时存在两条代码线：

- **MP 线**：跟随 lmcache dev 演进，上游持续维护。
- **IP 线**（In-Process，进程内）：固定于 lmcache v0.5.6，已停止维护。其 import 的 `lmcache.v1.config`、`v1.metadata`、`v1.storage_backend` 等模块在 dev 中已不存在，import 即报错。LMCache 已将 IP 线的运行时整体删除。

本分支的 PD 路径构建于 IP 线代码之上。**这部分代码上游已不再维护，仅因 PD 路径依赖而保留；不再使用的部分应予删除。** 按是否使用，其处理方式分为三类：

```mermaid
flowchart LR
    subgraph IP["上游的 IP 线（进程内）：已停止维护，在 dev 上 import 即报错"]
        L["LMCache 中的<br/>pd_backend、metadata、token_database、<br/>GPU 连接器、通道基类"]
        A["LMCache-Ascend 中的<br/>PD 后端、传输通道、NPU 连接器、<br/>存储管理器、CacheBlend、进程内引擎"]
    end
    L -->|"仍需使用：冻结拷贝"| F["冻结拷贝<br/>lmcache_v056，12 个模块<br/>仅修改 import"]
    A -->|"仍需使用：接管并自行维护"| K["接管：19 个文件，约 5400 行<br/>PD 后端、通道、NPU V2 连接器<br/>图中同为灰色虚线框，已修改的加红色边框"]
    A -->|"不再使用：应删除"| D1["已删除<br/>CreateStorageBackends<br/>进程内 NPU 连接器家族"]
    A -->|"不再使用：应删除"| D2["待删除：仍在分支中<br/>21 个文件，约 1 万行"]
    F -.->|"被接管的部分引用"| K

    classDef dead fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    classDef mod fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    class L,A,F,D1,D2 dead
    class K mod
```

*图 12　IP 线的去向。图中全部为 IP 线死代码，统一使用灰色虚线框；红色边框表示本分支修改过。*

| 去向 | 条件 | 处理方式 | 规模 |
| :-- | :-- | :-- | :-- |
| 冻结拷贝 | 属于 LMCache，仍需使用 | 拷贝至 `lmcache_v056/`，仅修改 import | 12 个模块，约 3700 行 |
| 接管 | 属于 LMCache-Ascend，仍需使用 | 保留并修改 import，后续自行维护；图中同为灰色虚线框，已修改的加红色边框 | 19 个文件，约 5400 行（11 个已修改，8 个未修改） |
| 应删除 | 不再使用 | 见下述两张表 | 已删除 4 类；待删除 21 个文件，约 1 万行 |

#### 已删除（本分支已移除）

| 删除项 | 原位置 | 删除原因 |
| :-- | :-- | :-- |
| `CreateStorageBackends`（及 `AscendStorageManager`、P2P 插件启动器） | `storage_backend/__init__.py` | 服务于进程内 v1 运行时；本分支 `__init__.py` 仅保留文档字符串 |
| `CreateNPUConnector` 工厂 | `npu_connector/__init__.py` | 同上，本分支无调用方 |
| `VLLMBufferLayerwiseNPUConnector`、`VLLMPagedMemLayerwiseNPUConnector`、`SGLangNPUConnector`、`SGLangLayerwiseNPUConnector`（及 CacheBlend 变体） | `npu_connector/npu_connectors.py` | 进程内连接器家族；冻结快照中已不包含其父类。仅保留 `VLLMPagedMemNPUConnectorV2` |
| `is_npu_worker` | `npu_connector/npu_connectors.py` | 随工厂一并移除 |

#### 待删除（仍在分支中，在 dev 上无法 import）

以下 21 个文件的顶层 import 均指向 dev 中已不存在的模块，MP+PD 运行链亦不引用它们。

| 类别 | 文件 | 行数 |
| :-- | :-- | --: |
| 引擎适配层 | `integration/vllm/vllm_v1_adapter.py`、`vllm_v1_adapter_hole.py`、`lmcache_ascend_connector_v1.py`、`lmcache_ascend_hole_connector_v1.py`、`integration/sglang/sglang_adapter.py` | 2166 |
| 进程内引擎 | `v1/cache_engine.py`、`hole_cache_engine.py`、`hole_segment_utils.py`、`cache_controller/worker.py`、`storage_backend/storage_manager.py`、`storage_backend/p2p_backend.py`、`internal_api_server/memory/memory_api.py` | 4069 |
| CacheBlend 和 hole | `v1/blend/`（attention、blender、hole_blender、utils）、`v1/npu_hole_connector.py`、`v1/lookup_client/lmcache_async_lookup_client.py`、`v1/lookup_client/lmcache_hole_lookup_server.py` | 3602 |
| 其他 | `serde/pac.py`、`v1/timer.py` | 164 |
| **合计** | **21 个文件** | **10001** |

另有 34 个文件约 2900 行未被运行链引用、但仍可 import（补丁模块 `integration/patch/`、blend 模型定义、若干工具模块及包的 `__init__`）。其中多数同属 IP 线，但不会报错，删除前需逐个确认。

统计口径：按正则求 import 闭包判断“运行链是否引用”，对照 dev @ `61faa902` 判断“模块是否存在”。该结果为静态估算，修改代码前需逐个再确认。

**合并上游时的风险**：接管的 19 个文件中有 8 个本分支未修改。若上游删除 IP 线，下次合并时这 8 个文件会被 git **静默删除、不产生冲突**，另外 11 个会报“对方删除、我方修改”。合并后应先运行 `tests/v1/test_mp_pd_modules.py` 的 `test_runtime_chain_imports`，其第一步即 import 该运行链。

> 这些代码仍保留在上游 main 及 v0.5.6 时期的分支中，并未永久丢失。P2P 后端的测试仅适用于进程内模式，本分支不执行。

### 3.10 类图要点

1. **通过继承获得能力，通过组合获得灵活性**。`Conn` 以继承方式直接复用上游 L1 路径；PD 路径全部采用组合（`PDEngine` → `AscendPDBackend` → 通道），各层均可独立替换和单元测试。
2. **冻结类仅作为基类**。所有冻结类在图中均处于继承箭头的尾端，fork 的类在箭头头部对其进行扩展；不存在反向依赖（fork 类不会被冻结代码 import）。这保证了"dev 提供替代实现 → 切换 import → 删除冻结副本"这一退出路径可行。
3. **Mixin + MRO 实现角色分离**。发送逻辑与接收逻辑分别位于不同的 mixin，角色中立的代码（分配器、查找、释放）位于 `AscendPDBackend`。
4. **以 dataclass 承载指令**。指令、上报、发货单均为普通 dataclass，不含行为，随 vLLM metadata 序列化并跨进程传递。
5. **鸭子类型替代强类型配置**。冻结后端只读 `pd_*` 字段，因此使用 `SimpleNamespace` 即可满足需求，无需 dev 的 `LMCacheEngineConfig`。
6. **不做推测的原则贯穿始终**。几何分类无法确定时返回 `None` 回退；L1 探针无法确认时按未命中处理；PD 缺块时交由 vLLM 重算。正确性优先于性能。
7. **把“等待”和“追踪”做成不依赖引擎的纯逻辑对象**（后 10 个提交）。`ExpectedWaiter` 不持有 vLLM 对象，连接器只把到达进度交给它，再执行它给出的决定，等待与超时的规则因此可以在 CPU 上单独测试。`RequestTracer` 关闭时不改变任何行为。

---

## 4. 时序图（动态行为）

### 4.1 单个请求的端到端流程

**定位**：结合图 1 与图 3。

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant Px as pd_proxy
    participant PS as P 调度器<br/>connector scheduler 侧
    participant PW as P Worker<br/>PDEngine + sender
    participant DS as D 调度器<br/>connector scheduler 侧 + 账本
    participant DW as D Worker<br/>receiver + PDEngine

    C->>Px: POST /v1/chat/completions
    par prefill 路
        Px->>PS: ① prefill 请求 max_tokens=1
        PS->>PS: _pd_maybe_capture_spec 构建发货单
        PS->>PS: _pd_build_send_instructions 生成 PDSendInstruction
        PS->>PW: metadata.pd_send_instructions
        PW->>DW: remote allocate 取远端页表
        DW-->>PW: AscendAllocResponse 带 uuid 和页号
        PW->>DW: channel.batched_write 页面直传
        PS-->>Px: prefill 返回，结果只记录日志
    and decode 路
        Px->>DS: ② decode 请求原样转发，带 pd_expected 标记
        DS->>DS: 查找时登记等待，上报预告范围为外部命中
        DS->>DW: 保留块；L1 取回
        loop 每个调度步
            DS->>DS: 检查 KV 到达进度
        end
        DS->>DS: 到达后 ledger.update_coverage 计算外部命中数
        DS->>DW: PDLoadInstruction 将到达 chunk 写入 paged pool
        DW->>DW: execute_pd_load D2D 加载
        DW-->>DS: MPPDWorkerMetadata 带 pd_loaded 等
        DW-->>DS: get_finished 上报 recving
        DS->>DW: store-through 注入 STORE 指令
        DW->>DW: wait_for_save 写入本节点 lmcache server
        DS-->>Px: 流式 decode
    end
    Px-->>C: 响应
```

*图 13　端到端（并发代理）。① prefill 路与 decode 路同时发出，prefill 路的返回只作记录，不再作为“KV 已到达”的信号；② decode 请求到达时 KV 尚未到达，D 调度器凭请求上的标记登记等待，块分配与 L1 取回随即进行，与 P 侧的计算重叠。*

代理不加 `--concurrent` 时为串行方式：decode 路在 prefill 路返回之后才开始，decode 请求不带标记，D 调度器按已经到达的 chunk 决定外部命中数；其余步骤与图 13 相同。两种方式的差别集中在 D 调度器的第一次查找（§4.8）。

### 4.2 P 侧：发送

**定位**：图 7 的 `AscendPDSenderMixin` 与图 6 的 `execute_send`。

```mermaid
sequenceDiagram
    autonumber
    participant S as P 调度器进程<br/>Connector
    participant W as P Worker 进程<br/>Connector.wait_for_save
    participant E as PDEngine.execute_send
    participant B as AscendPDBackend<br/>sender mixin
    participant C as MooncakeChannel<br/>或 Hccl / Hixl
    participant R as D 节点 receiver<br/>alloc 线程

    S->>S: _pd_maybe_capture_spec 构建 PDTransferSpec
    S->>S: _pd_build_send_instructions 对齐 chunk 算出 start 和 end
    S->>W: metadata.pd_send_instructions
    W->>E: execute_send(instr, kvcaches)
    E->>E: token_db.process_tokens 推导 chunk key
    E->>B: backend.allocate(shapes, dtypes, fmt)
    B-->>E: MemObj 列表
    E->>E: npu_connector.batched_from_gpu 从 paged pool 聚合
    opt 混合模型
        E->>E: _gather_state_pages 只取最后边界的 state page
    end
    E->>B: batched_submit_put_task(keys, objs, transfer_spec=instr)
    B->>B: 熔断检查 _peer_alloc_backoff
    B->>B: _ensure_peer_connection 执行通道握手并建立 alloc REQ
    B->>R: AscendAllocRequest 带 token 上下文
    R->>R: 按接收缓冲与 L1 探针去重，再分配页并 put
    R-->>B: AscendAllocResponse
    alt alloc_failed
        B->>B: 释放 pinned 对象，设置 backoff 后返回
    else 正常
        B->>C: batched_write(objects, spec)
        C->>R: RDMA 写入 receiver 的 NPU 页
        C-->>B: 页数
    end
    E->>B: release_memory_objects(objs)
    E-->>W: 完成并记录日志 PD SEND
```

*图 14　P 侧发送（push 模式）。代理的工作方式不影响这一侧；并发方式下这段发送与 D 侧的等待同时进行。*

四个要点：

- **只在本步调度了该请求的步骤生成发送指令**（`_pd_build_send_instructions`，:1456-1463）。请求等待异步 L1 加载时，有的调度步不会把它下发给 worker；这些步骤生成的指令会随步骤一起丢弃，而发货单的 `sent_end` 已经推进，对应区间的 KV 就永远不会发送。
- **发送范围 = L1 命中前缀 + 本步新计算的 token**（:1463-1466）。两者均已在 paged pool 中，均可发送；若不发送 L1 命中部分，D 侧将出现只能重算的空缺。
- **按 PD chunk 对齐**（:1479-1483）。尚未计算完成时向下取整至 chunk 边界；全部计算完成后发送至 prompt 末尾。
- **引用计数约定**：`batched_submit_put_task` 的约定是"调用方负责释放 `allocate()` 产生的引用"。`PDEngine` 未经过存储管理器，因此由其承担调用方职责——在 `try/finally` 中执行 `release_memory_objects(objs)`（`pd_engine.py:854-859`）。

### 4.3 D 侧：接收 → 观察 → 合并 → 加载

**定位**：图 7 的 `AscendPDReceiverMixin`（接收）→ 图 4 的 scheduler 钩子（合并）→ 图 6 的 `execute_pd_load`（加载）。

```mermaid
sequenceDiagram
    autonumber
    participant DW as D Worker 进程
    participant B as AscendPDBackend<br/>receiver
    participant E as PDEngine
    participant DS as D 调度器进程<br/>Connector + RequestLedger
    participant V as vLLM Scheduler

    Note over DW,B: 后台 alloc 线程持续接收 chunk 并 put 至 data

    DW->>DW: start_load_kv
    DW->>E: drain_arrived_keys 和 drain_removed_keys
    E-->>DW: 新到与已释放的 key 集合
    DW->>E: received_prefix_tokens(token_ids)
    E-->>DW: 已到达的 chunk 对齐前缀长度
    DW->>DS: build_connector_worker_meta 发 MPPDWorkerMetadata
    DS->>DS: update_connector_output 维护 _pd_arrived 与 _pd_landed
    V->>DS: get_num_new_matched_tokens(request, num_computed_tokens)
    alt 请求带 pd_expected 标记
        DS->>DS: 登记等待 ExpectedWaiter.register
        DS-->>V: 返回预告范围内的 token 数
        V->>DS: update_state_after_alloc 分配块
        loop 每个调度步的 build_connector_meta
            DS->>DS: _pd_advance_expected_waits 检查 KV 到达进度
        end
        Note over DS: 到达末端达到预告末端则继续；超时则改为重算
    else 请求不带标记
        DS->>DS: _pd_reached 从本地覆盖点向后遍历到达集合
        alt 部分到达且未超时
            DS-->>V: 返回 None，本轮等待，下一步再查询
        else 完整到达或超时
            DS->>DS: ledger.update_coverage(apc, l1, pd)
            DS-->>V: ledger.external_tokens
        end
    end
    V->>DS: build_connector_meta(scheduler_output)
    DS->>DS: _pd_build_load_instructions 每请求一次
    DS->>DW: metadata.pd_load_instructions
    DW->>E: execute_pd_load(instr, kvcaches)
    E->>B: _lookup(key, pin=True)
    E->>E: npu_connector.batched_to_gpu 做 D2D 落地
    E->>B: release(key) 归还 staging 页
    E-->>DW: failed_blocks 和 landed_end
    DW->>DS: get_finished 报 finished_recving
    DS->>DS: 过滤不应上报的 finished_recving
    DS-->>V: 释放 WAITING_FOR_REMOTE_KVS
    V->>DW: 首个计算步
```

*图 15　D 侧。带标记的请求走左侧分支：先登记等待，再由调度器每步检查到达进度。worker 负责观测到达情况，决定由 scheduler 侧的账本与等待策略完成。*

四个需要说明的要点：

1. **"到达"基于内容寻址**。worker 上报"接收缓冲中现有哪些 chunk key"，不掌握等待中的请求信息；scheduler 使用请求自身的 token 推导 key，从 decoder 自身覆盖点（L1 命中与 APC 命中的较大者）所在的 chunk 起，向后连续匹配（`_pd_reached`，:1556-1578）。因此不需要任何按请求下发的传输参数；并发代理只在 decode 请求上写入 `pd_expected` 这一个标记。
2. **部分到达时有界等待**。不带标记的请求若发现传输已经开始但尚未到齐，`pd_pending_timeout`（默认 3 秒）内返回 `None`，vLLM 于下一步再查询；超时则按已到达部分计算，缺失部分重算（`_pd_maybe_wait_for_arrival`，:1332-1405）。
3. **带标记的请求不会因为“尚无到达”而重算**。它登记的是一次预告的等待，使用另外两个上限（§4.8）；只有在等待超时之后才转为本地重算。
4. **`finished_recving` 上报对象错误会触发 vLLM 断言、导致引擎异常退出**，因此 scheduler 侧和 worker 侧各有一道过滤。该问题在压力测试中发现，详见 §7.2。

### 4.4 Pull 模式

**定位**：图 7 中两个 mixin 内与 pull 相关的方法。

```mermaid
sequenceDiagram
    autonumber
    participant SM as Sender mixin<br/>P 侧主线程
    participant DL as Sender done 监听线程
    participant RM as Receiver mixin<br/>D 侧 alloc 线程
    participant NC as D 侧 NPUConnector<br/>to_gpu 时拉取

    SM->>SM: _wait_for_backpressure 固定页数不超过高水位
    SM->>SM: ref_count_up 固定 MemObj
    SM->>RM: PullReadyNotif 带 sender 的页表引用
    RM->>RM: 按接收缓冲和 L1 探针去重
    alt eager 模式
        RM->>RM: 分配 NPU 页并 batched_read 立即拉取 再 put
        RM-->>SM: PullReadyDoneAck
        RM->>DL: PullDoneSignal 先回 ack 再发 done
    else delay 模式
        RM->>RM: 只建 ProxyMemoryObj 不分配页
        RM-->>SM: PullReadyDoneAck
        NC->>SM: batched_to_gpu 时按需 RDMA 读
        NC->>DL: PDTransferContext.send_done_now 发 done
    end
    DL->>DL: _handle_pull_done 释放已固定的 MemObj
    Note over DL: 未收到 done 时按 pd_pull_pending_ttl 清理
```

*图 16　Pull 模式。发送端固定页面，待接收端读取完成并发送 done 后才释放。*

Pull 模式的三项保护机制，用于防止接收端异常或过慢导致发送端内存耗尽：

| 机制 | 字段 | 默认值 | 位置 |
| :-- | :-- | --: | :-- |
| 背压高水位 | `pd_pull_backpressure_reserve_pct` | 2% | `sender_mixin.py:193-226` |
| TTL 清扫 | `pd_pull_pending_ttl` | 360 秒 | `sender_mixin.py:164-191` |
| 熔断 | `pd_alloc_fail_backoff_ttl` | 2 秒 | `sender_mixin.py:412-439` |

一个关键细节：**ack 必须先于 done 发出**（`receiver_mixin.py:570-576`）。发送端的 done 监听线程与主线程并发执行，若 done 先到达而主线程尚未登记 `_pull_pending`，该记录将永远不会被释放。因此接收端先在 REP 套接字上回复 ack，再执行 post-ack 回调发送 done；发送端另设有 `_early_pull_done` 作为补偿机制。

### 4.5 Store-through：D 节点将 PD 前缀写入 L1

**定位**：图 4 的 `_pd_inject_store_through`。

```mermaid
sequenceDiagram
    autonumber
    participant DS as D 调度器进程<br/>Connector
    participant T as LMCacheMPRequestTracker<br/>lmcache dev
    participant DW as D Worker 进程<br/>上游 wait_for_save
    participant Srv as 本节点 lmcache server

    DW-->>DS: MPPDWorkerMetadata.pd_loaded 连续落地前缀
    DS->>DS: _pd_landed 取各请求的最大值
    DS->>T: 读 num_stored_tokens 与 allocated_block_ids
    DS->>DS: _pd_inject_store_through 仅存储完整的 server chunk
    DS->>DS: metadata.requests.append 一条 STORE 指令
    DS->>T: increase_num_stored_tokens 防止重复下发
    DS->>DW: 随 build_connector_meta 下发
    DW->>Srv: 经上游 STORE 流程，D2H 后写入 L1
    Note over DS,Srv: 下次相同 prompt 到达时 alloc 线程的 L1 探针命中，P 节点不再重传
```

*图 17　Store-through。*

背景：上游不允许 decoder 存储缓存——`_can_store` 仅对 producer 为真，且存储范围限定于"已计算 token"，经 PD 加载的前缀不在其中。导致相同 prompt 再次到达时，D 侧缓存为空，P 只能全量重传（`connector.py:1702-1725`）。

实现方式是**复用上游自身的存储数据通路**：对每个"worker 确认连续落地的前缀"超过 `num_stored_tokens` 的请求，追加一条 `direction="STORE"` 的 `LMCacheMPRequestMetadata`，并推进水位线以维持"已存储"不变量。

两点约束：

- 仅存储**完整的 server chunk**，PD 尾部不足一个 server chunk 的部分不存储。建议将 PD chunk 设置为与 server chunk 相等以获得完整覆盖。
- 仅存储 `landed_end` 以内的范围——中间存在空缺则必须截断，否则会将未成功加载的无效数据块写入 L1。

### 4.6 Mooncake 握手

**定位**：图 8 的 `MooncakeChannel.lazy_init_peer_connection` + 图 11。

```mermaid
sequenceDiagram
    autonumber
    participant SE as Sender 侧<br/>MooncakeChannel
    participant Z as ZMQ init 侧信道<br/>tcp REQ 连接 10 秒超时
    participant RE as Receiver 侧<br/>MooncakeChannel._init_loop

    SE->>SE: _register_buffers 建 TransferEngine 并注册 CPU 与 NPU 缓冲
    SE->>Z: MooncakeInitRequest 带 local_id 和 engine_name
    Z->>RE: 转发
    RE->>RE: _connect_to_peer 记下对端 engine_name
    RE-->>Z: MooncakeInitResponse 带 engine_name
    Z-->>SE: 记入 remote_engine_dict
    SE->>Z: MooncakeMemInfoRequest 带本端缓冲表
    Z->>RE: 转发
    RE->>RE: _store_remote_mem_info 存对端缓冲表
    RE-->>Z: MooncakeMemInfoResponse 带对端缓冲表
    Z-->>SE: 记入 remote_peer_buffers
    Note over SE,RE: 之后每次传输 batch_transfer_sync 按页地址直接 RDMA 不再握手
```

*图 18　Mooncake 握手。与 HCCL/HIXL 通道采用相同模板：经 ZMQ 交换布局表，随后按页地址进行 RDMA 传输。*

### 4.7 暂存 chunk 在接收端的生命周期

**定位**：图 7 中 `AscendPDBackend.data`，即接收缓冲字典。

```mermaid
flowchart LR
    A["收到 AscendAllocRequest<br/>去重后仍缺失的 chunk"] --> B["allocate 分配 NPU 页<br/>不足时由 _evict_oldest_landed 逐出最早的"]
    B --> C["put(key, obj)<br/>进入 backend.data"]
    C --> D["sender batched_write<br/>数据落页"]
    D --> E["drain_arrived_keys 上报<br/>scheduler 记入 _pd_arrived"]
    E --> F["execute_pd_load<br/>_lookup 且 pin"]
    F --> G["batched_to_gpu<br/>D2D 写入 paged pool"]
    G --> H["ref_count_down<br/>release(key) 释放页"]
    H --> I["drain_removed_keys 上报<br/>scheduler 从 _pd_arrived 中移除"]
    E -. "超时重算 / 抢占 / 单次 prompt<br/>不会被加载" .-> J["被 _evict_oldest_landed 逐出<br/>同样通过 removed 上报"]

    classDef ok fill:#DFF2E1,stroke:#2E8B57,color:#111111
    classDef warn fill:#FDE6C8,stroke:#C56A0B,color:#111111
    class B,J warn
    class H,I ok
```

*图 19　接收缓冲为有界的暂存区。*

若无 `release` 与逐出机制，接收缓冲在压力下将单调增长直至占满。被逐出的 key 通过 `drain_arrived_keys` 的差分上报（`pd_engine.py:1161-1183`），使 scheduler 的到达集合中不残留已释放 chunk 的记录。

### 4.8 并发代理：decoder 等待一次预告的传输

**定位**：图 3 的 `ExpectedWaiter`，以及图 4 中 `get_num_new_matched_tokens`、`build_connector_meta`、`get_finished` 三个钩子里为带标记的请求增加的分支。

并发代理下，decode 请求在 P 节点开始计算的同时到达 decoder。此时接收缓冲里没有任何属于它的 chunk，按 §4.3 的规则会被判定为“传输不会发生”而立即重算。带标记的请求因此改走下面的流程。

```mermaid
sequenceDiagram
    autonumber
    participant Px as pd_proxy
    participant DS as D 调度器进程<br/>连接器
    participant V as vLLM 调度器
    participant DW as D Worker 进程<br/>连接器
    participant P as P 节点

    Px->>DS: decode 请求，带 pd_expected 标记
    V->>DS: get_num_new_matched_tokens
    DS->>DS: _pd_expected_end 计算预告末端
    DS->>DS: ExpectedWaiter.register 登记等待
    DS-->>V: 外部命中数 = 预告末端 − 已计算 token 数
    V->>DS: update_state_after_alloc
    V->>DS: build_connector_meta
    DS->>DW: 告知等待中的请求；RETRIEVE 指令
    DW->>DW: 提交 L1 取回，记下等待中的请求
    P->>DW: chunk 陆续到达接收缓冲
    loop 每个调度步
        V->>DS: build_connector_meta
        DS->>DS: _pd_advance_expected_waits 检查到达进度
    end
    DS->>DW: 加载指令
    DW->>DW: 加载到达的 chunk
    DW-->>DS: get_finished：PD 与 L1 均完成后放行
    DS-->>V: finished_recving
    V->>DW: 首个计算步
```

*图 20　带标记的请求在 decoder 侧的完整过程。查找、分配与 L1 取回都在 P 节点计算期间进行；只有对 KV 的等待留到传输到达之后。*

**第一步：查找时登记等待**（`_pd_expected_end`，`connector.py:1580-1604`）。

vLLM 只在分配前调用一次 `get_num_new_matched_tokens`。带标记的请求在这次调用里不能按“已经到达多少”回答，而要回答“将会到达多少”。不需要等待的情况有四种：请求没有标记；等待被关闭（`pd_expected_timeout` 为 0）；decoder 上没有配置 PD；decoder 自身的覆盖（L1 命中与 APC 命中的较大者）已经到达预告末端。

需要等待时（`connector.py:1092-1129`）：

- 预告末端取“prompt 按 chunk 对齐的长度”与“prompt 长度减一”中的较小者。最后一个 token 始终由 decoder 本地计算。
- 起点取自身覆盖点向下对齐到 chunk 的位置。P 节点可能不发送自己 L1 命中的那一段，接收缓冲里的 chunk 不一定从 token 0 开始。
- 账本的 `pd_tokens` 暂记为起点，并向 `ExpectedWaiter` 登记等待。
- 向 vLLM 上报“预告末端减去已计算 token 数”作为外部命中数。

上报之后，vLLM 立即为请求分配块，并让它进入等待远端 KV 的状态；上游连接器照常发起 L1 取回。这里与《TTFT 优化分析》当初的提案不同：提案让查找返回 `None`，由 vLLM 下一步重查，请求因此不会分配块，L1 取回也无法提前开始。

**第二步：每个调度步检查到达进度**（`_pd_advance_expected_waits`，`connector.py:1606-1667`）。

请求已经分配了块，vLLM 不会再调用它的查找，到达进度必须由调度器每步主动检查。检查位于 `build_connector_meta`，对每个等待中的请求，从它的起点起数连续到达的 chunk，再交给 `ExpectedWaiter.observe`（`expected_wait.py:82`）判断。

```mermaid
flowchart TD
    A["每个调度步<br/>build_connector_meta"] --> B{"有等待中的请求？"}
    B -->|"否"| Z["结束"]
    B -->|"是"| C["用请求自身的 token 推导 chunk key<br/>从起点起数连续到达的 chunk"]
    C --> D{"到达末端不小于预告末端？"}
    D -->|"是"| E["就绪：账本记录到达的范围<br/>随后照常生成加载指令"]
    D -->|"否"| F{"尚无 chunk 到达<br/>且已超过等待首个 chunk 的上限？"}
    F -->|"是"| G["失败：生成重算指令<br/>范围为预告的区间"]
    F -->|"否"| H{"已有 chunk 到达<br/>且超过无进展的上限？"}
    H -->|"是"| G
    H -->|"否"| W["继续等待：本步不生成加载指令<br/>下一步再检查"]
```

*图 21　每步检查的决定（`ExpectedWaiter.observe`）。*

| 结果 | 条件 | 后续动作 |
| :-- | :-- | :-- |
| 就绪 | 到达末端不小于预告末端 | 账本的 `pd_tokens` 更新为到达末端；加载指令由原有逻辑生成（`connector.py:1846`） |
| 继续等待 | 未就绪，且未超过上限 | 本步不生成加载指令（`connector.py:1866`） |
| 失败 | 等待首个 chunk 超过 30 秒，或开始到达后 10 秒无进展 | 生成一条重算指令，范围为预告的区间（`connector.py:1669`） |

两个上限都可以配置。重复登记保留第一次的开始时间，vLLM 再次查找同一请求时不会重新获得等待预算。

**第三步：worker 在两个条件都满足后放行**（`_pd_release_announced`，`connector.py:758-786`）。

带标记的请求多了一个风险：它的 L1 取回可能先于 PD 传输完成。上游连接器会把“L1 取回完成”作为 `finished_recving` 上报，vLLM 收到后即开始计算，而此时预告范围内的块还是空的。因此对这类请求，worker 把上游的信号理解为“L1 取回完成”，等 PD 加载也完成后再放行。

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

*图 22　worker 侧的放行逻辑。没有 L1 取回的请求只需要 PD 加载完成。*

配套的两处改动：

- scheduler 通过 `metadata.pd_wait_requests` 告诉 worker 哪些请求在等待，每个请求只告知一次（`connector.py:948-957`）；worker 在 `start_load_kv` 中把它们记入 `_pd_wait_local`（`connector.py:559`）。
- `_pd_note_load_done` 对带标记的请求只记录“PD 加载完成”，不再直接加入放行集合（`connector.py:701-705`）。

**重算指令**。等待失败时生成的加载指令带 `recompute=True`。worker 收到后不搬运数据，而是把指令覆盖范围内的块标记为加载失败，并记为加载完成（`connector.py:601-618`），由 vLLM 重算这些块。

### 4.9 加载指令未被确认时的兜底

**定位**：图 6 的 `PDLoadInstruction.recompute`，以及图 4 的 `_pd_stale_load_orders`。

加载指令对每个请求只下发一次。如果 worker 从未执行它，就没有任何上报，请求会一直停在等待远端 KV 的状态。本分支为此增加一个计时：加载指令下发时记下时间（`connector.py:1897`），之后的 10 秒内（`pd_load_timeout`）若没有 worker 上报、没有确认落地、请求也没有被调度，就重发一条重算指令（`connector.py:1900`）。scheduler 在 `update_connector_output` 中移除已经结束的计时（`connector.py:964-972`）。

```mermaid
flowchart LR
    A["下发加载指令<br/>记下时间"] --> B{"pd_load_timeout 内出现<br/>worker 上报、确认落地或请求被调度？"}
    B -->|"是"| C["结束计时"]
    B -->|"否，已超时"| D["重发重算指令<br/>范围为空"]
    D --> E["worker 把请求的全部块标记为失败<br/>并记为加载完成"]
    E --> F["vLLM 重算这些块"]
```

*图 23　加载指令未被确认时的兜底（`_pd_stale_load_orders`）。范围为空的重算指令覆盖请求的全部块；图 21 中等待超时的重算指令只覆盖预告的区间。*

---

## 5. 代码走读（图 → 代码）

### 5.1 `ledger.py`：请求账本

**定位**：图 5 的 `RequestLedger`。文件 `lmcache_ascend/v1/mp_pd/ledger.py`，共 192 行。

**阅读顺序**：`KVSource`（:33）→ `Segment`（:41）→ `RequestLedger.update_coverage`（:94）→ `_resolve_segments`（:112）→ `external_tokens`（:157）。

```python
# ledger.py:122-138（节选）—— 三个覆盖长度，一张分段图
reaches = [
    (self.apc_tokens, KVSource.APC),
    (self.l1_tokens, KVSource.L1),
    (self.pd_tokens, KVSource.PD_IN),
]
priorities = [KVSource.APC, KVSource.L1, KVSource.PD_IN]

def owner(pos: int) -> Optional[KVSource]:
    for src in priorities:
        if pos < reach_by_source[src]:
            return src
    return None

breakpoints = sorted({r for r, _ in reaches if r > 0})
```

示例：prompt 1000 个 token，`apc=128`、`l1=512`、`pd=768`。

```text
token:   0         128                  512                  768        1000
         |   APC    |        L1         |       PD_IN        |  新计算的 token
来源:    vLLM 前缀缓存   本节点 lmcache server   P 节点直传到达        本地 prefill
```

断点为 `{128, 512, 768}`，逐段调用 `owner(pos)` 判定：`[0,128)` 只有 APC 覆盖 → APC；`[128,512)` L1 覆盖 → L1；`[512,768)` 只有 PD 覆盖 → PD_IN。

```python
# ledger.py:157-166 —— 上报给引擎的数
@property
def external_tokens(self) -> int:
    total_reach = max(self.l1_tokens, self.pd_tokens)
    return max(0, total_reach - self.apc_tokens)
```

本例 `external = max(512, 768) − 128 = 640`。APC 部分引擎已通过 `num_computed_tokens` 计入，不应重复计算。

另一个体现优先级的示例：`apc=600, l1=512, pd=768` → `[0,600)` 全部归 APC（L1 覆盖的 512 个 token 被 APC 完全覆盖，不产生额外开销），`[600,768)` 归 PD_IN，`external = 168`。

> **说明**：账本本身不搬运 KV，仅回答每段 token 的 KV 应来自何处。每次 `update_coverage` 均从头重新计算全部分段，因此不存在增量状态的残留问题。

**调用方**：`get_num_new_matched_tokens` 读 `external_tokens`；`_pd_build_load_instructions` 读 `pd_receive_segments()`（只把 PD_IN 段下发给 worker 加载）；`describe()` 进调试日志。

### 5.2 `group_geometry.py`：几何分类的确定性

**定位**：图 5 的 `GFn`。文件 `lmcache_ascend/v1/mp_pd/group_geometry.py`，共 419 行。

```mermaid
flowchart TD
    S["遍历 kv_caches 的每个 entry<br/>build_group_geometries"] --> R{"原始页视图<br/>4 维 且第 2、3 维都是 1<br/>且 dtype 是 int8 或 uint8"}
    R -->|"是"| REC["recurrent 组<br/>page_size_bytes = 第 4 维长度"]
    R -->|"否"| A{"attention 形态<br/>（k, v）对 / 2×nb×bs×H×D / nb×bs×H×D"}
    A -->|"是"| ATT["attention 组<br/>按 (H, D) 分桶<br/>shape = (L, 2, chunk, H, D)"]
    A -->|"否"| M{"MLA 平面元组<br/>每个都是 nb×bs×1×w<br/>且宽度或 dtype 不同"}
    M -->|"是"| MLA["MLA 组<br/>按（展平宽度, dtype）分桶<br/>shape = (L, 1, chunk, 1, 展平宽度)"]
    M -->|"否"| SL{"recurrent 状态列表<br/>rank 一致 且 num_blocks 一致"}
    SL -->|"page-packed"| REC2["recurrent 组<br/>region = 首个 state 的块步长字节"]
    SL -->|"slice-planes"| REC3["recurrent 组<br/>region = 各 state 字节之和"]
    SL -->|"都不是"| ERR["抛出 ValueError<br/>字节级传输不做推测"]
    SL -->|"不是状态列表"| NONE["返回 None<br/>调用方回退旧的模型配置几何"]
    SORT["最后排序<br/>attention 组在前 recurrent 组在后<br/>各组按首层序号"]
    ATT --> SORT
    MLA --> SORT
    REC --> SORT
    REC2 --> SORT
    REC3 --> SORT

    classDef ok fill:#DFF2E1,stroke:#2E8B57,color:#111111
    classDef warn fill:#FDE6C8,stroke:#C56A0B,color:#111111
    classDef bad fill:#F8D7DA,stroke:#C0392B,color:#111111
    class ATT,MLA,REC,REC2,REC3 ok
    class NONE warn
    class ERR bad
```

*图 24　几何分类决策树。判定顺序就是源码 `build_group_geometries` 里 :353-376 的顺序。*

**仅依据张量的 shape / stride / storage，不依赖模型配置，不做运行时探测。** 四条硬性规则（均有单元测试覆盖）：

| 规则 | 代码 | 规避的问题 |
| :-- | :-- | :-- |
| 状态列表的 rank 必须一致 | :273-278 | MLA 风格的 `(k, v)` 对两半 rank 不同，被误判为 recurrent |
| page-packed 形态意味着同一个后备池 | :279-295 | 分属不同 storage 的张量无法构成带填充的共享页 |
| page-packed 视图最内层必须连续 | :127-136 | `as_strided` 静默读取错位数据 |
| slice-planes 必须是稠密连续切片 | :297-304 | 同上 |

MLA 的 flatten 实现为**字节数求和后除以首个平面的 itemsize**（:238-247），因此 DeepSeek V4 中 int8 latent + fp16 scale 的混合 dtype 平面也可合并为一个平面；总字节数不是 itemsize 整数倍时抛出异常。

**第一组必须为注意力组的原因**：组合对象协议把第一个 shape 当作主注意力组（token 维、尾部 chunk 收窄都按它算），而 Qwen3.8 这类交错模型第一层是线性层，所以要显式排序（:416-418）。

### 5.3 `backend.py` + 两个 mixin：后端组合

**定位**：图 7。`backend.py` 461 行、`sender_mixin.py` 748 行、`receiver_mixin.py` 597 行。

**阅读顺序**：`backend.py:49`（类定义）→ `__init__`（:69-209）→ `initialize_allocator`（:211-288）→ `allocate`（:290-334）→ `release`（:442-461）→ sender 的 `batched_submit_put_task_push`（:462-572）→ receiver 的 `_allocate_and_put`（:176-264）和 `_mem_alloc_loop`（:523-597）。

```python
# backend.py:314-320 —— 谁在哪种内存上分配页
use_cpu = self.pd_config.buffer_device == "cpu" or (
    self.pd_config.role == "sender" and self.use_cpu_offload
)
alloc_type = "cpu" if use_cpu else "gpu"
obj = self.memory_allocator.allocate(
    shapes, dtypes, fmt=fmt, allocator_type=alloc_type
)
```

```python
# sender_mixin.py:418-439（节选）—— 按对端熔断
with self._peer_alloc_backoff_lock:
    now = time.monotonic()
    backoff_until = self._peer_alloc_backoff.get(receiver_id, 0)
    if now < backoff_until:
        ...
        # NOTE: Do NOT call release_memory_objects here.
        return
```

> **说明**：熔断跳过时**不能**释放对象——此时尚未执行 `ref_count_up`，而调用方 `PDEngine` 会在 `finally` 中释放一次。多释放一次将导致分配器的双重释放，这是引用计数代码中的典型错误。

`initialize_allocator` 中关于 2MB 对齐的注释（:229-269）同样值得说明：`torch.empty()` 返回的指针不保证 2MB 对齐，将导致 HCCL/HIXL 注册内存失败；因此多申请 2MB、向上对齐，并使用视图而非拷贝；同时**有意不使用** `init_gpu_memory_allocator()`，否则 `free_blocks` 将指向未对齐的原缓冲。

### 5.4 `mooncake_channel.py`：新通道

**定位**：图 8 的 `MC`。文件 679 行，其中约前 235 行为模块级的自适应辅助函数。

**阅读顺序**：`_load_mooncake`（:74）→ `_resolve_opcodes`（:172）→ `_resolve_notify_arg`（:201）→ `MooncakeChannel._register_buffers`（:270）→ `lazy_init_peer_connection`（:364）→ `batched_write / batched_read`（:580-616）。

```python
# mooncake_channel.py:575-578 —— 对不同 Mooncake 构建布局的自适应
args = [target, local_addrs, remote_addrs, lengths, opcode]
if self._notify_arg is not _NO_NOTIFY_ARG:
    args.append(self._notify_arg)
_check_status(self.engine.batch_transfer_sync(*args), what)
```

上述适配均来自实际部署中遇到的问题：

| 问题 | 代码中的处理 |
| :-- | :-- |
| canonical wheel 和部分 vllm-ascend 镜像中重新打包的包，API 位置不同 | `_load_mooncake` 依次试 `mooncake.transfer_engine`、`mooncake.engine`、包顶层 |
| `TransferOpcode` 成员拼写不同（`WRITE` / `OP_WRITE` / `Write` …） | `_resolve_opcodes` 逐个尝试，**匹配失败时抛出错误并列出可见成员，不以整数值回退**——传输方向错误将直接导致数据损坏 |
| 重打包版本 `batch_transfer_sync` 多一个 `TransferNotify` 参数 | `_resolve_notify_arg` 解析空操作成员，`_NO_NOTIFY_ARG` 哨兵表示"无需该参数" |
| pybind 返回值 0 / None / True 都表示成功 | `_check_status` 统一判断 |
| `MC_TRANSFER_TIMEOUT` 不大于 2 倍 `ASCEND_TRANSFER_TIMEOUT` 时传输会提前超时 | `_validate_transfer_timeouts` 启动即告警 |

### 5.5 `pd_engine.py`：装配、发送、加载

**定位**：图 6。文件 1475 行，为本分支规模最大的两个文件之一。

**阅读顺序**：5 个数据类（:77-200）→ `build_pd_chunk_db`（:221）→ `L1QueryOracle`（:264）→ `PDEngine.maybe_create`（:469）→ `_build_config_shim`（:492）→ `assemble`（:540）→ `execute_send`（:711）→ `execute_pd_load`（:1185）。

```python
# pd_engine.py:506-538（节选）—— 配置适配层：冻结后端仅读取 pd_* 属性名
shim = SimpleNamespace(
    pd_role=self.pd_role,
    pd_buffer_size=int(extra["pd_buffer_size"]),
    pd_buffer_device=extra.get("pd_buffer_device", "npu"),
    pd_peer_host=extra.get("pd_peer_host", default_peer_host),
    pd_peer_init_port=extra.get("pd_peer_init_port"),
    pd_peer_alloc_port=extra.get("pd_peer_alloc_port"),
    pd_skip_proxy_notification=True,
    transfer_channel=extra.get("transfer_channel", "hccl"),
    ...
)
shim.get_extra_config_value = get_extra_config_value
```

`assemble`（:540-705）将几何信息转换为装配参数，依次执行六步：推导组几何 → 解析每组的 tokens-per-block → 校验"至少一个注意力组、至多一个 recurrent 组"→ 构造 `LMCacheMetadata` → 建后端 + chunk 数据库 → 每个注意力组建一个 NPU 连接器。

```python
# pd_engine.py:1132 —— 状态页的块号必须使用 recurrent 组自身的 tokens-per-block
blk = rec_block_ids[(end - 1) // rec_tpb]
```

该行是 hybrid 传输中最易出错之处。注意力组的 block size 可能为 16，recurrent 组可能为 64；若以注意力组的步长索引 recurrent 的块表，状态页将写入错误的槽位。因此 `_resolve_group_layout` 在无法获取 `rec_tpb` 时直接抛出异常（:950-957）。

`execute_pd_load`（:1185-1389）的返回值是 `(failed_blocks, landed_end)`，`landed_end` 是**从 `start` 起连续成功的 chunk 的末端**——store-through 只存这个范围以内的数据。

### 5.6 连接器的 12 个钩子

**定位**：图 4。文件共 1984 行，为本分支规模最大的文件。§3.2 的表格为其概览，本节重点说明其中四处。

**① 合并查询**（`get_num_new_matched_tokens`，:1047-1155）——本分支的核心逻辑：

```python
# connector.py:1086-1092、1129-1148（节选）
l1_tokens = tracker.num_lmcache_hit_tokens if tracker else 0
expected_end = self._pd_expected_end(
    request, num_computed_tokens, l1_tokens
)
if expected_end is not None:
    ...                      # 带标记：登记等待，上报预告范围（见 ④）
    return expected_end - num_computed_tokens, True
pd_tokens = self._pd_union_prefix(
    request, l1_tokens, num_computed_tokens
)
if self._pd_maybe_wait_for_arrival(request, l1_tokens, pd_tokens):
    ...                      # 部分到达：返回 None，vLLM 下一步再查询
    return None, False
ledger = self._ledger_for(request.request_id)
ledger.update_coverage(num_computed_tokens, l1_tokens, pd_tokens)
external = ledger.external_tokens
# 整段命中时减 1，保证最后一个 token 由本节点计算
if max(l1_tokens, pd_tokens) >= len(request.all_token_ids):
    external = max(0, external - 1)
return external, external > 0
```

带标记的请求在第一次查找时走上面的分支；等待结束后，它不再经过这里，而是由每步检查接手（见 ④）。

**② 到达范围的遍历**（`_pd_reached`，:1556-1578）：

```python
# connector.py:1566-1578（节选）
base = base_tokens // chunk * chunk
reached = 0
for start, end, key in self._pd_key_db.process_tokens(tokens=token_ids):
    if start < base:
        continue
    if key_str not in self._pd_arrived:
        break                      # 遇到空缺即停止
    reached = end                  # 连续到达则继续推进
return reached
```

`base_tokens` 是 decoder 自身的覆盖点，即 L1 命中与 APC 命中的较大者。起点所在的 chunk 尚未到达时结果为 0：起点以下有空缺时，不能从接收缓冲里取用任何 chunk。

**③ 重置后的死锁保护**（:1066-1085）：请求的 PD 加载已经下发并上报过一次后，若 vLLM 因加载块无效或抢占将其重置（`num_computed_tokens == 0`），此处直接返回 `0, False`，交由其本地重算。否则再报一次外部命中会把请求重新送回 `WAITING_FOR_REMOTE_KVS`，而加载指令是一次性的，永远不会有第二次 `finished_recving`——请求将永久阻塞。

**④ 每步检查等待**（`_pd_advance_expected_waits`，:1606-1667）：

```python
# connector.py:1620-1648（节选）
for req_id in self._pd_wait.request_ids():
    tracker = trackers.get(req_id)
    wait = self._pd_wait.get(req_id)
    ...
    reached = self._pd_reached(tracker.get_token_ids(), wait.base)
    state = self._pd_wait.observe(req_id, reached, now)
    if state == WAITING:
        continue
    self._pd_wait.pop(req_id)
    ...
    if state == READY:
        # 到达：让加载指令照常处理已经到达的范围
        ledger.update_coverage(
            ledger.apc_tokens, ledger.l1_tokens,
            min(reached, wait.load_end),
        )
    else:
        # 超时：预告范围内的内容一律不用，转为本地重算
        self._pd_wait_failed[req_id] = wait
```

这段代码每个调度步对每个等待中的请求执行一次。它只负责把到达进度交给等待策略，决定（继续等待、就绪、失败）由 `ExpectedWaiter` 给出。

### 5.7 `expected_wait.py`：等待策略

**定位**：图 5 的 `ExpectedWait`、`ExpectedWaiter` 与 `wait_record`。文件 133 行，只依赖 Python 标准库。

**阅读顺序**：`ExpectedWait`（:28）→ `ExpectedWaiter.register`（:53）→ `ExpectedWaiter.observe`（:82）→ `wait_record`（:115）。

```python
# expected_wait.py —— observe 的判断顺序
if reached > wait.reached:          # 有进展：更新到达末端和时间
    wait.reached = reached
    wait.last_progress = now
if wait.reached > wait.base:
    wait.transfer_started = True
    if wait.first_arrival is None:
        wait.first_arrival = now
if wait.reached >= wait.load_end:
    return READY                   # 到达末端不小于预告末端
if (not wait.transfer_started
        and now - wait.started >= self.start_timeout):
    return FAILED                  # 尚无 chunk 到达，超过首个 chunk 的上限
if (wait.transfer_started
        and now - wait.last_progress >= self.stall_timeout):
    return FAILED                  # 已开始到达，超过无进展的上限
return WAITING
```

判断顺序有三点含义：

- **就绪优先于超时**。到达末端一旦达到预告末端，即使同时超过了上限，结果也是就绪。
- **两个上限的计时起点不同**。首个 chunk 的上限从请求到达 decoder 时开始计，因为 P 节点需要先完成 prefill；无进展的上限从最近一次有进展时开始计。
- **未登记的请求返回失败**。没有任何对象在等待它，连接器据此不把它留在等待状态。

`wait_record` 在等待结束时生成追踪记录的字段（`wait_ms`、`first_ms`、`pd`、`need`），见 §5.8。

### 5.8 `trace.py`：时延追踪

**定位**：图 5 的 `RequestTracer`。文件 324 行，只依赖 Python 标准库。

`RequestTracer` 为每个请求保存两类数据：时间戳（`mark`，同名标记只记录第一次）和命名值（`set`、`set_once`）。`ms` 计算两个标记之间的毫秒数，`emit` 输出一条 `PDTRACE` 记录。开关 `pd_trace` 关闭时，这些方法全部为空操作。

**阅读顺序**：`RequestTracer.emit`（:100）→ `mark`（:116）→ `ms`（:133）→ `trace_line`（:222）→ `parse_trace_line`（:245）→ `summarize`（:265）。

| 进程 | 角色 | 记录 | 内容 |
| :-- | :-- | :-- | :-- |
| P 调度器 | sched | `request` | L1 查询、到分配的等待、L1 取回等待、排队、计算到响应、总时延 |
| D 调度器 | sched | `request` | L1 查询、到分配的等待、等待 KV 加载、排队、首个计算步、首 token 时延，以及账本的 APC、L1、PD 三段长度 |
| D 调度器 | sched | `exp_wait` | 等待预告传输的起止：`phase` 为 `begin`、`arrived` 或 `timeout`，`wait_ms` 为整个等待时长，`first_ms` 为首个 chunk 到达所用的时间 |
| P / D worker | worker | `l1_retrieve_submit`、`l1_retrieve_done` | 提交 L1 取回的耗时；从提交到上游报告完成 |
| P / D worker | worker | `l1_store_submit` | 提交 L1 存储的耗时 |
| P worker | worker | `pd_send` | 整个发送的耗时，以及聚合、远端分配握手、网络写入三段的耗时 |
| D worker | worker | `pd_load` | 加载的耗时、chunk 数、token 数、落地末端 |
| 代理 | proxy | `first_chunk`、`done` | prefill 路耗时、decoder 首 chunk 的延迟、总耗时 |

使用时有三条约束：

- 每个进程只在自己内部做时间相减，不同进程、不同节点的记录不按时间拼接。
- P 和 D 对同一个请求使用不同的引擎请求 ID，汇总时按阶段统计，不跨节点关联。
- decoder 的请求记录在该请求首个计算步的输出被处理时写出，每个请求只写一次。

记录默认写入引擎日志；设置 `pd_trace_file` 后追加写入指定文件，文件不可写时回退到日志。`examples/disagg_prefill/pd_trace_summary.py`（72 行）读取记录，按进程侧、角色、记录种类分组，输出每个耗时字段的样本数、平均值、p50、p90 和最大值。

### 5.9 `pd_proxy.py`：入口代理

**定位**：图 1 的 `pd_proxy`。文件 467 行，基于上游 `disagg_proxy_server.py` 修改，移除了 HTTP 遥测前置条件。

- `_handle_disagg_request`（:311 起）：复制请求、`max_tokens=1`、`stream=False`，构造 prefill 请求。串行方式下等待 prefill 请求返回后再发送 decode 请求；并发方式下把 prefill 路作为后台任务启动，同时向 decoder 发送 decode 请求。
- 并发方式下，decode 请求的 `kv_transfer_params` 中写入 `pd_expected: true`，原有的其他字段保留。prefill 路的失败只记录日志。
- 代理在 decode 响应返回前等待 prefill 路结束，保证后台任务不会在响应之后仍在运行。
- `pick_clients`（:174）：prefill 和 decode 各自轮询。
- `--trace-file`：把 `PDTRACE` 记录写入文件；记录格式与 `trace.py` 相同。代理运行在独立的虚拟环境中，无法导入 `lmcache_ascend`，因此单独实现了一份格式化函数。

> **说明**：入口代理的实现刻意保持简单。串行方式下不写入任何 `kv_transfer_params`；并发方式下只写入 `pd_expected` 一个标记，不做请求 ID 关联，不涉及引擎侧遥测环境变量。KV 的匹配仍然全部依靠连接器中按内容寻址的 chunk key。

---

## 6. 关键设计决策

| # | 决策 | 原因 | 代价与注意事项 |
| :-: | :-- | :-- | :-- |
| 1 | 冻结 v0.5.6，而非重写或继续停留在旧版本 | dev 删除了运行时且无原生直传；重写将舍弃经过压力测试的实现 | 冻结代码无法获得上游修复，只能依靠退出机制（§2.1 规则 3） |
| 2 | PD 路径**不**经 `CreateStorageBackends` 注册为存储后端 | MP 模式下存储归独立 server 所有，经存储管理器会造成重复记账 | `PDEngine` 未经过存储管理器，需自行承担调用方职责、负责释放引用 |
| 3 | 单体连接器继承 `LMCacheMPConnector` | L1 路径无需 fork 即可复用；两条路径共用同一账本，方能实现 APC > L1 > PD_IN 合并 | 覆盖了 12 个钩子，上游签名变更时需同步调整（设计文档已逐个核对） |
| 4 | 采用 Mixin + MRO，而非直接在子类中修改 | 发送/接收职责分离；mixin 通过 `super()` 复用冻结基类的 `_init_*` | `AscendPDBackend.__init__` 未调用父类构造函数，阅读时需注意 |
| 5 | `SimpleNamespace` 配置适配层 | 冻结后端只读 `pd_*` 字段 | 适配层与 `PDConfig.from_cache_engine_config` 读取的属性名必须一致，由单元测试保证 |
| 6 | 内容寻址的 chunk key，worker 不感知请求信息 | 在任何路由/代理之后均能正常工作；无需按请求的传输参数 | P/D/S 三处必须计算出相同 key → `build_pd_chunk_db` 为唯一来源 |
| 7 | 不做推测：无法分类则回退，无法确认则按未命中处理 | 字节级传输一旦推测错误将导致静默数据损坏 | 可能退回次优路径（重算、重传），但保证正确性 |
| 8 | 接收缓冲为暂存区而非持久存储 | 否则在压力下单调增长直至占满 | 依赖到达/移除的差分上报保持 scheduler 状态准确 |
| 9 | hybrid 状态页仅在最后一个边界携带 | 更早边界的块在 gather 时可能已被回收或复用，读取结果可能是其他请求的状态 | 中间存在空缺时不执行状态页 scatter，交由 vLLM 原生重算 |
| 10 | 递归块表使用自身的 tokens-per-block 索引 | 两组 block size 可能不同 | 无法获取 `rec_tpb` 时直接抛出异常，不做推测 |
| 11 | 并发代理：decode 请求带 `pd_expected` 标记，由 decoder 自己等待 KV 传输 | 串行方式下 D 侧的全部准备排在 prefill 之后；只改代理而不改连接器时，decoder 会因“尚无到达”立即重算 | prefill 失败时 decode 请求已经到达 decoder，要等到等待上限后才重算；上限需与代理的 prefill 超时统筹设置 |
| 12 | 查找时把预告范围直接上报为外部命中，而不是返回 `None` | 让 vLLM 立即为请求分配块，L1 取回得以与 P 侧的 prefill 并行 | vLLM 此后不再调用该请求的查找，到达进度必须由调度器每步主动检查 |
| 13 | 等待策略做成不依赖引擎的纯逻辑对象 `ExpectedWaiter` | 规则可以在 CPU 上单独测试；连接器只执行它给出的决定 | 到达进度仍然来自连接器的到达集合，策略本身不接触 KV |
| 14 | 重算复用加载指令（`recompute=True`） | 等待超时和加载指令未被确认都需要“让 vLLM 重算”，无需新增一种指令 | worker 对带标记的指令不搬运数据，只上报失败的块 |
| 15 | 时延追踪关闭时全部为空操作，并且只在本进程内做时间相减 | 追踪不能影响引擎行为；不同进程的时钟不可比较 | 不能给出跨节点的端到端拆分，只能按阶段汇总 |

---

## 7. 注意事项与风险

### 7.1 代码注意事项

| 注意点 | 位置 | 说明 |
| :-- | :-- | :-- |
| 未调用父类构造函数 | `backend.py:69-209` | `AscendPDBackend.__init__` 自行完成全部初始化 |
| 熔断跳过时不能释放对象 | `sender_mixin.py:429` | 否则将与调用方 `finally` 中的释放叠加，造成双重释放 |
| already-sent 的对象需执行 `ref_count_down` | `sender_mixin.py:525-532` | 进入函数时已统一执行 ref_count_up，未发送的对象需手动执行 ref_count_down |
| ZMQ REQ/REP 必须回复 | `receiver_mixin.py:578-595` | 若不回复，REP 套接字将永久停留在"必须发送"状态，此后每次 `recv()` 均报错，因此异常路径也需执行 `send(b"")` |
| REQ 套接字超时后不可用 | `sender_mixin.py:446-460` | 超时的 REQ 套接字将停留在未完成的请求周期中，必须关闭后重建 |
| `PDSendInstruction` 属性名即接口 | `sender_mixin.py:369-379` | 修改字段名时两侧必须同步修改，且无类型检查保护 |
| 组合对象的"第一组"必须是注意力组 | `group_geometry.py:416-418` | 该排序属于协议约定 |
| 状态页块号使用 recurrent 组自身的步长 | `pd_engine.py:1132` | 收发两端必须使用相同的索引公式 |
| 多组模型下关闭 alloc 时的 L1 去重 | `connector.py:402` | 探针仅检查主组驻留情况，组合对象模式下可能遗漏其他组的数据；待探针支持按组检查后再启用 |
| `AscendPDBackend` 的 docstring 仍标注为 HCCL | `backend.py:50` | 实际支持 hccl / hixl / mooncake，注释未同步更新 |
| 类型标注为 `LMCacheEngineConfig` | `backend.py:71` | 实际传入的是 `SimpleNamespace`；依靠 `from __future__ import annotations` 避免报错 |
| 发送指令只在调度该请求的步骤生成 | `connector.py:1456-1463` | 空闲步骤不下发 worker，此时生成的指令会被丢弃 |
| 带标记的请求不能由 L1 取回单独放行 | `connector.py:758-786` | 预告范围内的块在 PD 加载之前是空的，提前计算会得到错误结果 |
| 等待中的请求不生成加载指令 | `connector.py:1866` | 到达之前没有可以加载的内容 |
| 加载指令下发后开始计时 | `connector.py:1897` | 超过 `pd_load_timeout` 仍无上报、无落地、未被调度时，转为本地重算 |
| `pd_wait_requests` 是运行时添加的 metadata 属性 | `connector.py:956` | 上游的 metadata 类没有声明这个字段，依赖该对象允许添加属性【推断】 |
| 追踪文件写入失败时回退到日志 | `trace.py:100` | 追踪不影响引擎运行 |

### 7.2 调度器断言约束（压力测试中发现）

vLLM 的 `_update_from_kv_xfer_finished` 要求 `finished_recving` 中的请求仍在 vLLM 的请求表中，并且处于 `WAITING_FOR_REMOTE_KVS` 状态或已结束；否则**触发断言失败，引擎退出**。本分支有三种情形会触发该断言：

1. 同一请求既有上游 L1 取回又有 PD 加载。L1 取回先完成并释放请求，PD 加载随后落地时请求已在运行中。
2. 请求因等待超时已转为本地重算，尾 chunk 随后才到达，其首次 PD recving 指向一个运行中的请求。
3. 请求在传输或 L1 取回仍在进行时结束或被中止，worker 随后报告它接收完成，而 vLLM 已经不再持有这个请求。

**两道过滤**：worker 侧 `_pd_note_load_done(suppress_recving=...)`（:672）处理情形 1——同一请求有 L1 取回在进行时，不报告 PD 加载完成。scheduler 侧 `update_connector_output`（:985-1012）处理情形 2 和 3——已经进入计算的请求，以及没有上游 tracker 的请求（即 vLLM 已不再持有的请求），它们的 recving 被丢弃。worker 无法感知“请求是否已被调度”“是否已被 vLLM 移除”，这两项信息只有 scheduler 掌握。

### 7.3 待验证的问题（**【推断】**，尚未在节点验证）

发送端自身的 init 侧信道绑定地址可能存在错误。

- `AscendPDBackend.__init__`（`backend.py:137-143`）以 `pd_peer_host:pd_peer_init_port[tp_rank]` 作为**自身**通道的 init REP 绑定地址。该写法源自 v0.5.6，当时接收端的 `pd_peer_*` 描述的是本机的主机和端口。
- 但在本分支的配置语义中，发送端的 `pd_peer_*` 描述的是**对端 D 节点**（连接器的报错信息明确要求填写 decode 节点的 init/alloc 端口，`connector.py:281-289`）。因此发送端会尝试在本机绑定 D 节点的地址。
- 推断的影响：绑定在守护线程中执行（`base_channel.py:140-152`），失败仅导致该线程退出并输出 traceback，不影响主流程——push 和 pull 均由发送端**主动**向接收端发起握手，不需要自身的入站 init 端口。因此双节点部署下预计仅表现为启动日志中多一条 ZMQ bind 报错；**单机 1P1D 部署时若 P 先于 D 启动，P 可能占用 D 的 init 端口**，导致 D 的握手线程无法启动。
- 建议：在节点上启动 P 节点后检查日志中是否存在 ZMQ bind 报错；若确认，修正方式为发送端始终使用 `_find_free_port()` 或本机 IP 作为自身绑定地址。

### 7.4 版本与环境

- 设计文档注明：Windows 工作站无法运行 `isort`，import 顺序为手工调整；部署前需重新运行 `isort`（black profile）。
- dev 每日约 40 个提交；验证基线为 `61faa902`，节点部署前需重新固定版本并重跑闭包检查。
- Mooncake 通道：`async_batched_write` 未实现，P2P KV 共享仍需使用 hccl/hixl。

### 7.5 并发代理相关的注意事项

| 注意点 | 说明 |
| :-- | :-- |
| prefill 失败时的等待变长 | 串行方式下 prefill 请求失败后 decode 请求不会发出。并发方式下 decode 请求已经到达 decoder，需要等到等待首个 chunk 的上限（默认 30 秒）才转为本地重算 |
| 等待中的请求不再被 vLLM 查询 | 到达进度只能由调度器在 `build_connector_meta` 中每步检查；代价是每个等待中的请求每步遍历一次它的 chunk |
| 两种代理方式可以并存 | 连接器按请求判断是否带有标记。不带标记的请求仍按到达集合决定，同一个 decoder 可以同时处理两种代理发来的请求【推断】 |
| 重算依赖块级的失败上报 | 重算指令通过 `invalid_block_ids` 让 vLLM 重算。若所用 vLLM 版本对多 KV 组模型禁止这一路径，需要改为按请求上报【推断】 |
| 设计文档未同步 | `docs/mp_mode/mp_pd_dev_port.md` 仍描述串行代理 |
| 本地占位文件 | 工作区中的 `lmcache_ascend/c_ops.py` 未纳入版本控制，文件头注明它只是编译算子的本地占位文件，不应提交 |

---

## 8. 配置项速查

全部来自 `kv_connector_extra_config`，键名与进程内 YAML 相同。`pd_role` 由 `kv_role` 推导：`kv_producer` → sender，`kv_consumer` → receiver；`kv_both` 下 PD 路径禁用并输出告警（L1 路径不受影响）。

| 键 | 默认 | 作用 | 读取位置 |
| :-- | :-- | :-- | :-- |
| `pd_buffer_size` | —（配置后启用 PD 路径） | 接收/发送缓冲字节数 | `pd_engine.py:477, 508` |
| `pd_buffer_device` | `npu` | 缓冲所在设备，可设 `cpu` | `:509` |
| `pd_peer_host` | — | 对端/本端主机（见 §7.3） | `:510` |
| `pd_peer_init_port` | — | 每个 TP rank 一个 init 端口 | `:511` |
| `pd_peer_alloc_port` | — | 每个 TP rank 一个 alloc 端口 | `:512` |
| `transfer_channel` | `hccl` | `hccl` / `hixl` / `mooncake` | `:530` |
| `chunk_size` | `256` | PD chunk 大小，必须整除 MP chunk | `:448`、`connector.py:237-246` |
| `save_unfull_chunk` | `True` | 是否发送/预期尾部不完整的 chunk | `:449` |
| `pd_save_policy` | `both` | P 侧：`both` / `pd_only` / `l1_only` | `:450` |
| `pd_use_cpu_offload` | `False` | P 侧先写入 CPU 再进行 RDMA | `:522` |
| `pd_cpu_buffer_size` | 同 `pd_buffer_size` | CPU 缓冲大小 | `:529` |
| `pd_pull_mode` / `pd_delay_pull` | `False` | pull 模式 / 延迟 pull（需 NPU 缓冲） | `:523-524` |
| `pd_pull_done_port` | — | pull 模式发送端 done 监听端口，每 rank 一个 | `:528` |
| `pd_alloc_fail_backoff_ttl` | `2.0` | 熔断 TTL（秒），同时作为分配重试超时 | `:526` |
| `pd_alloc_rpc_timeout_ms` | `10000` | alloc RPC 超时 | `sender_mixin.py:298` |
| `pd_pull_pending_ttl` | `360.0` | pull 模式下固定对象的 TTL 清理 | `sender_mixin.py:84` |
| `pd_pull_backpressure_reserve_pct` | `2.0` | pull 模式背压预留比例 | `sender_mixin.py:121` |
| `pd_store_through` | `True` | D 侧将 PD 落地前缀存入本节点 L1 | `connector.py:165` |
| `pd_alloc_check_l1` | `True` | D 侧 alloc 时按 L1 去重 | `connector.py:166` |
| `pd_pending_timeout` | `3.0` | D 侧部分到达的有界等待（秒） | `connector.py:181-182` |
| `pd_expected_timeout` | `30.0` | 并发代理：等待首个 chunk 的上限（秒）。0 表示关闭等待，按已到达的内容决定 | `connector.py:235` |
| `pd_expected_stall_timeout` | `10.0` | 并发代理：开始到达后无进展的上限（秒） | `connector.py:236` |
| `pd_load_timeout` | `10.0` | 加载指令下发后未被确认的上限（秒）。0 表示关闭 | `connector.py:206-208` |
| `pd_trace` | `False` | 开启时延追踪 | `connector.py:216` |
| `pd_trace_file` | 空 | 追踪记录的输出文件；为空时写入引擎日志 | `connector.py:217` |
| `lmcache.mp.hash_algorithm` | `blake3` | L1 探针使用的哈希算法，须与 server 一致 | `connector.py:194` |

环境变量：

| 变量 | 作用 |
| :-- | :-- |
| `LMCACHE_ASCEND_DUMP_MAMBA=1` | 注册时打印 recurrent 条目的实际页布局（用于部署验证） |
| `MC_TRANSFER_TIMEOUT` / `ASCEND_TRANSFER_TIMEOUT` | Mooncake 超时；前者应严格大于后者的 2 倍 |
| `OPENAI_API_KEY` | 代理转发时附加 `Authorization` 请求头 |

代理参数：

| 参数 | 作用 |
| :-- | :-- |
| `--concurrent` | 两路请求同时发出，decode 请求带 `pd_expected` 标记 |
| `--trace-file` | 把代理的 `PDTRACE` 记录追加写入指定文件 |
| `--prefill-timeout` | prefill 路的超时；与 `pd_expected_timeout` 统筹设置 |

---

## 9. 线程与套接字模型

分析并发问题前，先说明线程与套接字的分布。

| 进程 | 线程 | 职责 | 位置 |
| :-- | :-- | :-- | :-- |
| P worker | 主线程（vLLM worker） | `wait_for_save` → `execute_send` → 同步的 alloc RPC + `batched_write` | `connector.py:453` |
| P worker | 通道 `_init_loop` | REP 循环，应答握手（见 §7.3） | `base_channel.py:145` |
| P worker | `_pull_done_listener_loop`（仅 pull） | 接收 `PullDoneSignal`，释放已固定的对象；每轮同时执行 TTL 清理 | `sender_mixin.py:140` |
| D worker | 后端 `mem_alloc_thread` | REP 循环：处理 `AllocRequest` / `PullReadyNotif`，分配页并 `put` | `receiver_mixin.py:523` |
| D worker | 通道 `_init_loop` | REP 循环，应答握手 | `base_channel.py:145` |
| D worker | 主线程（vLLM worker） | `start_load_kv` → drain key → `execute_pd_load`（D2D） | `connector.py:539` |
| 两侧 scheduler | vLLM 调度线程 | 账本、等待的推进、生成指令、过滤 recving | `connector.py:871` 起 |
| 代理 | asyncio 事件循环 | 每个请求一个任务；并发方式下 prefill 路作为后台任务运行 | `pd_proxy.py:311` |

套接字：

| 套接字 | 绑定方 | 连接方 | 用途 |
| :-- | :-- | :-- | :-- |
| init 侧信道（REP） | 各通道自身 | 对端临时 REQ，10 秒超时 | 握手：交换 engine 名和缓冲布局表 |
| alloc（REP） | 接收端 `pd_peer_alloc_port[tp_rank]` | 发送端每个对端一个 REQ | 远程分配页、pull 通知与 ack |
| pull done（PULL） | 发送端 `pd_pull_done_port[tp_rank]` | 接收端每个 sender 一个 PUSH | `PullDoneSignal` |

并发方面需要注意：`backend.data` 字典由 alloc 线程写入、主线程读取，**所有访问均通过 `data_lock`**（`_lookup`、`_partition_keys`、`release`、`put`）。追踪记录在产生它的线程中写出，文件按行追加；追踪关闭时没有任何文件操作。

---

## 10. 测试

| 文件 | 测试函数数 | 覆盖 |
| :-- | :-: | :-- |
| `tests/v1/test_mp_pd_modules.py` | 34 | 冻结快照消息往返、import 迁移后的模块可导入性、Mooncake 协议与工厂、PD 传输层消息语义、账本、几何分类、设计文档守卫 |
| `tests/v1/test_pd_group_geometry.py` | 24 | 几何分类的各种布局（attention / hybrid / MLA / DSA / V4 混合 dtype / 两种 mamba 形态 / 违约异常） |
| `tests/v1/test_pd_expected_wait.py` | 16 | 等待策略：无到达、部分到达、到达不回退、达到或超过预告末端即就绪、两种上限的计时起点、就绪后不再判失败、重复登记、等待结束时的追踪字段 |
| `tests/v1/test_pd_trace.py` | 20 | 时延追踪：关闭时不保留数据、时间戳只在本进程内测量、记录的格式与解析、分组统计、输出到文件或日志、文件不可用时回退 |

- 全部为 CPU-only 测试：不依赖 NPU、lmcache server 和网络，使用模拟对象逐模块验证契约。后两个文件只测试 `expected_wait.py` 和 `trace.py` 两个标准库模块。
- 随 import 迁移同步调整的两个既有测试文件：`tests/v1/test_npu_connector.py` 仅保留 V2 基准；`tests/v1/storage_backend/test_ascend_pd_backend.py` 同步调整 import。
- **Windows 工作站无法执行测试**：`tests/conftest.py` → `bootstrap.py` → `import lmcache_ascend` → `import lmcache`，因工作站未安装 lmcache，测试收集阶段即报 `ModuleNotFoundError`。**需在部署节点执行以下命令并记录结果（待确认）**：

```bash
pytest tests/v1/test_mp_pd_modules.py tests/v1/test_pd_group_geometry.py tests/v1/test_pd_expected_wait.py tests/v1/test_pd_trace.py -v
```

- 测试引导脚本按 `LMCACHE_UPSTREAM_TAG`（本分支改为 `"dev"`）在 `/workspace/LMCache`（或环境变量 `LMCACHEPATH`）对齐上游仓库——其跟踪的是 dev 分支头，而非固定 commit。部署前需确认上游版本为验证基线 `61faa902`。

---

## 11. 已知限制与后续

| 限制 | 说明 |
| :-- | :-- |
| 仅完成静态验证 | 提交时执行了 `py_compile`、pyflakes 未定义名称扫描、模块与符号闭包检查、签名比对；节点 bring-up 为下一阶段 |
| `kv_both` 未支持 | PD 路径需要 `kv_producer` / `kv_consumer`，`kv_both` 将被拒绝并输出告警 |
| 静态 1P1D 拓扑 | 发货单来自静态 `pd_peer_*` 配置，不支持按请求的传输参数 |
| 多组约束 | 至少一个注意力组、至多一个 recurrent 组，否则 `NotImplementedError` |
| 多组模型下 alloc 时 L1 去重关闭 | 待探针支持按组检查 |
| store-through 仅存储完整 server chunk | PD 尾部不存储；建议 PD chunk = server chunk |
| Mooncake 无异步写 | P2P KV 共享仍使用 hccl/hixl |
| 冻结代码无法获得上游修复 | 退出机制见 §2.1 |
| IP 线死代码尚未清理完毕 | 分支中仍有 21 个文件约 1 万行在 dev 上无法 import，运行链亦不引用（§3.9），建议清理 |
| 并发代理的收益未量化 | 时延追踪已经具备，需在节点上对比串行和并发两种方式（待确认） |

**节点 bring-up 步骤**（设计文档 §8）：两端 checkout lmcache dev 固定版本并重新安装 → checkout 本分支并重新编译 `c_ops` → 带 `LMCACHE_ASCEND_DUMP_MAMBA=1` 启动 decoder → 核对三行启动日志（组分类、去重状态、无 "hybrid grouping unavailable"）→ 单请求闭环验证 → 与原生 vLLM 做不变性对比 → lm-eval → `multi_round_qa` 压力测试（10 用户 × 8 轮）。

**并发代理的验证步骤**（建议）：先用串行方式跑通上述步骤 → 代理加 `--concurrent` 重跑单请求闭环，确认 decoder 日志出现“announced PD transfer arrived” → 重跑不变性对比和压力测试 → 打开 `pd_trace`，用 `pd_trace_summary.py` 对比两种方式下 decoder 的 `kv_load_wait_ms`、`queue_ms`、`ttft_ms` 和代理的 `decode_first_ms`。

---

## 12. Q&A 预案

**Q1：为什么不直接升级 lmcache dev 并使用上游的 PD 实现？**
dev 没有原生 P→D 直传，其支持的 disagg 路径为经共享 MP server 中转且仅支持 1p1d，没有可迁移的目标。

**Q2：冻结 v0.5.6 后，是否会与上游逐渐偏离？**
存在该风险，因此规则中明确了退出机制：dev 提供某模块的原生替代时，切换 import 并在同一次改动中删除冻结副本。重点关注 dev 的 `distributed/transfer_channel` 和服务端 PD 相关工作。

**Q3：如何保证 P 和 D 两端计算出的 chunk key 一致？**
三处（P worker 发送、D worker 记录到达、D scheduler 遍历到达集合）均通过同一个 `build_pd_chunk_db`、基于同一份配置构建 `ChunkedTokenDatabase`，哈希算法固定为 builtin 前缀哈希。

**Q4：P 侧传输失败或超时时，D 侧是否会阻塞？**
不会。不带标记的请求在部分到达时最多等待 `pd_pending_timeout`（默认 3 秒），随后按已到达部分计算；带标记的请求最多等待 `pd_expected_timeout`（默认 30 秒），随后转为本地重算。加载时发现缺块，则将对应块标记为 load error，由 vLLM 重算。被重置的请求另有一道死锁保护（§5.6 ③）。

**Q5：为什么 `finished_recving` 需要过滤？**
vLLM 对其有断言约束，违反将导致引擎异常退出。worker 无法感知“请求是否已被调度”“是否已被 vLLM 移除”，scheduler 无法感知“同一请求是否存在进行中的 L1 取回”，因此两侧分别处理各自可见的情形（§7.2）。

**Q6：接收缓冲是否会被占满？**
接收缓冲为有界的暂存区：chunk 落地后执行 `release`；分配失败时逐出最早的已到达 chunk；逐出与释放均通过差分上报给 scheduler（图 19）。

**Q7：引用计数由谁负责？**
三条规则：调用方（`PDEngine`）负责释放 `allocate()` 产生的引用；进入 `batched_submit_put_task` 后统一执行 ref_count_up，未发送的对象（already-sent）需手动执行 ref_count_down；熔断跳过时不做任何操作。

**Q8：Mooncake 通道为什么不能用于 P2P？**
该通道仅提供同步传输接口，`async_batched_read` 内部亦为同步实现，不具备 P2P 所需的异步写和主机 staging 能力。

**Q9：hybrid 模型（Mamba + Attention）如何传输？**
每个 chunk 边界一个组合对象，所有组的切片拼接；recurrent 状态页仅在每条指令的最后一个边界携带；接收端仅在整段连续落地时执行状态页 scatter，存在空缺则交由 vLLM 原生重算（§6 第 9、10 条）。

**Q10：store-through 存储的范围是什么？**
worker 确认**连续**落地的前缀，向下取整至完整 server chunk；自 `num_stored_tokens` 起存储，并推进水位线以防止重复下发。

**Q11：scheduler 进程和 worker 进程的连接器实例如何共享状态？**
不共享。下行通过 vLLM 的 connector metadata（`pd_send_instructions` / `pd_load_instructions` / `pd_wait_requests` / 注入的 STORE），上行通过 `MPPDWorkerMetadata`。TP 多 rank 时 `aggregate()` 合并：`pd_loaded` 取最大，到达/移除 key 取并集。

**Q12：未配置 PD 时该连接器的行为是什么？**
`PDEngine.maybe_create` 返回 `None`，scheduler 侧 `_pd_key_db` 为 `None`，`get_num_new_matched_tokens` 原样返回上游结果，即行为与普通的 `LMCacheMPConnector` 一致，并附带账本记录。

**Q13：为什么账本每次均全量重算？**
三个覆盖长度均为"从 0 起的累计值"，全量重算代价很低，且不会产生增量状态的残留。

**Q14：为什么并发代理需要 decoder 配合，只改代理行不行？**
不行。decoder 靠到达集合判断传输是否到达，在没有任何 chunk 到达时，它无法区分“传输尚未开始”和“传输不会发生”。只改代理时，decoder 会在 P 节点发出任何 chunk 之前判定整段缺失并重算，P 节点的 prefill 随之作废。因此代理在 decode 请求上写入 `pd_expected` 标记，连接器据此改为等待。

**Q15：decoder 怎么知道应该等多少、等多久？**
等待的数量来自请求自身的 prompt 长度：prompt 按 chunk 对齐，再减去最后一个 token；起点是 decoder 自身 L1 命中与 APC 命中的较大者。等待的时间由两个上限控制：等待首个 chunk 最多 30 秒，因为 P 节点需要先完成 prefill；开始到达后无进展最多 10 秒。两个上限都可以配置。

**Q16：并发方式下，请求的 L1 取回和 PD 传输是什么关系？**
两者并行进行，但请求要等两者都完成才交给 vLLM 计算。只凭 L1 取回完成就放行的话，预告范围内的块还是空的，vLLM 会在空块上计算。

**Q17：P 节点的传输迟迟不到，或加载指令没有被执行，怎么办？**
前一种情况由等待的两个上限处理，超时后 decoder 只重算预告的范围。后一种情况由加载指令的计时处理：下发后 10 秒内没有被确认，就重算该请求。两种情况都通过带 `recompute` 标记的加载指令完成，不需要新增指令类型。

**Q18：并发方式下首 token 时延一定更短吗？**
不一定，取决于 prefill 时长与 D 侧准备时长的相对关系。并发方式节省的是两者中重叠的那一部分；等待期间 decoder 还要每步检查到达进度。收益需要用追踪工具在节点上实测（待确认）。

**Q19：代理不加 `--concurrent` 时，行为与基点分支一致吗？**
代理不写入标记，连接器的等待分支不会被触发，请求按到达集合决定，与基点分支一致。后 10 个提交中的健壮性修复和时延追踪在这两种方式下都生效。

---

## 附录 A　类清单

| 类 | 文件 | 类别 | 说明 |
| :-- | :-- | :-: | :-- |
| `LMCacheAscendMPPDConnectorV1Dynamic` | `integration/vllm/lmcache_ascend_mp_pd_connector.py` | 新增 | 本分支的连接器：继承上游 MP 连接器，增加 PD 路径和等待逻辑 |
| `PDEngine` | `integration/vllm/pd_engine.py` | 新增 | 显式装配 PD 能力面；P 侧发送、D 侧加载 |
| `PDTransferSpec` | `pd_engine.py` | 新增 | 发货单：请求 → D 节点地址 + `sent_end` |
| `PDSendInstruction` | `pd_engine.py` | 新增 | scheduler→worker 发送指令，兼 sender 的 `transfer_spec` |
| `PDLoadInstruction` | `pd_engine.py` | 新增 | scheduler→worker 加载指令；`recompute` 为真时兼作重算指令 |
| `MPPDWorkerMetadata` | `pd_engine.py` | 新增 | worker→scheduler 上报（PD 观测） |
| `L1QueryOracle` | `pd_engine.py` | 新增 | 批量查询 lmcache server：指定 server chunk 是否存在于 L1 |
| `_ObjTensorView` | `pd_engine.py` | 新增 | 组合对象中单组切片的最小 MemoryObj 封装 |
| `RequestLedger` | `v1/mp_pd/ledger.py` | 新增 | 每请求覆盖图 → 不相交分段 |
| `Segment` / `KVSource` | `v1/mp_pd/ledger.py` | 新增 | 半开区间 + 来源 / 来源枚举 |
| `KVGroupGeometry` | `v1/mp_pd/group_geometry.py` | 新增 | 一个 KV 组的存储几何 |
| `ExpectedWait` / `ExpectedWaiter` | `v1/mp_pd/expected_wait.py` | 新增 | 一个请求的等待进度 / 全部等待的策略与判定 |
| `RequestTracer` | `v1/mp_pd/trace.py` | 新增 | 按请求记录时间戳，输出 `PDTRACE` 记录 |
| `MooncakeChannel` | `v1/transfer_channel/mooncake_channel.py` | 新增 | Mooncake TE RDMA 通道 |
| `MooncakeMsgBase` 及 5 个消息 | `v1/transfer_channel/mooncake_protocol.py` | 新增 | 握手消息 |
| `AscendAllocRequest` | `v1/storage_backend/pd/messages.py` | 新增 | alloc 请求带 token 上下文 + 每组几何 |
| `ClientInfo` | `examples/disagg_prefill/pd_proxy.py` | 新增 | 代理中的 httpx 客户端封装 |
| `AscendPDBackend` | `v1/storage_backend/pd/backend.py` | IP 线 · 已修改 | 两个 mixin + 冻结基类；角色中立的分配/查找/释放 |
| `AscendPDSenderMixin` | `v1/storage_backend/pd/sender_mixin.py` | IP 线 · 已修改 | push/pull 发起、背压、熔断、done 监听 |
| `AscendPDReceiverMixin` | `v1/storage_backend/pd/receiver_mixin.py` | IP 线 · 已修改 | alloc 处理、去重、落地至暂存区、到达通知 |
| `PullReadyNotif` | `v1/storage_backend/pd/messages.py` | IP 线 · 已修改 | 新增 token 上下文与每组几何共 4 个字段 |
| `BaseMultiBufferChannel` / `HcclChannel` / `HixlChannel` | `v1/transfer_channel/` | IP 线 · 仅改 import | 仅修改 import |
| `VLLMPagedMemNPUConnectorV2` | `v1/npu_connector/npu_connectors.py` | IP 线 · 仅改 import | 基类改指向冻结快照；本包仅保留该类 |
| `PDBackend` / `PDConfig` / `AllocRequest` / `AllocResponse` | `v1/lmcache_v056/pd_backend.py` | IP 线 · 冻结 | PD 线协议、分配循环、push 路径 |
| `BaseTransferChannel` | `v1/lmcache_v056/channel_abstract.py` | IP 线 · 冻结 | 所有昇腾通道的基类 |
| `ChunkedTokenDatabase` / `LMCacheMetadata` / `CacheEngineKey` | `v1/lmcache_v056/` | IP 线 · 冻结 | chunk 边界、引擎元数据、chunk key |
| `PagedCpuGpuMemoryAllocator` / `PagedTensorMemoryAllocator` | `v1/lmcache_v056/` | IP 线 · 冻结 | 分页内存分配 |
| `VLLMPagedMemGPUConnectorV2` / `GPUConnectorInterface` | `v1/lmcache_v056/gpu_connectors.py` | IP 线 · 冻结 | NPU V2 连接器的父类 |
| `AllocatorBackendInterface` / `LMCStatsMonitor` | `v1/lmcache_v056/` | IP 线 · 冻结存根 | 替代上游已删除接口的空实现 |

新增类共 24 个（含 dataclass / 枚举 / 消息结构），其中 `ExpectedWait`、`ExpectedWaiter`、`RequestTracer` 三个为后 10 个提交新增。IP 线死代码：冻结 12 个模块，接管 19 个文件。

## 附录 B　日志关键字

| 关键字 | 含义 | 位置 |
| :-- | :-- | :-- |
| `PD engine assembled` | 引擎装配完成，含角色/chunk/通道信息 | `pd_engine.py:700` |
| `PD KV groups: N attention, M recurrent` | 组分类结果 | `pd_engine.py:635` |
| `hybrid grouping is unavailable` | 几何分类失败，已回退旧路径 | `pd_engine.py:611` |
| `[MAMBA-DUMP]` | recurrent 页布局转储（需环境变量） | `connector.py:335` |
| `Mooncake TE initialized` | Mooncake 引擎就绪 | `mooncake_channel.py:289` |
| `PD peer connection established` | 与对端握手完成，alloc 套接字就绪 | `sender_mixin.py:305` |
| `PD XFER req=… total_chunks=… sent_chunks=… skipped_chunks=…` | 实际传输与去重跳过的 chunk 数 | `sender_mixin.py:567` |
| `PD SEND req=… range=[a,b)` | 一次发送指令完成 | `pd_engine.py:870` |
| `PD RECV:` | receiver 收到的 chunk 数，以及其中已在缓冲、需要分配的数量 | `receiver_mixin.py:198`、`connector.py:552` |
| `PD transfer complete for req` | D 侧观察到全部到达 | `connector.py:574` |
| `waits for its announced PD transfer` | 带标记的请求登记等待（debug 级） | `connector.py:1122` |
| `announced PD transfer arrived` | 预告的传输在等待后到达 | `connector.py:1650` |
| `announced PD transfer incomplete` | 等待超时，转为本地重算 | `connector.py:1660` |
| `PD arrival not observed` | 不带标记的请求没有观察到任何到达，本地重算 | `connector.py:1363` |
| `PD arrival partial … waiting for the rest` | 部分到达，有界等待中 | `connector.py:1388` |
| `failing closed to recompute` | 等待超时，转重算 | `connector.py:1399` |
| `PD LOAD req=… landed=[a,b)` | 一次加载的结果 | `pd_engine.py:1379` |
| `PD load not acknowledged` | 加载指令下发后未被确认，转重算 | `connector.py:1925` |
| `restore-point state slot is the null block` | hybrid 状态页无效，整段失败并重算 | `pd_engine.py:1280` |
| `state scatter suppressed` | 存在空缺，不执行状态页 scatter | `pd_engine.py:1352` |
| `L1 query oracle ready` | L1 探针就绪 | `pd_engine.py:323` |
| `alloc-time L1 dedup disabled` | 多组模型，关闭 alloc 时 L1 去重 | `connector.py:402` |
| `MP+PD store-through: storing req` | 注入一条 STORE 指令 | `connector.py:1834` |
| `dropped finished_recving for … already computing` | 过滤了已进入计算的请求的 recving 上报 | `connector.py:999` |
| `dropped finished_recving for … vLLM no longer holds` | 过滤了 vLLM 已不再持有的请求的 recving 上报 | `connector.py:1006` |
| `is backed off` | 对端熔断中，跳过传输 | `sender_mixin.py:422` |
| `MP-PD ledger after lookup`（debug 级） | 账本快照 | `connector.py:1984` |
| `PDTRACE` | 时延追踪记录（需开启 `pd_trace`） | `trace.py:222` |
| `Prefill leg failed for` | 并发代理的 prefill 路失败，只记录日志 | `pd_proxy.py:300` |

## 附录 C　要点速查

```text
分支     mp-pd-dev-concurrent @ 4416b1f  =  mp-pd-dev @ 5d0831f + 10 commits（1 并发代理 / 4 健壮性 / 5 追踪）
三类代码 dev 活代码(仅 import) | lmcache_v056 冻结(仅改 import) | 本仓库自研
IP 线    上游进程内代码，仅因 PD 路径依赖而保留：冻结 12 模块 | 接管 19 文件 | 应删除(待删 21 文件约 1 万行)；图中均为灰色虚线框
入口     LMCacheAscendMPPDConnectorV1Dynamic  继承  LMCacheMPConnector
两条路径 L1 路径 = 上游继承     PD 路径 = PDEngine → AscendPDBackend → Channel
账本     RequestLedger :  APC > L1 > PD_IN  →  external_tokens = max(L1,PD) − APC
等待     ExpectedWaiter ： 带标记的请求登记等待，调度器每步检查到达进度
         上限 ： 等待首个 chunk 30s | 开始到达后无进展 10s | 加载指令未被确认 10s
后端     AscendPDBackend(SenderMixin, ReceiverMixin, PDBackend)   ← MRO 顺序
指令     PDTransferSpec → PDSendInstruction | PDLoadInstruction（可兼作重算指令）| MPPDWorkerMetadata
通道     BaseTransferChannel(冻结) → BaseMultiBufferChannel → Hccl / Hixl / Mooncake
几何     build_group_geometries ： attention / MLA / recurrent ，无法分类则返回 None
三回退   几何无法分类→回退   L1 无法确认→未命中   PD 缺块或超时→vLLM 重算
三保护   熔断(2s)  背压(2%)  TTL 清理(360s)     D 侧等待(3s)
两道过滤 finished_recving ： worker 抑制 + scheduler 按“已计算”和“已移除”过滤
追踪     pd_trace ： request / exp_wait / pd_send / pd_load / l1_* / proxy ，pd_trace_summary.py 汇总
```
