# LMCache-Ascend mp-pd-dev 分支 · PD+APC 消融基线方案串讲

> **配套文档**：《串讲文档》（原方案全貌）、《TTFT 优化分析》（关键路径）。本文只讲一件事：基线分支相对原方案改了什么、没改什么、为什么这样改是完整的。
> **代码基线**：分支 `mp-pd-pd-apc-baseline` @ `171d6ed`，基于 `mp-pd-dev` @ `5d0831f`。文中 `文件:行号` 对应该基线；`connector.py` 指 `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py`，`pd/` 指 `lmcache_ascend/v1/storage_backend/pd/`，上游行号对应 lmcache dev @ `61faa902`。
> **整理日期**：2026-12-02

## 0. 文档定位

基线是一个**消融实验（ablation）**用的分支：把原方案里 D 侧的 L1 闭环整体拿掉，让 D 只靠 APC 和 PD 到货。它和原方案跑同一份配置、同一个负载，两者的差值就是“D 侧 L1 闭环值多少”。

一句话定义：**D 不往自己的 L1 池存任何东西，也不告诉 P“我这里已经有哪些”；P 每个请求都把整段 prompt 发过来，D 只用引擎自带的 APC 和到货的 KV。**

## 1. 方案定义与边界

### 1.1 三条约束

| 约束 | 落点 |
| :-- | :-- |
| 不存 | store-through 关闭；上游存储路径对 kv_consumer 本就不生效 |
| 不查重 | 分配时不装配 L1 oracle，接收端不回报 L1 已覆盖的 chunk |
| 只认 APC + PD 到货 | 账本实现不变，L1 腿恒为 0，分段只剩 APC 与 PD_IN |

### 1.2 保留项（刻意不动）

| 保留 | 原因 |
| :-- | :-- |
| D 侧的 L1 查询 | 它是“异步等待泵”：首次返回 None 让 vLLM 下一步重查，直到 PD 到货被观测到。拆掉它，请求会在到货前被判定为全段缺失并立即重算 |
| 传输层在途去重（`_partition_keys`） | 属于 PD 腿，与 L1 无关 |
| P 侧全部行为 | 照常存取 P 自己的 L1、按 chunk 对齐发货 |
| 账本、到货等待、装载单 | 这些是 PD 腿与调度，不是 L1 闭环 |

## 2. 类图

```mermaid
classDiagram
    direction TB

    class KVConnectorBase_V1 {
        <<vLLM 上游>>
    }
    class LMCacheMPConnector {
        <<lmcache 上游 61faa902>>
        _can_store = is_kv_producer
        L1 腿：ZMQ 查询 / RETRIEVE / STORE
    }
    class LMCacheAscendMPPDConnectorV1Dynamic {
        <<171d6ed · PD_DECODER_L1_BASELINE = True>>
        +_pd_store_through = False
        +_pd_alloc_check_l1 = False
        +get_num_new_matched_tokens()
        +build_connector_meta()
        +_pd_build_send_instructions() P 侧不变
        +_pd_union_prefix()
        +_pd_maybe_wait_for_arrival()
        +_pd_build_load_instructions()
        -_pd_inject_store_through() 基线恒返回
        -_pd_maybe_attach_l1_oracle() 基线恒返回
    }
    class RequestLedger {
        +apc_tokens
        +l1_tokens 基线恒 0
        +pd_tokens
        +segments
        +update_coverage()
        +external_tokens
        +pd_receive_segments()
    }
    class Segment {
        +start
        +end
        +source
    }
    class KVSource {
        <<enumeration>>
        APC
        L1
        PD_IN
    }
    class MPPDWorkerMetadata {
        +pd_arrived_keys
        +pd_loaded
        +pd_removed_keys
    }
    class PDEngine {
        +execute_send()
        +execute_pd_load()
        +received_prefix_tokens()
        +drain_arrived_keys()
        +attach_l1_oracle() 基线不调用
    }
    class AscendPDBackend {
        <<底盘>>
        +allocate() 满时驱逐最老未消费 chunk
        +_partition_keys() 在途去重
        +l1_oracle = None
    }
    class AscendPDSenderMixin {
        <<发货技能包>>
        +batched_submit_put_task()
        _remote_allocate()
        batched_write()
    }
    class AscendPDReceiverMixin {
        <<收货技能包>>
        +_allocate_and_put()
        -_l1_covered_key_indexes() 基线恒返回空集
    }
    class PDBackend {
        <<lmcache_v056 冻结快照>>
    }
    class L1QueryOracle {
        +present_server_chunks()
        基线：不装配
    }
    class BaseMultiBufferChannel {
        +batched_write()
        +batched_read()
    }
    class HcclChannel
    class HixlChannel
    class MooncakeChannel

    KVConnectorBase_V1 <|-- LMCacheMPConnector
    LMCacheMPConnector <|-- LMCacheAscendMPPDConnectorV1Dynamic
    LMCacheAscendMPPDConnectorV1Dynamic *-- RequestLedger : 每请求一本
    RequestLedger *-- Segment
    Segment --> KVSource
    LMCacheAscendMPPDConnectorV1Dynamic *-- PDEngine : 工人半边
    LMCacheAscendMPPDConnectorV1Dynamic ..> MPPDWorkerMetadata : 工人上报
    PDEngine *-- AscendPDBackend : 直接组装
    PDEngine ..> L1QueryOracle : 基线不调用 attach
    AscendPDBackend --|> AscendPDSenderMixin
    AscendPDBackend --|> AscendPDReceiverMixin
    AscendPDBackend --|> PDBackend
    AscendPDReceiverMixin o-- L1QueryOracle : 基线为 None
    AscendPDBackend o-- BaseMultiBufferChannel : 三选一
    BaseMultiBufferChannel <|-- HcclChannel
    BaseMultiBufferChannel <|-- HixlChannel
    BaseMultiBufferChannel <|-- MooncakeChannel

    note for LMCacheAscendMPPDConnectorV1Dynamic "基线只改这一个类：\n两个开关硬编码关闭\n其余方法原样复用"
    note for AscendPDBackend "原方案的 L1 闭环在这条链上：\n落地后 store-through 写 L1\n分配时 oracle 查 L1\n基线把这两处都断开"
```

