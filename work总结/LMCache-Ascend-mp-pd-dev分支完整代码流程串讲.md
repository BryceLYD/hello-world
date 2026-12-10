# LMCache-Ascend mp-pd-dev 分支 · 一次请求的完整代码流程

> **代码基线**：分支 `mp-pd-dev` @ `c735e99`。文中的行号都对应这个版本，后续提交可能使行号偏移，以函数名为准。
> **上游依赖**：LMCache dev @ `61faa902`。vLLM 的行号来自我本地的 vLLM 检出，比节点上的版本新，仅作参考，请以函数名为准。
> **范围**：默认的顺序代理流程。并发代理分支 `mp-pd-dev-concurrent` 的改动不在本文范围内。
> **读法**：建议先读 0.5 节，了解 vLLM 每一步如何调用连接器，再打开下面四个文件，按阶段顺序对照阅读。标注“打点”的行与主流程无关，第一遍可以跳过。

## 0. 阅读前的准备

### 0.1 涉及的文件

| 简称 | 路径 | 作用 |
|---|---|---|
| 连接器 | `lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py` | 我们的主连接器，P 和 D 两侧共用一个类 |
| 引擎 | `lmcache_ascend/integration/vllm/pd_engine.py` | 工人侧的 PD 引擎，负责发送、落地和到货统计 |
| 发送端 | `lmcache_ascend/v1/storage_backend/pd/sender_mixin.py` | P 侧的发送技能包 |
| 接收端 | `lmcache_ascend/v1/storage_backend/pd/receiver_mixin.py` | D 侧的接收技能包 |
| 后端 | `lmcache_ascend/v1/storage_backend/pd/backend.py` | 发送端和接收端的公共底座 |
| 通道 | `lmcache_ascend/v1/transfer_channel/mooncake_channel.py` | Mooncake 传输通道 |
| 账本 | `lmcache_ascend/v1/mp_pd/ledger.py` | 每个请求一本的 KV 来源账本 |
| 代理 | `examples/disagg_prefill/pd_proxy.py` | 代理，决定两条腿的先后顺序 |
| 上游连接器 | `lmcache/integration/vllm/lmcache_mp_connector.py` | 上游 LMCache 的 MP 连接器，我们继承它 |
| 上游适配器 | `lmcache/integration/vllm/vllm_multi_process_adapter.py` | 上游工人侧，负责与 lmcache server 通信 |
| 调度器 | `vllm/v1/core/sched/scheduler.py` | vLLM 的调度器，决定每一步调度哪些请求，并在固定的位置调用连接器 |
| 工人混入类 | `vllm/v1/worker/kv_connector_model_runner_mixin.py` | vLLM 工人侧，在 forward 前后调用连接器 |

### 0.2 进程：每段代码运行在哪里

一个引擎由多个进程组成。连接器在调度进程和工人进程中各有一个实例，它们是不同的对象，不共享内存，只能通过每一步的元数据和输出传递信息。

| 进程 | 数量 | 运行的代码 |
|---|---|---|
| 代理 | 1 | 代理文件的全部 |
| 调度进程 | P、D 各 1 | 连接器中由 vLLM 调度器调用的方法：查找、分配后的处理、构造每步元数据、处理每步输出、请求结束 |
| 工人进程 | P、D 各 4 个，每个 TP rank 一个 | 连接器中由 vLLM 工人调用的方法：开始加载、等待保存、查询完成、构造工人元数据；引擎、发送端、接收端、后端、通道的全部代码 |
| lmcache server | 每个节点 1 个 | 上游代码，负责 L1 的存储和取回。本文不展开 |

### 0.3 名词

| 名词 | 含义 |
|---|---|
| APC | vLLM 自带的前缀缓存，KV 直接留在引擎的 KV 块池里 |
| L1 | lmcache server 管理的缓存池，位于主机内存 |
| PD_IN | 通过 PD 直传到达 D 的 KV，先落在 D 的接收缓冲区 |
| 账本 | 连接器为每个请求维护的记录，记载 prompt 每一段的 KV 从哪里来 |
| 发货单 | P 侧为一个请求建立的发货记录，包含接收方地址和已发送进度 |
| chunk | PD 传输的基本单位，默认 256 个 token |
| 接收缓冲区 | D 侧工人进程在 NPU 显存中申请的一块内存，PD 数据先写到这里 |
| 落地 | 把 KV 从接收缓冲区拷贝到 vLLM 的 KV 块池 |

### 0.4 总览

```mermaid
sequenceDiagram
    participant C as 客户端
    participant R as 代理
    participant PS as P 调度进程
    participant PW as P 工人进程
    participant DR as D 接收线程
    participant DS as D 调度进程
    participant DW as D 工人进程

    C->>R: 请求
    R->>PS: 第一条腿：prefill 请求
    PS->>PS: 查 L1，分配块，构造每步指令
    PS->>PW: 每步的元数据
    PW->>PW: 取回 L1
    PW-->>PS: 报告取回完成
    PS->>PS: 把请求放回等待队列
    PS->>PW: 每步的元数据
    PW->>PW: 计算 prompt
    PW->>DR: 分配握手
    DR->>DR: 分配接收缓冲
    DR-->>PW: 回复可写入的位置
    PW->>DR: 写入 KV
    PS-->>R: prefill 响应
    R->>DS: 第二条腿：decode 请求
    DS->>DS: 查 L1，合并账本，下发装载指令
    DS->>DW: 每步的元数据
    DW->>DW: 取回 L1，落地 PD 数据
    DW-->>DS: 报告完成
    DS->>DW: 调度第一个 decode 步
    DW-->>C: 第一个 token
```

### 0.5 vLLM 调度循环：连接器的方法在什么时候被调用

连接器自己不决定执行顺序。它的每个方法都由 vLLM 在固定的位置调用，所以要理清一个请求的流程，需要先知道 vLLM 每一步做了什么。

