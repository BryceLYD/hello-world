# LMCache-Ascend mp-pd-dev 分支 · 串讲对照手册（端到端的数据形态）

> **配套文档**：《串讲文档》§4.1 图 13（端到端时序图）。本手册逐条对应图 13 的 20 条消息，给出每一步流动的数据及其形态。
> **代码基线**：分支 `mp-pd-dev` @ `5d0831f`；lmcache dev @ `61faa902`。文中 `文件:行号` 对应该基线。
> **整理日期**：2026-12-01

## 0. 使用说明

- 讲到图 13 的第 N 条消息时，查本手册 §2 的第 N 步，即可看到该步的数据。
- 全文使用同一个贯穿示例。示例中的模型、IP、请求 ID、块号、页号均为说明性设定，非真实运行数据；数据的结构和字段来自源码。
- 示例设定：

| 项目 | 设定值 |
| :-- | :-- |
| 模型 | 36 层注意力，每层 8 个 KV 头 × 128 维，bf16，TP=1 |
| 一个 chunk 的页 | 张量 `[2, 36, 256, 1024]`，36 MB |
| PD chunk | 256 个 token |
| vLLM 块大小 | 128 个 token |
| 节点 | P：`10.0.0.44`；D：`10.0.0.45`（init 端口 7300，alloc 端口 7400） |
| 请求 | `chatcmpl-abc123`，prompt 1000 个 token |
| chunk 划分 | `K0=[0,256)`、`K1=[256,512)`、`K2=[512,768)`、`K3=[768,1000)`，最后一个 224 个 token |

## 1. 五类数据

| 数据 | 形态 | 产生方 | 消费方 |
| :-- | :-- | :-- | :-- |
| **token 列表** | `token_ids: list[int]`，示例中为 1000 个整数 | vLLM 的 `Request.all_token_ids` | 发送指令、加载指令、分配请求、存储指令均需携带 |
| **chunk key** | 5 个字段：模型名、world_size、worker_id、前缀哈希、dtype | `ChunkedTokenDatabase` 对"token 0 到本 chunk 末尾"做哈希 | 到达集合、接收缓冲字典、分配请求与应答 |
| **几何与地址** | 形状 `[2, 36, 256, 1024]`、dtype、页号、缓冲 uuid、块号列表、槽位表 | 装配时测量，分配时产生 | 后端、通道、NPU 连接器 |
| **控制记录** | 4 个 dataclass 与 2 个消息结构 | scheduler 或 worker | 另一进程或对端节点 |
| **载荷** | 一个 `MemoryObj`，一页 36 MB | NPU 连接器 gather | 通道传输至对端，对端 scatter 进分页池 |

### 1.1 chunk key 的生成

token 列表按 256 个一段做前缀哈希。第 i 个 chunk 的 key 由"第 0 个到第 256×(i+1) 个 token"决定，因此同一段内容在任何节点算出的 key 相同。

```python
CacheEngineKey(
    model_name="Qwen3-8B", world_size=1, worker_id=0,
    chunk_hash=<token[0:256] 的哈希>,        # K0；K1 为 token[0:512] 的哈希，依此类推
    dtype=torch.bfloat16,
)
```

字符串形式（跨进程、跨节点传递时使用）：`Qwen3-8B@1@0@3f9a2c7b1d4e5f60@bfloat16`。

`token_db.process_tokens(token_ids)` 返回三元组列表：`(0, 256, K0)`、`(256, 512, K1)`、`(512, 768, K2)`、`(768, 1000, K3)`。

### 1.2 控制记录一览

| 记录 | 作用 | 产生于 | 送达 |
| :-- | :-- | :-- | :-- |
| `PDTransferSpec` | 发货单：收件地址与发送进度 | P scheduler | 留在 P scheduler |
| `PDSendInstruction` | 发送指令：发送某请求的哪一段 | P scheduler | P worker |
| `AscendAllocRequest` / `AscendAllocResponse` | 分配请求与应答：为哪些 key 申请到哪几页 | P worker / D worker | 对端 |
| `PDLoadInstruction` | 加载指令：将某请求的哪一段写入哪些块 | D scheduler | D worker |
| `MPPDWorkerMetadata` | 上报：到达的 key、到货与落地长度 | D worker | D scheduler |
| `LoadStoreOp`（store-through） | 存储指令：将某段前缀写入 L1 | D scheduler | D worker |

