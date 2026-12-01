# LMCache-Ascend mp-pd-dev 分支 · TTFT 优化分析

> **背景**：multi_round_qa 对比测试中，修复后的官方 MultiConnector（MooncakeConnector + LMCacheMPConnector）TTFT 优于本分支约 20%。本文基于源码逐段分析 TTFT 关键路径，给出优化点清单、测量方案与实施顺序。
> **代码基线**：分支 `mp-pd-dev` @ `5d0831f`；lmcache dev @ `61faa902`。文中 `文件:行号` 对应该基线，`connector.py` 指 `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py`，`pd_engine.py` 指同目录 `pd_engine.py`，`pd/` 指 `lmcache_ascend/v1/storage_backend/pd/`。
> **整理日期**：2026-12-01

## 0. 结论摘要

20% 的劣化不是单一缺陷造成，而是本分支的 TTFT 关键路径相对 MultiConnector 多出三段**纯串行**开销：

| 编号 | 串行开销 | 根因 |
| :-- | :-- | :-- |
| P0 | D 侧全部准备工作排在 P 完成之后 | `pd_proxy.py` 顺序发两腿；D 侧在没有任何到货时直接重算，不敢提前发 |
| P1 | P 的响应被同步发货拖长 | PD 发货（gather → ZMQ 握手 → 同步写）在 P 的 forward 线程上执行 |
| P2 | D 首个 decode 步被 store-through 占用 | 到货即存的 gather + D2H 搭在首步的 `wait_for_save` 上 |
| P3 | P 每轮重算上一轮 answer | decode 尾部 KV 不落任何 P 可读的缓存层 |

其中 P0 + P1 互为前提，应一并实施；P2 改动最小；P3 收益确定但需启用 P 侧接收半边。动手前先按 §5 做测量，确认各段占比。

## 1. 问题现象与测试场景

- 测试场景：multi_round_qa，`--shared-system-prompt 3000 --user-history-prompt 3000 --answer-len 128 --qps 0.3`，`temperature: 0`，每配置冷启动。
- 现象：Ours 的 TTFT 相对 MultiConnector 劣化约 20%（前一轮测量为 10%）。
- 已定位的一项：D 侧 decode 生成的 KV 不进任何可复用层，P 每轮需重算上一轮 answer（见 §4.4）。该项只解释热轮差距的一部分，无法解释整体 20%，因此对关键路径做了完整的源码分析。

## 2. TTFT 关键路径对比

### 2.1 Ours 的关键路径

```
[代理] 收到请求
  → [P] prefill 腿（max_tokens=1）
        调度侧：L1 查询 → 分配 → 调度
        工人侧：L1 RETRIEVE（命中部分 H2D）→ 计算增量
        wait_for_save：
            (a) 上游 L1 STORE：gather + D2H（同步）
            (b) PD 发货：gather（D2D）→ ZMQ 握手 → 同步写     ← 全部在 forward 线程
      P 返回响应
  → [代理] 等到 P 响应后才发 decode 腿                              ← 串行点 P0
  → [D] decode 腿此时才开始
        调度步 1：get_num_new_matched_tokens → 上游 L1 异步查询 → None
        调度步 2：查询返回 → 合并账本 → 报 external → 分配 → WAITING_FOR_REMOTE_KVS
        build_connector_meta：RETRIEVE（L1 段）+ PDLoadInstruction（PD_IN 段）+ STORE（store-through）
        工人 start_load_kv：L1 RETRIEVE（H2D）+ execute_pd_load（落地 D2D）
        get_finished → 上报 → 调度侧释放 → 下一步调度
        首个 decode 步：wait_for_save 执行 store-through 的 gather + D2H    ← 串行点 P2
      首 token
```

### 2.2 MultiConnector 的关键路径

```
[代理] prefill 腿与 decode 腿同时发出
  → [D] 请求立即到达：L1 查询、分配、L1 RETRIEVE 与 P 的计算重叠     ← 重叠
        等待 Mooncake 传输
  → [P] prefill：L1 RETRIEVE + 计算；L1 STORE（同步 D2H）
        MooncakeConnector 发货在后台线程执行，P 的 forward 结束即返回
  → 传输直接写入 D 的页池块（无中间缓冲，无落地 D2D）
  → [D] get_finished → 释放 → 首个 decode 步
        LMCacheMP 只存本实例计算的 token（decode 生成的几个 token）
      首 token
```

### 2.3 差异归纳