vLLM 的引擎不停重复同一个循环，每重复一次叫一步。一步分为三个阶段：调度、forward、处理输出。调度进程和工人进程里各有一个连接器实例，下文中“连接器（调度）”和“连接器（工人）”指的就是这两个实例。

```mermaid
sequenceDiagram
    participant Sch as 调度进程
    participant Con as 连接器（调度）
    participant W as 工人进程
    participant WCon as 连接器（工人）

    loop 每一步
        Sch->>Con: get_num_new_matched_tokens
        Sch->>Sch: 分配 KV 块
        Sch->>Con: update_state_after_alloc
        Sch->>Con: build_connector_meta
        Sch->>W: 调度结果和元数据
        W->>WCon: start_load_kv
        W->>W: forward
        W->>WCon: wait_for_save
        W->>WCon: get_transfer_results
        W->>Sch: 输出
        Sch->>Con: update_connector_output
    end
```

本节的行号来自本地的 vLLM 检出，比节点上的版本新，请以函数名为准。“连接器第 N 行”指本分支连接器文件里的行号。

#### 阶段一：调度（调度进程的 `schedule()`，第 698 行）

vLLM 的调度器不区分“prefill 阶段”和“decode 阶段”。每个请求只记录一个数：已经有多少个 token 的 KV 被算了出来。每一步，调度器都设法让等待中的每个请求的这个数继续增长。

| 行号 | vLLM 做了什么 | 调用连接器的方法 |
|---|---|---|
| 717-718 | 新建本步的调度记录 `num_scheduled_tokens`（一个空字典），并设置本步可用的 token 预算 | 无 |
| 1109 | 逐个检查等待队列里的请求。只对还没有任何已计算 token 的请求查询缓存 | 无 |
| 1121-1126 | 先查 vLLM 自己的前缀缓存命中了多少 token | 无 |
| 1137-1141 | 再问连接器：外部还能提供多少个 token | `get_num_new_matched_tokens`（连接器第 932 行） |
| 1145-1150 | 连接器返回“暂时不知道”（None）时，跳过这个请求，下一步再问 | 无 |
| 1216-1218 | 把前缀缓存命中数与外部提供的数量相加，记为该请求已有的 token 数 | 无 |
| 1434-1451 | 为这个请求分配 KV 块 | 无 |
| 1481-1485 | 把分到的块和外部提供的数量告诉连接器 | `update_state_after_alloc`（连接器第 770 行） |
| 1513-1544 | 如果外部数据是异步加载的（连接器的第二个返回值为 True）：把请求标为“等待远端 KV”，把它已有的 token 数直接记上，本步不调度它计算 | 无 |
| 1546-1551 | 否则，请求进入运行队列，本步参与计算 | 无 |
| 1724 | 汇总本步的调度结果 `SchedulerOutput`，其中记录了每个被调度的请求本步要计算多少 token | 无 |
| 1755-1757 | 把调度结果交给连接器，换回要发给工人的元数据 | `build_connector_meta`（连接器第 811 行） |

#### 阶段二：forward（工人混入类第 65-107 行，每个工人进程各执行一遍）

| 行号 | vLLM 做了什么 | 调用连接器的方法 |
|---|---|---|
| 77 | 把调度进程生成的元数据绑定到连接器上 | `bind_connector_metadata`（上游实现） |
| 83-90 | 提交本步的加载。本步有同步加载时在 forward 之前提交，否则在 forward 之后提交 | `start_load_kv`（连接器第 509 行） |
| 无 | 执行 forward，计算本步调度的 token | 无 |
| 91-92 | forward 之后提交保存 | `wait_for_save`（连接器第 423 行） |
| 94-104 | 收集本步的完成信号、加载失败的块，以及要上报给调度进程的信息 | `get_transfer_results`（上游实现，内部调用连接器第 663 行的 `get_finished`）、`get_block_ids_with_load_errors`、`build_connector_worker_meta`（连接器第 728 行） |

没有 forward 的步也会把上表除 forward 外的流程走一遍（工人混入类第 25-37 行）。所以正在等待数据的请求，它的进度每一步都会被工人检查并上报。

#### 阶段三：处理输出（调度进程的 `update_from_output()`）

| 行号 | vLLM 做了什么 | 调用连接器的方法 |
|---|---|---|
| 2585-2586 | 发现这一步的输出里带有 KV 连接器的上报，于是处理它。输出里没有连接器上报的步不会走到这里 | 无 |
| 3567 | 把工人的上报交给连接器 | `update_connector_output`（连接器第 845 行） |
| 无 | 连接器在上报交给 vLLM 处理之前先打点，见下文 | `_trace_on_output`（连接器第 1061 行） |
| 3570-3579 | 处理“接收完成”信号：处于“等待远端 KV”状态的请求被记为可以继续 | 无 |
| 3580-3583 | 处理“发送完成”信号：释放对应请求的 KV 块 | 无 |
| 3468-3518 | 之后把请求放回等待队列，并把已到货的块登记进前缀缓存（仅在前缀缓存开启时生效） | 无 |
| 3396 或 3400 | 请求结束时调用。vLLM 把连接器识别为支持多组 KV 时走第 3400 行，上游的 `request_finished_all_groups`（上游连接器第 1826 行）再转调 `request_finished` | `request_finished`（连接器第 1001 行） |

**`_trace_on_output` 做什么**（连接器第 1061-1090 行）

它在调度进程里运行，每处理一步的输出调用一次，没有 forward 的步也包括在内。引擎里没有任何请求时不执行步，也就不会调用（vLLM 引擎核心 `core.py` 第 717-718 行）。

- 没有开启打点（`pd_trace` 没有设为 true）时，它立即返回（第 1071-1072 行）。
- P 侧：给上报里“取回已完成”的请求记下“已放行”的时间（第 1073-1074 行），把已处理的步数加一，然后返回（第 1076-1077 行）。
- D 侧：做完上面两件事后，再检查是否有请求刚完成第一个 decode 步，有就输出这个请求的打点记录（第 1078-1090 行）。