## 2. 逐步数据（对应图 13）

### P 侧：第 1–9 步

**第 1 步　客户端 → 入口代理**

```json
{"model": "Qwen3-8B", "messages": [{"role": "user", "content": "…"}], "max_tokens": 200, "stream": true}
```

**第 2 步　代理 → P 调度器（prefill 请求）**

代理复制原请求，改写两个字段：`max_tokens=1`、`stream=false`。token 化后对应 vLLM 的 `Request`：

```python
Request(request_id="chatcmpl-abc123", num_prompt_tokens=1000,
        all_token_ids=[151644, 872, 198, …])       # 1000 个整数
```

**第 3 步　`_pd_maybe_capture_spec`：构建发货单**（`connector.py:890`）

输入：`request_id`、`num_prompt_tokens`。收件地址来自静态配置 `pd_peer_*`。输出存入 `_pd_specs[request_id]`：

```python
PDTransferSpec(
    req_id="chatcmpl-abc123",
    receiver_host="10.0.0.45",
    receiver_init_port=[7300],        # 每个 TP rank 一个
    receiver_alloc_port=[7400],
    num_prompt_tokens=1000,
    sent_end=0,                      # 水位：已发送到的位置
)
```

前提四个：本节点为 producer；PD 已配置；对端地址已配置；该请求尚未建单。

**第 4 步　`_pd_build_send_instructions`：生成发送指令**（`connector.py:985`）

输入为发货单与上游请求跟踪器：

```python
tracker.num_lmcache_hit_tokens = 0                    # L1 命中
tracker.num_scheduled_tokens   = 600                  # 已计算
tracker.allocated_block_ids    = {0: [17, 42, 3, 88, 5, 9, 12, 40]}   # 按 token 顺序的块号
tracker.get_token_ids()        = [151644, 872, …]      # 1000 个
```

计算：`handled = 0 + 600`；不足整 chunk 的部分暂不发送，`end = 600 // 256 × 256 = 512`；`start = 上次水位 0`。输出：

```python
PDSendInstruction(
    req_id="chatcmpl-abc123",
    receiver_host="10.0.0.45", receiver_init_port=[7300], receiver_alloc_port=[7400],
    token_ids=[151644, 872, …],               # 完整 1000 个，非仅本段
    block_ids=[17, 42, 3, 88, 5, 9, 12, 40],  # 前 4 块覆盖 0..511
    block_size=128,
    start=0, end=512,                          # 本次发送 K0、K1
    is_last_prefill=False,
    group_block_ids={0: [17, 42, 3, 88, 5, 9, 12, 40]},
)
```

随后 `spec.sent_end` 推进到 512。剩余 400 个 token 计算完成后生成第二条指令：`start=512, end=1000, is_last_prefill=True`。以下各步以第二条指令为例。

指令携带完整 token 列表的原因：key 是从 token 0 起算的前缀哈希，发送后半个 chunk 也需要此前的全部 token。

**第 5 步　P 调度器 → P worker**

指令列表挂在 vLLM 的 connector metadata 上：`metadata.pd_send_instructions = [PDSendInstruction(start=512, end=1000), …]`，每个有进展的请求一条。

**第 6 步　`execute_send` → 远端分配**（`pd_engine.py:703`、`sender_mixin.py:462`）

`execute_send` 内部的中间数据：

| 数据 | 值 |
| :-- | :-- |
| 落在 `[512, 1000)` 的 chunk | `K2`、`K3` |
| 申请的页（P 侧缓冲） | 页 `5`：张量 `[2, 36, 256, 1024]`；页 `9`：张量 `[2, 36, 224, 1024]` |
| 槽位表 | 长度 1000 的整数张量，第 pos 项 = `块号[pos//128] × 128 + pos % 128`，如位置 600 → `5 × 128 + 88 = 728` |