D 侧的准备工作（代理跳转、L1 查询往返、分配、落地、多步上报链）在 MultiConnector 中与 P 的计算重叠，在本分支中全部位于关键路径上。热轮 P 只计算约 178 token（answer 128 + question），耗时很短，D 侧这段串行开销在 TTFT 中的占比随之放大。

## 3. 优化点清单

按预计收益与改动量排序。

| 优先级 | 问题 | 代码位置 | 改法 | 预期收益 |
| :-- | :-- | :-- | :-- | :-- |
| P0 | 代理顺序发两腿，D 侧准备无法与 P 重叠 | `pd_proxy.py:222-256`；`connector.py:942` | 两腿并发；D 侧凭“预期有传输”的信号先等货 | 最大：热轮 D 侧全部准备与 P 重叠 |
| P1 | P 侧发货同步阻塞 forward 线程 | `connector.py:398-406` → `pd_engine.py:842` → `pd/sender_mixin.py:491, 535` | gather 保持同步，握手与写交给后台线程 | P 响应提前，D 腿提前 |
| P2 | store-through 占用 D 的首个 decode 步 | `connector.py:1182`；上游 `lmcache_mp_connector.py:1195` | 从第 2 个 decode 步起发 STORE，每步限量 | 首轮省整段 prompt 的 D2H |
| P3 | decode 尾部 KV 不落盘 | `connector.py:1191-1195` | 请求末步将含 answer 的尾 chunk 反向发回 P | 热轮 P 计算量 178 → 约 50 token |
| P4 | L1 oracle 查询位于 P→D 握手内 | `pd/receiver_mixin.py:192, 154` | 小批量跳过，或改为异步 | 每请求数毫秒 |
| P5 | P 侧 L1 存储与 PD 发货各 gather 一遍 | `pd_engine.py:806` 与上游 store 路径 | 一次 gather 两用 | P 侧每 chunk 省一次 D2D |
| P6 | D 侧落地为二次拷贝 | `pd_engine.py:1162` | 纯 PD 场景直写页池块 | 首轮较大，改动大，后置 |
| P7 | 调度循环每步重算全部 chunk 哈希 | `connector.py:1090-1121` | 按请求缓存 key | CPU 小优化 |

## 4. 各优化点详述

### 4.1 P0：代理顺序发两腿

**现象**。`pd_proxy.py` 的 `_handle_disagg_request`（202-259 行）先 `await` prefill 腿（222-224 行），返回后才发 decode 腿（236-259 行）。文件头说明这样设计的原因：本分支是 store-through 连接器，prefill 实例的 HTTP 响应本身就是“KV 已到达解码端”的信号（`pd_proxy.py:6-8`）。

**为什么不能直接并发**。D 侧的 `_pd_maybe_wait_for_arrival`（`connector.py:921-976`）在 `pd_tokens <= l1_tokens` 时直接返回不等待（942 行），注释写明“a transfer that never started never waits — the missing range recomputes immediately”。D 侧没有逐请求的发货单，到货按内容匹配；在没有任何到货时，D 无法区分“传输尚未开始”与“传输不会发生”，因此只能立即重算。若代理并发而连接器不变，首轮 D 会在 P 尚未发货时判定全段缺失并整段重算，P 的 prefill 全部作废。

**改法**。
1. 代理：prefill 腿与 decode 腿并发发出，prefill 腿的响应只记录日志。
2. 连接器：代理在 decode 请求的 `kv_transfer_params` 中带上预期标记（例如 `pd_expected: true`）；`_pd_maybe_wait_for_arrival` 在有标记且到货不完整时返回 `None`（vLLM 下一步重查），而不是走重算。
3. 超时预算：`pd_pending_timeout` 默认 3.0 秒（`connector.py:173-175`）。并发模式下“P 尚未算完、尚无到货”的阶段可能很长，3 秒不足会 fail-closed 整段重算。有预期标记时应使用长预算；观察到首块到货后，再切换到 3 秒的停滞预算。

**风险**。需确认上游 `LMCacheMPConnector` 对 `kv_transfer_params` 中新增的键不敏感；P 失败时 D 会等待到超时后才重算，超时值需与代理的 prefill 超时（`--prefill-timeout`，默认 300 秒）协调。

### 4.2 P1：P 侧发货同步阻塞 forward 线程

**现象**。`wait_for_save`（`connector.py:398-406`）在调用上游之后执行 `_pd_execute_send_instructions`，逐条调用 `PDEngine.execute_send`（`pd_engine.py:703-854`）。`execute_send` 在调用线程上依次完成：