它在连接器过滤完成信号之前被调用，所以一个随后会被丢弃的完成信号，也会先在这里留下“已放行”的时间。这只影响打点，不影响请求的处理。

节点上的 vLLM 版本更旧，行号与上表不同。据 12 月 7 日那次引擎崩溃的堆栈，节点版本里 `update_from_output` 在第 1597 行，处理完成信号的 `_update_from_kv_xfer_finished` 在第 2238 行。

#### 对连接器有影响的六条规则

1. **查找只发生在请求开始计算之前。** 第 1109 行规定，只有还没有任何已计算 token 的请求才会被查询。请求开始计算之后，vLLM 不再调用 `get_num_new_matched_tokens`，连接器只能通过工人的上报了解后来的到货情况。例外是请求被重置（例如被抢占后已计算 token 数回到 0），这时 vLLM 会重新查询。
2. **返回 None 会让请求晚一步。** 查询 L1 的结果还没回来时，连接器返回 None，vLLM 这一步跳过该请求（第 1145-1150 行），下一步重新调用。
3. **异步加载是先记账、后等待。** 第 1513-1544 行先把外部提供的 token 记为已有，再让请求等待。工人报告“接收完成”后，请求才会在下一步被调度计算。因此 `update_state_after_alloc` 会被调用两次：第一次是为外部数据分配存放的块，第二次是为要计算的 token 分配新的块。如果外部提供的数量覆盖了整个 prompt，vLLM 会把它减 1，保证至少有一个 token 需要计算（第 3516-3517 行）；连接器第 992-993 行做了同样的处理。
4. **一个请求的 prompt 可能分几步计算。** 每一步能计算的 token 总数有上限（第 718 行，由启动参数 `--max-num-batched-tokens` 决定）。因此调度结果里的 `num_scheduled_tokens` 只记本步的数量，而 `request_tracker` 里的 `num_scheduled_tokens` 是累计值。
5. **每一步都会调用 `build_connector_meta`。** 没有调度任何请求的步也会调用（第 1755-1757 行）。连接器靠调度结果里有没有某个请求，来判断本步是否调度了它。
6. **完成信号只能指向 vLLM 仍然持有的请求。** 第 3572-3579 行要求“接收完成”信号对应的请求还在请求表里，并且处于“等待远端 KV”状态或已经结束，否则引擎会退出。连接器第 858-897 行的过滤逻辑就是为此而设。

#### 把一个请求的经历串起来

以 P 侧一个 L1 命中的请求为例：

| 步 | 调度进程 | 工人进程 |
|---|---|---|
| 第 k 步 | 查询连接器，结果未回，跳过该请求 | 无事可做 |
| 第 k+1 步 | 查询返回命中数；分配 KV 块；调用 `update_state_after_alloc`；请求进入“等待远端 KV”；`build_connector_meta` 生成 L1 取回指令 | `start_load_kv` 提交 L1 取回 |
| 第 k+2 步起 | 请求继续等待 | 每步检查取回是否完成，完成后上报“接收完成” |
| 取回完成后的下一步 | 把请求放回等待队列；为剩余 token 分配块；再次调用 `update_state_after_alloc`；`build_connector_meta` 生成 L1 存储指令和 PD 发送指令 | forward；`wait_for_save` 提交 L1 存储并执行 PD 发送 |
| 输出返回后 | 请求结束，调用 `request_finished` | 返回完成信号 |

一条请求的处理分为八个阶段，下文逐一展开。

## 阶段 A：启动和初始化

这一阶段发生在任何请求到来之前。

### A1. 代理启动

代理是一个独立进程，监听一个端口。它不初始化任何与 KV 有关的状态。

### A2. vLLM 创建连接器

vLLM 在调度进程和每个工人进程中各创建一个连接器实例，调用连接器的 `__init__`（连接器第 105 行）。

| 行号 | 做了什么 |
|---|---|
| 105-122 | 调用上游的 `__init__`（上游连接器第 628 行）。上游在其中确定本实例是否可以写入 L1（第 678 行），并连接本节点的 lmcache server |
| 123 | 创建工人侧的 PD 引擎。只有工人进程才会真正创建，调度进程中这个属性是空值 |
| 147 | 读取 `pd_save_policy`，默认 `both`，表示既写 L1 又做 PD 发送 |
| 159 | 读取 `pd_store_through`，默认开启，表示 D 侧是否做“到货即存” |
| 160 | 读取 `pd_alloc_check_l1`，默认开启，表示握手时是否让 D 查询自己的 L1 |
| 163 | 记录本实例的角色，`kv_producer` 或 `kv_consumer` |
| 243-244 | 调度进程中，如果配置了 `pd_buffer_size`，就建立 chunk 键库 |

PD 引擎的创建逻辑在引擎文件第 469 行的 `maybe_create`。它检查两件事：是否配置了 `pd_buffer_size`，以及角色是否为 `kv_producer` 或 `kv_consumer`。角色决定引擎是发送方还是接收方（第 439-442 行）。

### A3. 工人进程注册 KV 缓存

vLLM 把模型的 KV 缓存交给连接器，调用连接器的 `register_kv_caches`（第 332 行）。

| 行号 | 做了什么 |
|---|---|
| 333 | 调用上游的 `register_kv_caches`（上游连接器第 1015 行）。上游在第 1038 行把 KV 缓存注册给本节点的 lmcache server，此后 server 可以直接读写这块显存 |
| 339 | 把 KV 缓存记录下来，交给 PD 引擎 |
| 340 | 调用引擎的 `assemble`（引擎第 540 行），组装 PD 后端 |
| 341 | 仅 D 侧：调用 `_pd_maybe_attach_l1_oracle`（第 343 行），在第 416 行把 L1 查询工具交给 PD 后端 |