读图要点：整个基线只动了左上角那一个连接器类里的两个开关；右半边的传输链（PDEngine → AscendPDBackend → 通道）一行没改。原方案的 L1 闭环是“落地后写 L1、分配时查 L1”两根线，基线把这两根都断开，其余全部复用。

## 3. 与原方案的详细对比

### 3.1 总表

| 维度 | 原方案（mp-pd-dev） | 基线（mp-pd-pd-apc-baseline） | 影响 |
| :-- | :-- | :-- | :-- |
| D 侧写入 L1 | store-through：PD 落地段即时 D2H 存入 D 的 lmcache server | 关闭 | D 没有跨轮、跨请求的持久缓存 |
| D 侧读取 L1 | 账本 L1 腿可命中 | 查询照发，恒 miss，`l1_tokens = 0` | 账本退化为 APC + PD_IN |
| 账本优先级 | APC > L1 > PD_IN | 同一实现，L1 腿恒 0 | 代码不变，行为退化 |
| P 发货范围 | 全覆盖（L1 命中部分 + 新算部分） | 相同 | 无变化 |
| 握手期 L1 查重 | 装配 oracle，D 已有的 chunk 回报 already_sent，P 跳发 | 不装配 | 热轮从发 1 chunk 变为发整段 |
| 接收缓冲占用 | 每请求驻留增量，落地即释放 | 每请求驻留整段；APC 覆盖的不落地，靠分配时驱逐 | 容量需求按“整段 / 增量”倍增 |
| APC 驱逐后 | L1 命中，本地 H2D 拉取 | 无兜底：等 P 重传后 D2D 落地，或重算 | 多用户、长上下文下差距放大 |
| 配置项 `pd_store_through` / `pd_alloc_check_l1` | 默认 true，可配 | 硬编码 false，传 true 打 warning | 同一份配置两个分支都能跑 |
| 分支标记 | 无 | `PD_DECODER_L1_BASELINE = True`（`connector.py:100`） | 节点 pre-flight |
| 代码量 | — | 单文件 +34 / −7 | 其余全部复用 |

### 3.2 数值推演

设定：热轮，prompt 24 个 chunk 共 6144 token，上一轮 prompt 6000 token，L1 只存整 chunk（命中到 5888）。

**场景 A：D 的 APC 未被驱逐（覆盖前 6000 token）**

| 步骤 | 原方案 | 基线 |
| :-- | :-- | :-- |
| P：L1 命中 / 新算 | 5888 / 256 | 相同 |
| P：发货 | 1 chunk（oracle 让 P 跳过 23 个） | 24 chunk |
| D：接收缓冲分配 | 1 页 | 24 页，可能触发驱逐 |
| D：账本 | apc=6000, l1=5888, pd=6144 | apc=6000, l1=0, pd=6144 |
| D：分段 | [0,6000) APC，[6000,6144) PD_IN | 相同 |
| D：落地 / store-through | 1 chunk D2D / 1 chunk D2H | 1 chunk D2D / 无 |
| 缓冲驻留 | 0 | 23 页未消费，待驱逐 |

场景 A 里两边的落地量相同，差距全在 **P 侧多发 23 个 chunk**（gather、握手、跨节点写都在 P 的 forward 线程上，见《TTFT 优化分析》P1）。

**场景 B：D 的 APC 已被驱逐（apc = 0）**

| 步骤 | 原方案 | 基线 |
| :-- | :-- | :-- |
| D：账本 | apc=0, l1=5888, pd=6144 | apc=0, l1=0, pd=6144 |
| D：分段 | [0,5888) L1，[5888,6144) PD_IN | [0,6144) 全部 PD_IN |
| P：发货 | 1 chunk | 24 chunk |
| D：取数 | 5888 token 本地 H2D + 1 chunk D2D | 6144 token 全部 D2D 落地 |

