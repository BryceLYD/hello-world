# LMCache-Ascend mp-pd-dev 分支 · 串讲答疑手册

> **配套文档**：《LMCache-Ascend-mp-pd-dev分支串讲文档》（同目录）
> **代码基线**：分支 `mp-pd-dev` @ `5d0831f`；lmcache dev @ `61faa902`（2026-11-16）
> **整理日期**：2026-12-01
> **来源**：准备串讲过程中提出的问题，逐个对照源码和 git 历史回答后整理。文中 `文件:行号` 对应上述基线。
> **标记**：无标记 = 代码或 git 历史里明确写的；**【读码推断】** = 读代码得出、未在节点上验证。

## 怎么用这份文档

- 第一部分是全局认识：代码的来历、上游的两条线、哪些是该删的代码。第二部分自顶向下把各组件过一遍。
- 每个问题先给一句话结论，再展开。串讲前通读一遍，被问到时先答"结论"那一句。
- 第二部分的顺序是有意安排的：先讲做决定的连接器，再一层层往下讲到搬字节的 Mooncake。后面的问题会引用前面的结论。

| 部分 | 问题 |
| :-- | :-- |
| 一、全局认识 | Q1 代码来历 · Q2 上游两条线 · Q3 该删没删的代码 · Q4 Q5 两个通道基类 · Q6 dev 的 transfer_channel |
| 二、自顶向下 | Q7 Q8 连接器 · Q9 Q10 账本 · Q11 PD 引擎 · Q12 PD 后端 · Q13 Q14 L1 探针 · Q15–Q18 几何与混合模型 · Q19 NPU 连接器 · Q20 Q21 Mooncake 通道 |

---

## 第一部分 全局认识

### Q1 原项目里有 AscendPDBackend 吗？为什么文档说它是"修改"而不是"自己写的"

**结论：有，而且不是本分支作者写的。它是上游 LMCache-Ascend 今年 3 月就合进来的代码，本分支在它上面做了扩展。**

git 里的证据：

- 整个 `lmcache_ascend/v1/storage_backend/pd/` 目录（`backend.py` 里的 `class AscendPDBackend`、两个 mixin、`messages.py`）是 2026-03-06 由 Matthew Yeung 在 PR #173 一次性加入的，提交说明是 "Enable Direct rH2D / D2D KVtransfer in P2P and PD backend"。
- 到本分支基点为止共 8 次提交、7 位作者（xleoken、niming、Junyuan、Xiaoyou Song、zhaoyueqiang、marcobarlo），没有 BryceLYD。
- 同类情况：`transfer_channel/` 目录 18 次提交、8 位作者；`npu_connectors.py` 7 次提交、4 位作者，都没有本分支作者。
- 本分支在这个目录的改动是 +497 / −83 行，分三次提交：`967220a` 只改 import（+19 / −13）、`b13955f` 扩成传输层（+290 / −39）、`ceb3484` 多组支持（+206 / −49）。
- 名字对不上是正常的：仓库里从来没有叫 `ascend_pd_backend.py` 的文件。记得的多半是测试文件 `tests/v1/storage_backend/test_ascend_pd_backend.py`，或者类名。
- 在 main 上它由 `CreateStorageBackends` 在 YAML 配了 `enable_pd: true` 时实例化，属于进程内那条线。本分支删掉了这个工厂，改由 `PDEngine.assemble` 直接创建。

复核命令：

```bash
git log origin/main --diff-filter=A --format="%h %ad %an %s" --date=short --name-status -- lmcache_ascend/v1/storage_backend/pd/
git diff --stat origin/main mp-pd-dev -- lmcache_ascend/v1/storage_backend/pd/
```

讲法：上游既有的进程内 PD 后端，本分支在上面扩出了传输层。新增的约 500 行是我们做的，底下的约 1300 行不是。

### Q2 上游维护了两条线吗？IP 线被删我们会受影响吗

**结论：上游 LMCache-Ascend 的 main 里确实有两套代码、两个基线；我们同时用到了两条线；IP 线被删我们会受影响，但分支本身不会坏。**

上游 main 的两个 CI 装 lmcache 的方式不一样：

- MP 的 CI（`mp-npu-ci.yml`）从 LMCache 仓库按一个可配置的 ref 现场编译安装，跟着上游走。
- 通用 CI（`build-and-test.yml`）按 `LMCACHE_UPSTREAM_TAG` 克隆，main 上这个值是 `v0.5.6`。

main 上最新的提交 #358 就是在让 MP 那部分跟上 dev 的模块搬家。

两条线的定义：

- **MP 线**：跟着 lmcache dev 走，上游还在维护。
- **IP 线**（In-Process，进程内）：钉在 lmcache v0.5.6，没人维护。它 import 的 `lmcache.v1.config`、`v1.metadata`、`v1.storage_backend` 等模块在 dev 里已经不存在，一 import 就报错。LMCache 那边已经把 IP 线的运行时整个删了。

我们同时用了两条线：继承 dev 的 `LMCacheMPConnector`（MP 线），PD 腿的运行链 import 约 19 个文件、5351 行 main 上就有的 IP 线代码。

有一点要说准：这些代码在上游 main 上**只属于 IP 线**，唯一入口是 `CreateStorageBackends`，MP 那条路不碰它们。不是"MP 和 IP 共用的代码"，是我们把它们接到了 MP 连接器上。

IP 线被删时的三层影响：

| 层次 | 会发生什么 |
| :-- | :-- |
| 分支本身 | 不会坏。git 分支不随上游变化，我们分支里这些文件都在 |
| 下次合并上游 | 改过的 11 个文件报"对方删除、我方修改"冲突，必须逐个选保留；**没改过的 8 个文件被 git 静默删除，不报冲突**，一跑才 ImportError |
| 之后 | 约 5400 行归自己维护，上游不再修 bug；上游的测试也会删，我们分支上还留着 |

会被静默删除的 8 个文件：`buffer_config.py`、`transfer_spec.py`、`hccl_agent.py`、`hccl_metadata.py`、`hixl_engine.py`、`hixl_protocol.py`、`transfer_context.py`、`kv_format.py`。

防线是现成的：`tests/v1/test_mp_pd_modules.py` 的 `test_runtime_chain_imports` 第一件事就是 import 这条链。每次合并上游之后先跑它。

冻结快照 `lmcache_v056` 不在此列，它在我们自己的仓库里。

治本的办法是让这 19 个文件在上游成为 MP 线的一部分：把 MP+PD 合进上游 main（设计文档里 `mp-pd-clean` 的 PR #362 就是这条路），或者至少向上游说明删 IP 线时这些文件要留下。

### Q3 分支里还有多少该删没删的 IP 线死代码

**结论：21 个文件、10001 行，顶层 import 在 dev 上已经坏掉，MP+PD 的运行链也不引用它们。另有 34 个文件约 2900 行没被引用但还能 import，需要逐个确认。**

统计口径：对分支里 `lmcache_ascend` 下的 98 个 Python 文件做静态扫描，逐个看顶层 import 引用的 lmcache 模块在 dev @ `61faa902` 里是否存在，再按 import 闭包判断是否被运行链引用。这是估算，动代码之前逐个再确认。

| 类别 | 文件数 | 行数 | 说明 |
| :-- | --: | --: | :-- |
| 运行链在用，import 都好 | 43 | 14788 | MP+PD 自己的代码、冻结拷贝、接管的 IP 线代码、MP 面 |
| **死代码，顶层 import 已坏** | **21** | **10001** | 见下表 |
| 没被引用，但能 import | 34 | 2906 | 补丁、blend 模型定义、工具模块、包的 `__init__`，多半也是 IP 线的 |

死代码的 21 个文件，分四块：

| 属于哪块 | 文件 | 行数 |
| :-- | :-- | --: |
| 引擎适配层 | `integration/vllm/vllm_v1_adapter.py`、`vllm_v1_adapter_hole.py`、`lmcache_ascend_connector_v1.py`、`lmcache_ascend_hole_connector_v1.py`、`integration/sglang/sglang_adapter.py` | 2166 |
| 进程内引擎 | `v1/cache_engine.py`、`hole_cache_engine.py`、`hole_segment_utils.py`、`cache_controller/worker.py`、`storage_backend/storage_manager.py`、`storage_backend/p2p_backend.py`、`internal_api_server/memory/memory_api.py` | 4069 |
| CacheBlend 和 hole | `v1/blend/`（attention、blender、hole_blender、utils）、`v1/npu_hole_connector.py`、`v1/lookup_client/lmcache_async_lookup_client.py`、`v1/lookup_client/lmcache_hole_lookup_server.py` | 3602 |
| 其他 | `serde/pac.py`、`v1/timer.py` | 164 |
| **合计** | **21 个文件** | **10001** |

这 21 个文件引用的 37 个 lmcache 模块里，36 个在 dev 里确实不存在了；`trace_utils`、`cache_controller`、`inprocess` 在 dev 里都找不到。

本分支对 IP 线代码的处理规则：

| 这块代码 | 条件 | 处理 |
| :-- | :-- | :-- |
| LMCache 的，还要用 | 依赖 PD 线协议 | 冻结拷贝进 `lmcache_v056/`，只改 import |
| LMCache-Ascend 的，还要用 | PD 腿会调用 | 接管：留下，改 import，今后自己维护 |
| 用不到 | 只有进程内那条线用 | 已删的 4 类；该删没删的上表 |