`batched_from_gpu(两页, [512, 768], [768, 1000], 36 层张量, 槽位表)` 将 KV 行从分页池拷入两页。随后 `batched_submit_put_task(keys=[K2, K3], objs=[页5, 页9], transfer_spec=指令)`。

经 ZMQ 发往 D 的分配请求（msgpack 编码）：

```python
AscendAllocRequest(
    keys=["Qwen3-8B@1@0@…", "Qwen3-8B@1@0@…"],        # K2、K3 的字符串形式
    fmt=1, shape=[2, 36, 256, 1024], dtype="bfloat16",
    last_chunk_toks=224,                          # 末尾 chunk 的实际长度
    token_ids=[151644, 872, …], token_start=512,   # 供 D 侧查询 L1
    shapes=[[2, 36, 256, 1024]], dtypes=["bfloat16"],
)
```

**第 7 步　D worker → P worker：分配应答**

```python
AscendAllocResponse(
    already_sent_indexes=[],                      # D 已持有的 chunk 下标
    remote_buffer_uuids=["a1b2c3d4-…", "a1b2c3d4-…"],   # D 的哪一块注册缓冲
    remote_indexes=[12, 13],                     # 该缓冲内的页号
    alloc_failed=False,
)
```

**第 8 步　`channel.batched_write`：页面直传**

P 侧给通道的传输参数为普通字典：

```python
{"receiver_id": "10.0.0.457300",
 "remote_buffer_uuids": ["a1b2c3d4-…", "a1b2c3d4-…"],
 "remote_mem_indexes": [12, 13]}
```

通道换算为地址后调用 Mooncake。过线的只有载荷，即两张 36 MB 的页；key 与 token 列表走第 6 步的 ZMQ 请求，不走此路径。

```python
engine.batch_transfer_sync(
    "10.0.0.45:23456",                            # D 的引擎名，握手时获得
    local=[P缓冲基址 + 5×36MB, P缓冲基址 + 9×36MB],
    remote=[D缓冲基址 + 12×36MB, D缓冲基址 + 13×36MB],
    lengths=[36MB, 36MB], WRITE)
```

**第 9 步　P 调度器 → 代理：prefill 返回**

HTTP 响应，含 1 个生成 token（代理丢弃）。该响应返回即表示第 8 步已完成。

### D 侧：第 10–20 步

**第 10 步　代理 → D 调度器（decode 请求）**

原始请求原样转发（`max_tokens=200`，`stream=true`）。D 侧 vLLM 生成自己的 `Request`，`all_token_ids` 与 P 侧相同。

**第 11 步　`_pd_union_prefix`：遍历到达集合**（`connector.py:1090`）

输入：请求的 1000 个 token，L1 命中数 0。用与 P 相同的方式重算 key，得到 `K0..K3`，在到达集合中顺序查找：

```python
self._pd_arrived = {"Qwen3-8B@1@0@…K0", "…K1", "…K2", "…K3"}   # D worker 上报的 key 字符串
```

四个均存在，返回 `1000`（`pd_tokens`）。

**第 12 步　`ledger.update_coverage(0, 0, 1000)`**

```python
RequestLedger(apc_tokens=0, l1_tokens=0, pd_tokens=1000,
              segments=[Segment(0, 1000, PD_IN)], external_tokens=1000)
```

整个 prompt 命中，减 1 后向 vLLM 返回 `(999, True)`：跳过 999 个 token，最后一个重算。

**第 13 步　`_pd_build_load_instructions` → D worker**（`connector.py:1267`）

加载指令与发送指令对称，块号为 D 侧自行分配：

```python
PDLoadInstruction(
    request_id="chatcmpl-abc123",
    token_ids=[151644, 872, …],
    block_ids=[61, 7, 22, 90, 3, 44, 18, 77],     # D 侧块号
    block_size=128, start=0, end=1000,
    null_block_id=None,
)
```

挂在 `metadata.pd_load_instructions`。

**第 14 步　`execute_pd_load`：D2D 加载**（`pd_engine.py:1162`）