1. 从页池 gather 到 sender MemObj（806 行，`batched_from_gpu`）；
2. `backend.batched_submit_put_task`（842 行）→ push 路径（`pd/sender_mixin.py:462-541`）：`_remote_allocate`（491 行，ZMQ 往返，对端处理器内含分配与 L1 oracle 查询）→ `batched_write`（535 行，同步写）。

整条链路运行在 P 的 forward 线程上，既推迟 P 的 HTTP 响应（顺序代理下 D 腿由它门控），也阻塞 P 处理下一步。

**改法**。gather 保持同步（页池块必须在步结束前取出），握手中与写入交给后台线程。gather 出的 MemObj 已是私有副本，异步发送不依赖页池块的存活。MultiConnector 中的 MooncakeConnector 即采用后台线程发货。

**风险**。异步后“响应 = 到货”的假设不再成立，必须与 P0 的 D 侧等货逻辑一并上线。后台线程需有队列上限与退出时的排空逻辑。

### 4.3 P2：store-through 占用 D 的首个 decode 步

**现象**。`_pd_inject_store_through`（`connector.py:1123-1217`）只搭“本步实际执行该请求”的步（1182 行），对 D 侧请求即首个 decode 步。STORE 进入该步元数据后，由工人侧 `wait_for_save` 执行：上游 `batched_submit_store_requests`（`lmcache_mp_connector.py:1195`）在 forward 线程上完成页池 gather 与 D2H，再交给本节点的 lmcache server。首个 token 的输出在 forward 返回之后，这段时间计入 TTFT。

**规模**。存储范围是 `num_stored_tokens` 到 PD 落地末尾（1191-1195 行）。首轮 PD_IN 覆盖整段 prompt（约 24 个 chunk）；热轮只有增量（约 1 个 chunk）。

**对照**。上游存储范围以本实例计算的 token 为界（`connector.py:1126-1128` 的说明），MultiConnector 下 D 侧只存 decode 生成的少量 token，首步开销很小。

**改法**。从请求的第 2 个 decode 步开始发 STORE，每步限制 N 个 chunk，摊到整个 decode 阶段（answer-len 128）。块在请求运行期间始终有效，延后存储是安全的。

### 4.4 P3：decode 尾部 KV 不落盘

**现象**。两处代码共同把 D 侧 decode 生成的 KV 排除在所有可复用层之外：

- `vllm_v1_adapter_hole.py:1282`：`save_kv_layer` 对 `kv_consumer` 直接返回；
- `connector.py:1191-1195`：store-through 的 `store_end` 以 `num_prompt_tokens` 为上限。

answer 的 KV 只存在于 D 的 vLLM APC 中，PD 为单向 P→D，P 的 L1 永远没有这段。第 k+1 轮 P 的 L1 只命中到第 k 轮的 question 末尾，必须重算 `a_k`，每轮增量约为 128 + question。

**对照**。MultiConnector 修复后（`2faecdc4`），D 侧 LMCacheMPConnector（`kv_both`）在请求结束时把含 decode token 的 chunk 存入 lmcache server，P 下一轮直接命中，只计算新的 question。

**改法**。D 侧在请求的最后一个 decode 步，把覆盖 decode 尾部的 chunk 反向发回 P；P 侧启用接收半边并存入 P 的 L1。`pd_engine.py:30-32` 记录了 `kv_both` 的 both 组装尚未完成，本项需要补齐该路径。

### 4.5 P4：L1 oracle 查询位于握手内

**现象**。D 侧分配处理器 `_allocate_and_put`（`pd/receiver_mixin.py:176-257`）在回复 P 之前调用 `_l1_covered_key_indexes`（192 行），后者通过 `oracle.present_server_chunks`（154 行）向 D 的 lmcache server 发起查询。该查询位于 P→D 握手的往返之内，P 的同步写必须等待它完成。

在本测试场景中，P 只发送自身 L1 未命中的增量，D 的 L1 通常也没有这部分内容，oracle 多数情况下返回空集，但每次握手都要付出一次往返。

**改法**。批量不超过 1 个 chunk 时跳过查询；或改为异步并设置短超时。可先用 `pd_alloc_check_l1=false`（`connector.py:158`）做 A/B 量化。

### 4.6 P5：P 侧重复 gather

P 的 `wait_for_save` 中，上游 L1 STORE 与 PD 发货各自从页池 gather 同一段 token（上游 store 路径与 `pd_engine.py:806`）。可一次 gather 后同时用于 D2H 存储与 PD 发送，每个 chunk 省一次 D2D。

### 4.7 P6：D 侧二次拷贝