### Q4 BaseTransferChannel 和 BaseMultiBufferChannel 是什么关系

**结论：`BaseMultiBufferChannel` 继承 `BaseTransferChannel`。前者是接口（规定能干什么），后者是三种昇腾通道的公共骨架（把大家都要做的握手和缓冲登记先做好）。**

```
BaseTransferChannel            纯接口，冻结自 lmcache v0.5.6
  └─ BaseMultiBufferChannel    公共骨架，LMCache-Ascend 自己的
       ├─ HcclChannel
       ├─ HixlChannel
       └─ MooncakeChannel
```

| | `BaseTransferChannel` | `BaseMultiBufferChannel` |
| :-- | :-- | :-- |
| 文件 | `lmcache_v056/channel_abstract.py` | `transfer_channel/base_channel.py` |
| 来历 | 上游 lmcache v0.5.6 的接口，dev 删了，我们冻结 | LMCache-Ascend 自己的，main 上 2026-03 的 #173 就有；本分支只改了 8 行 import |
| 有没有状态 | 没有 `__init__`，没有任何属性 | 有：ZMQ 上下文、缓冲登记表、线程列表、状态锁 |
| 做的事 | 声明 11 个抽象方法 | 实现握手线程和缓冲登记，留 3 个抽象钩子给子类 |

`BaseTransferChannel` 只定义"能干什么"（`channel_abstract.py:25-289`）：连接对端（`lazy_init_peer_connection` 及异步版）、单边搬运（`batched_write`、`batched_read`，只需一侧调用）、双边搬运（`batched_send`、`batched_recv`，两侧配对调用）。它唯二有实现的方法是 `handle_init_side_msg` 和 `send_init_side_msg`，用来在握手时顺带交换一条附加消息。

`BaseMultiBufferChannel` 实现"大家都要怎么做"：

- **握手服务**：`__init__` 里绑定一个 ZMQ REP 套接字，起一个守护线程循环收握手请求（`base_channel.py:134-186`）。收到后解码、交给子类的 `_handle_init_msg`、把回复发回去；出异常用子类的 `_make_error_response` 回一个错误响应。
- **多块缓冲的登记**：`mem_handles` 记录本端每一块缓冲，每块有自己的基地址、大小、页大小和 uuid。`get_local_buffer_refs` 把一个 `MemoryObj` 换算成 `(缓冲 uuid, 页号)`（:101-118），`_resolve_transfer_addrs` 把对端的 `(uuid, 页号)` 换算成绝对地址（:230-256）。
- **留给子类填的三个钩子**：`_register_buffers`、`_handle_init_msg`、`_make_error_response`。

"多缓冲"指一条通道可以同时挂多块内存，比如一块 NPU 设备缓冲加一块 CPU 主机缓冲，发送端从主机内存发、接收端直接落到设备内存。代价是地址要用 `(哪块缓冲, 第几页)` 两个数定位。v0.5.6 原生通道只接受单块缓冲的三个参数，所以 `__init__` 保留了把旧参数包成单元素列表的兼容分支（:51-68）。

两个容易困惑的点：

- 本分支里直接继承 `BaseTransferChannel` 的只有 `BaseMultiBufferChannel` 一个，三个具体通道不直接碰那个冻结接口。
- `BaseTransferChannel` 把双边搬运的四个方法也定成抽象的，而昇腾的三种通道都只做单边读写。Python 要求抽象方法必须被覆盖，否则类没法实例化，所以 `BaseMultiBufferChannel` 给这四个方法写了空壳（:258-284）。`MooncakeChannel.async_batched_write` 抛异常也是同一个原因。

### Q5 删代码是 LMCache 的行为，LMCache-Ascend 也一样吗

**结论：删除只发生在 LMCache 仓库。上游 LMCache-Ascend 的 main 什么都没删；在 LMCache-Ascend 里删代码的只有我们的分支，而且是被动的。**

两个类在两个不同的仓库：

| | `BaseTransferChannel` | `BaseMultiBufferChannel` |
| :-- | :-- | :-- |
| 原来在哪 | **LMCache** 仓库，`lmcache/v1/transfer_channel/abstract.py` | **LMCache-Ascend** 仓库，`lmcache_ascend/v1/transfer_channel/base_channel.py` |
| 谁能删 | 只有 LMCache 能删，它确实删了 | LMCache 删不着；上游 LMCache-Ascend 的 main 上现在还在 |
| 本分支怎么处理 | 冻结一份拷贝到 `lmcache_v056/` | 原样保留 |

LMCache-Ascend 一直只是 import 别人家的 `BaseTransferChannel`。上游一删，这个 import 就悬空了，而我们还要用，所以拷一份进来。

`BaseMultiBufferChannel` 本来就在自己仓库里，不需要拷。但它也被波及：main 上它 import 了两个被删的 LMCache 模块，还用了 `lmcache.v1.rpc_utils` 里被 dev 去掉的两个函数（`get_zmq_context`、`get_zmq_socket`）。本分支为它改了 8 行 import，基类指向冻结拷贝，两个函数改用我们自己 `rpc_utils.py` 里抄回来的版本。

上游 LMCache-Ascend main（`bd67db0`）的现状：

- `transfer_channel/`、`storage_backend/pd/`、`p2p_backend.py`、`storage_manager.py`、进程内那套 NPU 连接器都还在，测试基线仍写着 `LMCACHE_UPSTREAM_TAG = "v0.5.6"`。
- 但它的进程内代码在 dev 上已经跑不起来：那几个文件 import 的 `lmcache.v1.config`、`v1.metadata`、`v1.storage_backend`、`v1.gpu_connector`、`v1.compute.blend`、`v1.event_manager`，在 dev 里全没了。它们只能在 v0.5.6 上工作。

所以对 LMCache-Ascend 来说，删除只发生在我们的分支里：分支切到了 LMCache dev，进程内那套代码既 import 不了，MP+PD 又用不到，就一并去掉了。`967220a` 的提交说明写的正是这个理由。

PD 后端那四个文件也 import 了四个被删的 LMCache 模块，正好是我们冻结的 `pd_backend`、`metadata`、分页分配器，外加用配置垫片替掉的 `config`。它们属于"还要用"，所以是保留加改 import，而不是删。

上游 LMCache-Ascend 以后如果也把 main 切到 dev，会面对同样的选择。

### Q6 LMCache dev 的 `v1/distributed/transfer_channel`（nixl、Mooncake TE）和我们的通道有什么关联、区别，能复用吗

**结论：有关联但不是一回事。它是 lmcache server 进程里 server↔server 共享 L1 的通道；我们是 vLLM worker 进程里 P 引擎→D 引擎的直传通道。直接拿来替换不合适，有几处可以借用。**

以下基于 dev @ `61faa902`。

关联：

- 是两条独立的线，v0.5.6 时就并存。`distributed/transfer_channel` 是 2026-06 为 MP 模式 P2P 新加的（#3712），一直在 dev 上演进：11-09 加了 RDMA write，11-10 加了额外内存区域。我们冻结的 `channel_abstract.py` 来自另一条线 `lmcache/v1/transfer_channel/`（引擎侧），dev 10-21 把它并入 inprocess 后随运行时一起删了。
- 思路相同：都是"预注册缓冲 + 单边 RDMA + ZMQ 侧信道握手"。两个 Mooncake 实现都用 `P2PHANDSHAKE` 模式、`ip:rpc_port` 作会话名、同一套 `TransferEngine` API。
- 已经有一处间接关联：我们 D 侧的 `L1QueryOracle` 调的 `p2p_lookup_and_lock` 等三个 RPC，正是 dev `P2PController` 提供的，而这个控制器就是 dev 通道的创建者。我们只拿返回值判断"在不在"，没用它返回的传输地址。

区别：

| 维度 | dev `distributed/transfer_channel` | 我们的 `transfer_channel` |
| :-- | :-- | :-- |
| 所在进程 | lmcache server（`P2PController` 创建） | vLLM worker（`AscendPDBackend` 创建） |
| 服务对象 | `P2PL2Adapter`：server 间 KV 共享 | `AscendPDBackend`：PD 直传 |
| 注册的内存 | 一块本地 DRAM L1（要求恰好一个） | 多块：NPU 设备缓冲 + 可选 CPU 缓冲，都可作源和目的 |
| 搬什么 | KV 对象，`(offset, size)` 相对单一基址 | 页，`(缓冲 uuid, 页号)` 查表换成绝对地址，长度固定 |
| API | 异步：`submit_read/write` 返回 task id，`query_status` 轮询 | 同步：`batched_write/read`；Mooncake 通道的异步读是同步兜底，异步写未实现 |
| 对端发现 | coordinator 的 `/instances`；被连一方也会被动建反向 client | 静态配置 `pd_peer_*`；应答方只记录对端信息 |
| 实例数 | 进程级单例，重复初始化报错 | 每个后端一个 |
| 后端 | `nixl`（默认）、`mooncake_te` | `hccl`、`hixl`、`mooncake` |
| Mooncake 细节 | 只从 `mooncake.engine` 导入；协议和设备取环境变量（默认 tcp / CPU）；用 `batch_transfer_async_*` | 依次尝试多个导入位置；协议和设备走参数（默认 `ascend`）；用 `batch_transfer_sync`，自适应 opcode/notify 参数 |

最本质的差别在前两行：它的内存模型是"server 的一块 host L1"，我们的 PD 需要的是"落进 D 引擎的 NPU 页"。