再次计算 key，逐个从接收缓冲字典取出：`{"…K0": 页, "…K1": 页, "…K2": 页12, "…K3": 页13}`。按 D 侧块号计算槽位表，`batched_to_gpu(4 页, …, D 的 36 层张量, 槽位表)` 将 KV 写入 D 的分页池。随后 4 页从字典删除并归还缓冲。返回 `([], 1000)`：无失败块，落地到 1000。

**第 15 步　D worker → D 调度器：上报**

```python
MPPDWorkerMetadata(
    pd_received={"chatcmpl-abc123": 1000},          # 到货前缀长度
    pd_arrived_keys=["…K0", "…K1", "…K2", "…K3"],   # 新到达的 key
    pd_loaded={"chatcmpl-abc123": 1000},            # 连续落地长度
    pd_removed_keys=["…K0", "…K1", "…K2", "…K3"],   # 已归还缓冲的 key
)
```

scheduler 处理：到达集合加入这 4 个 key，随后因已归还而减去；`_pd_landed["chatcmpl-abc123"] = 1000`。

**第 16 步　`get_finished`：上报 recving**

`(sending, recving= {"chatcmpl-abc123"})`，vLLM 据此将该请求从等待状态释放。

**第 17 步　store-through：注入存储指令**（`connector.py:1123`）

```python
LMCacheMPRequestMetadata(
    request_id="chatcmpl-abc123", direction="STORE",
    op=LoadStoreOp(token_bytes=<1000 个 token 的打包字节>,
                   block_ids=[[61, 7, 22, 90, 3, 44]],   # 覆盖 0..767 的 6 块
                   start=0, end=768),                 # 1000 向下取整到 256 的整数倍
    cache_salt="", request_configs=None,
)
```

追加到 `metadata.requests`，与普通 L1 存储指令格式相同；同时 `tracker.num_stored_tokens` 推进到 768。

**第 18 步　`wait_for_save`：写入 L1**

worker 按普通存储流程处理该指令：按块号从分页池取出 `[0, 768)` 的 KV，写入本节点 lmcache server。

**第 19–20 步　流式 decode**

D 侧从第 999 个 token 开始生成，逐 token 流式返回代理与客户端。此后每一步的 KV 由 D 侧自行处理。

## 3. 一页总览

```text
token_ids（1000 个整数）
   │ 按 256 一段做前缀哈希
   ▼
K0 K1 K2 K3（chunk key）
   │ 作为把手
   ├─ P 侧：按 key 申请页，gather 36 MB 载荷，发送分配请求（携带 key）
   ├─ D 侧：按 key 分配页、登记接收缓冲；接收载荷
   ├─ D worker：将出现的 key 上报 scheduler
   └─ D scheduler：以相同 token 重算 key，在到达集合中查找，决定跳过的 token 数
```

| 步 | 函数 | 输入数据 | 输出数据 |
| :-: | :-- | :-- | :-- |
| 3 | `_pd_maybe_capture_spec` | `Request`（id、prompt 长度）、静态对端配置 | `PDTransferSpec` |
| 4 | `_pd_build_send_instructions` | `PDTransferSpec`、跟踪器（token、块号、已计算数） | `PDSendInstruction` |
| 6 | `execute_send` / 发送端 mixin | `PDSendInstruction`、36 层张量 | 页（载荷）、`AscendAllocRequest` |
| 7 | 接收端 `_allocate_and_put` | `AscendAllocRequest` | `AscendAllocResponse`、接收缓冲字典新增条目 |
| 8 | `channel.batched_write` | 传输参数字典、页 | 对端缓冲页被写入 |
| 11 | `_pd_union_prefix` | token、到达集合 | `pd_tokens` |
| 12 | `ledger.update_coverage` | 三个覆盖长度 | 分段与 `external_tokens` |
| 13 | `_pd_build_load_instructions` | 账本分段、跟踪器块号 | `PDLoadInstruction` |
| 14 | `execute_pd_load` | `PDLoadInstruction`、接收缓冲字典、36 层张量 | D 分页池被写入；`([], 1000)` |
| 15 | `build_connector_worker_meta` | 到达、移除、落地记录 | `MPPDWorkerMetadata` |
| 17 | `_pd_inject_store_through` | `_pd_landed`、跟踪器 | `LoadStoreOp`（STORE） |

