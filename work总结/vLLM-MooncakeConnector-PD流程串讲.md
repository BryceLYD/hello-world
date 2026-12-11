# vLLM MooncakeConnector · PD 流程串讲

> **配套文档**：《mp-pd-dev 分支串讲文档》（我们的 MP+PD 连接器）、《全量传输方案完整代码流程串讲》（原名 PD+APC 消融基线方案）。本文说明 vLLM 原生 MooncakeConnector 的 PD 流程，并与我们的方案逐点对比。
> **代码基线**：vLLM main @ `66360a5cd0`（2026-11-03）。文件 `vllm/distributed/kv_transfer/kv_connector/v1/mooncake/mooncake_connector.py`（下文简称 `mc`）与同目录 `mooncake_utils.py`（下文简称 `utils`）。节点上的 vLLM 版本更早，核心机制相同；租约心跳、布局缓存、调度器与工人拆分是新版的内容，核对时以节点文件为准。
> **整理日期**：2026-12-02

## 0. 直接回答：没有"P 询问 D 有哪些 chunk"的过程

MooncakeConnector 里**不存在任何内容级的协商**：没有 chunk、没有内容哈希、没有“你那里已经有哪些”。它只有两类消息：

1. **D 问地址簿**：D 的工人向 bootstrap server 查 P 各 rank 的通信地址（每个 P 引擎查一次，之后缓存）；
2. **D 告诉 P 往哪写**：D 的工人把自己的块号和 KV 基址发给 P，P 照着直接写入。

方向是 **D 问 P，不是 P 问 D**；问的是“地址”，不是“库存”。数据虽然由 P 写过去，但发起权在 D。

## 1. 四个角色

| 角色 | 是什么 | 证据 |
| :-- | :-- | :-- |
| Bootstrap server | 一个 HTTP 地址簿：P 的工人登记自己的通信地址，D 来查 | `utils:36` "A centralized registry for prefiller connection info"；路由 `POST /register`（`utils:55`）、`GET /query`（`utils:56`） |
| Transfer Engine | 每个工人一个的搬运引擎，启动时初始化并注册本端 KV 内存 | `mc:1386-1414`、`mc:2479` `batch_register_memory` |
| 侧信道 | 每个工人一个 ZMQ ROUTER 端口，登记到地址簿，用于收拉取请求 | `mc:1662-1663` |
| 代理 | 把请求同时发给 P 和 D，并注入 `kv_transfer_params` | 参数名见 `mc:1182`、`mc:1212-1214`、`mc:758-765` |

代理注入的 `kv_transfer_params`：P 侧请求带 `do_remote_decode` 和 `transfer_id`；D 侧请求带 `do_remote_prefill`、`transfer_id`、`remote_engine_id`、`remote_bootstrap_addr`。

## 2. 一次请求的完整流程

```mermaid
sequenceDiagram
    participant R as 代理
    participant PS as P 调度器
    participant PW as P 工人
    participant B as Bootstrap 地址簿
    participant DS as D 调度器
    participant DW as D 工人

    Note over PW,B: 启动期：P 各 rank 的工人 POST /register 登记地址
    R->>PS: prefill 请求（do_remote_decode, transfer_id）
    R->>DS: decode 请求（do_remote_prefill, remote_bootstrap_addr）
    Note over R,DS: 两腿并发，D 不等 P

    DS->>DS: get_num_new_matched_tokens<br/>count = prompt 长度 − 本地 APC 命中
    DS->>DS: 分配块，只取未被 APC 覆盖的块
    DS->>DW: PullReqMeta（transfer_id, 本地块号）
    DW->>B: GET /query（该 P 引擎首次）
    B-->>DW: P 各 rank 的侧信道地址
    DW->>PW: MooncakeXferMetadata<br/>（我的块号 + 我的 KV 基址 + 布局）
    Note over PS,PW: 与此同时 P 在做 prefill
    PW->>PW: 等 ready（prefill 完成）
    PW->>PW: 块配对：P 的块多于 D 的目的块时只取尾部
    PW->>DW: batch_transfer_sync_write 直写 D 的页池块
    PW-->>DW: MooncakeXferResponse（FINISH, ok_reqs）
    DW->>DS: finished_recving
    DS->>DS: 释放请求，开始 decode
    PW->>PS: finished_sending，释放 P 的块
```

逐步说明：

| 步 | 谁做了什么 | 代码 |
| :-- | :-- | :-- |
| 1 | 代理把两腿并发发出 | 见 §1 |
| 2 | D 调度器**自己回答**要拉多少：prompt 长度减去本地 APC 命中，返回 `(count, True)` 表示异步加载 | `mc:1182-1190` |
| 3 | D 分配块后，只把**未被 APC 覆盖**的块记为待接收 | `mc:1219-1226` |
| 4 | D 工人首次遇到该 P 引擎时查地址簿，结果缓存；并发调用者共用同一次查询 | `mc:2903-2909`、`mc:2804-2852` |
| 5 | D 工人向 P 的每个配对 rank 发拉取请求 | `mc:2880-2901`、`mc:2647-2682` |
| 6 | P 工人收到拉取请求；若该请求的 prefill 还没结束，先建条目等 `ready` | `mc:1832-1845`、`mc:1865` |
| 7 | P 工人在发送线程池里执行 RDMA 写，**直接写进 D 的页池块** | `mc:1942-1949`、`mc:2253` |
| 8 | P 回复传输结果；一个请求的所有发送完成后，P 的块才允许释放 | `mc:1970-1984`、`mc:1297-1350` |