复用的可能：

- **直接替换我们的通道：不建议。** Mooncake 实现只注册一块缓冲，读只能读进 L1，撑不起 CPU + NPU 多缓冲的用法；换掉会丢掉 hccl/hixl 两个备选和对重打包版 Mooncake 的适配；dev 用的异步 API 在昇腾版 Mooncake 上是否可用未知。
- **可以现成借用的**：异步接口形态（以后给 Mooncake 通道补真异步时，task id、状态码映射、"完成只报一次"的写法可以照搬）；并发握手的去重、握手超时转成带提示的错误；dev 的单测写法和一个读写吞吐工具 `lmcache/tools/transfer_channel_benchmark`（那个工具只跑 host DRAM 路径）。
- **两个架构级方向（都不是代码复用）**：server 侧 PD（dev 的 `write_enabled` 让一台 server 把 KV 写进对端 server 的 L1，数据多一跳 host 内存，和我们的 store-through 功能有重叠）；反向包装（把我们的昇腾通道实现成 dev 的 `TransferChannelContext`，接口只有 8 个方法，让 dev 的 P2P L1 共享在昇腾上跑，是另一个功能）。

对串讲文档的一处修正：文档里原来写"关注 dev 的 `distributed/transfer_channel` 作为未来替代"，这句话不准确。它不是冻结通道基类的退出路径；真正的退出信号是 dev 重新提供引擎侧的 PD 传输，而 dev 里目前搜不到任何 `pd_backend`。

---

## 第二部分 自顶向下过组件

### Q7 连接器要实现哪些功能

**结论：连接器是 vLLM 唯一看得见的入口，它要回答"每个请求能省多少计算、发哪段、加载哪段、存不存"，并把这些决定变成指令交给 worker 执行。**

同一个类在两个进程里各有一半，两半不共享内存。scheduler 进程里那一半做决定，worker 进程里那一半调 `PDEngine` 干活。vLLM 只提供固定的几个钩子，PD 的所有行为都必须塞进这些钩子里。

```mermaid
flowchart TB
    V["vLLM 引擎"] --> C["连接器：拥有状态，做决定"]
    C -->|"指令：发哪段、加载哪段"| E["PDEngine：把决定变成操作"]
    E -->|"chunk key 和页"| B["PD 后端：要车位、去重、传输"]
    E -->|"槽位号"| N["NPU 连接器：搬 KV 行"]
    B --> T["传输通道：搬字节"]

    classDef a fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    classDef b fill:#DFF2E1,stroke:#2E8B57,color:#111111
    class C a
    class E,B,N,T b
```

scheduler 那一半（文件 `lmcache_ascend_mp_pd_connector.py`）：

| 功能 | 钩子（行号） | 直观地说 |
| :-- | :-- | :-- |
| 认出 PD 请求，建发货单 | `update_state_after_alloc`（:675）、`get_num_new_matched_tokens`（:807） | P 节点上的每个请求都是 PD 请求。第一次见到它，就从静态配置建发货单：发给哪台 D、它的 init 和 alloc 端口 |
| 合并查询 | `get_num_new_matched_tokens`（:801） | vLLM 问"这个请求能跳过多少 token"。上游只答 L1 的部分，这里加上 PD 到货的部分，记进账本，返回合计 |
| 等待或放弃 | 同上，`_pd_maybe_wait_for_arrival`（:921） | 到货到一半时最多等 3 秒（返回 `None` 让 vLLM 下轮再问），超时就按已有的算，缺的重算 |
| 生成下发指令 | `build_connector_meta`（:714） | P 侧：算出每个请求这一步该发的 token 区间，生成发送指令。D 侧：从账本里读出该加载的区间，生成加载指令 |
| store-through | 同上，`_pd_inject_store_through`（:1123） | D 侧把"已经确认落地的 PD 前缀"伪造成一条普通的存储指令，让上游的存储流程把它写进本节点的 L1 |
| 吸收 worker 上报 | `update_connector_output`（:739） | 更新到达 key 集合、每个请求的落地长度，把到货长度记进账本；并过滤掉会让 vLLM 崩溃的迟到通知 |
| 清理 | `request_finished`（:864） | 删掉这个请求的账本、发货单和各种集合 |

worker 那一半：

| 功能 | 钩子（行号） | 直观地说 |
| :-- | :-- | :-- |
| 装配 | `register_kv_caches`（:307） | vLLM 交来 KV 张量时，装配 `PDEngine`，并给 D 侧挂上 L1 探针 |
| 发送 | `wait_for_save`（:398） | 先跑上游的 L1 存储，再逐条执行发送指令。`pd_only` 策略下临时摘掉 PD 请求的 L1 存储 |
| 观察到达 | `start_load_kv`（:468） | 问 `PDEngine`"哪些 chunk 新到了、哪些被释放了"，算出每个请求到货了多长 |
| 加载 | 同上 | 逐条执行加载指令，失败的块记下来 |
| 上报 | `get_finished`（:581）、`get_block_ids_with_load_errors`（:626）、`build_connector_worker_meta`（:633） | 把加载完成的请求和加载失败的块报给 vLLM，把观察到的东西打包成 `MPPDWorkerMetadata` 交给 scheduler |
| 关闭 | `shutdown`（:665） | 关掉 `PDEngine` |

两半怎么通信：下行靠 scheduler 把指令挂在每一步的 connector metadata 上，vLLM 带给 worker；上行靠 worker 的 `MPPDWorkerMetadata`，vLLM 带回 scheduler，进 `update_connector_output`。

它给自己定的硬规则，不做就会出错：

| 规则 | 位置 | 不做会怎样 |
| :-- | :-- | :-- |
| `finished_recving` 只能报给还在等的请求 | worker 侧 :545、scheduler 侧 :753 | vLLM 断言失败，引擎直接退出 |
| PD 加载下发过的请求被重置后，不再报外部命中 | :816-835 | 请求永远等不到第二次通知，死锁 |
| store-through 只在请求真正被调度的那一步注入 | :1179-1183 | 水位线前移了但存储没发出去，那段数据永远丢失 |
| store-through 只存完整的服务器 chunk | :1191-1197 | 违反上游"已存 token 数必须是 chunk 整数倍"的约定 |
| PD chunk 必须整除 server chunk | 初始化时 :236-245 | 账本的分段和 L1 查询的边界对不上 |
| 多组模型关闭 alloc 时的 L1 去重 | :335-351 | 探针只看主组，可能把别的组落下 |

它不做的：L1 腿的全部能力（继承上游 `LMCacheMPConnector`）；把区间和块表变成具体的搬运（`PDEngine`）；要车位、去重、传输（后端和通道）；分段怎么算（`RequestLedger`）。连接器自己的 1346 行里，大部分是状态维护和这些硬规则，真正"干活"的调用只有 `execute_send` 和 `execute_pd_load` 两处。

三层的分工可以这么记：**连接器拥有状态、做决定；`PDEngine` 把决定变成操作；后端执行操作。**

### Q8 `wait_for_save` 每一行什么意思

**结论：它是 vLLM 每步 forward 结束时调的钩子，做四件事：摘掉不需要的 L1 存储、跑上游的 L1 存储、放回去、执行 PD 发送指令。**

调用时机：vLLM 在 worker 里每一步 forward 结束时调一次（上游注释："called as the forward context exits"）。这时这一步算出来的 KV 已经在分页池里、而且还没被覆盖，所以它是"存 L1"和"PD 发货"共同的时机。

```python
def wait_for_save(self):                                   # :398
    self._pd_maybe_suppress_l1_stores()                    # :399
    try:                                                   # :400
        super().wait_for_save()                            # :401
    finally:                                               # :402
        self._pd_restore_l1_stores()                       # :403
    if self._pd_engine is None or self._pd_kv_caches is None:  # :404
        return                                             # :405
    self._pd_execute_send_instructions(self._get_connector_metadata())  # :406
```

**:399** `self._pd_maybe_suppress_l1_stores()`：在上游跑之前，先决定要不要把一部分 L1 存储指令从这一步的 metadata 里摘掉。只在一种情况下动手：本节点是 P 侧，且 `pd_save_policy` 是 `pd_only`。这时凡是这一步有 PD 发送指令的请求，它们的 STORE 指令都被摘掉，意思是"这段 KV 走 PD 发给 D 就行，不用再往本节点 L1 存一份"。摘下来的原列表存在 `_pd_suppressed_requests` 里。

**:400-401** `try: super().wait_for_save()`：调上游的实现（dev `lmcache_mp_connector.py:1165`）。它扫描 `metadata.requests`，挑出方向为 STORE 的条目（此刻已经不含被摘掉的那部分），打包成一个批次交给 worker adapter，由后者把 KV 从分页池取出、写进 lmcache server。

**:402-403** `finally: self._pd_restore_l1_stores()`：不管上游成功还是抛异常，都把 `metadata.requests` 换回原来的列表。这样"摘掉"的作用范围只限于 :401 那一次调用，之后同一步里其他读 `metadata.requests` 的代码（比如 `start_load_kv`）看到的仍是完整列表。

**:404-405** 两个守卫，任一成立就返回。`_pd_engine is None`：PD 没配置，或者这个实例不是 worker 侧的，此时它就是一个普通的 `LMCacheMPConnector`。`_pd_kv_caches is None`：引擎建了，但 `register_kv_caches` 还没被调过，没东西可发。D 侧不会被拦住，但也不会出错：scheduler 只给 P 侧的 metadata 挂发送指令，D 侧的 `pd_send_instructions` 是空的，下一行的循环自然什么都不做。