`assemble` 内部创建 `AscendPDBackend`（后端第 49 行），它是发送技能包、接收技能包和上游基类的组合。后端构造时做三件事：

| 行号（后端文件） | 做了什么 |
|---|---|
| 176 | 创建传输通道，这里是 Mooncake 通道 |
| 211-262 | 在 NPU 显存中申请接收缓冲区（第 239 行），并注册给通道 |

Mooncake 通道的初始化在通道文件第 270 行的 `_register_buffers`：第 279 行初始化传输引擎，第 301 行把缓冲区注册给引擎。

### A4. 接收线程开始等待

后端创建时，接收技能包启动一个线程，运行 `_mem_alloc_loop`（接收端第 523 行）。这个线程一直在循环，等待 P 发来的分配请求。此时它阻塞在第 555 行之前。

## 阶段 B：请求到达代理

客户端把请求发给代理，代理运行 `_handle_disagg_request`（代理第 262 行）。

| 行号 | 做了什么 |
|---|---|
| 269 | 选择一对 P 和 D 后端 |
| 271-276 | 复制请求，生成 prefill 请求：把输出长度设为 1，关闭流式输出。这样 P 只计算 prompt，不生成答案 |
| 288-291 | 把 prefill 请求发给 P，并等待 P 返回响应 |
| 296-329 | 如果客户端要求流式输出，把原始请求发给 D，并把 D 返回的数据逐块转发给客户端 |
| 331-336 | 否则，把原始请求发给 D，等 D 返回完整结果后转发给客户端 |

**关键点**：decode 请求要等 prefill 请求返回响应之后才发出。所以 D 收到请求时，P 已经完成了计算和发送。

## 阶段 C：P 侧调度进程：查找与分配

### C1. vLLM 请求连接器判断缓存命中

对等待队列里还没有任何已计算 token 的请求，vLLM 调度器在 `schedule()` 函数中调用连接器的 `get_num_new_matched_tokens`（vLLM 调度器第 1138 行，连接器第 932 行）。连接器返回 None 时，这一步跳过该请求，下一步重新调用；直到连接器给出确定的数，请求才会被分配 KV 块。详见 0.5 的规则 1、2。

| 行号 | 做了什么 |
|---|---|
| 938 | 调用 `_pd_maybe_capture_spec`（第 1142 行）。如果是 P 侧，为这个请求建立发货单。发货单的数据结构是引擎第 78 行的 `PDTransferSpec`，记录接收方地址和已发送进度 |
| 940 | 调用上游的查找（上游连接器第 1377 行），查询本节点的 L1 |
| 946-951 | 上游查询尚未完成时原样返回。vLLM 会在下一步重新调用本方法 |
| 951-970 | 如果请求的装载指令已经下发，之后又被 vLLM 重置，返回 0，让它在本地重算 |

上游查找的内部分三步，都在调度进程里执行：

| 行号（上游连接器） | 做了什么 |
|---|---|
| 1409 | 为请求建立跟踪记录 |
| 1463 | 向 lmcache server 提交异步查询 |
| 1478-1480 | 查询结果未返回时返回空值 |

查询完成之后，连接器继续执行：

| 行号 | 做了什么 |
|---|---|
| 971-973 | 从跟踪记录读取 L1 命中的 token 数 |
| 974-976 | 调用 `_pd_union_prefix`（第 1373 行），扫描已到货的 PD chunk。P 侧没有到货，结果为 0 |
| 977 | 调用 `_pd_maybe_wait_for_arrival`（第 1173 行）。它在第 1192 行规定自己只在 D 侧起作用，P 侧直接返回 |
| 988 | 把 APC 命中、L1 命中、PD 到货三个数写入账本 |
| 992-993 | 如果缓存覆盖了整个 prompt，把数量减 1，保证至少有一个 token 需要计算 |
| 999 | 返回外部可提供的 token 数 |

连接器返回的数字告诉 vLLM：这个请求的前多少个 token 的 KV 可以由外部提供，不需要计算。

### C2. vLLM 分配 KV 块

vLLM 根据上一步的数字分配 KV 块，然后调用连接器的 `update_state_after_alloc`（vLLM 调度器第 1481 行，连接器第 770 行）。

| 行号 | 做了什么 |
|---|---|
| 777 | 调用上游的 `update_state_after_alloc`（上游连接器第 1600 行）。上游在此记录分配到的块，并安排 L1 取回 |
| 782 | 再次确保发货单存在。这一步与第 938 行重复，是保险措施 |

如果请求有 L1 命中，vLLM 会把它置为“等待远端 KV”的状态（vLLM 调度器第 1522 行），直到取回完成才调度它计算。请求被调度计算时，vLLM 会第二次调用 `update_state_after_alloc`，为要计算的 token 分配新的块。详见 0.5 的规则 3。

### C3. 每一步构造发给工人的指令

vLLM 每执行一步，都会调用连接器的 `build_connector_meta`（vLLM 调度器第 1755-1757 行，连接器第 811 行），把这一步的指令交给工人进程。没有调度任何请求的步也会调用。

| 行号 | 做了什么 |
|---|---|
| 814 | 先调用上游的 `build_connector_meta`（上游连接器第 1694 行）。上游在其中生成 L1 存储和 L1 取回的指令 |
| 821 | 记录本步被调度计算的请求 |
| 832 | P 侧分支：调用 `_pd_build_send_instructions`（第 1255 行），生成 PD 发送指令 |

`_pd_build_send_instructions` 的内部逻辑：

| 行号 | 做了什么 |
|---|---|
| 1299-1303 | 只有本步调度了该请求，才为它生成指令。这样避免了在空闲步上推进发送进度 |
| 1304-1310 | 计算该请求已经处理的 token 数，即 L1 命中数加上已计算数 |
| 1321 | 把发送终点对齐到 chunk 边界。如果已处理到 prompt 末尾，终点就是 prompt 长度 |
| 1348 | 发送起点是发货单中记录的进度 |
| 1353 | 把发货单的进度推进到这次的终点 |