## 3. 关键数据结构

| 结构 | 方向 | 内容 | 位置 |
| :-- | :-- | :-- | :-- |
| `MooncakeXferMetadata` | D 工人 → P 工人 | D 的主机名、RPC 端口、TP/PP 规模；`req_blocks`：每个请求的 `transfer_id` 与 **D 的本地块号**；D 的 KV 基址与布局 | `mc:629-653` |
| `PullReqMeta` | D 调度器 → D 工人 | `d_req_id`、`transfer_id`、本地块号、远端引擎 id 与地址簿地址 | `mc:714-726` |
| `SendBlockMeta` | P 工人内部 | `ready` 事件、`need_send` / `sent` / `sending` 计数 | `mc:730-738` |
| `MooncakeXferResponse` | P 工人 → D 工人 | 状态（FINISH / CONTINUE / ERROR）、`ok_reqs`、`err_reqs` | `mc:656-678` |

整条链路上没有任何字段描述“缓存里有什么”。

## 4. 到底有哪些“问”

| 谁问谁 | 问什么 | 频率 | 与缓存内容有关 |
| :-- | :-- | :-- | :-- |
| D 工人 → 地址簿 | P 各 rank 的地址 | 每个 P 引擎一次 | 否 |
| D 工人 → P 工人 | 拉取请求：往我的这些块里写 | 每请求一次（每个配对 rank） | 否 |
| P 工人 → D 工人 | 传输结果 | 每请求 | 否 |
| D 工人 → P 工人 | 租约心跳（仅配置了 `kv_lease_duration` 时） | 定期 | 否 |
| P 问 D 有哪些 chunk | **不存在** | — | — |
| 任何一方问 lmcache server | **不存在**：MooncakeConnector 对 LMCache 一无所知 | — | — |

## 5. D 自己的缓存怎么参与：靠隐式信号，不靠查询

MooncakeConnector 只认 vLLM 自带的前缀缓存（APC），参与方式有三处，全在 D 本地：

1. vLLM 先于连接器查 APC，命中数以 `num_computed_tokens` 传入，连接器据此少报要拉的数量（`mc:1186`）；
2. 分配后只把未被覆盖的块记为待接收（`mc:1219-1226`）；
3. P 发现自己的块比 D 给的目的块多时，**只发尾部那几块**（`mc:2109-2111`，注释 "Partial prefix cache hit: just read uncomputed blocks"）。

所以 D 的 APC 能减少传输量，但 P 只看到“D 要的块变少了”，不知道原因，也不需要知道。若 D 在 P 上没有可拉的内容（例如 APC 全命中），D 仍会发一个空块列表的拉取，目的只是通知 P 释放块（`mc:1216-1218`）。

## 6. 与我们方案的对比

| 维度 | MooncakeConnector | 原方案（mp-pd-dev） | 全量传输方案（mp-pd-pd-apc-baseline） |
| :-- | :-- | :-- | :-- |
| 传输单位 | 请求 + 块号 | 内容 chunk（哈希键） | 内容 chunk |
| 握手方向 | D → P 拉取 | P → D 分配请求 | 同原方案 |
| “你有什么”协商 | 无 | 有：D 回报接收缓冲与 L1 里的已有 chunk | 有：仅接收缓冲 |
| 谁决定传多少 | D 先决定（只给需要的块的地址） | P 全量发起，D 回报后 P 剔除 | 同原方案 |
| 数据落点 | 直写 D 的页池块 | D 的接收缓冲，再 D2D 落地到页池 | 同原方案 |
| D 侧缓存来源 | 仅 APC | APC > L1 > PD_IN 账本 | APC + PD_IN |
| 搬运在谁的线程 | P 的发送线程池，异步 | P 的 forward 线程，同步 | 同原方案 |
| 握手在 P 的关键路径上 | 否 | 是 | 是 |
| D 请求何时到达 | 与 P 并发 | P 响应之后（顺序代理） | 同原方案 |
| P 的块何时释放 | D 拉完后 | 写完即释放 | 同原方案 |
| 外部缓存后端 | 无 | 两侧各一个 lmcache server | D 侧不写入 |

## 7. 对我们的启示

1. **协商放在 D 侧，且不占 P 的 forward 线程。** Mooncake 让 D 先决定要多少，P 只是执行；我们的方案是 P 同步发起、等 D 回报再剔除。《TTFT 优化分析》的 P1（发货异步化）和 P0（两腿并发）要解决的就是这个差异，Mooncake 的“D 发起、P 执行”是现成的参考。
2. **它只认 APC。** Mooncake 没有跨请求的持久缓存：APC 被驱逐后 D 只能重新拉。我们账本多出的 L1 那条腿正是补这个缺口，也是全量传输方案要量化的东西。
3. **对比测试时的归因。** 原方案相对 Mooncake 多出的是：接收缓冲的一次中转、P 侧同步握手、D 侧准备串行；多出的是 L1 这条腿。全量传输方案把 L1 腿拿掉后仍保留前三项，因此“原方案 − 全量传输方案”只量 L1 腿，“原方案 − MultiConnector”才是整体架构差。