**:406** `self._pd_execute_send_instructions(self._get_connector_metadata())`：`_get_connector_metadata()` 是上游的取值函数，返回 vLLM 为这一步绑定的 metadata，里面有 scheduler 那一半挂上的发送指令。然后逐条执行 `PDEngine.execute_send(指令, KV 张量)`。每条指令单独 `try/except`（:408-420）：发送失败只打日志，不让 worker 崩；D 侧等不到这段，3 秒有界等待到期后会自己重算。

两个细节：

- **PD 发货放在 L1 存储之后**，两者都只读分页池，先后不影响正确性。放在同一步的末尾是因为 scheduler 生成发送指令时依据的是"到这一步为止已经算好的 token 数"，这个时刻分页池里的内容恰好覆盖指令的范围；再往后 vLLM 就可能回收或覆盖这些块。
- **这个函数是同步的**，上游的 L1 存储要先完成，PD 发货里的要车位和写页也是阻塞的。入口代理等 prefill 腿返回才发 decode 请求，靠的正是这一点：函数返回时 KV 一定已经写进 D 的接收缓冲。

### Q9 `RequestLedger` 的 `update_coverage` 和 `_resolve_segments` 是干嘛的，外部谁调用

**结论：两个函数是一对，`update_coverage` 是记账，`_resolve_segments` 是算账。前者有三处外部调用，全在连接器的 scheduler 侧；后者是私有方法，没有外部调用者。**

`update_coverage`（`ledger.py:94`）：把三个数存下来，负数截成 0，然后调一次算账。三个数的含义相同，都是"从第 0 个 token 算起，这类来源能覆盖到第几个"：

| 字段 | 含义 | 谁量出来的 |
| :-- | :-- | :-- |
| `apc_tokens` | vLLM 自己的前缀缓存覆盖到哪 | vLLM 传进来的 `num_computed_tokens` |
| `l1_tokens` | 本节点 lmcache server 命中到哪 | 上游连接器的请求跟踪器 |
| `pd_tokens` | P 节点直传到货到哪 | worker 上报，或 scheduler 走到达集合算出来 |

每次调用都是整张图从头重算，不留增量状态。

`_resolve_segments`（`ledger.py:112`）：三个数互相重叠（APC 命中的那段，L1 通常也命中），这个函数把重叠压平，规则是每个 token 归最便宜的来源，优先级 APC > L1 > PD_IN。详见 Q10。

`update_coverage` 在生产代码里的三处调用，区别在于"调用时手里掌握了几个数"：

| 调用处 | 行号 | 传什么 | 什么时候 |
| :-- | :-- | :-- | :-- |
| `get_num_new_matched_tokens` | `connector.py:850` | 三个数全是新的 | vLLM 来问"这个请求能省多少计算"，此时 L1 查询已出结果、PD 到达也已走完 |
| `update_connector_output` | `connector.py:792` | 只更新 `pd_tokens`，另外两个保持原值 | worker 上报了新的到货长度 |
| `_sync_ledger_from_tracker` | `connector.py:1341` | 更新 `apc` 和 `l1`，`pd_tokens` 保持原值 | 查询还没出结果的提前返回路径：PD 没配置、L1 还在查、部分到货在等、请求被重置 |

第三处的那个函数本身也是被 `get_num_new_matched_tokens` 调的（:814、:834、:848）。真正决定调度的是第一处：它紧接着读 `external_tokens` 返回给 vLLM。

算出来的分段被 `_pd_build_load_instructions`（`connector.py:1287`）使用：取来源为 PD_IN 的分段，首段的起点到末段的终点就是加载指令的范围。`external_tokens` 不走分段，直接用原始的三个数算：`max(L1, PD) − APC`。

### Q10 `_resolve_segments` 的输入、流程和输出

**结论：没有参数，也没有返回值。输入是对象上的三个字段，输出是对象上的 `segments` 字段。**

输入：`self.apc_tokens`、`self.l1_tokens`、`self.pd_tokens`，单位都是"从第 0 个 token 起的累计长度"，不是区间。它们互相重叠是正常的。

输出：`self.segments`，一个 `Segment` 列表，每个有 `start`、`end`、`source`，区间左闭右开。列表按 `start` 升序、互不重叠、相邻首尾相接，只覆盖到三个数里最大的那个为止。原来的列表被整个替换。

流程五步：

1. **列出三个长度**（:122），排成 `(长度, 来源)` 的三元组。
2. **定优先级**（:129），固定的顺序：APC、L1、PD_IN，便宜的在前。
3. **写判定函数 `owner(pos)`**（:132），问"第 `pos` 个 token 归谁"：按优先级顺序，找第一个长度大于 `pos` 的来源。都不覆盖返回 `None`。
4. **取断点**（:138），三个数里大于 0 的，去重后排序。断点是"归属可能发生变化"的唯一位置，所以相邻断点之间归属一定不变，问左端点就够了。
5. **逐段走**（:141-150），从 0 开始，对每个相邻断点区间 `[prev, bp)` 调 `owner(prev)`；有归属就生成一段；如果归属和上一段相同且首尾相接，就把上一段拉长，不新建。

例一，`apc=128, l1=512, pd=768`，断点是 128、512、768：

| 轮次 | 区间 | `owner(左端点)` | 结果 |
| :-- | :-- | :-- | :-- |
| 1 | `[0,128)` | APC（0 < 128） | `[0,128) APC` |
| 2 | `[128,512)` | L1（128 不小于 128，跳过 APC；128 < 512） | 加 `[128,512) L1` |
| 3 | `[512,768)` | PD_IN（前两个都不覆盖；512 < 768） | 加 `[512,768) PD_IN` |

```text
0        128              512              768
|  APC   |       L1       |     PD_IN     |
```

例二，`apc=600, l1=512, pd=768`，断点是 512、600、768：

| 轮次 | 区间 | `owner(左端点)` | 结果 |
| :-- | :-- | :-- | :-- |
| 1 | `[0,512)` | APC | `[0,512) APC` |
| 2 | `[512,600)` | APC（512 < 600） | **合并**，变成 `[0,600) APC` |
| 3 | `[600,768)` | PD_IN | 加 `[600,768) PD_IN` |

```text
0                         600              768
|          APC            |     PD_IN     |
```

例二走了三个区间，最后只有两段。合并那一步就是为了这种情况：L1 的 512 个 token 被 APC 全盖住了，不给它留位置。

边界情况：

| 输入 | 输出 |
| :-- | :-- |
| 三个数全是 0 | 空列表 |
| 两个数相等，如 `apc=512, l1=512, pd=768` | 断点里 512 只出现一次；`[0,512) APC`、`[512,768) PD_IN`，L1 什么都没分到 |
| PD 比 L1 短，如 `apc=128, l1=768, pd=512` | `[0,128) APC`、`[128,768) L1`，PD_IN 什么都没分到 |
| 有负数 | 取断点时被 `> 0` 过滤掉，`owner` 里也永远不命中，等价于 0 |

### Q11 `PDEngine` 本身实现什么功能，只是调用那三个组件吗

**结论：不只是调用。它自己有四块实打实的逻辑：把工单翻译成具体操作、处理混合模型的状态页规则、对齐"我们的组"和"vLLM 的组"、记账。那三个组件是它手里的工具。**

| 组件 | 回答的问题 | 性质 |
| :-- | :-- | :-- |
| `KVGroupGeometry` | 每组数据多大、什么形状 | 一张尺寸表，纯数据 |
| `VLLMPagedMemNPUConnectorV2` | 给定一批槽位号，把 KV 行在分页池和连续页之间搬 | 一个核函数的封装，搬"行" |
| `AscendPDBackend` | 给定 key 和页，完成要车位、去重、传输、释放 | 发货协议 |
| `PDEngine` | 把一条工单（token 区间 + 块表）翻译成上面这些调用，并处理特殊规则 | 工长 |

`PDEngine` 自己实现的（文件 `pd_engine.py`）：

| 逻辑 | 位置 | 干什么 |
| :-- | :-- | :-- |
| 工单翻译（P 侧） | `execute_send`（:703） | 从 token 区间推出 chunk key；从块表算出每个 token 的槽位号；分配页（混合模型按组拼形状、尾部 chunk 收窄）；先 gather 注意力、最后取状态；交给后端发货；在 `finally` 里放开页 |
| 工单翻译（D 侧） | `execute_pd_load`（:1162） | 逐个 chunk 查找并钉住；记下连续落地到哪（`landed_end`）和哪些块失败；scatter 进分页池；解开钉；把已落地的页从仓库释放 |
| 组与组的对应 | `_resolve_group_layout`（:860） | 几何量出来的组序和 vLLM 自己的组序可能不一样。按层名匹配，找到每组该用哪份块表；状态组用它自己的 tokens-per-block，拿不到就报错 |
| 组合页的字节布局 | `_group_tensor_view`（:967）、`_gather_multi_attn`（:976）、`_scatter_multi_attn`（:1025） | 多个注意力组拼在一页里时，算每组在页内的偏移，逐组各起一次核 |
| 状态页的规则 | `_gather_state_pages`（:1065）、`_scatter_state_pages`（:1368），以及 :1230、:1310 的两处判断 | 只取最后边界的；块号用状态组自己的步长算；恢复点落在空块上就整条作废；中间有洞就不写状态 |
| 装配和配置翻译 | `_build_config_shim`（:484）、`assemble`（:532） | 把 `kv_connector_extra_config` 翻译成后端认的属性；量尺寸、查约束、建后端和连接器 |
| 到达记账 | `drain_arrived_keys`（:1138） | 用差分算出"哪些 chunk 新到了、哪些被释放了" |
| 同文件里的独立组件 | `L1QueryOracle`（:259）、`build_pd_chunk_db`（:216）、4 个数据类（:77） | 探针、唯一的 key 推导入口、连接器用的工单类型 |