生成的指令是引擎第 97 行的 `PDSendInstruction`，包含 token 列表、KV 块号、发送范围和接收方地址。

## 阶段 D：P 侧工人进程：取回、等待完成、计算、发货

以下代码在每个 TP rank 的工人进程里各执行一遍。

### D1. 开始加载 L1

vLLM 工人在每一步调用连接器的 `start_load_kv`（vLLM 工人混入类第 85 或 90 行，连接器第 509 行）。本步没有同步加载时，这次调用发生在 forward 之后。

| 行号 | 做了什么 |
|---|---|
| 511 | 调用上游的 `start_load_kv`。上游把 L1 取回请求提交给 lmcache server（上游适配器第 1884 行，在第 1929 行提交）。真正的数据拷贝由 server 在后台完成 |

### D2. 等待 L1 取回完成并上报

提交取回之后，请求要等数据真正写进 KV 块池才能开始计算。vLLM 不知道数据何时写完，它只是让请求处于“等待远端 KV”状态，等工人报告完成。工人报告的过程如下。D 侧的 L1 取回也用同一套流程。

**提交时留下的记录**

| 行号（上游适配器） | 做了什么 |
|---|---|
| 1929 | 把取回请求发给 lmcache server，得到一个用于查询进度的凭证 |
| 1938 | 把这个凭证和请求的块号一起记入 `retrieve_futures` |

**每一步检查是否完成**

vLLM 工人在每一步收集输出时都会调用连接器的 `get_transfer_results`（vLLM 工人混入类第 94 行），没有 forward 的步也会调用。调用链依次是：连接器第 663 行的 `get_finished`，上游连接器第 1228 行的 `get_finished`，上游适配器第 2060 行的 `get_finished`。

| 行号（上游适配器） | 做了什么 |
|---|---|
| 2140-2141 | 逐个检查 `retrieve_futures` 里的请求，对每一个调用 `_poll_transfer`（第 373 行） |
| 381 | `_poll_transfer` 先查询凭证。凭证没有完成，就返回“未完成”，这个请求这一步不处理 |
| 383 | 凭证已完成，取出结果 |
| 2145 | 把完成的请求加入“取回已完成”集合。取回失败的请求也会加入，同时把它的块记为加载失败（第 2147-2149 行），vLLM 之后会重算这部分 |
| 2161-2163 | 把它从 `retrieve_futures` 里移除，之后的步不再检查 |
| 2188 | 返回两个集合：存储已完成的请求，以及取回已完成的请求 |

**凭证什么时候算完成**

凭证要同时满足两个条件才算完成（`lmcache/v1/client/worker_transfer.py` 第 754-800 行，`lmcache/v1/transport/futures.py` 第 206-228 行）：

1. lmcache server 的回复已经到达工人进程。server 处理完这个取回请求、把拷贝操作提交到设备之后才回复。
2. 回复里带回的完成信号已经触发。这个信号表示拷贝在设备上已经执行完毕。

**上报到调度进程**

| 位置 | 做了什么 |
|---|---|
| 上游连接器第 1249-1256 行 | 把适配器返回的两个集合原样交给连接器 |
| 连接器第 666 行 | 调用上游的 `get_finished`，得到取回已完成的请求集合 |
| vLLM 工人混入类第 94-99 行 | 把“取回已完成”的请求集合放进本步的输出 |
| vLLM 的汇总逻辑（`vllm/distributed/kv_transfer/kv_connector/utils.py` 第 79-80 行、第 140 行） | 等所有 TP rank 的工人都报告了同一个请求，才把它报告给调度进程 |
| vLLM 调度器第 2585-2586 行、第 3567 行 | 调度进程处理这一步的输出时，先调用连接器的 `update_connector_output`（连接器第 845 行） |
| 连接器第 848 行 | 调用 `_trace_on_output`（第 1061 行）。打点开启时，它给这个请求记下“已放行”的时间。详见 0.5 的阶段三 |
| vLLM 调度器第 3570-3576 行 | 调度进程收到报告后，把处于“等待远端 KV”状态的请求记为可以继续。之后的处理见 0.5 的阶段三 |

打点字段 `retrieve_wait_ms` 记录的是从分配 KV 块到调度进程处理这次报告的时间（连接器第 1127 行）：起点是分配时记下的时间，终点是 `_trace_on_output` 记下的“已放行”时间。

### D3. 计算 prompt

工人报告取回完成、调度进程把请求放回等待队列之后，调度进程才会调度它计算（见 0.5 的规则 3）。被调度的那一步里，模型进行前向计算，把剩余 prompt 的 KV 写入 KV 块池。

### D4. 保存

前向计算完成后，vLLM 调用连接器的 `wait_for_save`（vLLM 工人混入类第 92 行，连接器第 423 行）。

| 行号 | 做了什么 |
|---|---|
| 424 | 如果配置为 `pd_only`，暂时移除 L1 存储指令（第 463 行） |
| 427 | 调用上游的 `wait_for_save`（上游连接器第 1165 行）。上游在第 1195 行把 L1 存储提交给 lmcache server。与取回一样，这里只做提交，拷贝由 server 在后台完成（上游适配器第 1811 行，在第 1871 行提交） |
| 430 | 恢复被移除的 L1 存储指令 |
| 434 | 调用 `_pd_execute_send_instructions`（第 436 行），执行 PD 发送 |

### D5. 执行一次发送

`_pd_execute_send_instructions` 在第 440 行对每条发送指令调用引擎的 `execute_send`（引擎第 711 行）。

