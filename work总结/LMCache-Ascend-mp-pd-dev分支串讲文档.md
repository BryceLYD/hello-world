# LMCache-Ascend `mp-pd-dev` 分支串讲文档（类图版）

> **仓库**：`LMCache-Ascend`（桌面 worktree `LMCache-Ascend-mp-pd-dev`）
> **分支**：`mp-pd-dev` @ `5d0831f`　**基点**：`origin/main` @ `bd67db0`
> **范围**：bryce（BryceLYD）在基点之上的 7 个提交，46 个文件，+9904 / −1686
> **整理日期**：2026-11-28　**文中行号**：均对应分支头 `5d0831f`
> **配套材料**：仓库内设计文档 `docs/mp_mode/mp_pd_dev_port.md`；桌面《MP+PD分支代码串讲.md》偏汇报素材，本文档偏类图与代码走读，两者可配合使用

**阅读约定**

- `文件:行号` 都指分支上的真实位置，讲的时候现场打开对照。
- 事实标记：无标记 = 代码或提交说明里明确写的；**【推断】** = 读码得出、未在节点上验证；**【待补】** = 讲之前需要你自己补一句最新情况（验证状态、性能数据等）。
- 每节开头的 **📍地图定位** 说明"现在讲的是类图的哪一块"。串讲的节奏就是：**整体 → 局部，静态 → 动态，图 → 代码**；每切一次代码，都回到类图上指一下位置。
- 全文 20 张图都是 Mermaid（9 张类图、6 张时序图、5 张流程图），已在 Mermaid v10 和 v11 两个大版本下逐张验证可渲染。

---

## 0. 串讲前准备

### 0.1 三句话版本（电梯版）

1. **背景**：上游 lmcache dev 把进程内 v1 运行时整个删了，我们原有的 PD 直传管道建在它上面，一下没了地基。
2. **做了什么**：把被删的 v0.5.6 模块原样冻结进来，把只是"搬家"的模块指向新路径，然后在这块地基上做出 **MP + PD 单体连接器**：一个连接器同时管 L1 缓存腿（继承上游）和 PD 直传腿（自研传输层），用每请求一本账把三条 KV 来源合并。
3. **现状**：已跑通，性能劣化20%

### 0.2 记住三个数字

| 数字 | 含义 |
| :-- | :-- |
| **7** | 7 个提交：2 个"搬家" + 4 个"盖房子" + 1 个"写说明书" |
| **3** | 3 类代码并存：lmcache dev 活代码 / `lmcache_v056` 冻结快照 / fork 自研 |
| **2 + 1** | 2 条腿（L1 腿、PD 腿），1 本账（`RequestLedger`）合并 |

### 0.3 时间盒

| 环节 | 60 分钟版 | 30 分钟版 |
| :-- | --: | --: |
| 开场背景 + 7 个提交故事线 | 8 | 4 |
| 三类代码 + IP 线去向 + 继承主干（图 2、图 4、图 12） | 7 | 5 |
| 类图精讲：后端 Mixin、账本、连接器（图 6、7、9） | 12 | 8 |
| 时序：一个请求走一遍（图 13 → 14） | 15 | 8 |
| 代码走读：ledger、union walk、execute_pd_load | 10 | 3 |
| 设计决策 + 坑点 | 5 | 2 |
| Q&A | 3 | — |

### 0.4 课前检查清单

- [ ] 代码：`git log --oneline origin/main..mp-pd-dev` 确认正好 7 个提交、头是 `5d0831f`
- [ ] 上游基线：设计文档写的是 lmcache dev @ `61faa902`（2026-11-16）；dev 每天几十个提交，讲之前确认没漂 **【待补】**
- [ ] IDE 书签：`pd_engine.py:423`（PDEngine）、`lmcache_ascend_mp_pd_connector.py:89`、`backend.py:49`、`ledger.py:112`、`mooncake_channel.py:238`
- [ ] 渲染：本文所有图是 Mermaid，确认投屏用的工具能渲染
- [ ] 单测在节点上跑一遍并截图（本机 Windows 没装 lmcache，跑不起来，见 §10）
- [ ] 最新验证状态与性能数据 **【待补】**

---

## 1. 开场：这个分支在干什么

### 1.1 先把三个名词对齐

| 名词 | 一句话 |
| :-- | :-- |
| **PD 分离** | P 节点（prefiller）算 prompt 的 KV，D 节点（decoder）逐字生成；P 算完的 KV 要搬到 D，D 才能不重算 |
| **MP 模式** | LMCache 的多进程部署：KV 缓存归独立的 `lmcache server` 进程所有，vLLM 通过 `LMCacheMPConnector` 挂上去。本文的"L1"指这个服务器 |
| **本分支做的事** | 让 vLLM 的一个连接器**同时**具备 L1 能力和 P→D 直传能力，直传走昇腾的 hccl / hixl / mooncake 通道 |

### 1.2 为什么会有这个分支

原来的 PD 管道建在 lmcache **v0.5.6** 的进程内运行时上，继承的是 `lmcache/v1/storage_backend/pd_backend.py` 里的 `PDBackend`。后来：

1. 上游 dev 把整个进程内 v1 运行时挪进 `lmcache/inprocess/`（v0.5.7），然后**删了**（#6254）：`pd_backend`、`metadata`、`token_database`、GPU 连接器实现、传输通道基类全没了。
2. dev **没有原生的 P→D 直传**（它支持的 disagg 路径是经共享 MP server 存转，且只支持 1p1d），没有东西可以迁过去。
3. dev 是上游 lmcache-ascend `main` 唯一跟踪的线（nightly 910B3 CI），也是唯一带 hybrid 模型所需 mamba 布局修复（#5702）的线。

所以：留在 v0.5.6 是死路；从头重写会丢掉一套压测过的实现。选的路线是——**冻结被删的模块，把只是搬家的模块指向新路径**。这是整个分支所有设计的出发点，后面类图上的三种颜色都由它而来。

### 1.3 七个提交的故事线

| # | 提交 | 主题 | 规模 | 一句话 |
| :-: | :-- | :-- | :-- | :-- |
| 1 | `9f695f7` | Vendor | 13 文件 +3673 | 把被删的 v0.5.6 模块拷进 `lmcache_v056/`，只改 import |
| 2 | `967220a` | Refactor | 18 文件 +134 / −1601 | 现有 PD/NPU 代码的 import 改到冻结快照和 dev 新路径；删掉进程内专用的连接器家族与存储管理器 |
| 3 | `450ebc1` | Feature | 3 文件 +750 / −2 | 新增 Mooncake TE 通道 |
| 4 | `b13955f` | Feature | 4 文件 +290 / −39 | PD 后端扩成传输层：push/pull、背压、熔断、alloc 消息带 token 上下文、CPU+NPU 双分配器 |
| 5 | `9970e06` | Feature | 8 文件 +2522 / −14 | 对 vLLM 的入口：连接器 + 账本 + PD 引擎 + 入口代理 |
| 6 | `ceb3484` | Feature | 10 文件 +2338 / −115 | 多组 KV 传输（hybrid Mamba、MLA/DSA）+ 调度器侧 `finished_recving` 过滤 |
| 7 | `5d0831f` | Docs | 3 文件 +282 | 设计文档 + 文档守卫测试 |

> 🎤 **讲法**：前 2 个提交是"搬家"，不改行为；中间 4 个是"盖房子"，自底向上——通道 → 传输层 → 门面 → 多组；最后 1 个是"写说明书"。先讲搬家，是因为不讲清"代码现在住哪"，后面的类图就看不懂为什么有三类颜色。

### 1.4 部署上下文：谁跑在哪个进程里

📍地图定位：这是整个串讲的"你在这里"总图，后面所有类图都是它的局部放大。

```mermaid
flowchart LR
    Client["客户端"] --> Proxy["pd_proxy.py<br/>入口代理 · 独立 venv"]
    subgraph PProc["P 节点 · vLLM · kv_producer"]
        PS["Scheduler 进程<br/>connector scheduler 半边"]
        PW["Worker 进程<br/>connector worker 半边 + PDEngine"]
        PS -->|"metadata.pd_send_instructions"| PW
    end
    subgraph DProc["D 节点 · vLLM · kv_consumer"]
        DS["Scheduler 进程<br/>connector scheduler 半边 + 账本"]
        DW["Worker 进程<br/>connector worker 半边 + PDEngine"]
        DS -->|"pd_load_instructions + STORE 指令"| DW
        DW -->|"MPPDWorkerMetadata"| DS
    end
    Proxy -->|"① prefill 腿 max_tokens=1"| PS
    Proxy -->|"② decode 腿 原样转发"| DS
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

要点三条：

1. **连接器是跨进程的**：`LMCacheAscendMPPDConnectorV1Dynamic` 在 scheduler 进程和 worker 进程各有一半。`PDEngine` 只在 worker 侧存在，账本只在 scheduler 侧存在。
2. **数据面与控制面分离**：KV 页面走通道直传（图中最粗的箭头）；谁发给谁、发哪段，走 vLLM 的 metadata；alloc 握手走 ZMQ。
3. **入口代理只做排队**：先发 prefill 腿（`max_tokens=1`，输出丢弃），返回后再发 decode 腿。prefill 腿失败或超时只打日志，D 节点会自己重算，服务不中断。

---

## 2. 先看地图：三类代码

### 2.1 三类代码与图例

| 类别 | 含义 | 规则 | 本文类图配色 |
| :-- | :-- | :-- | :-- |
| **lmcache dev 活代码（MP 线）** | 只是搬了家的模块（`common.kv_format`、`common.token_hasher`、`client.transport` 等） | 从新路径 import，**绝不冻结副本** | 🟢 绿 |
| **本分支新增** | 本分支自己写的代码（连接器、PD 引擎、账本、几何、Mooncake 通道） | 面向 dev API 写 | 🔵 蓝 |
| **IP 线死代码 · 冻结拷贝** | LMCache 已删、但 PD 线协议还依赖的 v0.5.6 模块 | 放在 `lmcache_ascend/v1/lmcache_v056/`，行为不变 | ⬜ 灰虚线框 |
| **IP 线死代码 · 接管** | LMCache-Ascend 的进程内代码，PD 腿还要用（PD 后端、传输通道、NPU 连接器） | 留下，改 import，今后自己维护。**要不是 PD 腿用到，它早该删了** | ⬜ 灰虚线框；本分支改过的加红边 |
| **IP 线死代码 · 应删** | 上游进程内那条线留下的代码：没人维护，在 dev 上 import 就报错 | 用不到。本分支删了一部分，还有 21 个文件约 1 万行没删（§3.9） | ⬜ 灰虚线框 |

类图配色一共 3 种，外加一个记号：🔵 本分支新增　🟢 上游还在维护、我们没动的代码（lmcache dev 和 vLLM）　⬜ 灰虚线框 = IP 线死代码（冻结拷贝、接管、应删都在内）。灰虚线框加红边 = 其中本分支改过的。

**灰虚线框要传达的一句话：这些代码上游已经不要了，只因为 PD 腿用到才留着；用不到的部分早该删。**

"IP 线"指上游 LMCache-Ascend 的进程内那条线（In-Process）。它和还在维护的 MP 线是两回事，§3.9 用一张图讲它的去向。

冻结快照的四条规矩（写在 `lmcache_v056/__init__.py`）：

1. 每个文件从 v0.5.6 tag 原样拷贝，**只改 import 路径**。
2. 冻结副本里不加新功能；新代码面向 dev API 写。
3. dev 长出某个模块的原生替代时，**换回 fork import 并在同一次改动里删掉冻结副本**——这是退出机制。
4. 文件裁剪到本仓库运行时真正用到的面，裁掉的类列在文件头。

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
        K1["v1.mp_pd<br/>ledger.py / group_geometry.py"]
        K2["v1.storage_backend.pd<br/>backend / sender_mixin / receiver_mixin / messages"]
        K3["v1.transfer_channel<br/>base / hccl / hixl / mooncake"]
        K4["v1.npu_connector<br/>VLLMPagedMemNPUConnectorV2"]
        K5["integration.vllm<br/>pd_engine.py / lmcache_ascend_mp_pd_connector.py"]
        K6["examples/disagg_prefill/pd_proxy.py"]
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

> 🎤 **讲法**：指着图说一句话——"② 是地基，③ 是房子，① 是公共设施。房子可以随便改，地基不动，公共设施跟着上游走。"

### 2.3 import 迁移表（被问"具体搬了哪些"时用）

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
| `lmcache.v1.rpc_utils.get_zmq_context / get_zmq_socket` | `lmcache_ascend.v1.rpc_utils`（fork，从 v0.5.6 原样抄回） |
| `lmcache.v1.config.LMCacheEngineConfig` | 不再用，改成鸭子类型的 `SimpleNamespace` 配置垫片 |

---

## 3. 类图（静态结构）

### 3.1 总览类图

📍地图定位：先建立整体，后面每张局部类图都能在这里找到位置。

```mermaid
classDiagram
direction TB
    class vLLM["vLLM 引擎<br/>分 Scheduler 进程和 Worker 进程"]
    class MPC["LMCacheMPConnector<br/>上游的连接器，单MP"]
    class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>新连接器，MP+PD"]
    class Ledger["RequestLedger<br/>每个请求一本账，记 KV 从哪来"]
    class Engine["PDEngine<br/>装配 PD 腿，管收发"]
    class Geo["KVGroupGeometry<br/>一个 KV 组的形状"]
    class NPU["VLLMPagedMemNPUConnectorV2<br/>在分页 KV 池和传输页之间搬数据"]
    class Backend["AscendPDBackend<br/>分配页、去重、发起传输"]
    class Oracle["L1QueryOracle<br/>问 L1 里有没有这个 chunk"]
    class BTC["BaseTransferChannel<br/>IP 线 · 冻结的 v0.5.6 通道基类"]
    class BMBC["BaseMultiBufferChannel<br/>三种通道的公共父类"]
    class HC["HcclChannel<br/>IP 线 · 没改"]
    class HX["HixlChannel<br/>IP 线 · 没改"]
    class MC["MooncakeChannel"]
    class Srv["lmcache server<br/>独立进程"]

    vLLM ..> MPC : 动态加载 kv_connector
    vLLM ..> Conn : 动态加载 kv_connector
    MPC <|-- Conn : 继承
    Conn *-- Engine : 只在 Worker 进程，1 个
    Conn *-- Ledger : 只在 Scheduler 进程，每请求 1 本
    Engine *-- Backend : 1 个
    Engine *-- NPU : 每个注意力组 1 个
    Engine *-- Geo : 装配时算出，每个 KV 组 1 份
    Backend ..> Oracle : 只在 D 侧，分配页时调用
    Backend *-- BTC : 1 个，hccl、hixl、mooncake 三选一
    BTC <|-- BMBC
    BMBC <|-- HC
    BMBC <|-- HX
    BMBC <|-- MC
    Oracle ..> Srv : 发 RPC 查询
    Conn ..> Srv : L1 腿的查和存

    style Conn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Engine fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Ledger fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Geo fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Oracle fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MC fill:#DCEBFA,stroke:#1F6FB2,color:#111111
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