一条工单进来，它做了什么。工单 `PDSendInstruction(req_id, token_ids, block_ids=[…], start=1536, end=2048)`，假设 chunk 是 256，块大小是 128：

| 步骤 | 做什么 | 谁干的 |
| :-- | :-- | :-- |
| 1 | 算出这段覆盖两个 chunk：`[1536,1792)`、`[1792,2048)`，推出两个 key | PDEngine（调 `token_db`） |
| 2 | 申请两页 | PDEngine → 后端的分配器 |
| 3 | 对位置 0 到 2047 逐个算槽位号：`块号 × 128 + 块内偏移` | **PDEngine 自己算** |
| 4 | 把这两段 token 的 KV 行从分页池 gather 进两页 | PDEngine → NPU 连接器 |
| 5 | （混合模型才有）把状态页拷进最后一页的尾部 | **PDEngine 自己写** |
| 6 | 发货 | PDEngine → 后端 |
| 7 | 放开两页 | PDEngine |

第 3、5 步没有任何组件可以代劳。连接器只认"一批槽位号"，它不知道块表是什么；状态页的规则也不在任何别的文件里。D 侧是对称的：逐个 key 查找、算槽位号、scatter、按"连续落地到哪"决定状态页写不写、释放。

规模：`PDEngine` 类本身约 1030 行。收发两个函数合计约 360 行，装配和配置约 330 行，组对应、字节布局、状态页这些辅助约 200 行，其余是记账和生命周期。

### Q12 PD 后端实现了什么

**结论：通道只会"把字节从 A 搬到 B"，PD 后端负责把它变成"一次可靠的发货"。**

一个类比：卡车是传输通道，调度室是 PD 后端，车位是接收缓冲里的一页，仓库账本是 `AscendPDBackend.data` 字典（chunk key → 页），发货前的电话是 ZMQ 上的 alloc 请求和应答。

三个类各管什么：

| 类 | 角色 | 文件 |
| :-- | :-- | :-- |
| `AscendPDSenderMixin` | 发货方（P 侧）：打电话要车位、发货、被拒收怎么办、什么时候放开货物 | `sender_mixin.py` |
| `AscendPDReceiverMixin` | 收货方（D 侧）：接电话、腾车位、查重、登记入库 | `receiver_mixin.py` |
| `AscendPDBackend` | 两边公用：车位本身（分配器）、仓库账本、按键查找和释放 | `backend.py` |

一次发货的七步（push 模式，P 侧发 3 个 chunk）：

**① 先看这家是不是正在拒收**（`batched_submit_put_task`，`sender_mixin.py:393`）。每个对端有一个熔断计时器，上次它说"没车位"之后的 2 秒内直接跳过。

**② 第一次合作先互相认识**（`_ensure_peer_connection`，:256）。让通道完成握手（换地址簿），再建一条专门用来打电话要车位的 ZMQ 线路，之后一直复用。

**③ 把货物钉住**（:469）。每个 chunk 的引用计数加一，发货期间不能被回收。

**④ 打电话要车位**（`_remote_allocate`，:311）。发一个 `AscendAllocRequest`，内容是 3 个 chunk 的 key、形状、完整的 prompt token。对面接电话的是接收端的后台线程（`_mem_alloc_loop`，`receiver_mixin.py:516`），它做四件事（`_allocate_and_put`，:176）：查仓库（`_partition_keys`，`backend.py:409`）；查 L1（`_l1_covered_key_indexes`，:121，见 Q13）；腾车位（`allocate_with_retry`，:214）；先登记（`put`，:247）。回给 P 的是 `AscendAllocResponse`。

**⑤ 看回电**（:493-525）。没车位就放开货物、启动熔断；一部分已有就放开这部分；正常就只发剩下的。

**⑥ 发货**（:535）。到这里才用上通道 `batched_write`。

**⑦ 放开货物**（:540）。引用计数减一。

三道保险，都在发货方：

| 风险 | 机制 | 位置 |
| :-- | :-- | :-- |
| 对面没车位 | 熔断：2 秒内不再往这家发 | `sender_mixin.py:412-439` |
| 对面死了，电话没人接 | 10 秒超时，当作拒收处理；电话线作废，下次重建 | :311、:446 |
| 对面收得慢，把我的货都占着（仅 pull 模式） | 钉住的页数超过水位线就暂停发货；收不到回执的货 6 分钟后强制放开 | :193、:164 |

车位的生死：入库是在打电话时登记（货还在路上）；出库是 PD 引擎把这一页加载进 vLLM 的分页池之后调 `release`（`backend.py:442`）；来了新货没车位时，把账本上最老的、已经到货却一直没人取的 chunk 逐出去（`_evict_oldest_landed`，:336）。

pull 模式的差别：发货方不送，改成让收货方自己来取。发货方先登广告（`PullReadyNotif`），收货方自己来读，读完发回执（`PullDoneSignal`），发货方收到回执才放开货物。

两个设计点：

- **为什么先登记、后到货**：回电一发出去，发货方紧接着就可能为下一批再打电话，接收端必须已经能查到上一批，否则会重复分配。这样做是安全的，因为入口代理要等 prefill 腿返回才发 decode 请求，而发货是同步的。
- **车位必须 2MB 对齐**（`initialize_allocator`，`backend.py:229`）：HCCL 和 HIXL 注册内存时要求 2MB 对齐，而 `torch.empty` 不保证。所以多申请 2MB，向上对齐取一段，用视图而不拷贝。

### Q13 `L1QueryOracle` 是什么

**结论：D 侧的一个探针。给定一段 token，问 D 节点自己的 lmcache server"这几个 chunk 是不是已经在你的 L1 里"。**

解决的问题：store-through 会把 PD 到货的 KV 存进 D 节点的 L1，于是同一个 prompt 第二次来时 D 的 L1 里其实已经有了，但 P 不知道，照旧让 D 分配页、照旧全量传。接收缓冲里原有的按 chunk key 去重挡不住这种情况，因为 chunk 落地后 staging 页就释放了。

怎么工作：`present_server_chunks(token_ids, start, end)` 返回"L1 里驻留的 server chunk 序号"，三步（`pd_engine.py:356-411`）：

1. **算 key**：用 `TokenHasher` 对 token 从 0 开始滚动哈希，拼成 `ObjectKey`，必须和 server 当初存这些 chunk 时用的 key 逐字节一致。
2. **问 server**：调上游的 `p2p_lookup_and_lock`，再轮询 `p2p_query_lookup_results`。返回列表与 key 一一对应，没命中的位置是无效地址，所以只看 `addr.is_valid()`。
3. **解锁**：命中的 key 调 `p2p_unlock_objects`，尽力而为。

两个设计：

- **复用上游 P2P 的 RPC，而不是新加接口**。这组 RPC 本来是给 server 间读 KV 用的：先 lookup 并锁住对端 L1 里的对象，RDMA 读完再解锁。上游实现里查询限定为"本地 DRAM L1、不查任何 L2、允许中间有洞"（dev `p2p_controller.py:346-355`），正好是探针要的语义。
- **任何失败都当作未命中**。没配探针、请求没带 token、RPC 超时（2 秒）、哈希配置对不上，都返回空集，P 照常全量传。

接线：

| 步骤 | 位置 | 做什么 |
| :-- | :-- | :-- |
| 建探针 | `connector.py:318-396` | 只在 D 侧 worker、`pd_alloc_check_l1` 打开（默认开）时建 |
| 注入 | `pd_engine.py:1419`、:656 | 经 `PDEngine.attach_l1_oracle` 挂到 `AscendPDBackend.l1_oracle` |
| P 侧带上下文 | `sender_mixin.py:344-391` | alloc 请求升级为 `AscendAllocRequest`，带完整 prompt 的 token 和起始位置 |
| D 侧调用 | `receiver_mixin.py:121-174` | alloc 线程处理请求时调探针，命中的序号并入 `already_sent_indexes` |
| P 侧生效 | `sender_mixin.py:509-525` | 跳过 already-sent 的对象，不 gather 不传 |

P 侧必须把完整 token 发过来，是因为 server 认 chunk 靠的是从 token 0 起的滚动哈希。

边界和代价：

- **粒度约束**：探针按 server chunk 回答，PD chunk 必须整除 server chunk（`connector.py:235-245`）。
- **多组模型下自动关闭**：探针只看主组的驻留情况，而组合对象带着所有组的数据（`connector.py:335-351`）。
- **锁是即时的**：探针拿到答案就解锁了，而调度器那边的 L1 查询要等 decode 请求到了才做。两次之间如果 chunk 被淘汰，D 会重算这一段，结果仍然正确。
- **每次 alloc 多一次 server 往返**。