| 行号（引擎） | 做了什么 |
|---|---|
| 711-729 | 用请求的 token 推导出每个 chunk 的键 |
| 740-775 | 为每个 chunk 在发送缓冲区中申请一块内存（第 750 行） |
| 783-815 | 构造槽位映射，记录每个 token 的 KV 在 KV 块池中的位置 |
| 816 | 从 KV 块池把数据收集到发送缓冲区。这是 NPU 内部的拷贝 |
| 855-858 | 提交给后端，进入发送端的流程。第 859 行释放发送缓冲区 |

### D6. 发送端：握手与写入

后端把提交转给发送技能包的 `batched_submit_put_task`（发送端第 393 行），再进入 push 路径 `_batched_submit_put_task_push`（第 462 行）。

| 行号（发送端） | 做了什么 |
|---|---|
| 477 | 确认与 D 的连接已经建立。首次连接时会完成握手 |
| 493 | 分配握手：调用 `_remote_allocate`（第 311 行）。第 323 行把分配请求通过 ZMQ 发给 D，第 324 行等待 D 的回复 |
| 500 | 如果 D 回复“分配失败”，放弃这次发送 |
| 516 | 从回复中得知哪些 chunk D 已经有了 |
| 542-549 | 网络写入：调用通道的 `batched_write`（通道第 580 行）。它在第 578 行调用 Mooncake 引擎的批量传输接口，把数据从 P 的发送缓冲区写到 D 的接收缓冲区 |

### D7. P 侧请求结束

P 的请求输出一个 token 后结束。vLLM 调用连接器的 `request_finished`（vLLM 调度器第 3396 行或第 3400 行，连接器第 1001 行，见 0.5 的阶段三）。

| 行号 | 做了什么 |
|---|---|
| 1006 | 调用上游的 `request_finished`（上游连接器第 1754 行）。上游在第 1794 行判断是否需要延迟释放 KV 块 |
| 1012-1019 | 清理本连接器为该请求保存的状态，包括账本、发货单和各种登记表 |

之后 P 返回 HTTP 响应，代理收到响应后才发送 decode 请求。

## 阶段 E：传输的接收端

这一阶段的代码运行在 D 侧工人进程的接收线程里，与 vLLM 的计算步骤无关。

### E1. 首次连接时的握手

P 首次连接 D 时，通道执行 `lazy_init_peer_connection`（通道第 364 行）。D 侧在 `_handle_init_msg`（第 499 行）中处理 P 发来的初始化消息，双方交换传输引擎的地址和内存信息。

### E2. 处理分配请求

接收线程在 `_mem_alloc_loop`（接收端第 523 行）中循环。收到 P 的分配请求后，它调用 `_allocate_and_put`（第 176 行）。

| 行号（接收端） | 做了什么 |
|---|---|
| 189 | 检查哪些 chunk 已经在接收缓冲区里 |
| 192 | 调用 `_l1_covered_key_indexes`（第 121 行），向 D 节点的 lmcache server 查询哪些 chunk 已在 L1 中（第 154 行） |
| 221 | 为需要接收的 chunk 在接收缓冲区中申请页 |
| 254 | 把 chunk 登记到后端的数据表中 |
| 243-262 | 返回响应，告诉 P 哪些 chunk 已经有了，以及其余 chunk 应该写入的位置 |

接收线程在第 556 行把响应发回给 P。

### E3. 数据到达

P 写入完成后，KV 数据已经在 D 的接收缓冲区里。此时它还没有进入 vLLM 的 KV 块池。

## 阶段 F：D 侧调度进程：查找、合并账本、下发装载

### F1. 查找缓存命中

decode 请求到达 D 后，vLLM 调度器同样调用 `get_num_new_matched_tokens`（连接器第 932 行）。D 侧的执行路径与 P 侧有三处不同。

**第一处：到货信息来自工人的上报。** D 的调度进程不直接访问接收缓冲区，它只能从工人的每步输出中得知哪些 chunk 到达了。

| 位置 | 做了什么 |
|---|---|
| 连接器第 519 行（工人） | 每一步开始时，从引擎取出新到达的 chunk 键（引擎第 1161 行） |
| 连接器第 728 行（工人） | 把这些键放进工人元数据。元数据的数据结构是引擎第 123 行的 `MPPDWorkerMetadata` |
| 连接器第 845 行（调度） | 每一步输出到达调度进程时，调用 `update_connector_output` |
| 连接器第 901-902 行（调度） | 把上报的键加入调度进程的到货集合 `_pd_arrived` |
| 连接器第 910-912 行（调度） | 记录每个请求已经落地的进度 |

`update_connector_output` 在第 848 行调用 `_trace_on_output` 打点（详见 0.5 的阶段三），在第 858-897 行还有一段过滤逻辑。vLLM 要求“接收完成”信号指向的请求必须仍然在它的请求表里，这段逻辑负责丢弃那些不满足条件的信号。

**第二处：扫描到货的 chunk。**

| 行号 | 做了什么 |
|---|---|
| 974 | 调用 `_pd_union_prefix`（第 1373 行） |
| 1397 | 计算扫描的起点。起点是 APC 命中与 L1 命中中较长的一个，并对齐到 chunk 边界 |
| 1399-1407 | 从起点开始逐个检查 chunk 是否在到货集合里。遇到第一个没有到货的 chunk 就停止 |

**第三处：判断是否需要等待。**

| 行号 | 做了什么 |
|---|---|
| 1194 | 没有任何到货时不等待，按本地缓存的情况处理 |
| 1216 | 计算期望到达的终点 |
| 1219 | 已经全部到货，不需要等待 |
| 1227 | 只到了一部分，暂时不调度这个请求，等待其余部分。最多等待 `pd_pending_timeout` 秒 |

之后与 P 侧相同：第 988 行写入账本，第 999 行返回外部可提供的 token 数。在 D 侧，这个数字是 L1 命中与 PD 到货合并后的结果。

### F2. vLLM 分配 KV 块

与 P 侧相同，vLLM 调用 `update_state_after_alloc`（连接器第 770 行）。