场景 B 才体现“从 L1 更快地拉取”：原方案用本地 H2D 拿到大头，基线要靠跨节点重传。

### 3.3 逐钩子对比

| 钩子 | 位置 | 原方案 | 基线 |
| :-- | :-- | :-- | :-- |
| `get_num_new_matched_tokens` | `connector.py:828` | 上游 L1 查询 → 合并账本 | 相同，l1 恒 0 |
| `_pd_maybe_wait_for_arrival` | `connector.py:948` | 到货不完整时有界等待 | 相同 |
| `build_connector_meta` | `connector.py:741` | 装载单 + store-through 注入 | 仅装载单 |
| `_pd_inject_store_through` | `connector.py:1150` | 注入 STORE 元数据 | `:1174` 恒返回 |
| `_pd_maybe_attach_l1_oracle` | `connector.py:345` | 装配 oracle | `:359` 恒返回 |
| `_pd_build_load_instructions` | `connector.py:1294` | PD_IN 段装载单 | 相同 |
| `start_load_kv` | `connector.py:495` | L1 RETRIEVE + PD 落地 | 仅 PD 落地 |
| `_allocate_and_put` | `pd/receiver_mixin.py:176` | 在途去重 + L1 查重 | 仅在途去重 |
| `_l1_covered_key_indexes` | `pd/receiver_mixin.py:121` | 问 oracle | `:140` oracle 为 None，返回空集 |
| `wait_for_save` | `connector.py:425` | P：L1 STORE + PD 发货；D：store-through | P 相同；D 无额外存储 |

### 3.4 代码差异

| 位置 | 改动 |
| :-- | :-- |
| 模块 docstring（`:45-53`） | 增加 BASELINE BRANCH 说明 |
| 模块常量（`:100`） | `PD_DECODER_L1_BASELINE = True` |
| `__init__`（`:166-185`） | 两个开关硬编码 False；配置传入 true 时打 warning |

两个开关正好是 L1 闭环的完整闸门：`_pd_store_through` 只在 `_pd_inject_store_through` 入口被读，`_pd_alloc_check_l1` 只在 `_pd_maybe_attach_l1_oracle` 入口被读。关闭它们等价于关闭整条闭环，不需要删代码。

## 4. 重新检查的结论

| 检查项 | 结论 | 证据 |
| :-- | :-- | :-- |
| D 的 L1 是否真的无人写 | 是 | 上游 `lmcache_mp_connector.py:678` `_can_store = is_kv_producer`；store-through 是唯一写入方 |
| 未落地的 chunk 是否泄漏 | 否 | 已落地的在 `pd_engine.py:1354` 即时释放；未消费的在接收缓冲满时由 `pd/backend.py:321-334` 驱逐最老的一条 |
| 无 store 时收尾逻辑是否干净 | 是 | `_pd_drain_consumer_store_tracking`（`connector.py:626`）只丢弃存储 id，集合为空时为空操作 |

由此得到两条**实验设计上的注意事项**：

1. **接收缓冲容量**。基线每个在途请求占用整段 prompt 的页，原方案只占增量。若 `pd_buffer_size` 是按原方案调的，基线可能在请求到货途中驱逐自己需要的 chunk，表现为部分到货、等满 3 秒后重算。跑基线时盯 `PD arrival partial` 与 `failing closed to recompute` 日志，出现则调大 `pd_buffer_size`，否则差距里会混入与 L1 无关的成分。
2. **消融效应量取决于 APC 压力**。APC 不驱逐时两边落地量相同（场景 A），差值主要来自 oracle 的跳发；只有 APC 被驱逐时（场景 B）才测到“L1 拉取更快”。若要体现后者，需要多用户、长上下文等让 APC 承压的场景。

另有一点机制上的差异：基线里共享系统提示词的去重只剩传输层在途去重，而落地即释放使它只在并发窗口内有效；原方案由 oracle 基于 L1 判断，不受释放影响。

## 5. 部署与验证

```bash
# 节点 pre-flight
python3 -c "from lmcache_ascend.integration.vllm.lmcache_ascend_mp_pd_connector import PD_DECODER_L1_BASELINE as m; assert m"
```

- 配置与原方案完全相同，不需要改任何 `kv_connector_extra_config`。
- P、D 两节点都检出该分支。功能上只有 D 侧生效，保持树一致避免混淆。
- 生效证据：D 侧 `MP+PD store-through:` 日志消失；P 侧 `PD SEND req=... tokens=` 在热轮回到整段 prompt。
- 异常信号：`PD arrival partial`、`failing closed to recompute`，见 §4 第 1 条。

## 6. 三方对比的读法

| 对比 | 差值回答的问题 |
| :-- | :-- |
| 原方案 − 基线 | D 侧 L1 闭环值多少（本文的分支） |
| 原方案 − MultiConnector | 架构对比：区间级账本合并 vs 请求级二选一 |

按轮拆分时，round 1 两个分支应基本持平（冷轮 D 的 L1 本来就是空的），差距应出现在 round 2 及以后。若 round 1 就拉开，先排查 §4 第 1 条的缓冲容量问题。