### Q14 `L1QueryOracle` 在"七步"中的哪一步

**结论：第 ④ 步，而且是收货方那边的"查 L1"那一项。其他六步都不碰它。**

```text
P 侧：_remote_allocate ── AscendAllocRequest ──▶ D 侧后台线程
                                                  _mem_alloc_loop        receiver_mixin.py:516
                                                    _allocate_and_put      :176
                                                      ① _partition_keys            查仓库：是不是已经收过了
                                                      ② _l1_covered_key_indexes    :121  ← L1QueryOracle 在这里
                                                          oracle.present_server_chunks   pd_engine.py:337
                                                      ③ allocate_with_retry        腾车位
                                                      ④ put                        登记
```

为什么放在这里：必须在腾车位之前，L1 里已有的 chunk 不需要再占一页；必须在回电话之前，查到的结果要并进回电里的"已有"列表（:192-197），P 侧在第 ⑤ 步看到"已有"就不会发这部分；必须在收货方，探针问的是 D 节点自己的 lmcache server，只有 D 侧有到它的连接。

pull 模式下位置和作用一致，只是函数名不同：`_handle_pull_eager`（:295）和 `_handle_pull_delay`（:404）各调一次 `_l1_covered_key_indexes`。

### Q15 `KVGroupGeometry` 是干嘛的

**结论："一个 KV 组长什么样"的描述。PD 传输按组决定搬多少字节、什么形状，它就是那个依据。**

为什么需要：以前 PD 腿假设整个模型只有一种 KV 形状，直接从模型配置算 `(层数, 2, chunk 大小, KV 头数, 头维度)`。这个假设在两类模型上不成立：混合模型（如 Qwen3.8）的注意力层存每个 token 的 K、V，线性层只存一份状态快照；MLA/DSA 模型（DeepSeek 系列）每层是好几个平面组成的元组，宽度和 dtype 都可能不一样。而 PD 传输的单位是"一页"，一页要装下所有组的切片，所以必须先知道每组多大、什么形状。

它是个纯数据的类（`group_geometry.py:51-71`），没有行为：

| 字段 | 含义 |
| :-- | :-- |
| `layer_indices`、`layer_names` | 这个组包含哪些层 |
| `shape`、`dtype` | 存储形状和类型 |
| `recurrent` | 是不是线性层的状态组 |
| `mla` | 是不是 MLA 平面组 |
| `page_size_bytes` | 状态组每页的字节数 |

怎么产生：`build_group_geometries(kv_caches, kv_dtype, chunk_size)`（:306-419）只看 vLLM 注册的张量本身（形状、步长、是否共用存储），不看模型配置。每个条目依次尝试归入三类：

| 类别 | 识别依据 | 得到的形状 |
| :-- | :-- | :-- |
| 注意力组 | `(k, v)` 对，或 `[2, 块数, 块大小, H, D]`，或 `[块数, 块大小, H, D]`；按 `(H, D)` 分桶 | `(层数, 2, chunk, H, D)` |
| MLA 组 | 宽度或 dtype 不同的平面元组；按字节求和展平 | `(层数, 1, chunk, 1, 展平宽度)` |
| 状态组 | `[num_blocks, 1, 1, C]` 的 int8 页，或共页的状态列表 | `(层数, C)`，`uint8` |

两条原则：分不开就返回 `None`，调用方回退到旧的"按模型配置算"的路径，不猜；注意力组排在前、状态组排在后，因为后面按"第一组是注意力组"处理，而 Qwen3.8 这类模型第一层是线性层。

### Q16 `KVGroupGeometry` 要按模型重新适配吗

**结论：不用。形状不是写死的，是启动时从 vLLM 实际注册的张量上量出来的。**

换个模型时发生的三件事：

1. vLLM 把模型所有的 KV 张量交给连接器（`register_kv_caches`，`connector.py:307`），有多少层给多少层。
2. `build_group_geometries` 逐个量这些张量（`group_geometry.py:350-376`），按形状分桶。注意力组的形状是 `(这组的层数, 2, chunk, H, D)`，其中"这组的层数"就是数出来的桶里有几个元素（:381-391）；状态组的页大小是从张量的步长或字节数算的（:286-304）。
3. 形状随 alloc 请求发给对端（`AscendAllocRequest.shapes/dtypes`），对端不需要认识这个模型。

所以注意力层从 36 变成 40、线性层从 12 变成 8，结果只是量出来的数字不一样，代码一行不用改。

适配的单位是**张量的形态**，不是模型。碰到不认识的形态才会出问题：

| 情况 | 现在的行为 |
| :-- | :-- |
| 某个条目归不进任何一类（比如 K、V 形状不同的 `(k, v)` 对） | 整个返回 `None`，退回旧的"按模型配置算"的路径。这条路只对单一注意力形态的模型是对的 |
| 状态组多于一个 | 直接报 `NotImplementedError`（`pd_engine.py:584-599`） |
| 状态页出现了第三种布局 | 能确认是状态列表但布局不认识时抛异常；不会猜 |

真正要盯的是 vLLM-Ascend 的版本。同一个模型，vLLM-Ascend 换个版本，注册出来的张量布局可能就变了。代码注释里已经记了一例：旧版给的是分开的状态切片，新版给的是整页的 int8 视图，所以两种都认（`group_geometry.py:74-91`）。新模型或新版本第一次上节点，带 `LMCACHE_ASCEND_DUMP_MAMBA=1` 启动，它会把实际注册的状态张量布局打印出来。

边界：以上是读代码得出的结论。逻辑上是通用的，24 个几何单测覆盖了各种层数和布局的组合；但分支提交时只做过静态验证和 CPU 单测，具体模型在节点上跑通没有，设计文档里写的是"bring-up 是下一道门"。

### Q17 用 Qwen3.8-27B 走一遍：几何在 PD 链路里怎么用

数字出自《Qwen3.8-27B_Hybrid_PD_立项分析.md》§3（TP=4 每卡），块大小出自仓库 `docs/mp_mode/qwen3_5.md` 里 vLLM-Ascend v0.23 那一行。

这个模型有什么：

| | 层数 | 每卡每层多大 |
| :-- | :-- | :-- |
| 全注意力层 | 16 | 1 个 KV 头 × 256 维，bf16 |
| GDN 线性层 | 48 | 一个状态页：conv 15 KB + ssm 768 KB = 783 KB |

注意力层每个 token 都要存 K、V；线性层不存每个 token，只存一份"算到这里时的状态"，大小和序列长度无关。vLLM 启动时把这 64 层的张量交给连接器，两边节点各做一次。

一页长什么样（每个 chunk 1536 个 token）：

```text
一页 ≈ 60.7 MiB，P、D 两边一样大
┌────────────────────────────┬────────────────────────────────┐
│ 注意力切片  24 MiB          │ 状态槽  36.7 MiB                │
│ (16, 2, 1536, 1, 256) bf16 │ (48, 801792) uint8              │
│ 16 层 × K和V × 1536 token  │ 48 层 × 每层一页状态             │
└────────────────────────────┴────────────────────────────────┘
```

`KVGroupGeometry` 就是这两块各自的尺寸表，一共两条。

一个 4000 token 的 prompt：

**① 量尺寸**（`build_group_geometries`，`group_geometry.py:306`）。16 个 `(k, v)` 对形状相同，归成一组：`(16, 2, 1536, 1, 256)`，bf16。48 个状态条目归成一组：每页 801792 字节，`uint8`。注意力组排到前面。

**② 按尺寸做箱子**（`AscendPDBackend.initialize_allocator`，`backend.py:220`）。两块尺寸加起来 60.7 MiB，这就是一页。

**③ 装箱**（P 侧，`execute_send`，`pd_engine.py:703`）。4000 个 token 切成三个 chunk：`[0,1536)`、`[1536,3072)`、`[3072,4000)`，每个 chunk 一页。每页前 24 MiB 由 NPU 连接器按注意力组的形状 gather（:806）。只在最后一页的末尾填状态：把 48 层当前的状态页拷进状态槽（:813），取哪一块状态用状态组自己的块大小来算块号。

**④ 发货单上写尺寸**（`AscendAllocRequest`，`sender_mixin.py:380`）。请求里带着两组的形状和 dtype。

**⑤ D 侧照单备箱**（`_allocate_and_put`，`receiver_mixin.py:176`）。从请求里读出两组尺寸，分配三页，把页号回给 P。最后一页只有 928 个 token，所以只把注意力组的 token 维收窄成 `(16, 2, 928, 1, 256)`；状态槽永远是整页（:68）。

**⑥ 拆箱**（D 侧，`execute_pd_load`，`pd_engine.py:1162`）。三页都到货后，每页前 24 MiB scatter 进注意力的分页池。因为整段连续到货，取最后一页末尾的状态页，写进 GDN 池的第 3 块（`(4000−1) // 1536 = 2`）。如果中间缺了一页：到货的注意力部分照常落，状态页不写，缺的那段交给 vLLM 重算。

尺寸表在每一步的作用：

| 步骤 | 用到尺寸表的什么 |
| :-- | :-- |
| ① | 量出两组的形状、dtype、页大小 |
| ② | 所有组加起来 = 一页多大 |
| ③ | 注意力组决定 gather 的形状；状态组决定状态槽多大、取哪一块 |
| ④⑤ | 两组的形状随请求过线，D 侧不认识模型也能分配 |
| ⑥ | 注意力组决定 scatter 的形状；状态组决定写到哪个槽位 |