### F3. 每一步构造发给工人的指令

`build_connector_meta` 在 D 侧走另一个分支（连接器第 836-842 行），依次调用三个函数。

**第一个函数是 `_pd_build_load_instructions`（第 1554 行），生成落地指令。**

| 行号 | 做了什么 |
|---|---|
| 1574 | 从账本中取出应当由 PD 提供的分段 |
| 1585 | 取分段的范围 |
| 1601-1602 | 登记该请求已经下发过指令。每个请求只下发一次 |

生成的指令是引擎第 177 行的 `PDLoadInstruction`。

**第二个函数是 `_pd_stale_load_orders`（第 1605 行），处理未被确认的指令。** 第 1621 行检查：如果一条装载指令下发后超过 `pd_load_timeout` 秒仍没有完成确认，就下发一条重算指令，让 vLLM 在本地重算这一段。

**第三个函数是 `_pd_inject_store_through`（第 1410 行），生成“到货即存”的存储指令。**

| 行号 | 做了什么 |
|---|---|
| 1434 | 如果 `pd_store_through` 关闭，直接返回 |
| 1469 | 只在本步调度了该请求时才生成指令 |
| 1478-1483 | 计算要存储的范围。只存已经落地的部分，并对齐到 chunk 边界 |
| 1539 | 把存储指令加入上游的存储列表。之后它由上游的保存流程执行，与 P 侧写 L1 是同一条路径 |
| 1540 | 推进该请求的已存储进度 |

## 阶段 G：D 侧工人进程：取回、落地、存储

### G1. 开始加载

vLLM 工人调用 `start_load_kv`（连接器第 509 行）。

| 行号 | 做了什么 |
|---|---|
| 511 | 上游提交 L1 取回请求，由 lmcache server 把 L1 中的数据拷贝到 KV 块池 |
| 519 | 取出新到达的 chunk 键，供上报给调度进程 |
| 527 | 取出已从接收缓冲区释放的 chunk 键 |
| 528-546 | 记录每个请求的到货情况 |
| 557-561 | 找出本步同时有 L1 取回的请求 |
| 562-625 | 逐条执行装载指令 |

第 562 行的循环分为两种情况：

| 行号 | 情况 |
|---|---|
| 563-573 | 重算指令：把相关 KV 块标记为无效，vLLM 会重新计算它们 |
| 574-607 | 普通的装载指令：在第 576 行调用引擎的 `execute_pd_load` |

`execute_pd_load` 在引擎第 1185 行。

| 行号（引擎） | 做了什么 |
|---|---|
| 1185 之后 | 从接收缓冲区中找到指令范围内的 chunk |
| 中段 | 把每个 chunk 的数据拷贝到 vLLM 的 KV 块池。这是 NPU 内部的拷贝 |
| 1364 | 等待 NPU 上的拷贝全部完成 |
| 1377-1378 | 释放接收缓冲区中的这些 chunk |
| 1379-1384 | 输出日志 `PD LOAD` |

### G2. 报告完成

装载完成后，连接器在 `get_finished`（连接器第 663 行）中向 vLLM 报告。

| 行号 | 做了什么 |
|---|---|
| 666 | 调用上游的 `get_finished`（上游连接器第 1228 行）。上游检查 L1 取回是否完成，并报告已完成的请求。检查方法见 D2 |
| 667-680 | 打点：记录 L1 取回的耗时 |
| 681-683 | 把 PD 装载已完成的请求并入报告 |

vLLM 收到报告后，把这个请求从“等待远端 KV”的状态中释放。具体过程是：调度进程在 `update_from_output` 里处理完成信号（vLLM 调度器第 3570-3579 行），之后把请求放回等待队列（第 3468-3518 行），下一步再调度它计算。

### G3. 存储

第一个 decode 步计算完成后，vLLM 调用 `wait_for_save`（连接器第 423 行）。上游在第 427 行提交“到货即存”的存储请求，由 lmcache server 在后台完成拷贝。

### G4. 第一个 decode 步

vLLM 调度这个请求，工人执行第一个 decode 步，输出第一个 token。

## 阶段 H：请求结束

### H1. D 侧请求结束

生成完所有 token 后，vLLM 调用连接器的 `request_finished`（连接器第 1001 行），清理与 P 侧相同的各类状态。

### H2. 代理转发响应

代理把 D 的响应转发给客户端（代理第 296-336 行）。

## 附 1：关键数据结构

| 数据结构 | 位置 | 内容 | 在哪里使用 |
|---|---|---|---|
| `PDTransferSpec` | 引擎第 78 行 | 接收方地址、prompt 长度、已发送进度 | P 侧调度进程 |
| `PDSendInstruction` | 引擎第 97 行 | token 列表、KV 块号、发送范围、接收方地址 | 从 P 调度进程发给 P 工人进程 |
| `PDLoadInstruction` | 引擎第 177 行 | token 列表、KV 块号、落地范围、是否为重算指令 | 从 D 调度进程发给 D 工人进程 |
| `MPPDWorkerMetadata` | 引擎第 123 行 | 新到达的 chunk 键、每个请求的落地进度 | 从 D 工人进程发给 D 调度进程 |
| `RequestLedger` | 账本第 60 行 | APC、L1、PD 三个覆盖长度，以及解析后的分段 | 两侧调度进程 |
| `Segment` | 账本第 42 行 | 一个 token 区间和它的来源 | 账本内部 |
| `KVSource` | 账本第 33 行 | 来源的枚举：APC、L1、PD_IN | 账本内部 |

账本的解析规则在账本第 112 行的 `_resolve_segments`：第 129 行规定了优先级为 APC、L1、PD_IN。同一个 token 位置由优先级最高的来源提供。对外部可提供的 token 数由第 158 行的 `external_tokens` 计算。

## 附 2：按文件索引