传输先写入接收端 NPU 缓冲，再由 `execute_pd_load`（`pd_engine.py:1162`）D2D 散射到页池。MultiConnector 的 MooncakeConnector 直接写入页池块。纯 PD 场景可直写页池块地址以省去落地拷贝；改动面较大，首轮收益高于热轮，后置。

### 4.8 P7：调度循环中的重复哈希

`_pd_union_prefix`（`connector.py:1090-1121`）每次调用都对请求的全部 token 重新执行 `process_tokens` 生成 chunk key。请求等待期间每步都会调用。chunk key 不随时间变化，可按请求缓存字符串形式。

## 5. 测量方案

改动前先确认各段占比，避免盲目优化。

### 5.1 按轮拆分 TTFT

对两个配置的 `summary.csv` 按 `question_id` 分组，分别统计第 1 轮与第 2 轮及以后的平均 TTFT。

| 观测 | 判断 |
| :-- | :-- |
| 各轮次均劣化约 20% | 主因为 P0 / P1 / P2（串行开销） |
| 仅热轮明显劣化 | 主因为 P3（answer 重算） |
| 首轮劣化显著大于热轮 | 优先 P2、P6（与到货量成正比的开销） |

### 5.2 代理日志

`pd_proxy.py` 已输出两行关键耗时：

- `Request %s: prefill leg took %.4fs`（230-234 行）：P 侧总耗时，含计算、L1 存储与同步发货；
- `Request %s: decode first chunk +%.2fms after prefill leg`（243-250 行）：P 返回后到 D 首个响应块的耗时，即 D 侧全部串行开销。

两者之和近似 TTFT，可直接看出 P 段与 D 段的占比。

### 5.3 零改动的 A/B 开关

以下开关均在 `kv_connector_extra_config` 中，不改代码即可量化对应开销：

| 开关 | 量化的项 |
| :-- | :-- |
| `pd_store_through=false`（`connector.py:157`） | P2 |
| `pd_alloc_check_l1=false`（`connector.py:158`） | P4 |

### 5.4 引擎内日志

- `PD SEND req=... range=[..) chunks=N tokens=M`（`pd_engine.py:847`）：每次发货的规模。
- `PD copy-out for req %s: %d chunks in %.3fs`（`pd_engine.py:828`）：P 侧 gather 耗时。
- `MP+PD store-through: req %s landed=%d store_end=%d`（`connector.py:1204`）：store-through 的规模。

## 6. 实施顺序

1. 测量：§5.1 与 §5.2 先行，§5.3 的两组 A/B 穿插进行。
2. P0 + P1 一并实施：发货异步化后 D 侧必须具备等货能力，两者互为前提。
3. P2：改动最小，首轮收益明显。
4. P3：收益确定，需补齐 P 侧接收半边，作为独立任务。
5. P4 至 P7 视测量结果决定是否实施。

## 附录 A：关键路径代码索引

| 环节 | 位置 |
| :-- | :-- |
| 代理顺序发两腿 | `examples/disagg_prefill/pd_proxy.py:202-259` |
| P 侧 `wait_for_save` | `connector.py:398-406` |
| P 侧发货执行 | `pd_engine.py:703-854` |
| push 路径握手与写入 | `pd/sender_mixin.py:462-541` |
| D 侧分配处理与 L1 oracle | `pd/receiver_mixin.py:121-257` |
| D 侧合并查询 | `connector.py:801-862` |
| D 侧到货等待 | `connector.py:921-976` |
| D 侧装载指令 | `connector.py:1267-1315` |
| D 侧落地执行 | `connector.py:468-543`；`pd_engine.py:1162` |
| D 侧到货上报与释放 | `connector.py:545-597, 739-799` |
| store-through | `connector.py:1123-1217` |
| decode 尾部排除 | `vllm_v1_adapter_hole.py:1282`；`connector.py:1191-1195` |

## 附录 B：相关配置项

| 配置项 | 默认值 | 位置 | 说明 |
| :-- | :-- | :-- | :-- |
| `pd_save_policy` | `both` | `connector.py:145` | P 侧存储策略：`both` / `pd_only` / `l1_only` |
| `pd_store_through` | `true` | `connector.py:157` | D 侧到货即存 |
| `pd_alloc_check_l1` | `true` | `connector.py:158` | 分配时 L1 查重 |
| `pd_pending_timeout` | `3.0` | `connector.py:173-175` | D 侧到货等待上限（秒） |
| `save_unfull_chunk` | `true` | `connector.py:179-181` | 尾部不满 chunk 的处理策略 |