### Q18 混合模型：前面几页末尾的状态槽是空的吗，为什么这么设计

**结论：没填，严格说不是"空"而是"上一轮用剩的旧字节"；照样会传给对端，但对端不读。**

三点事实：

- 页是从缓冲池里循环拿的，没人清零，里面是这一页上一轮用剩的旧字节。
- 通道按整页传，Mooncake 通道里每一项的长度固定是页大小（`mooncake_channel.py:560`）。
- D 侧只在整段连续到货时读最后一页的状态槽（`pd_engine.py:1310`）。

```text
第 1 页  [注意力 KV 1536 token][状态槽：旧字节]          传，不读
第 2 页  [注意力 KV 1536 token][状态槽：旧字节]          传，不读
第 3 页  [注意力 KV  928 token][状态槽：第 3 块的真实状态]  传，且读
```

为什么每页都要留这个槽：

- **页只能有一种尺寸。** 接收缓冲是分页分配器，启动时按"所有组加起来"算出一个页大小，整块缓冲按它切（`backend.py:220-226`）。通道寻址是"页号 × 页大小"，页大小不一样就对不上地址。最后一页需要装状态，所以每页都得按能装下状态来做。
- **一个 chunk 对应一个对象，布局统一。** 每个 chunk key 在接收端对应一页，形状列表完全相同。alloc 请求只需要带一份形状，线协议不用加"这页有没有状态"之类的标记。代码注释把这一点叫作 uniform object composition，并直接承认旧字节会跟着过去（`pd_engine.py:822`）。
- **分配的时候不知道哪页是最后一页。** 发送端先分配好所有页，再逐页填。

为什么只填最后一页：

- **前面的不能填。** 状态页是 vLLM 运行时"当前算到哪"的现场，只有最后一块还是活的。更早的块在 gather 时可能已被回收或分给别的请求，去读会读到别人的状态（`pd_engine.py:816-821`）。
- **前面的也用不上。** D 侧恢复生成的起点，永远是某条指令的最后一个边界。

这是个权衡：好处是分配器、通道、线协议都不用为混合模型改结构；代价是带宽。【读码推断】chunk 取 1536 时，线上字节最多是有效数据的 `(24+36.7)/24 ≈ 2.5` 倍，prompt 越长越接近；chunk 取代码默认的 256 时更糟，注意力切片只有 4 MiB，状态槽还是 36.7 MiB。所以混合模型的 `chunk_size` 应该设成和注意力块大小一样。

有一点串讲时要讲清楚：立项分析里"只发最后一份状态"是为了省带宽，但现在的实现只在**生成**上做到了，**传输**上并没有。

以后要省的话：配置层面把 `chunk_size` 设成和注意力块大小一样（现在就能做）；前面的页只传注意力那一段（Mooncake 通道的长度本来就是逐项给的）；状态单独放一个池（`BaseMultiBufferChannel` 支持一条通道挂多块缓冲，但后端的分配器和 alloc 应答要改）。

### Q19 `VLLMPagedMemNPUConnectorV2` 为什么需要，实现了什么

**结论：它是 vLLM 分页 KV 池与 PD 传输缓冲之间的搬运适配器。真正搬数据的是昇腾 C++ 核，这个类负责识别 KV 张量布局、准备参数、调核、管流和同步。**

两种内存布局对不上：vLLM 的 KV cache 是分页的，每层 K、V 各一张量 `[num_blocks, block_size, num_heads, head_size]`，一个 token 落在哪个 block 的哪个槽由 `slot_mapping` 决定；PD 通道搬的是整页连续内存。所以 P 侧发送前必须 gather，D 侧收到后必须 scatter。

里面实现了什么（文件 `npu_connector/npu_connectors.py`）：

| 分组 | 方法（行号） | 做什么 |
| :-- | :-- | :-- |
| 构造 | `from_metadata`（:84） | 从 `LMCacheMetadata.kv_shape` 取层数、chunk 大小、头数、头维度建实例 |
| 布局识别 | `initialize_kvcaches_ptr`（:124） | 原样保存 vLLM-Ascend 的每层 `(k, v)` 结构 |
| | `_initialize_pointers`（:145） | 用 `KVCacheFormat.detect` 判格式（MERGED / SEPARATE / MLA / DSA），建每层指针表并拷到 NPU |
| 搬运入口 | `from_gpu`（:444） | 分页池 → MemObj（P 侧发送前用） |
| | `to_gpu`（:386） | MemObj → 分页池（D 侧落地时用） |
| | `from_gpu_310p` / `to_gpu_310p`（:325 / :260） | 310P 的张量布局不同，走专门的核 |
| 批量与流 | `batched_from_gpu`（:757） | 在 store 流上依次搬，整批只在末尾同步一次，返回耗时 |
| | `batched_to_gpu`（:539） | 在 load 流上依次搬，末尾同步 |
| 代理对象 | `_remote_batched_to_gpu`（:601） | 遇到 `ProxyMemoryObj` 时用乒乓双缓冲把 RDMA 读和 scatter 重叠 |

核的语义在 `csrc/mem_kernels.cpp:31-42`：给定连续缓冲、指针表、`slot_mapping`，`direction=True` 表示分页池 → 连续缓冲，`False` 反之。

在 PD 引擎里怎么用：`PDEngine.assemble` 每个注意力组建一个实例（`pd_engine.py:670-690`）；`execute_send` 调 `batched_from_gpu`（:806）；`execute_pd_load` 调 `batched_to_gpu`（:1293）。Mamba 状态页不走它，按字节直接 `copy_`（:1094-1117）。

为什么不直接用上游的（我们冻结的 `VLLMPagedMemGPUConnectorV2` 就是上游版本）：

| | 上游 V2（冻结父类） | NPU V2 |
| :-- | :-- | :-- |
| 核 | `device_ops`，CUDA 签名 | `c_ops`，昇腾签名（含 MLA/DSA 维度） |
| 设备断言 | `assert device.type == "cuda"`（:241） | `"npu"` |
| 引擎张量 | 先经 `attempt_permute_to_contiguous_view` 归一化，元组被打平，vLLM-Ascend 的 `(k, v)` 认不出 | 原样保存，自己识别格式 |
| 格式 | 上游 dev 的格式体系 | MERGED / SEPARATE / MLA / DSA，外加 310P |
| 代理对象流水线、失败上报、批量末尾同步 | 无 | 有 |

第三行是必须覆盖父类的直接原因，`initialize_kvcaches_ptr` 的 docstring（:124-136）写的就是这件事。

### Q20 `MooncakeChannel` 主要实现了什么，有哪些流程函数

**结论：把 Mooncake 的 TransferEngine 包装成我们通道骨架的一个实现。基类已经搭好骨架，这个类只做三件事：注册内存、和对端换地址簿、按页做单边 RDMA。**

一个类比：门牌号是 Mooncake 引擎的 RPC 端点（`engine_name`，`ip:rpc_port`）；地址簿是对端每块缓冲的基址、大小、页大小（`remote_peer_buffers[peer_id]`）；寄第 N 箱就是按"页号 × 页大小"算出绝对地址。"单边"是关键：握手换好地址簿之后，传输时对端连线程都不用参与。

四个阶段（文件 `transfer_channel/mooncake_channel.py`）：

**① 出生：把内存交给 Mooncake**

| 函数 | 行号 | 干什么 |
| :-- | :-: | :-- |
| `__init__` | :242 | 收配置（协议默认 `ascend`、metadata 模式 `P2PHANDSHAKE`），建两个空字典，调基类构造 |
| `_register_buffers` | :270 | 建 `TransferEngine`，`engine.initialize(ip:端口, …)`，对每块缓冲 `register_memory`，把每页的起始地址列成表 |

`engine_name` 用的是 `engine.get_rpc_port()` 返回的实际绑定端口。

**② 认人：握手，只发生在第一次传输之前**

| 函数 | 行号 | 干什么 |
| :-- | :-: | :-- |
| `lazy_init_peer_connection` | :364 | 发送方主动：开一个临时 ZMQ REQ（10 秒超时），连对端的 init 端口，两步：换门牌号、换地址簿 |
| `_handle_init_msg` | :499 | 接收方被动：按消息类型分发，InitRequest 记下对端门牌号并回自己的，MemInfoRequest 存对端地址簿并回自己的 |
| `_connect_to_peer` / `_store_remote_mem_info` | :328 / :337 | 只是往那两个字典里各写一条。Mooncake 不需要显式 connect，目标门牌号是每次传输时当参数传的 |

**③ 干活：传数据**

| 函数 | 行号 | 干什么 |
| :-- | :-: | :-- |
| `batched_write` | :580 | push 方向：把我们的页写到对端的接收缓冲 |
| `batched_read` | :599 | pull 方向：从对端缓冲把页读回来 |
| `_build_transfer_args` | :536 | 核心翻译：查地址簿，把 `(uuid, 页号)` 翻成远端地址，把我们的 `(data_ptr, 页号)` 翻成本地地址，长度 = 页大小 × 个数 |
| `_batch_transfer_sync` | :563 | 真正调 `engine.batch_transfer_sync` |
| `async_batched_read` | :639 | 同步兜底 |
| `async_batched_write` | :618 | 直接抛 `NotImplementedError` |

**④ 退场**：`close`（:668）停线程、注销每块缓冲（`_unregister_memory` :659）。