| 文件 | 函数 | 行号 | 所在进程 |
|---|---|---|---|
| 代理 | `_handle_disagg_request` | 262 | 代理 |
| 连接器 | `__init__` | 105 | 调度、工人 |
| 连接器 | `register_kv_caches` | 332 | 工人 |
| 连接器 | `_pd_maybe_attach_l1_oracle` | 343 | 工人 |
| 连接器 | `wait_for_save` | 423 | 工人 |
| 连接器 | `_pd_execute_send_instructions` | 436 | 工人 |
| 连接器 | `start_load_kv` | 509 | 工人 |
| 连接器 | `_pd_note_load_done` | 627 | 工人 |
| 连接器 | `get_finished` | 663 | 工人 |
| 连接器 | `build_connector_worker_meta` | 728 | 工人 |
| 连接器 | `update_state_after_alloc` | 770 | 调度 |
| 连接器 | `build_connector_meta` | 811 | 调度 |
| 连接器 | `update_connector_output` | 845 | 调度 |
| 连接器 | `_trace_on_output` | 1061 | 调度 |
| 连接器 | `get_num_new_matched_tokens` | 932 | 调度 |
| 连接器 | `request_finished` | 1001 | 调度 |
| 连接器 | `_pd_maybe_capture_spec` | 1142 | 调度 |
| 连接器 | `_pd_maybe_wait_for_arrival` | 1173 | 调度 |
| 连接器 | `_pd_build_send_instructions` | 1255 | 调度 |
| 连接器 | `_pd_union_prefix` | 1373 | 调度 |
| 连接器 | `_pd_inject_store_through` | 1410 | 调度 |
| 连接器 | `_pd_build_load_instructions` | 1554 | 调度 |
| 连接器 | `_pd_stale_load_orders` | 1605 | 调度 |
| 引擎 | `PDTransferSpec` | 78 | |
| 引擎 | `PDSendInstruction` | 97 | |
| 引擎 | `MPPDWorkerMetadata` | 123 | |
| 引擎 | `PDLoadInstruction` | 177 | |
| 引擎 | `build_pd_chunk_db` | 221 | 调度、工人 |
| 引擎 | `L1QueryOracle` | 264 | D 工人 |
| 引擎 | `PDEngine` | 428 | 工人 |
| 引擎 | `maybe_create` | 469 | 工人 |
| 引擎 | `assemble` | 540 | 工人 |
| 引擎 | `execute_send` | 711 | P 工人 |
| 引擎 | `drain_arrived_keys` | 1161 | D 工人 |
| 引擎 | `execute_pd_load` | 1185 | D 工人 |
| 发送端 | `_remote_allocate` | 311 | P 工人 |
| 发送端 | `batched_submit_put_task` | 393 | P 工人 |
| 发送端 | `_batched_submit_put_task_push` | 462 | P 工人 |
| 接收端 | `_l1_covered_key_indexes` | 121 | D 接收线程 |
| 接收端 | `_allocate_and_put` | 176 | D 接收线程 |
| 接收端 | `_mem_alloc_loop` | 523 | D 接收线程 |
| 后端 | `AscendPDBackend` | 49 | 工人 |
| 后端 | `initialize_allocator` | 211 | 工人 |
| 后端 | `allocate` | 290 | 工人 |
| 后端 | `_evict_oldest_landed` | 336 | 工人 |
| 通道 | `MooncakeChannel` | 238 | 工人 |
| 通道 | `_register_buffers` | 270 | 工人 |
| 通道 | `_handle_init_msg` | 499 | D 工人 |
| 通道 | `batched_write` | 580 | P 工人 |
| 账本 | `RequestLedger` | 60 | 调度 |
| 账本 | `_resolve_segments` | 112 | 调度 |
| 账本 | `external_tokens` | 158 | 调度 |
| 上游连接器 | `wait_for_save` | 1165 | 工人 |
| 上游连接器 | `get_finished` | 1228 | 工人 |
| 上游连接器 | `get_num_new_matched_tokens` | 1377 | 调度 |
| 上游连接器 | `update_state_after_alloc` | 1600 | 调度 |
| 上游连接器 | `build_connector_meta` | 1694 | 调度 |
| 上游连接器 | `request_finished` | 1754 | 调度 |
| 上游适配器 | `submit_store_request` | 1811 | 工人 |
| 上游适配器 | `submit_retrieve_request` | 1884 | 工人 |
| 上游适配器 | `get_finished` | 2060 | 工人 |
| 上游连接器 | `request_finished_all_groups` | 1826 | 调度 |
| 调度器 | `schedule` | 698 | 调度 |
| 调度器 | `_update_from_kv_xfer_finished` | 3557 | 调度 |
| 调度器 | `_update_waiting_for_remote_kv` | 3468 | 调度 |
| 调度器 | `_connector_finished` | 3350 | 调度 |
| 工人混入类 | `kv_connector_no_forward` | 25 | 工人 |
| 工人混入类 | `_get_kv_connector_output` | 67 | 工人 |

## 附 3：流程中出现的配置项

| 配置项 | 默认值 | 含义 | 读取位置 |
|---|---|---|---|
| `pd_buffer_size` | 无默认值，必须设置 | 接收缓冲区的大小。设置它即启用 PD 功能 | 连接器第 243 行 |
| `pd_save_policy` | `both` | P 侧是否写 L1、是否做 PD 发送 | 连接器第 147 行 |
| `pd_store_through` | 开启 | D 侧是否做到货即存 | 连接器第 159 行 |
| `pd_alloc_check_l1` | 开启 | 握手时 D 是否查询自己的 L1 | 连接器第 160 行 |
| `pd_pending_timeout` | 3 秒 | D 侧等待部分到货的时间上限 | 连接器第 175 行 |
| `pd_load_timeout` | 10 秒 | 装载指令下发后等待确认的时间上限 | 连接器第 200 行 |
| `pd_trace` | 关闭 | 是否开启耗时打点 | 连接器第 210 行 |