*图 3　总览类图。三角箭头 = 继承；实心菱形 = 拥有，菱形一端的类持有另一端的对象；虚线箭头 = 使用或调用。颜色：蓝 = 本分支新增，绿 = 上游还在维护、我们没动的代码，灰虚线框 = IP 线死代码（只因为 PD 腿用到才留着；红边的表示本分支改过）。*

三条主线，串讲时顺着箭头走：

1. **继承主干**：vLLM 用同一套机制动态加载 kv_connector，`LMCacheMPConnector`（只有 L1 腿）和 `Conn`（L1 腿 + PD 腿）是并列的两个入口；`Conn` 继承 dev 的 `LMCacheMPConnector`，所以 L1 腿全部白拿。
2. **组合主干**：`Conn` 拥有 `PDEngine`（worker 侧），`PDEngine` 拥有 `AscendPDBackend` + 若干 NPU 连接器，后端持有一个传输通道。
3. **记账主干**：`Conn` 拥有每请求一本 `RequestLedger`（scheduler 侧），决定"哪段 token 的 KV 从哪来"。

### 3.2 继承主干全图

📍地图定位：把分支里所有 `class X(Y)` 的关系一次看全。左边是基类，右边是子类。

```mermaid
classDiagram
direction LR
    class ABI["AllocatorBackendInterface<br/>IP 线 · 冻结 · 空存根"]
    class PDB["PDBackend<br/>IP 线 · 冻结"]
    class SM["AscendPDSenderMixin<br/>IP 线 · 改过"]
    class RM["AscendPDReceiverMixin<br/>IP 线 · 改过"]
    class APDB["AscendPDBackend<br/>IP 线 · 改过"]
    class BTC["BaseTransferChannel<br/>IP 线 · 冻结 · ABC"]
    class BMBC["BaseMultiBufferChannel<br/>IP 线 · 没改"]
    class HC["HcclChannel<br/>IP 线 · 没改"]
    class HX["HixlChannel<br/>IP 线 · 没改"]
    class MC["MooncakeChannel<br/>新增"]
    class GCI["GPUConnectorInterface<br/>IP 线 · 冻结 · ABC"]
    class V2G["VLLMPagedMemGPUConnectorV2<br/>IP 线 · 冻结"]
    class V2N["VLLMPagedMemNPUConnectorV2<br/>IP 线 · 没改"]
    class TD["TokenDatabase<br/>IP 线 · 冻结 · ABC"]
    class CTD["ChunkedTokenDatabase<br/>IP 线 · 冻结"]
    class MAI["MemoryAllocatorInterface<br/>dev"]
    class PCG["PagedCpuGpuMemoryAllocator<br/>IP 线 · 冻结"]
    class PTM["PagedTensorMemoryAllocator<br/>IP 线 · 冻结"]
    class MO["MemoryObj<br/>dev · ABC"]
    class TMO["TensorMemoryObj<br/>dev"]
    class PMO["ProxyMemoryObj<br/>IP 线 · 没改"]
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
    class AARsp["AscendAllocResponse<br/>IP 线 · 没改"]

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

*图 4　继承主干。*

读这张图只要抓两点：

- **子类最多的两个基类都来自冻结快照**：`PDBackend` 和 `BaseTransferChannel`。这就是为什么说冻结快照是"地基"——房子的承重墙焊在地基上。
- **fork 自己新增的继承只有三处**：`MooncakeChannel`（加一个通道实现）、`AscendAllocRequest`（给冻结的 alloc 请求加字段）、`MPPDWorkerMetadata`（给 dev 的 worker 上报加字段）。其余都是"把已有类的基类换个地址"。

### 3.3 传输通道层

📍地图定位：图 3 右下角那一簇。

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
        +_init_side_channels() 起守护线程
        +_init_loop() REP 循环 收握手请求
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
        +async_batched_write(objects, spec) 抛 NotImplementedError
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

*图 5　传输通道层。带 `*` 的是抽象方法，子类必须实现。*

怎么读：

- **模板方法模式**：`BaseMultiBufferChannel.__init__` 定好了流程——注册缓冲区 → 起 init 侧信道线程；三个具体通道只填空（`_register_buffers`、`_handle_init_msg`、`_make_error_response`、`lazy_init_peer_connection`）。
- **多缓冲区**：一条通道上同时注册 CPU 和 NPU 两块缓冲。这样发送端可以从主机内存发（`pd_use_cpu_offload`），接收端直接落到设备内存。
- **地址用 `(uuid, 页号)` 定位，不用裸地址**：对端缓冲表里每块缓冲有自己的 uuid 和页大小，发送端通过 `RemotePeerBufferList.resolve_addr(uuid, page_index)` 解析远端地址（`base_channel.py:230-256`）。这是一条通道挂多块缓冲的前提，PD 线协议里的 `AscendAllocResponse.remote_buffer_uuids`（既有字段）就是为此设的。
- **Mooncake 的取舍**：只实现同步的 `batched_write / batched_read`（`async_batched_read` 是同步兜底），`async_batched_write` 直接抛异常。所以它只能用于 PD 的 push/pull，**不能用于 P2P KV 共享**。

### 3.4 PD 后端层：Mixin + MRO（重点）

📍地图定位：图 3 中间的 `AscendPDBackend`，放大成四个类。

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
        +_init_receiver() bind alloc REP 并起线程
        +_allocate_and_put(req) AllocResponse
        +_mem_alloc_loop()
        +put(key, mem_obj)
        +get_blocking(key) MemoryObj
        +remove(key)
        +pin(key) bool
        +unpin(key) bool
        +close()
    }
    class SM["AscendPDSenderMixin<br/>IP 线 · 改过 · sender_mixin.py"] {
        +_init_sender() super 之上加 pull 监听与背压
        +_pull_done_listener_loop()
        +_sweep_expired_pull_pending()
        +_wait_for_backpressure(num_new_pages)
        +_handle_pull_done(pull_id)
        +_ensure_peer_connection(...) 覆盖 通道握手加 alloc REQ
        +_remote_allocate(receiver_id, req) AscendAllocResponse
        +_get_remote_alloc_request(keys, mem_objs, spec) AllocRequest
        +batched_submit_put_task(keys, mem_objs, spec) 熔断后分流 push 或 pull
        +_teardown_peer_connection(receiver_id)
        +_batched_submit_put_task_push(keys, mem_objs, spec)
        +_batched_submit_put_task_pull(keys, mem_objs, spec)
    }
    class RM["AscendPDReceiverMixin<br/>IP 线 · 改过 · receiver_mixin.py"] {
        +_init_receiver() super 之上记 pull done URL
        +_l1_covered_key_indexes(msg) Set~int~
        +_allocate_and_put(req) AscendAllocResponse
        +_handle_pull_ready(msg, sender_id)
        +_handle_pull_eager(msg, sender_id)
        +_handle_pull_delay(msg, sender_id)
        +_send_pull_done_to_sender(sender_id, pull_id)
        +_mem_alloc_loop() 同时处理 AllocRequest 与 PullReadyNotif
    }
    class APDB["AscendPDBackend<br/>IP 线 · 改过 · backend.py"] {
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

*图 6　PD 后端：Mixin 组合。三个基类的顺序就是 MRO 顺序。*

#### 谁覆盖了谁（串讲时最常被问的一张表）

| 方法 | 冻结 `PDBackend` 的做法 | 本分支的做法 | 归属 |
| :-- | :-- | :-- | :-- |
| `_init_sender` | 按 `skip_proxy_notification` 决定是否连 proxy | 调 `super()` 后，pull 模式再起 done 监听线程、算背压高水位 | SenderMixin（:53） |
| `_ensure_peer_connection` | 走 nixl agent | 通道握手 + 建 ZMQ REQ alloc 套接字，带超时 | SenderMixin（:256）覆盖 |
| `_remote_allocate` | 裸 send/recv | 超时返回 `alloc_failed` 并拆掉 REQ 套接字 | SenderMixin（:311）覆盖 |
| `_get_remote_alloc_request` | 生成 `AllocRequest` | 带 token 上下文时生成 `AscendAllocRequest` | SenderMixin（:344）覆盖 |
| `batched_submit_put_task` | 单一 push 路径 | 先查按对端熔断，再分流 push / pull | SenderMixin（:393）覆盖 |
| `_init_receiver` | bind alloc REP + 起线程 | 调 `super()` 后，pull 模式记录各 sender 的 done URL | ReceiverMixin（:111） |
| `_allocate_and_put` | 逐个分配，分配不到就死循环重试 | 去重（缓冲 + L1）→ 按组形状分配（带超时）→ 返回 UUID 引用 | ReceiverMixin（:176）覆盖 |
| `_mem_alloc_loop` | 只认 `AllocRequest` | 同时处理 `AllocRequest` 与 `PullReadyNotif`；异常也必须回包 | ReceiverMixin（:516）覆盖 |
| `initialize_allocator` | 单设备分配器 | 2MB 对齐的 NPU 缓冲 + 可选 CPU 分配器 | `AscendPDBackend`（:211）覆盖 |
| `allocate` | 不分角色 | 发送端可落 CPU、接收端落 NPU；不够时逐出最老的已到货 chunk | `AscendPDBackend`（:290）覆盖 |
| `put` / `get_blocking` / `remove` / `pin` / `unpin` / `close` | — | 原样继承 | 冻结基类 |

#### MRO 怎么走（现场画给新人看）

```python
# backend.py:49 —— 整个 PD 后端的组合关系就这一行
class AscendPDBackend(AscendPDSenderMixin, AscendPDReceiverMixin, PDBackend):
```

MRO：`AscendPDBackend → AscendPDSenderMixin → AscendPDReceiverMixin → PDBackend → AllocatorBackendInterface → object`

以 `self._init_sender()` 为例：

1. `AscendPDBackend` 没有 → 找到 `AscendPDSenderMixin._init_sender`；
2. 它里面调 `super()._init_sender()` → MRO 里下一个是 `AscendPDReceiverMixin`，它没有 `_init_sender` → 跳过，到 `PDBackend._init_sender`；
3. 所以实际执行顺序是：先跑 `PDBackend._init_sender()`（经 `super()` 调用），再回到 `AscendPDSenderMixin._init_sender()` 执行它自己的扩展逻辑（pull 模式的 done 监听与背压）。源码里是先写 `super()._init_sender()`、再写自己的，意图就是"先立地基再加楼层"。

两个新人容易栽的点：

- **`AscendPDBackend.__init__` 没有调用 `PDBackend.__init__`**。它自己把 `running / tp_rank / pd_config / data / data_lock / memory_allocator / zmq_context` 等全初始化了一遍（`backend.py:69-209`），然后按角色调 `_init_sender()` 或 `_init_receiver()`。读的时候别以为父类构造函数跑过了。
- **`_init_receiver` 里起的线程，跑的是 mixin 的 `_mem_alloc_loop`**。因为 `threading.Thread(target=self._mem_alloc_loop)` 里的 `self._mem_alloc_loop` 按整个对象的 MRO 解析，不是按定义处所在的类。

### 3.5 纯逻辑层：账本与几何

📍地图定位：图 3 的 `RequestLedger` 和 `KVGroupGeometry`。这两个模块**只依赖 torch（几何）或什么都不依赖（账本）**，最适合单测，也最适合开场讲——先把规则讲清楚，再讲谁在用这些规则。

```mermaid
classDiagram
direction LR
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
        +__post_init__() end 小于 start 则报错
    }
    class RequestLedger {
        +request_id : str
        +apc_tokens : int 引擎前缀缓存覆盖
        +l1_tokens : int 本地 L1 命中
        +pd_tokens : int L1 加 PD 到货的并集到达点
        +segments : List~Segment~
        +update_coverage(apc_tokens, l1_tokens, pd_tokens)
        -_resolve_segments() 整张图从头重算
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
    KVSource --> Segment : source
    Segment "0..*" --> "1" RequestLedger : segments
    GFn ..> KGG : 产出
    RequestLedger ..> KVSource : 优先级

    style KVSource fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Segment fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style RequestLedger fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style KGG fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style GFn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
```

*图 7　纯逻辑层。*

- **`RequestLedger`**：三个"从 token 0 起累计的覆盖长度" → 一张互不重叠的分段图，固定优先级 **APC > L1 > PD_IN**（便宜的来源永远不会输给贵的，且没有一段 token 被算两次）。它是 scheduler 侧状态，自己不搬任何 KV。
- **`KVGroupGeometry`**：一个引擎 KV 组的存储几何。注意力组每个 chunk 一个对象，形状 `[layers, 2, chunk, H, D]`；recurrent 组每个状态页一个对象，形状 `[layers, page_size_bytes]` 的 `uint8` 不透明字节。
- **几何模块是个纯函数分类器**：输入 vLLM 注册的 KV 张量，输出每组一份几何；任何分不开的条目 → 整个返回 `None`，调用方回退旧的"按模型配置猜"的路径。**它从不猜。**

### 3.6 PD 引擎层

📍地图定位：图 3 的 `PDEngine`——它把后端、NPU 连接器、chunk 数据库装配起来，并承接连接器的两个入口：`execute_send`（P 侧）和 `execute_pd_load`（D 侧）。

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
    }
    class MMW["MPPDWorkerMetadata<br/>worker 上报 · dataclass"] {
        +pd_received : dict
        +pd_arrived_keys : list
        +pd_loaded : dict
        +pd_removed_keys : list
        +aggregate(other) MPPDWorkerMetadata
    }
    class Oracle["L1QueryOracle"]
    class View["_ObjTensorView<br/>组合对象某一组切片的最小外观"]
    class Fn["build_pd_chunk_db(vllm_config, extra)<br/>模块级函数 · 三处共用"]
    class Backend["AscendPDBackend"]
    class NPU["VLLMPagedMemNPUConnectorV2"]
    class TD["ChunkedTokenDatabase<br/>IP 线 · 冻结"]

    Spec ..> Send : 派生
    Engine ..> Send : 执行
    Engine ..> Load : 执行
    Engine ..> View : 多注意力组时使用
    Engine ..> Fn : assemble 时调用
    Engine *-- Backend
    Engine *-- NPU
    Engine *-- TD
    Engine o-- Oracle : 可选
    class Conn2["LMCacheAscendMPPDConnectorV1Dynamic"]
    Conn2 ..> Fn : scheduler 侧也算 key

    style Engine fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Spec fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Send fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Load fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MMW fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Oracle fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style View fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style Fn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
```

*图 8　PD 引擎与其 5 个数据类。*

读图要点：

- **三个 dataclass 就是两个进程之间的"工单"**。`PDSendInstruction` / `PDLoadInstruction` 由 scheduler 进程生成，随 vLLM metadata 下发到 worker 进程。
- **`PDSendInstruction` 一物两用**：它同时是 sender mixin 的 `transfer_spec`——后者用 `getattr(transfer_spec, "token_ids")`、`transfer_spec.receiver_init_port[self.tp_rank]` 这些**属性名**当接口读（`sender_mixin.py:369-379, 416-417`）。改字段名必须两边一起改。
- **`build_pd_chunk_db` 是唯一真理源**：P 侧 worker 算发送 key、D 侧 worker 算到达、D 侧 scheduler 走到达集合，三处必须对同样的 token 算出逐字节相同的 `CacheEngineKey`，所以都从这一个函数、同一份配置构建。
- **一个注意力组一个 NPU 连接器实例**（`npu_connectors` 列表），因为每个实例缓存自己的 KV 指针表；recurrent 组只拷不透明字节，不需要实例。

### 3.7 vLLM 连接器

📍地图定位：图 3 顶部的 `LMCacheAscendMPPDConnectorV1Dynamic`。这是分支对外的唯一入口，也是串讲"钩子怎么被 vLLM 调用"的落点。

```mermaid
classDiagram
direction TB
    class KW["KVConnectorBase_V1<br/>vLLM"]
    class MPC["LMCacheMPConnector<br/>lmcache dev · 提供 L1 腿全部能力"]
    class Tracker["LMCacheMPRequestTracker<br/>lmcache dev · 继承来的请求跟踪器"]
    class Conn["LMCacheAscendMPPDConnectorV1Dynamic<br/>新增 · lmcache_ascend_mp_pd_connector.py"] {
        〔scheduler 侧状态〕
        +_ledgers : dict of req_id to RequestLedger
        +_pd_specs : dict of req_id to PDTransferSpec
        +_pd_key_db : ChunkedTokenDatabase
        +_pd_arrived : Set~str~
        +_pd_landed : dict of req_id to int
        +_pd_scheduled_reqs : Set~str~
        +_pd_load_issued : Set~str~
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
    Conn ..> Tracker : 读 num_lmcache_hit_tokens 等
    Conn ..> PDEngine : worker 侧
    Conn ..> RequestLedger : scheduler 侧

    style Conn fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    style MPC fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style KW fill:#DFF2E1,stroke:#2E8B57,color:#111111
    style Tracker fill:#DFF2E1,stroke:#2E8B57,color:#111111
```

*图 9　vLLM 连接器。12 个公开钩子 = worker 侧 7 个 + scheduler 侧 5 个。*

**12 个钩子一览**（背这张表就能讲完连接器）

| 钩子 | 进程 | 行号 | 做了什么 |
| :-- | :-- | :-: | :-- |
| `register_kv_caches` | worker | 307 | 存下 KV 张量 → `engine.assemble()` → 挂 L1 探针 |
| `wait_for_save` | worker | 398 | 先跑上游 L1 存储（`pd_only` 时临时摘掉 PD 请求的 STORE），再执行 `pd_send_instructions` |
| `start_load_kv` | worker | 468 | 先跑上游 L1 取回；再 drain 到达 key、统计到货前缀、执行 `pd_load_instructions` |
| `get_finished` | worker | 581 | 把 PD 加载完成的请求并入 `recving` 上报 |
| `get_block_ids_with_load_errors` | worker | 626 | 把 PD 加载失败的块报给 vLLM 重算 |
| `build_connector_worker_meta` | worker | 633 | 包成 `MPPDWorkerMetadata` 上报；兼容 dev 返回 `None` 的情况 |
| `shutdown` | worker | 665 | 关闭 `PDEngine` |
| `update_state_after_alloc` | scheduler | 675 | 捕获 null block id；自建发货单 |
| `build_connector_meta` | scheduler | 714 | 记下"已调度过的请求"；producer 生成发送指令；consumer 生成加载指令 + 注入 store-through |
| `update_connector_output` | scheduler | 739 | 吃 worker 上报：到达集合、landed 前缀、`pd_tokens` 入账；过滤迟到的 `finished_recving` |
| `get_num_new_matched_tokens` | scheduler | 801 | **合并查询**：上游 L1 结果 + PD union walk → 账本 → `external_tokens` |
| `request_finished` | scheduler | 864 | 清账本、发货单和各种集合 |

### 3.8 线上消息

📍地图定位：不在图 3 上——消息是进程间流动的数据，单独一张图。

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
    class AARsp["AscendAllocResponse<br/>IP 线 · 没改"] {
        +remote_buffer_uuids : List~str~
        +alloc_failed : bool
    }
    class PRN["PullReadyNotif<br/>IP 线 · 改过：本分支加了 4 个字段"] {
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
    class PRDA["PullReadyDoneAck<br/>IP 线 · 没改"] {
        +already_sent_indexes : List~int~
        +alloc_failed : bool
    }
    class PDS["PullDoneSignal<br/>IP 线 · 没改"] {
        +pull_id : str
    }
    class APU["AscendPDMsg<br/>IP 线 · 改过的 Union 类型 · 解码入口"]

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

*图 10　PD 协议消息。新字段都带默认值，老发送端不发这些字段照样能解码。*

- **`AscendAllocRequest` 的 4 个新字段都有默认值**：没有 token 就跳过 L1 检查（fail-open，行为同以前）；`shapes/dtypes` 为空就走旧的单形状字段。
- **为什么要把完整 prompt 的 token 发过去？** 接收端按 PD chunk key 去重用的是字符串相等；而 lmcache server 认 chunk 靠的是"从 token 0 起滚动的内容哈希 + 模型/rank"，所以 token 序列本身必须随请求走（`messages.py:22-34`）。

Mooncake 的握手消息自成一组：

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

### 3.9 IP 线死代码：要不是 PD 腿用到，早该删了

📍地图定位：图 2 的 ②③ 两块里，各有一部分来自上游的 IP 线。类图里所有灰虚线框都是它。

先交代背景。上游 LMCache-Ascend 的 main 里同时有两条线：

- **MP 线**：跟着 lmcache dev 走，上游还在维护。
- **IP 线**（In-Process，进程内）：钉在 lmcache v0.5.6，没人维护。它 import 的 `lmcache.v1.config`、`v1.metadata`、`v1.storage_backend` 等模块在 dev 里已经不存在，一 import 就报错。LMCache 那边已经把 IP 线的运行时整个删了。

我们的 PD 腿恰好建在 IP 线的代码上。**这些代码在上游已经没人要了，只因为 PD 腿用到才留着；用不到的部分早该删。** 按我们用不用，它有三种去向：

```mermaid
flowchart LR
    subgraph IP["上游的 IP 线（进程内那条线）：没人维护，在 dev 上 import 就报错"]
        L["LMCache 里的<br/>pd_backend、metadata、token_database、<br/>GPU 连接器、通道基类"]
        A["LMCache-Ascend 里的<br/>PD 后端、传输通道、NPU 连接器、<br/>存储管理器、CacheBlend、进程内引擎"]
    end
    L -->|"用得到：冻结一份拷贝"| F["冻结拷贝<br/>lmcache_v056，12 个模块<br/>只改 import"]
    A -->|"用得到：接管，自己维护"| K["接管：19 个文件，约 5400 行<br/>PD 后端、通道、NPU V2 连接器<br/>图上同样是灰虚线框，改过的加红边"]
    A -->|"用不到：应删"| D1["已删<br/>CreateStorageBackends<br/>进程内 NPU 连接器家族"]
    A -->|"用不到：应删"| D2["该删没删：还在分支里<br/>21 个文件，约 1 万行"]
    F -.->|"被接管的部分引用"| K

    classDef dead fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    classDef mod fill:#E8E8E8,stroke:#A93226,color:#111111,stroke-dasharray: 4 3,stroke-width:2px
    class L,A,F,D1,D2 dead
    class K mod
```

*图 12　IP 线的去向。整张图都是 IP 线死代码，一律灰虚线框；红边的表示本分支改过。要不是 PD 腿用到其中一部分，这些代码早该删了。*

| 去向 | 条件 | 本分支怎么处理 | 规模 |
| :-- | :-- | :-- | :-- |
| 冻结拷贝 | LMCache 的，我们还要用 | 拷一份进 `lmcache_v056/`，只改 import | 12 个模块，约 3700 行 |
| 接管 | LMCache-Ascend 的，我们还要用 | 留下，改 import，今后自己维护；图上同样是灰虚线框，改过的加红边 | 19 个文件，约 5400 行（11 个改过，8 个没动） |
| 应删 | 用不到 | 见下面两张表 | 已删 4 类；该删没删 21 个文件，约 1 万行 |

> 🎤 **讲法**：指着图说——“这一整张图在上游都是死代码。灰虚线框的东西还在，只因为我们的 PD 腿用到它；用不到的那部分，该删。”

#### 已删（本分支已经删掉的）

| 删除项 | 原位置 | 为什么删 |
| :-- | :-- | :-- |
| `CreateStorageBackends`（及 `AscendStorageManager`、P2P 插件启动器） | `storage_backend/__init__.py` | 服务于进程内 v1 运行时；本分支 `__init__.py` 只剩文档字符串 |
| `CreateNPUConnector` 工厂 | `npu_connector/__init__.py` | 同上，本分支无人调用 |
| `VLLMBufferLayerwiseNPUConnector`、`VLLMPagedMemLayerwiseNPUConnector`、`SGLangNPUConnector`、`SGLangLayerwiseNPUConnector`（及 CacheBlend 变体） | `npu_connector/npu_connectors.py` | 进程内连接器家族；冻结快照里已不带它们的父类。只保留 `VLLMPagedMemNPUConnectorV2` |
| `is_npu_worker` | `npu_connector/npu_connectors.py` | 随工厂一起删 |

#### 该删没删（还在分支树里，在 dev 上 import 不了）

下面 21 个文件的顶层 import 都指向 dev 里已经不存在的模块，MP+PD 的运行链也不引用它们。

| 属于哪块 | 文件 | 行数 |
| :-- | :-- | --: |
| 引擎适配层 | `integration/vllm/vllm_v1_adapter.py`、`vllm_v1_adapter_hole.py`、`lmcache_ascend_connector_v1.py`、`lmcache_ascend_hole_connector_v1.py`、`integration/sglang/sglang_adapter.py` | 2166 |
| 进程内引擎 | `v1/cache_engine.py`、`hole_cache_engine.py`、`hole_segment_utils.py`、`cache_controller/worker.py`、`storage_backend/storage_manager.py`、`storage_backend/p2p_backend.py`、`internal_api_server/memory/memory_api.py` | 4069 |
| CacheBlend 和 hole | `v1/blend/`（attention、blender、hole_blender、utils）、`v1/npu_hole_connector.py`、`v1/lookup_client/lmcache_async_lookup_client.py`、`v1/lookup_client/lmcache_hole_lookup_server.py` | 3602 |
| 其他 | `serde/pac.py`、`v1/timer.py` | 164 |
| **合计** | **21 个文件** | **10001** |

另有 34 个文件约 2900 行没被运行链引用、但还能 import（打补丁的 `integration/patch/`、blend 的模型定义、几个工具模块和包的 `__init__`）。它们多半也是 IP 线的，但不会报错，删之前要逐个确认。

统计口径：按正则求 import 闭包判断“运行链是否引用”，对照 dev @ `61faa902` 判断“模块是否存在”。这是静态估算，动代码之前逐个再确认一遍。

**合并上游时要留意的坑**：接管的 19 个文件里有 8 个我们没改过。哪天上游删掉 IP 线，下次合并时这 8 个会被 git **静默删除、不报冲突**，另外 11 个会报“对方删除、我方修改”。合并之后先跑 `tests/v1/test_mp_pd_modules.py` 的 `test_runtime_chain_imports`，它第一件事就是 import 这条链。

> 这些代码仍保留在上游 main 和 v0.5.6 时代的分支上，不是永久丢失。P2P 后端的测试是进程内专用，本分支不跑。

### 3.10 读类图的 6 个要点（串讲的"设计升华"段落）

1. **继承拿能力，组合拿灵活性**。`Conn` 用继承白拿上游 L1 腿；PD 腿全部用组合（`PDEngine` → `AscendPDBackend` → 通道），每一层都能单独替换和单测。
2. **冻结的只做基类**。所有冻结类在图里都处于继承箭头的尾端，fork 的类在箭头头部扩展它们；没有反过来的依赖（fork 类不会被冻结代码 import）。这保证了"dev 长出替代品 → 换 import → 删冻结副本"的退出路径走得通。
3. **Mixin + MRO 做角色分离**。发送逻辑和接收逻辑各在一个 mixin 里，角色中立的代码（分配器、查找、释放）在 `AscendPDBackend`。
4. **dataclass 当工单**。指令、上报、发货单都是普通 dataclass，没有行为，随 vLLM metadata 序列化过进程边界。
5. **鸭子类型替代强类型配置**。冻结后端只读 `pd_*` 字段，所以一个 `SimpleNamespace` 就够了，不需要 dev 的 `LMCacheEngineConfig`。
6. **"不猜"原则贯穿始终**。几何分类分不开就返回 `None` 回退；L1 探针答不上来就当未命中；PD 缺块就让 vLLM 重算。宁可慢，不可错。

---

## 4. 时序图（动态行为）

### 4.1 一个请求的完整旅程

📍地图定位：把图 1 和图 3 合起来看。

```mermaid
sequenceDiagram
    autonumber
    participant C as 客户端
    participant Px as pd_proxy
    participant PS as P 调度器<br/>connector scheduler 半边
    participant PW as P Worker<br/>PDEngine + sender
    participant DW as D Worker<br/>receiver + PDEngine
    participant DS as D 调度器<br/>connector scheduler 半边 + 账本

    C->>Px: POST /v1/chat/completions
    Px->>PS: ① prefill 腿 max_tokens=1
    PS->>PS: _pd_maybe_capture_spec 自建发货单
    PS->>PS: _pd_build_send_instructions 生成 PDSendInstruction
    PS->>PW: metadata.pd_send_instructions
    PW->>DW: remote allocate 取远端页表
    DW-->>PW: AscendAllocResponse 带 uuid 和页号
    PW->>DW: channel.batched_write 页面直传
    PS-->>Px: prefill 返回 等价于 KV 已到货
    Px->>DS: ② decode 腿 原样转发
    DS->>DS: _pd_union_prefix 走到达集合
    DS->>DS: ledger.update_coverage 算外部命中数
    DS->>DW: PDLoadInstruction 把到货 chunk 落进 paged pool
    DW->>DW: execute_pd_load D2D 加载
    DW-->>DS: MPPDWorkerMetadata 带 pd_loaded 等
    DW-->>DS: get_finished 上报 recving
    DS->>DW: store-through 注入 STORE 指令
    DW->>DW: wait_for_save 写入本节点 lmcache server
    DS-->>Px: 流式 decode
    Px-->>C: 响应
```

*图 13　端到端。① prefill 腿同步返回时 KV 已经写进 D 的接收缓冲；② decode 腿到达时 D 先查"哪些已经到货"。*

### 4.2 P 侧：发送

📍地图定位：图 6 的 `AscendPDSenderMixin` + 图 8 的 `execute_send`。

```mermaid
sequenceDiagram
    autonumber
    participant S as P 调度器进程<br/>Connector
    participant W as P Worker 进程<br/>Connector.wait_for_save
    participant E as PDEngine.execute_send
    participant B as AscendPDBackend<br/>sender mixin
    participant C as MooncakeChannel<br/>或 Hccl / Hixl
    participant R as D 节点 receiver<br/>alloc 线程

    S->>S: _pd_maybe_capture_spec 建发货单 PDTransferSpec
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
    B->>B: _ensure_peer_connection 做通道握手并建 alloc REQ
    B->>R: AscendAllocRequest 带 token 上下文
    R->>R: 按接收缓冲和 L1 探针去重 再分配页并 put
    R-->>B: AscendAllocResponse
    alt alloc_failed
        B->>B: 释放 pinned 对象 设置 backoff 返回
    else 正常
        B->>C: batched_write(objects, spec)
        C->>R: RDMA 写入 receiver 的 NPU 页
        C-->>B: 页数
    end
    E->>B: release_memory_objects(objs)
    E-->>W: 完成并打日志 PD SEND
```

*图 14　P 侧发送（push 模式）。*

讲这段时强调三件事：

- **发送范围 = L1 命中前缀 + 本步新算的 token**（`_pd_build_send_instructions`，:1021-1024）。因为两者都已经在 paged pool 里，都能发；不发 L1 那段，D 侧会留个只能重算的洞。
- **对齐到 PD chunk**（:1037-1040）。没算完就向下取整到 chunk 边界；算完了就发到 prompt 末尾。
- **引用计数纪律**：`batched_submit_put_task` 的契约是"调用方负责释放 `allocate()` 那一次引用"。`PDEngine` 绕过了存储管理器，所以它来当这个调用方——`try/finally` 里 `release_memory_objects(objs)`（`pd_engine.py:841-846`）。

### 4.3 D 侧：接收 → 观察 → 合并 → 加载

📍地图定位：图 6 的 `AscendPDReceiverMixin`（接收）→ 图 9 的 scheduler 钩子（合并）→ 图 8 的 `execute_pd_load`（加载）。

```mermaid
sequenceDiagram
    autonumber
    participant DW as D Worker 进程
    participant B as AscendPDBackend<br/>receiver
    participant E as PDEngine
    participant DS as D 调度器进程<br/>Connector + RequestLedger
    participant V as vLLM Scheduler

    Note over DW,B: 后台 alloc 线程持续收 chunk 并 put 进 data

    DW->>DW: start_load_kv
    DW->>E: drain_arrived_keys 和 drain_removed_keys
    E-->>DW: 新到与已释放的 key 集合
    DW->>E: received_prefix_tokens(token_ids)
    E-->>DW: 已到货的 chunk 对齐前缀长度
    DW->>DS: build_connector_worker_meta 发 MPPDWorkerMetadata
    DS->>DS: update_connector_output 维护 _pd_arrived 与 _pd_landed
    V->>DS: get_num_new_matched_tokens(request, num_computed_tokens)
    DS->>DS: _pd_union_prefix 从 L1 到达点向后走
    alt 部分到货且未超时
        DS-->>V: 返回 None 本轮先等 下一步再问
    else 完整到货或超时
        DS->>DS: ledger.update_coverage(apc, l1, pd)
        DS-->>V: ledger.external_tokens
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
    DS->>DS: 按 _pd_scheduled_reqs 过滤迟到的 recving
    DS-->>V: 释放 WAITING_FOR_REMOTE_KVS
```

*图 15　D 侧。worker 只负责"看到了什么"，所有决策在 scheduler 的账本里。*

三个容易讲混的地方：

1. **"到达"是内容寻址的**。worker 上报的是"接收缓冲里现在有哪些 chunk key"，它不知道哪些请求在等；scheduler 用请求自己的 token 推导 key，在到达集合里从 L1 到达点往后连续走（`_pd_union_prefix`，:1090-1121）。所以不需要任何按请求下发的传输参数，代理也不用注入 `kv_transfer_params`。
2. **部分到货会等，但有上限**。`pd_pending_timeout`（默认 3 秒）内返回 `None` 让 vLLM 下一步再问；超时就按已到货的部分算，缺的重算（`_pd_maybe_wait_for_arrival`，:921-976）。
3. **`finished_recving` 报错会直接把引擎打死**，所以有两道过滤——worker 侧 `_pd_note_load_done`（有上游 L1 取回在飞的请求不报），scheduler 侧 `update_connector_output`（已调度过的请求不报）。这是压测踩出来的，见 §7.2。

### 4.4 Pull 模式

📍地图定位：图 6 两个 mixin 里带 `pull` 字样的方法。

```mermaid
sequenceDiagram
    autonumber
    participant SM as Sender mixin<br/>P 侧主线程
    participant DL as Sender done 监听线程
    participant RM as Receiver mixin<br/>D 侧 alloc 线程
    participant NC as D 侧 NPUConnector<br/>to_gpu 时拉取

    SM->>SM: _wait_for_backpressure 钉住页数不超高水位
    SM->>SM: ref_count_up 钉住 MemObj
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
    DL->>DL: _handle_pull_done 释放钉住的 MemObj
    Note over DL: 收不到 done 时按 pd_pull_pending_ttl 清扫
```

*图 16　Pull 模式。发送端钉住页面，等接收端读完发 done 才释放。*

Pull 模式的三道保险，都是防"接收端死了/慢了把发送端内存耗光"：

| 机制 | 字段 | 默认值 | 位置 |
| :-- | :-- | --: | :-- |
| 背压高水位 | `pd_pull_backpressure_reserve_pct` | 2% | `sender_mixin.py:193-226` |
| TTL 清扫 | `pd_pull_pending_ttl` | 360 秒 | `sender_mixin.py:164-191` |
| 熔断 | `pd_alloc_fail_backoff_ttl` | 2 秒 | `sender_mixin.py:412-439` |

一个精妙的细节值得讲：**ack 必须先于 done 发出**（`receiver_mixin.py:563-569`）。发送端的 done 监听线程和主线程是并发的，如果 done 先到而主线程还没把 `_pull_pending` 登记上，这条记录就永远不会被释放。所以接收端先在 REP 套接字上回 ack，再执行 post-ack 回调发 done；发送端还留了一个 `_early_pull_done` 兜底。

### 4.5 Store-through：让 D 节点也往 L1 里存

📍地图定位：图 9 的 `_pd_inject_store_through`。

```mermaid
sequenceDiagram
    autonumber
    participant DS as D 调度器进程<br/>Connector
    participant T as LMCacheMPRequestTracker<br/>lmcache dev
    participant DW as D Worker 进程<br/>上游 wait_for_save
    participant Srv as 本节点 lmcache server

    DW-->>DS: MPPDWorkerMetadata.pd_loaded 连续落地前缀
    DS->>DS: _pd_landed 取各请求最大值
    DS->>T: 读 num_stored_tokens 与 allocated_block_ids
    DS->>DS: _pd_inject_store_through 只存完整的 server chunk
    DS->>DS: metadata.requests.append 一条 STORE 指令
    DS->>T: increase_num_stored_tokens 防重复下发
    DS->>DW: 随 build_connector_meta 下发
    DW->>Srv: 走上游 STORE 流程 D2H 后写入 L1
    Note over DS,Srv: 下次相同 prompt 时 alloc 线程的 L1 探针命中 P 节点不再重传
```

*图 17　Store-through。*

为什么需要它：上游从不让 decoder 存——`_can_store` 只对 producer 为真，且存储范围被"已计算 token"框住，PD 加载进来的前缀不在其中。结果是同一个 prompt 再来一次，D 的缓存是空的，P 只能全量重传（`connector.py:1123-1146`）。

做法是**借上游自己的存储数据通路**：对每个"worker 确认连续落地的前缀"超过 `num_stored_tokens` 的请求，补一条 `direction="STORE"` 的 `LMCacheMPRequestMetadata`，并把水位推上去保持"已存"不变量。

两个约束要讲清楚：

- 只存**完整的 server chunk**，PD 尾部不足一个 server chunk 的部分不存。文档建议把 PD chunk 设成等于 server chunk 以获得完整覆盖。
- 只存 `landed_end` 以内的范围——中间有洞就必须截断，否则会把没加载成功的（垃圾）块写进 L1。

### 4.6 Mooncake 握手

📍地图定位：图 5 的 `MooncakeChannel.lazy_init_peer_connection` + 图 11。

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

*图 18　Mooncake 握手。与 HCCL/HIXL 兄弟通道同一个模板：ZMQ 换布局表，然后按页地址 RDMA。*

### 4.7 staging chunk 在接收端的一生

📍地图定位：图 6 的 `AscendPDBackend.data` —— 接收缓冲的字典。

```mermaid
flowchart LR
    A["收到 AscendAllocRequest<br/>去重后仍缺的 chunk"] --> B["allocate 分配 NPU 页<br/>不足时 _evict_oldest_landed 腾最老的"]
    B --> C["put(key, obj)<br/>进入 backend.data"]
    C --> D["sender batched_write<br/>数据落页"]
    D --> E["drain_arrived_keys 上报<br/>scheduler 记入 _pd_arrived"]
    E --> F["execute_pd_load<br/>_lookup 且 pin"]
    F --> G["batched_to_gpu<br/>D2D 写入 paged pool"]
    G --> H["ref_count_down<br/>release(key) 归还页"]
    H --> I["drain_removed_keys 上报<br/>scheduler 从 _pd_arrived 退休"]
    E -. "超时重算 / 抢占 / 一次性 prompt<br/>永远不会被加载" .-> J["被 _evict_oldest_landed 逐出<br/>同样走 removed 上报"]

    classDef ok fill:#DFF2E1,stroke:#2E8B57,color:#111111
    classDef warn fill:#FDE6C8,stroke:#C56A0B,color:#111111
    class B,J warn
    class H,I ok
```

*图 19　接收缓冲是一个有界的 staging 区，不是仓库。*

没有 `release` 和逐出，接收缓冲会在压力下单调增长直到填满。被逐出的 key 通过 `drain_arrived_keys` 的差分自汇报（`pd_engine.py:1138-1160`），scheduler 的到达集合里就不会留一个已被释放的假到达。

---

## 5. 代码走读（图 → 代码）

### 5.1 `ledger.py`：10 分钟讲完"账本"

📍地图定位：图 7 的 `RequestLedger`。文件 `lmcache_ascend/v1/mp_pd/ledger.py`，共 192 行。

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

**用一个例子讲**：prompt 1000 个 token，`apc=128`、`l1=512`、`pd=768`。

```text
token:   0         128                  512                  768        1000
         |   APC    |        L1         |       PD_IN        |  新算的 token
来源:    vLLM 前缀缓存   本节点 lmcache server   P 节点直传到货        本地 prefill
```

断点是 `{128, 512, 768}`，逐段问 `owner(pos)`：`[0,128)` 只有 APC 覆盖 → APC；`[128,512)` L1 覆盖 → L1；`[512,768)` 只有 PD 覆盖 → PD_IN。

```python
# ledger.py:157-166 —— 上报给引擎的数
@property
def external_tokens(self) -> int:
    total_reach = max(self.l1_tokens, self.pd_tokens)
    return max(0, total_reach - self.apc_tokens)
```

本例 `external = max(512, 768) − 128 = 640`。APC 那段引擎已经通过 `num_computed_tokens` 记过账，不能再算一遍。

再给一个体现优先级的例子：`apc=600, l1=512, pd=768` → `[0,600)` 全归 APC（L1 那 512 个被 APC 完全覆盖，一分钱不花），`[600,768)` 归 PD_IN，`external = 168`。

> 🎤 **讲法**："账本不搬 KV，只回答一个问题——每段 token 的 KV 该从哪来。每次 `update_coverage` 都从头重算整张图，所以没有增量状态会腐烂。"

**谁在用它**：`get_num_new_matched_tokens` 读 `external_tokens`；`_pd_build_load_instructions` 读 `pd_receive_segments()`（只把 PD_IN 段下发给 worker 加载）；`describe()` 进调试日志。

### 5.2 `group_geometry.py`：分类器怎么做到"不猜"

📍地图定位：图 7 的 `GFn`。文件 `lmcache_ascend/v1/mp_pd/group_geometry.py`，共 419 行。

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
    SL -->|"都不是"| ERR["抛 ValueError<br/>字节级传输不猜"]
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

*图 20　几何分类决策树。判定顺序就是源码 `build_group_geometries` 里 :353-376 的顺序。*

**只看张量的 shape / stride / storage，不看模型配置，不做运行时探测。** 四条硬规则（每条都有单测盯着）：

| 规则 | 代码 | 防的是什么 |
| :-- | :-- | :-- |
| 状态列表的 rank 必须一致 | :273-278 | MLA 风格的 `(k, v)` 对两半 rank 不同，被误判成 recurrent |
| page-packed 形态意味着同一个后备池 | :279-295 | 分属不同 storage 的张量拼不出一个带填充的共享页 |
| page-packed 视图最内层必须连续 | :127-136 | `as_strided` 静默读错位 |
| slice-planes 必须是稠密连续切片 | :297-304 | 同上 |

MLA 的 flatten 用的是**字节数求和再除回首个平面的 itemsize**（:238-247），所以 DeepSeek V4 那种 int8 latent + fp16 scale 的混 dtype 平面也能并成一个平面；总字节数不是 itemsize 整数倍就报错。

**为什么"第一组必须是注意力组"**：组合对象协议把第一个 shape 当作主注意力组（token 维、尾部 chunk 收窄都按它算），而 Qwen3.8 这类交错模型第一层是线性层，所以要显式排序（:416-418）。

### 5.3 `backend.py` + 两个 mixin：后端组合

📍地图定位：图 6。`backend.py` 461 行、`sender_mixin.py` 736 行、`receiver_mixin.py` 590 行。

**阅读顺序**：`backend.py:49`（类定义）→ `__init__`（:69-209）→ `initialize_allocator`（:211-288）→ `allocate`（:290-334）→ `release`（:442-461）→ sender 的 `batched_submit_put_task_push`（:462-565）→ receiver 的 `_allocate_and_put`（:176-257）和 `_mem_alloc_loop`（:516-590）。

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

> 🎤 **讲法**：这段 `NOTE` 一定要念出来。熔断跳过时**不能**释放对象——因为走到这里还没做过 `ref_count_up`，而调用方 `PDEngine` 在 `finally` 里一定会释放一次。多释放一次就是分配器的双重释放。这是读引用计数代码最典型的坑。

`initialize_allocator` 里那 20 多行 2MB 对齐的注释（:229-269）也值得念：`torch.empty()` 返回的指针不保证 2MB 对齐，HCCL/HIXL 注册内存会失败；所以多申请 2MB、向上对齐、用视图不拷贝；并且**故意不走** `init_gpu_memory_allocator()`，否则 `free_blocks` 会指向没对齐的旧缓冲。

### 5.4 `mooncake_channel.py`：新通道

📍地图定位：图 5 的 `MC`。文件 679 行，其中约前 235 行是模块级的自适应辅助函数。

**阅读顺序**：`_load_mooncake`（:74）→ `_resolve_opcodes`（:172）→ `_resolve_notify_arg`（:201）→ `MooncakeChannel._register_buffers`（:270）→ `lazy_init_peer_connection`（:364）→ `batched_write / batched_read`（:580-616）。

```python
# mooncake_channel.py:575-578 —— 对不同 Mooncake 构建布局的自适应
args = [target, local_addrs, remote_addrs, lengths, opcode]
if self._notify_arg is not _NO_NOTIFY_ARG:
    args.append(self._notify_arg)
_check_status(self.engine.batch_transfer_sync(*args), what)
```

这一段背后是一串"现场踩坑记录"，很适合串讲时当故事讲：

| 问题 | 代码里的应对 |
| :-- | :-- |
| canonical wheel 和部分 vllm-ascend 镜像里重打包的包，API 位置不同 | `_load_mooncake` 依次试 `mooncake.transfer_engine`、`mooncake.engine`、包顶层 |
| `TransferOpcode` 成员拼写不同（`WRITE` / `OP_WRITE` / `Write` …） | `_resolve_opcodes` 逐个试，**匹配不上就报错并列出可见成员，不做整数兜底**——方向搞反会直接写坏数据 |
| 重打包版本 `batch_transfer_sync` 多一个 `TransferNotify` 参数 | `_resolve_notify_arg` 解析空操作成员，`_NO_NOTIFY_ARG` 哨兵表示"不需要这个参数" |
| pybind 返回值 0 / None / True 都表示成功 | `_check_status` 统一判断 |
| `MC_TRANSFER_TIMEOUT` 不大于 2 倍 `ASCEND_TRANSFER_TIMEOUT` 时传输会提前超时 | `_validate_transfer_timeouts` 启动即告警 |

### 5.5 `pd_engine.py`：装配、发送、加载

📍地图定位：图 8。文件 1452 行，是分支里最大的两个文件之一。

**阅读顺序**：5 个数据类（:77-194）→ `build_pd_chunk_db`（:216）→ `L1QueryOracle`（:259）→ `PDEngine.maybe_create`（:460）→ `_build_config_shim`（:484）→ `assemble`（:532）→ `execute_send`（:703）→ `execute_pd_load`（:1162）。

```python
# pd_engine.py:498-530（节选）—— 配置垫片：冻结后端只认 pd_* 这些属性名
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

`assemble`（:532-697）是"把几何变成装配参数"的地方，按顺序做了六件事：推导组几何 → 解析每组的 tokens-per-block → 校验"至少一个注意力组、至多一个 recurrent 组"→ 构造 `LMCacheMetadata` → 建后端 + chunk 数据库 → 每个注意力组建一个 NPU 连接器。

```python
# pd_engine.py:1109 —— 状态页的块号必须用 recurrent 组自己的 tokens-per-block
blk = rec_block_ids[(end - 1) // rec_tpb]
```

这一行是 hybrid 传输最容易出错的地方。注意力组的 block size 可能是 16，recurrent 组可能是 64；用注意力组的步长去索引 recurrent 的块表，状态页会落到别人的槽位里。所以 `_resolve_group_layout` 在拿不到 `rec_tpb` 时宁可抛异常（:942-949）。

`execute_pd_load`（:1162-1366）的返回值是 `(failed_blocks, landed_end)`，`landed_end` 是**从 `start` 起连续成功的 chunk 的末端**——store-through 只存这个范围以内的数据。

### 5.6 连接器：12 个钩子怎么串起来

📍地图定位：图 9。文件 1346 行。§3.7 的表就是它的目录，这里只讲三个最值得现场打开的位置。

**① 合并查询**（`get_num_new_matched_tokens`，:801-862）——整个分支的核心 60 行：

```python
# connector.py:836-862（节选）
tracker = trackers.get(request.request_id)
l1_tokens = tracker.num_lmcache_hit_tokens if tracker else 0
pd_tokens = self._pd_union_prefix(request, l1_tokens)
if self._pd_maybe_wait_for_arrival(request, l1_tokens, pd_tokens):
    ...                      # 部分到货：返回 None，vLLM 下一步再问
    return None, False
ledger = self._ledger_for(request.request_id)
ledger.update_coverage(num_computed_tokens, l1_tokens, pd_tokens)
external = ledger.external_tokens
if max(l1_tokens, pd_tokens) >= len(request.all_token_ids):
    external = max(0, external - 1)   # 最后一个 token 永远重算，保证还有活干
return external, external > 0
```

**② union walk**（`_pd_union_prefix`，:1090-1121）：

```python
# connector.py:1109-1121（节选）
pos = l1_tokens // chunk * chunk          # 从 L1 到达点起步，下面的洞由 L1 补
reached = pos
for start, end, key in self._pd_key_db.process_tokens(tokens=token_ids):
    if start < pos:
        continue
    key_str = key if isinstance(key, str) else key.to_string()
    if key_str in self._pd_arrived:
        reached = end                      # 连续到货就往后推
    else:
        break                              # 一断就停
return reached
```

**③ 重置后的死锁保护**（:816-835）：请求的 PD 加载已经下发并上报过一次后，如果 vLLM 因为加载块无效或抢占把它重置（`num_computed_tokens == 0`），这里直接返回 `0, False` 让它本地重算。否则再报一次外部命中会把请求重新送回 `WAITING_FOR_REMOTE_KVS`，而加载指令是一次性的，永远不会有第二次 `finished_recving`——请求就死在那里了。

### 5.7 `pd_proxy.py`：入口代理

📍地图定位：图 1 的 `pd_proxy`。文件 299 行，改自上游 `disagg_proxy_server.py`，去掉了 HTTP 遥测门。

- `_handle_disagg_request`（:202-259）：拷贝请求、`max_tokens=1`、`stream=False`，发 prefill 腿；`try/except` 吞掉异常只打日志；然后按原请求是否流式决定转发方式。
- `pick_clients`（:150-154）：prefill 和 decode 各自轮询。
- 只有一个类 `ClientInfo`（:64），包了一下 `httpx.AsyncClient` 方便统一关闭。

> 🎤 **讲法**："代理笨到不能再笨，是故意的。它不注入 `kv_transfer_params`、不做请求 ID 关联、不碰引擎侧遥测环境变量。所有智能都在连接器里，靠内容寻址的 chunk key 对上号。"

---

## 6. 关键设计决策（"为什么这么写"）

| # | 决策 | 为什么 | 代价 / 注意 |
| :-: | :-- | :-- | :-- |
| 1 | 冻结 v0.5.6 而不是重写或留在旧版 | dev 删了运行时且无原生直传；重写丢掉压测过的实现 | 冻结代码不再吃上游修复，退出机制是唯一出路（§2.1 规矩 3） |
| 2 | PD 腿**不**经 `CreateStorageBackends` 注册为存储后端 | MP 模式下存储归独立 server 所有，走存储管理器会双重记账 | `PDEngine` 绕过了存储管理器，于是要自己当"调用方"负责释放引用 |
| 3 | 单体连接器继承 `LMCacheMPConnector` | L1 腿零 fork 白拿；两条腿共用一本账才能做 APC > L1 > PD_IN 合并 | 覆盖了 12 个钩子，上游改签名时要跟着对（设计文档逐个核对过） |
| 4 | Mixin + MRO 而不是直接在子类里改 | 发送/接收职责分离；mixin 通过 `super()` 复用冻结基类的 `_init_*` | `AscendPDBackend.__init__` 不调父类构造，读码时要留意 |
| 5 | `SimpleNamespace` 配置垫片 | 冻结后端只读 `pd_*` 字段 | 垫片和 `PDConfig.from_cache_engine_config` 读的属性名必须对齐，靠单测守 |
| 6 | 内容寻址的 chunk key，worker 不认识请求 | 任何路由/代理后面都一样工作；不需要按请求的传输参数 | P/D/S 三处必须算出相同 key → `build_pd_chunk_db` 唯一真理源 |
| 7 | "不猜"：分不开就回退，答不出就当未命中 | 字节级传输猜错就是静默数据损坏 | 可能退回次优路径（重算、重传），但正确 |
| 8 | 接收缓冲是 staging 区不是仓库 | 不然压力下单调填满 | 依赖到达/移除的差分上报保持 scheduler 真实 |
| 9 | hybrid 状态页只在最后边界携带 | 更早边界的块在 gather 时可能已被回收或复用，读出来可能是别的请求的状态 | 中间有洞时抑制状态页 scatter，交给 vLLM 原生重算 |
| 10 | 递归块表用自己的 tokens-per-block 索引 | 两组 block size 可能不同 | 拿不到 `rec_tpb` 直接抛异常，拒绝猜 |

---

## 7. 坑点与注意事项

### 7.1 代码里的坑（讲代码时点名）

| 坑 | 位置 | 说明 |
| :-- | :-- | :-- |
| 父类构造函数没跑 | `backend.py:69-209` | `AscendPDBackend.__init__` 自己重做全部初始化 |
| 熔断跳过时不能释放对象 | `sender_mixin.py:429` | 否则与调用方的 `finally` 释放叠加成双重释放 |
| already-sent 的对象要 `ref_count_down` | `sender_mixin.py:518-525` | 进函数时统一 up 过，不发的要手动 down |
| ZMQ REQ/REP 必须回包 | `receiver_mixin.py:571-588` | 不回包 REP 会永久卡在"必须发送"状态，之后每次 `recv()` 都报错，所以异常路径也要 `send(b"")` |
| REQ 套接字超时后是坏的 | `sender_mixin.py:446-460` | 超时的 REQ 永远卡在半个周期里，必须关掉重建 |
| `PDSendInstruction` 属性名即接口 | `sender_mixin.py:369-379` | 改字段名要两边一起改，没有类型检查兜底 |
| 组合对象的"第一组"必须是注意力组 | `group_geometry.py:416-418` | 排序不是美观，是协议 |
| 状态页块号用 recurrent 自己的步长 | `pd_engine.py:1109, 1410` | 收发两端必须用同一个索引公式 |
| 多组模型下关闭 alloc 时的 L1 去重 | `connector.py:335-351` | 探针只看主组驻留，组合对象下可能把其他组落下；等探针"按组感知"后再开 |
| `AscendPDBackend` 的 docstring 还写着 HCCL | `backend.py:50` | 实际支持 hccl / hixl / mooncake，文档滞后 |
| 类型标注写着 `LMCacheEngineConfig` | `backend.py:71` | 实际传进来的是 `SimpleNamespace`；靠 `from __future__ import annotations` 不报错 |

### 7.2 调度器断言的坑（压测踩出来的）

vLLM 的 `_update_from_kv_xfer_finished` 要求 `finished_recving` 里的请求要么还在 `WAITING_FOR_REMOTE_KVS`，要么已结束；否则**直接断言失败、引擎退出**。本分支有两种情形会撞上：

1. 同一请求既有上游 L1 取回又有 PD 加载。L1 取回先完成并释放了请求，PD 加载随后落地时请求已在运行。
2. 请求因等待超时已转为自己重算，迟到的尾 chunk 才到，它的第一次 PD recving 指向一个运行中的请求。

**两道过滤**：worker 侧 `_pd_note_load_done(suppress_recving=...)`（:545-579）处理情形 1；scheduler 侧 `update_connector_output` 按 `_pd_scheduled_reqs` 过滤（:753-766）处理情形 2——worker 看不到"请求是否被调度过"，只有 scheduler 知道。

### 7.3 读码疑点（**【推断】**，未在节点验证，bring-up 时确认）

发送端自己的 init 侧信道绑定地址可能不对。

- `AscendPDBackend.__init__`（`backend.py:137-143`）用 `pd_peer_host:pd_peer_init_port[tp_rank]` 作为**自己**通道的 init REP 绑定地址。这个写法来自 v0.5.6，那时在接收端 `pd_peer_*` 描述的是"自己的"主机和端口。
- 但在本分支的配置语义里，发送端的 `pd_peer_*` 描述的是**对端 D 节点**（连接器报错信息明确要求填 decode 节点的 init/alloc 端口，`connector.py:226-234`）。于是发送端会试图在自己的机器上绑定 D 节点的地址。
- 推断的影响：绑定发生在守护线程里（`base_channel.py:140-152`），失败只是线程退出并打一条 traceback，主流程不受影响——push 和 pull 都是发送端**主动**向接收端发起握手，并不需要自己的入站 init 口。所以双节点部署下预计只是启动日志多一条 ZMQ bind 报错；**单机 1P1D 时若 P 先于 D 启动，P 可能占住 D 的 init 端口**，那时 D 的握手线程起不来。
- 建议检查：节点上启动 P 节点后看日志有没有 ZMQ bind 报错；若确认，修法是发送端始终用 `_find_free_port()` 或本机 IP 作为自己的绑定地址。

### 7.4 版本与环境

- 设计文档注明：分支在 Windows 工作站上没法跑 `isort`，import 是手工排序的；上节点前重跑一遍 `isort`（black profile）。
- dev 每天约 40 个提交；验证基线是 `61faa902`，节点部署前要重新 pin 并重跑闭包检查。
- Mooncake 通道：`async_batched_write` 未实现，P2P KV 共享请继续用 hccl/hixl。

---

## 8. 配置项速查

全部来自 `kv_connector_extra_config`，键名与进程内 YAML 相同。`pd_role` 由 `kv_role` 推导：`kv_producer` → sender，`kv_consumer` → receiver；`kv_both` 下 PD 腿禁用并告警（L1 腿照常）。

| 键 | 默认 | 作用 | 读取位置 |
| :-- | :-- | :-- | :-- |
| `pd_buffer_size` | —（必填才启用 PD 腿） | 接收/发送缓冲字节数 | `pd_engine.py:469, 500` |
| `pd_buffer_device` | `npu` | 缓冲所在设备，可设 `cpu` | `:501` |
| `pd_peer_host` | — | 对端/本端主机（见 §7.3） | `:502` |
| `pd_peer_init_port` | — | 每个 TP rank 一个 init 端口 | `:503` |
| `pd_peer_alloc_port` | — | 每个 TP rank 一个 alloc 端口 | `:504` |
| `transfer_channel` | `hccl` | `hccl` / `hixl` / `mooncake` | `:522` |
| `chunk_size` | `256` | PD chunk 大小，必须整除 MP chunk | `:443`、`connector.py:236-245` |
| `save_unfull_chunk` | `True` | 是否发送/期待尾部不满的 chunk | `:444` |
| `pd_save_policy` | `both` | P 侧：`both` / `pd_only` / `l1_only` | `:445` |
| `pd_use_cpu_offload` | `False` | P 侧先落 CPU 再 RDMA | `:514` |
| `pd_cpu_buffer_size` | 同 `pd_buffer_size` | CPU 缓冲大小 | `:521` |
| `pd_pull_mode` / `pd_delay_pull` | `False` | 拉模式 / 延迟拉（需 NPU 缓冲） | `:515-516` |
| `pd_pull_done_port` | — | 拉模式发送端 done 监听端口，每 rank 一个 | `:520` |
| `pd_alloc_fail_backoff_ttl` | `2.0` | 熔断 TTL（秒），也是分配重试超时 | `:517` |
| `pd_alloc_rpc_timeout_ms` | `10000` | alloc RPC 超时 | `sender_mixin.py:298` |
| `pd_pull_pending_ttl` | `360.0` | 拉模式钉住对象的清扫 TTL | `sender_mixin.py:84` |
| `pd_pull_backpressure_reserve_pct` | `2.0` | 拉模式背压预留比例 | `sender_mixin.py:121` |
| `pd_store_through` | `True` | D 侧把 PD 落地前缀存进本节点 L1 | `connector.py:157` |
| `pd_alloc_check_l1` | `True` | D 侧 alloc 时按 L1 去重 | `connector.py:158` |
| `pd_pending_timeout` | `3.0` | D 侧部分到货的有界等待（秒） | `connector.py:173` |
| `lmcache.mp.hash_algorithm` | `blake3` | L1 探针的哈希，必须与 server 一致 | `connector.py:186` |

环境变量：

| 变量 | 作用 |
| :-- | :-- |
| `LMCACHE_ASCEND_DUMP_MAMBA=1` | 注册时打印 recurrent 条目的真实页布局（bring-up 用） |
| `MC_TRANSFER_TIMEOUT` / `ASCEND_TRANSFER_TIMEOUT` | Mooncake 超时；前者应严格大于后者的 2 倍 |
| `OPENAI_API_KEY` | 代理转发时带上 `Authorization` 头 |

---

## 9. 线程与套接字模型

讲并发问题前先把这张表投出来，能省一半口水。

| 进程 | 线程 | 做什么 | 位置 |
| :-- | :-- | :-- | :-- |
| P worker | 主线程（vLLM worker） | `wait_for_save` → `execute_send` → 同步的 alloc RPC + `batched_write` | `connector.py:398` |
| P worker | 通道 `_init_loop` | REP 循环，应答握手（见 §7.3） | `base_channel.py:145` |
| P worker | `_pull_done_listener_loop`（仅 pull） | 收 `PullDoneSignal`，释放钉住对象；每轮顺带清扫 TTL | `sender_mixin.py:140` |
| D worker | 后端 `mem_alloc_thread` | REP 循环：处理 `AllocRequest` / `PullReadyNotif`，分配页并 `put` | `receiver_mixin.py:516` |
| D worker | 通道 `_init_loop` | REP 循环，应答握手 | `base_channel.py:145` |
| D worker | 主线程（vLLM worker） | `start_load_kv` → drain key → `execute_pd_load`（D2D） | `connector.py:468` |
| 两侧 scheduler | vLLM 调度线程 | 账本、union walk、生成指令、过滤 recving | `connector.py:675-877` |

套接字：

| 套接字 | 绑定方 | 连接方 | 用途 |
| :-- | :-- | :-- | :-- |
| init 侧信道（REP） | 每个通道自己 | 对端临时 REQ，10 秒超时 | 握手：交换 engine 名和缓冲布局表 |
| alloc（REP） | 接收端 `pd_peer_alloc_port[tp_rank]` | 发送端每个对端一个 REQ | 远程分配页、pull 通知与 ack |
| pull done（PULL） | 发送端 `pd_pull_done_port[tp_rank]` | 接收端每个 sender 一个 PUSH | `PullDoneSignal` |

并发上要记住的一点：`backend.data` 字典被 alloc 线程写、被主线程读，**所有访问都走 `data_lock`**（`_lookup`、`_partition_keys`、`release`、`put`）。

---

## 10. 测试

| 文件 | 测试函数数 | 覆盖 |
| :-- | :-: | :-- |
| `tests/v1/test_mp_pd_modules.py` | 34 | 冻结快照消息往返、dev 改线后的 import 面、Mooncake 协议与工厂、PD 传输层消息语义、账本、几何分类、设计文档守卫 |
| `tests/v1/test_pd_group_geometry.py` | 24 | 几何分类的各种布局（attention / hybrid / MLA / DSA / V4 混 dtype / 两种 mamba 形态 / 违约报错） |

- 全部 CPU-only：不需要 NPU、不需要 lmcache server、不需要网络，用假对象逐个模块验证契约。
- 跟随 import 改线的两个旧测试文件：`tests/v1/test_npu_connector.py` 只保留 V2 基准；`tests/v1/storage_backend/test_ascend_pd_backend.py` 跟着改 import。
- **本机跑不起来**：`tests/conftest.py` → `bootstrap.py` → `import lmcache_ascend` → `import lmcache`，Windows 工作站没装 lmcache，收集阶段就 `ModuleNotFoundError`。**测试结果【待补：在节点上跑下面的命令】**：

```bash
pytest tests/v1/test_mp_pd_modules.py tests/v1/test_pd_group_geometry.py -v
```

- 测试引导脚本按 `LMCACHE_UPSTREAM_TAG`（本分支改为 `"dev"`）去 `/workspace/LMCache`（或环境变量 `LMCACHEPATH`）对齐上游仓库——它跟的是 dev 分支头，不是某个固定 commit。上节点前先确认上游停在验证基线 `61faa902`。

---

## 11. 已知限制与后续

| 限制 | 说明 |
| :-- | :-- |
| 只做了静态验证 | 提交时跑的是 `py_compile`、pyflakes 未定义名扫描、模块+符号闭包、签名比对；节点 bring-up 是下一道门 |
| `kv_both` 未支持 | PD 腿需要 `kv_producer` / `kv_consumer`，`kv_both` 被拒绝并告警 |
| 静态 1P1D 拓扑 | 发货单来自静态 `pd_peer_*` 配置，没有按请求的传输参数 |
| 多组约束 | 至少一个注意力组、至多一个 recurrent 组，否则 `NotImplementedError` |
| 多组下 alloc 时 L1 去重关闭 | 等探针按组感知 |
| store-through 只存完整 server chunk | PD 尾部不存；建议 PD chunk = server chunk |
| Mooncake 无异步写 | P2P KV 共享留在 hccl/hixl |
| 冻结代码不吃上游修复 | 退出机制见 §2.1 |
| IP 线死代码没清干净 | 分支里还有 21 个文件约 1 万行在 dev 上 import 不了，运行链也不引用（§3.9），建议清理 |

**节点 bring-up 阶梯**（设计文档 §8）：两端 checkout lmcache dev pin 并重装 → checkout `mp-pd-dev` 并重编 `c_ops` → 带 `LMCACHE_ASCEND_DUMP_MAMBA=1` 启动 decoder → 核对三行启动日志（组分类、去重状态、没有 "hybrid grouping unavailable"）→ 单请求闭环 → 与裸 vLLM 做不变性对比 → lm-eval → `multi_round_qa` 压测（10 用户 × 8 轮）。

---

## 12. Q&A 预案

**Q1：为什么不直接升 lmcache dev 用上游的 PD？**
dev 没有原生 P→D 直传，它支持的 disagg 路径是经共享 MP server 存转且只支持 1p1d，没有可迁移的目标。

**Q2：冻结一份 v0.5.6，会不会和上游越走越远？**
会，所以规矩里写了退出机制：dev 长出某模块的原生替代，就换 import 并在同一次改动里删冻结副本。重点关注 dev 的 `distributed/transfer_channel` 和服务端 PD 相关工作。

**Q3：怎么保证 P 和 D 两端算出的 chunk key 一致？**
三处（P worker 发送、D worker 记到达、D scheduler 走集合）都通过同一个 `build_pd_chunk_db`、从同一份配置构建 `ChunkedTokenDatabase`，哈希算法固定为 builtin 前缀哈希。

**Q4：P 传丢了或者超时，D 会卡死吗？**
不会。D 侧部分到货最多等 `pd_pending_timeout`（默认 3 秒）就按已到货的算；加载时发现缺块，把对应块报成 load error，vLLM 重算。重置后的请求还有一道死锁保护（§5.6 ③）。

**Q5：为什么 `finished_recving` 要过滤两次？**
因为 vLLM 对它有断言，违反就崩引擎。worker 看不到"请求是否已被调度"，scheduler 看不到"同请求是否有 L1 取回在飞"，所以两边各管自己能看到的那一半（§7.2）。

**Q6：接收缓冲会不会被填满？**
它是有界的 staging 区：chunk 落地后 `release`；分配不到时逐出最老的已到货 chunk；逐出和释放都通过差分上报给 scheduler（图 19）。

**Q7：引用计数到底谁负责？**
三条规则：调用方（`PDEngine`）负责释放 `allocate()` 那一次引用；进 `batched_submit_put_task` 后统一 up，不发的（already-sent）手动 down；熔断跳过时什么都不做。

**Q8：Mooncake 通道为什么不能用于 P2P？**
它只提供同步传输面和一个同步兜底的 `async_batched_read`，没有 P2P 需要的异步写和主机 staging。

**Q9：hybrid 模型（Mamba + Attention）怎么传？**
每个 chunk 边界一个组合对象，所有组的切片拼接；recurrent 状态页只在每条指令的最后一个边界携带；接收端只在整段连续落地时才 scatter 状态页，有洞就让 vLLM 原生重算（§6 第 9、10 条）。

**Q10：store-through 存的是什么范围？**
worker 确认**连续**落地的前缀，向下取整到完整 server chunk；只存到 `num_stored_tokens` 为止，并把水位推上去防止重复下发。

**Q11：scheduler 进程和 worker 进程的连接器实例怎么共享状态？**
不共享。下行靠 vLLM 的 connector metadata（`pd_send_instructions` / `pd_load_instructions` / 注入的 STORE），上行靠 `MPPDWorkerMetadata`。TP 多 rank 时 `aggregate()` 合并：`pd_loaded` 取最大，到达/移除 key 取并集。

**Q12：PD 没配置时这个连接器是什么行为？**
`PDEngine.maybe_create` 返回 `None`，scheduler 侧 `_pd_key_db` 为 `None`，`get_num_new_matched_tokens` 原样返回上游结果——就是一个普通的 `LMCacheMPConnector`，外加一点账本记账。

**Q13：为什么账本每次都从头重算？**
三个覆盖长度都是"从 0 起的累计值"，整张图重算代价很低，而且不会留下增量状态的残留。

---

## 附录 A　类清单（串讲时的索引）

| 类 | 文件 | 类别 | 一句话 |
| :-- | :-- | :-: | :-- |
| `LMCacheAscendMPPDConnectorV1Dynamic` | `integration/vllm/lmcache_ascend_mp_pd_connector.py` | 新增 | 我们的连接器：继承上游 MP 连接器，加 PD 腿 |
| `PDEngine` | `integration/vllm/pd_engine.py` | 新增 | 显式装配 PD 能力面；P 侧发送、D 侧加载 |
| `PDTransferSpec` | `pd_engine.py` | 新增 | 发货单：请求 → D 节点地址 + `sent_end` |
| `PDSendInstruction` | `pd_engine.py` | 新增 | scheduler→worker 发送指令，兼 sender 的 `transfer_spec` |
| `PDLoadInstruction` | `pd_engine.py` | 新增 | scheduler→worker 加载指令 |
| `MPPDWorkerMetadata` | `pd_engine.py` | 新增 | worker→scheduler 上报（PD 观测） |
| `L1QueryOracle` | `pd_engine.py` | 新增 | 批量问 lmcache server：这些 server chunk 在不在 L1 |
| `_ObjTensorView` | `pd_engine.py` | 新增 | 组合对象里某一组切片的最小 MemoryObj 外观 |
| `RequestLedger` | `v1/mp_pd/ledger.py` | 新增 | 每请求覆盖图 → 不相交分段 |
| `Segment` / `KVSource` | `v1/mp_pd/ledger.py` | 新增 | 半开区间 + 来源 / 来源枚举 |
| `KVGroupGeometry` | `v1/mp_pd/group_geometry.py` | 新增 | 一个 KV 组的存储几何 |
| `MooncakeChannel` | `v1/transfer_channel/mooncake_channel.py` | 新增 | Mooncake TE RDMA 通道 |
| `MooncakeMsgBase` 及 5 个消息 | `v1/transfer_channel/mooncake_protocol.py` | 新增 | 握手消息 |
| `AscendAllocRequest` | `v1/storage_backend/pd/messages.py` | 新增 | alloc 请求带 token 上下文 + 每组几何 |
| `ClientInfo` | `examples/disagg_prefill/pd_proxy.py` | 新增 | 代理里的 httpx 客户端包装 |
| `AscendPDBackend` | `v1/storage_backend/pd/backend.py` | IP 线 · 改过 | 两个 mixin + 冻结基类；角色中立的分配/查找/释放 |
| `AscendPDSenderMixin` | `v1/storage_backend/pd/sender_mixin.py` | IP 线 · 改过 | push/pull 发起、背压、熔断、done 监听 |
| `AscendPDReceiverMixin` | `v1/storage_backend/pd/receiver_mixin.py` | IP 线 · 改过 | alloc 处理、去重、落地入 staging、到达通知 |
| `PullReadyNotif` | `v1/storage_backend/pd/messages.py` | IP 线 · 改过 | 加了 token 上下文和每组几何共 4 个字段 |
| `BaseMultiBufferChannel` / `HcclChannel` / `HixlChannel` | `v1/transfer_channel/` | IP 线 · 只改 import | 只改 import |
| `VLLMPagedMemNPUConnectorV2` | `v1/npu_connector/npu_connectors.py` | IP 线 · 只改 import | 基类改指向冻结快照；本包仅剩这一个类 |
| `PDBackend` / `PDConfig` / `AllocRequest` / `AllocResponse` | `v1/lmcache_v056/pd_backend.py` | IP 线 · 冻结 | PD 线协议、分配循环、push 路径 |
| `BaseTransferChannel` | `v1/lmcache_v056/channel_abstract.py` | IP 线 · 冻结 | 所有昇腾通道的基类 |
| `ChunkedTokenDatabase` / `LMCacheMetadata` / `CacheEngineKey` | `v1/lmcache_v056/` | IP 线 · 冻结 | chunk 边界、引擎元数据、chunk key |
| `PagedCpuGpuMemoryAllocator` / `PagedTensorMemoryAllocator` | `v1/lmcache_v056/` | IP 线 · 冻结 | 分页内存分配 |
| `VLLMPagedMemGPUConnectorV2` / `GPUConnectorInterface` | `v1/lmcache_v056/gpu_connectors.py` | IP 线 · 冻结 | NPU V2 连接器的父类 |
| `AllocatorBackendInterface` / `LMCStatsMonitor` | `v1/lmcache_v056/` | IP 线 · 冻结存根 | 替代上游已删接口的空壳 |

新增类共 21 个（含 dataclass / 枚举 / 消息结构）。IP 线死代码：冻结 12 个模块，接管 19 个文件。

## 附录 B　日志关键字（现场演示时搜这些）

| 关键字 | 含义 | 位置 |
| :-- | :-- | :-- |
| `PD engine assembled` | 引擎装配完成，带角色/chunk/通道 | `pd_engine.py:692` |
| `PD KV groups: N attention, M recurrent` | 组分类结果 | `pd_engine.py:627` |
| `hybrid grouping is unavailable` | 几何分类失败，已回退旧路径 | `pd_engine.py:603` |
| `[MAMBA-DUMP]` | recurrent 页布局转储（需环境变量） | `connector.py:280` |
| `Mooncake TE initialized` | Mooncake 引擎就绪 | `mooncake_channel.py:289` |
| `PD peer connection established` | 与对端握手 + alloc 套接字就绪 | `sender_mixin.py:305` |
| `PD XFER req=… total_chunks=… sent_chunks=… skipped_chunks=…` | 实际过线多少、去重跳过多少 | `sender_mixin.py:555` |
| `PD SEND req=… range=[a,b)` | 一次发送指令完成 | `pd_engine.py:847` |
| `PD transfer complete for req` | D 侧观察到全部到货 | `connector.py:487` |
| `PD arrival partial … waiting for the rest` | 部分到货，有界等待中 | `connector.py:958` |
| `failing closed to recompute` | 等待超时，转重算 | `connector.py:968` |
| `PD LOAD req=… landed=[a,b)` | 一次加载的结果 | `pd_engine.py:1356` |
| `restore-point state slot is the null block` | hybrid 状态页落空，整段失败重算 | `pd_engine.py:1257` |
| `state scatter suppressed` | 有洞，抑制状态页 scatter | `pd_engine.py:1329` |
| `L1 query oracle ready` | L1 探针就绪 | `pd_engine.py:318` |
| `alloc-time L1 dedup disabled` | 多组模型，关闭 alloc 时 L1 去重 | `connector.py:347` |
| `MP+PD store-through: storing req` | 注入了一条 STORE | `connector.py:1254` |
| `dropped late finished_recving` | 过滤了迟到的 recving | `connector.py:760` |
| `is backed off` | 对端熔断中，跳过传输 | `sender_mixin.py:422` |
| `MP-PD ledger after lookup`（debug 级） | 账本快照 | `connector.py:1345` |

## 附录 C　速记卡

```text
分支     mp-pd-dev @ 5d0831f  =  origin/main + 7 commits（2 搬家 / 4 盖房 / 1 文档）
三类码   dev 活代码(只 import)  |  lmcache_v056 冻结(只改 import)  |  fork 自研
IP 线    上游进程内线，已死，只因为 PD 腿用到才留着：冻结 12 模块 | 接管 19 文件 | 应删(待删 21 文件约 1 万行)；图上一律灰虚线框
入口     LMCacheAscendMPPDConnectorV1Dynamic  继承  LMCacheMPConnector
两条腿   L1 腿 = 上游继承        PD 腿 = PDEngine → AscendPDBackend → Channel
一本账   RequestLedger :  APC > L1 > PD_IN  →  external_tokens = max(L1,PD) − APC
后端     AscendPDBackend(SenderMixin, ReceiverMixin, PDBackend)   ← MRO 顺序
工单     PDTransferSpec → PDSendInstruction | PDLoadInstruction | MPPDWorkerMetadata
通道     BaseTransferChannel(冻结) → BaseMultiBufferChannel → Hccl / Hixl / Mooncake
几何     build_group_geometries ： attention / MLA / recurrent ，分不开就 None
三不猜   几何分不开→回退    L1 答不出→未命中    PD 缺块→vLLM 重算
三保险   熔断(2s)  背压(2%)  TTL 清扫(360s)     D 侧等待(3s)
两过滤   finished_recving ： worker 抑制 + scheduler 按 _pd_scheduled_reqs 过滤
```