一条真实的调用链（push 模式，P 侧发 3 页）：

```text
sender_mixin._batched_submit_put_task_push
  → _ensure_peer_connection            首次：lazy_init_peer_connection 两步握手
  → _remote_allocate                   ZMQ 要来 D 侧的 (uuid, 页号) 列表
  → transfer_channel.batched_write     mooncake_channel.py:580
      → _build_transfer_args           查两个表，算出本地/远端各 3 个地址、3 个页大小
      → _batch_transfer_sync           engine.batch_transfer_sync("D的门牌号", …, WRITE)
```

模块级的"防坑"函数，文件前 235 行全是适配，因为 canonical 的 Mooncake wheel 和部分 vllm-ascend 镜像里重打包的版本长得不一样：

| 函数 | 行号 | 防的坑 |
| :-- | :-: | :-- |
| `_load_mooncake` | :74 | API 位置不同（`mooncake.transfer_engine` vs `mooncake.engine`） |
| `_resolve_opcodes` | :172 | 读写枚举拼写不同；匹配不上就报错列出现有成员，不静默用整数兜底，因为方向搞反会直接写坏数据 |
| `_resolve_notify_arg` | :201 | 重打包版要多传一个 TransferNotify 参数 |
| `_check_status` | :122 | 不同版本把成功报成 0 / None / True |
| `_validate_transfer_timeouts` | :130 | `MC_TRANSFER_TIMEOUT` 必须大于 2 倍 `ASCEND_TRANSFER_TIMEOUT`，否则提前超时 |
| `_build_addr_list` | :232 | 建本地页地址表 |

### Q21 我们调了 Mooncake TE 哪些接口，自己实现了什么

**结论：接口面非常窄，一共 6 个方法加 2 个枚举类型，剩下的全是自己实现的。Mooncake 只负责搬字节，谁是对端、往哪搬、搬哪几页、怎么适配不同构建，全是我们的。**

```mermaid
flowchart TB
    subgraph ours["我们实现的（协调层）"]
        PD["PD 后端：alloc 协议、push 或 pull 决策、熔断背压"]
        CH["MooncakeChannel 和基类：握手线程与消息、地址簿交换、页号到地址的换算、批量语义、opcode 与 notify 适配、生命周期"]
    end
    subgraph te["只下沉到 Mooncake 的部分"]
        E1["TransferEngine 和 initialize 和 get_rpc_port"]
        E2["register_memory 和 unregister_memory"]
        E3["batch_transfer_sync：目标、本地地址、远端地址、长度、方向"]
    end
    PD --> CH
    CH --> E1
    CH --> E2
    CH --> E3

    classDef a fill:#DCEBFA,stroke:#1F6FB2,color:#111111
    classDef b fill:#E8E8E8,stroke:#777777,color:#111111,stroke-dasharray: 4 3
    class PD,CH a
    class E1,E2,E3 b
```

我们调用的 Mooncake 接口：

| 阶段 | 接口 | 调用处 | 作用 |
| :-- | :-- | :-- | :-- |
| 建立 | `mooncake.TransferEngine()` | `mooncake_channel.py:276` | 建引擎实例 |
| 建立 | `engine.initialize(ip:端口, "P2PHANDSHAKE", "ascend", 设备名)` | :279 | 启动引擎。`P2PHANDSHAKE` 意味着不需要外部元数据服务，对端用名字直接寻址 |
| 建立 | `engine.get_rpc_port()` | :288 | 拿实际绑定的 RPC 端口，拼成 `engine_name` |
| 建立 | `engine.register_memory(基址, 大小)` | :300 | 把每块缓冲注册给它 |
| 传输 | `engine.batch_transfer_sync(目标, 本地地址[], 远端地址[], 长度[], 方向)` | :578 | 唯一的数据面调用 |
| 拆除 | `engine.unregister_memory(基址[, 长度])` | :659 | 注销缓冲，两种签名都要试 |

只读不调的类型：`TransferOpcode`（取 WRITE/READ 成员，:172）、`TransferNotify`（重打包版要当第六个参数传的空操作对象，:201）。`MC_TRANSFER_TIMEOUT`、`ASCEND_TRANSFER_TIMEOUT` 两个环境变量是 Mooncake 自己读的，我们只校验大小关系。

一个反差：dev 上游的 Mooncake 通道调的是异步接口（`batch_transfer_async_write/read` 加 `transfer_check_status` 轮询），我们只用同步这一套。

我们自己实现的，按重要性排：

| 自研的东西 | 在哪 | 解决什么 |
| :-- | :-- | :-- |
| 对端发现和握手 | `lazy_init_peer_connection`（:364）+ 基类 `_init_loop` + `_handle_init_msg`（:499） | Mooncake 在 P2PHANDSHAKE 模式下只知道"目标叫什么名字能传"，不知道对端叫什么。我们用 ZMQ 侧信道做两步握手 |
| 握手消息 | `mooncake_protocol.py` 5 个结构体 | 握手用的报文格式 |
| 地址簿 | `remote_peer_buffers`、`PeerBufferInfo`（`buffer_config.py`） | 对端得知道我们每块缓冲的基址、大小、页大小才能被写。`register_memory` 只是本进程本地的事 |
| 页级寻址的换算 | `_build_transfer_args`（:536）、`resolve_local_addr`、`RemotePeerBufferList.resolve_addr` | 把"第几页"翻译成绝对地址。"一个 MemoryObj 就是一页"这个语义完全是我们的 |
| 批量接口的适配层 | `batched_write` / `batched_read`（:580 / :599） | 上层给的是"一组 MemoryObj 加一个 transfer_spec 字典"，我们翻译成四个平行列表 |
| 构建差异适配 | `_load_mooncake`、`_resolve_opcodes`、`_resolve_notify_arg`、`_check_status` | API 位置、枚举拼写、参数个数、返回值表示 |
| 生命周期 | `__init__`、`close`（:668）、状态锁、线程 | 什么时候注册、什么时候注销、线程怎么收 |
| 异步的占位和兜底 | `async_batched_read`（:639）、`async_batched_write`（:618） | 读用同步兜底；写直接抛异常 |
| 超时校验 | `_validate_transfer_timeouts`（:130） | 两个环境变量配反了会提前超时，启动时告警 |

还有一个边界要说清："写哪几页"也不是 Mooncake 的事，甚至不是这个通道的事。是 PD 后端先用 alloc 请求问 D 侧"给我留 3 页"，D 回 `(uuid, 页号)` 列表，通道拿到这个 transfer_spec 才知道远端地址。

一次真实调用的样子，P 侧写 3 个 36 MB 的页：

```python
# 我们准备好这些（全部是我们自己的代码算出来的）：
target  = "10.50.85.45:23456"                              # 对端 engine_name，握手时换来的
local   = [0x7f8a1000000, 0x7f8a1240000, 0x7f8a1480000]    # 本端 3 个页地址
remote  = [0x5a321400000, 0x5a321640000, 0x5a321880000]    # 对端页地址 = 基址 + 页号 × 36MB
lengths = [37748736, 37748736, 37748736]

# 唯一交给 Mooncake 的这一行：
engine.batch_transfer_sync(target, local, remote, lengths, WRITE)
```

这个边界为什么值得知道：换传输库的成本低，数据面只有一个同步调用，HCCL 和 HIXL 两个兄弟通道也是同样的骨架；所有适配集中在一个文件，不同构建的 Mooncake 差异全关在 `mooncake_channel.py` 前 235 行里。

---

## 附录 A　串讲文档在这一轮的修改记录

| 改动 | 说明 |
| :-- | :-- |
| 图 3 加一条虚线 | vLLM → `LMCacheMPConnector` 也画"动态加载"，表示它和我们的连接器是并列的两个入口 |
| 图 3 去掉术语和多重性 | 删掉 `0..1`、`0..*` 等数字，改成中文说明；副标题从"门面""外部基类"改成说功能；空心菱形统一成实心 |
| 配色调整 | 先紫改红，再按"合成同一种绿"调整；最终把所有来自 IP 线的类统一成灰虚线框（见下一条） |
| §3.9 重写 | 标题改为"IP 线死代码：要不是 PD 腿用到，早该删了"；新增图 12（IP 线的去向）、三种去向对照表、21 个该删没删的文件清单；原图 12–19 顺延为 13–20 |
| 配色定稿 | 🔵 本分支新增　🟢 上游还在维护、我们没动　⬜ 灰虚线框 = IP 线死代码（冻结拷贝、接管、应删都在内），加红边的表示本分支改过 |
| 渲染校验 | 20 张图在 Mermaid v10 和 v11 下逐张验证通过 |

## 附录 B　没法在这台机器上确认的事

| 事项 | 状态 |
| :-- | :-- |
| 单元测试结果 | 本机 Windows 没装 lmcache，测试在收集阶段就失败，需要在节点上跑 `pytest tests/v1/test_mp_pd_modules.py tests/v1/test_pd_group_geometry.py -v` |
| 具体模型在节点上是否跑通 | 设计文档写的是提交时只做了静态验证，bring-up 是下一道门 |
| 混合模型状态槽的死字节在线上的实际占比 | 【读码推断】，可用传输日志对比过线字节数和 token 数来核实 |
| 发送端 init 侧信道的绑定地址 | 【读码推断】可能有误，见串讲文档 §7.3 |
| 死代码审计 | 静态估算，删之前逐个确认 |