## 附录 A　数据结构定义

| 结构 | 字段 | 定义位置 |
| :-- | :-- | :-- |
| `PDTransferSpec` | `req_id: str`、`receiver_host: str`、`receiver_init_port: list`、`receiver_alloc_port: list`、`num_prompt_tokens: int`、`sent_end: int` | `pd_engine.py:77` |
| `PDSendInstruction` | `req_id`、`receiver_host`、`receiver_init_port`、`receiver_alloc_port`、`token_ids: list`、`block_ids: list`、`block_size: int`、`start: int`、`end: int`、`is_last_prefill: bool`、`group_block_ids: Optional[dict]` | `pd_engine.py:96` |
| `PDLoadInstruction` | `request_id`、`token_ids: list`、`block_ids: list`、`block_size: int`、`start: int`、`end: int`、`group_block_ids: Optional[dict]`、`null_block_id: Optional[int]` | `pd_engine.py:176` |
| `MPPDWorkerMetadata` | `pd_received: dict[str, int]`、`pd_arrived_keys: list`、`pd_loaded: dict[str, int]`、`pd_removed_keys: list`（另继承上游的 `completed_store_requests`、`failed_store_requests`） | `pd_engine.py:122` |
| `AscendAllocRequest` | `keys: list[str]`、`fmt: int`、`shape: list[int]`、`dtype: str`、`last_chunk_toks: int`、`token_ids: list[int]`、`token_start: int`、`shapes: list[list[int]]`、`dtypes: list[str]` | `storage_backend/pd/messages.py:19` |
| `AscendAllocResponse` | `already_sent_indexes: list[int]`、`remote_indexes: list[int]`、`remote_buffer_uuids: list[str]`、`alloc_failed: bool` | `messages.py:48` |
| `CacheEngineKey` | `model_name: str`、`world_size: int`、`worker_id: int`、`chunk_hash: int`、`dtype` | `lmcache_v056/cache_key.py:18` |
| `LoadStoreOp` | `token_bytes: bytes`、`block_ids: list[list[int]]`、`start: int`、`end: int` | dev `vllm_multi_process_adapter.py:483` |
| 通道传输参数（字典） | `receiver_id`、`remote_buffer_uuids`、`remote_mem_indexes` | `storage_backend/utils.py:33` |
| `MemoryObj`（载荷） | `tensor`（如 `[2, 36, 256, 1024]`）、`meta.address`（缓冲内页号）、`data_ptr` | dev `memory_management.py` |

上游请求跟踪器 `LMCacheMPRequestTracker`（dev `lmcache_mp_metadata.py:53`）中本分支读取的字段：`all_token_ids`、`num_prompt_tokens`、`allocated_block_ids: dict[int, list[int]]`、`num_scheduled_tokens`、`num_stored_tokens`、`num_lmcache_hit_tokens`、`cache_salt`、`request_configs`。

## 附录 B　数据保存在哪个进程

| 进程 | 持有的数据 |
| :-- | :-- |
| P 调度器 | `_pd_specs`（请求 → 发货单）；上游跟踪器（token、块号、水位） |
| P worker | `_pd_kv_caches`（36 层张量）；`PDEngine` 及其发送缓冲 |
| D 调度器 | `_pd_arrived`（key 集合）、`_pd_landed`（请求 → 落地长度）、`_ledgers`（请求 → 账本）、`_pd_scheduled_reqs`、`_pd_load_issued` |
| D worker | `_pd_received`、`_pd_arrived_pending`、`_pd_removed_pending`、`pd_loaded_pending`、`_pd_failed_blocks`、`_pd_load_done`；后端的 `data` 字典（key 字符串 → 页） |

调度器与 worker 之间不共享内存：下行依靠 vLLM 的 connector metadata（发送指令、加载指令、存储指令），上行依靠 `MPPDWorkerMetadata`。
