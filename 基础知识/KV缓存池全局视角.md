# KV缓存池全局视角

AscendStore / MemCache / MemFabric 三者介绍，以及它们与 LMCache-Ascend 分支（mp-pd-dev）的对应关系。

> 整理日期：2026-12-02。来源：vLLM-Ascend 最新文档“KV 缓存池（Ascend Store）”、昇腾社区技术文章（2026-03-11）、MemFabric 与 MemCache 的 README。这些项目迭代很快，部署前以当时的官方文档为准。

------

一句话：三者是自下而上的三层。MemFabric 把多机的内存池化成一块，MemCache 在它之上做成 KV 存储引擎，AscendStore 是 vLLM-Ascend 里把它们接进推理流程的连接器。

| 层 | 组件 | 一句话定位 | 开源时间 / 位置 |
| :-- | :-- | :-- | :-- |
| 上 | AscendStore（`AscendStoreConnector`） | vLLM-Ascend 的 KV 缓存池连接器，自 vLLM-Ascend v0.23.0 起提供 | vllm-project/vllm-ascend |
| 中 | MemCache（`memcache-hybrid`） | 面向推理场景的分布式 KVCache 存储引擎 | 2025-11 开源，gitcode.com/Ascend/memcache |
| 下 | MemFabric（`memfabric-hybrid`） | 内存池化底座，跨机跨介质直接访问 | 2025-11 开源，gitcode.com/Ascend/memfabric_hybrid |

```text
vLLM（vllm-ascend）
  └─ AscendStoreConnector ────── KV 缓存池连接器（也可换成 Mooncake、Yuanrong 后端）
       └─ MemCache ───────────── 对象式 put / get / exist / remove，MetaService + LocalService
            └─ MemFabric ─────── 全局虚拟地址，xcopy，OneCopy 跨机跨介质
                 └─ 硬件 ─────── A3 超节点 Device UB；A2 Device RoCE；鲲鹏 Host RoCE / Host UB
```

名称澄清：这里的 MemCache 是华为的开源项目，和老牌内存缓存软件 memcached 没有关系。

------

## 一、MemFabric：把多机的内存池化成一块

**做什么**：把多个节点的 DRAM 和 NPU 的 HBM 统一编址，形成全局虚拟地址（GVA），再提供接近 `memcpy` 的"内存语义"拷贝接口。

GVA 的三个特点：是一个 64 位整数；所有进程的起始地址一致；所有进程按同样的线性布局排布。

**核心价值**：跨机、跨介质直接访问，数据不经过本机内存中转，文档里称为 OneCopy。典型路径：

| 路径 | 含义 |
| :-- | :-- |
| D2RH | 本机 HBM → 远端 DRAM |
| RH2D | 远端 DRAM → 本机 HBM |
| RH2H | 远端 DRAM → 本机 DRAM |
| D2D / D2H / H2D | 本机内的设备和主机之间 |

**四个模块**：

| 模块 | 职责 |
| :-- | :-- |
| Global Memory Management | 全局地址编排、页表映射策略，通过驱动注入页表 |
| Data Operation | xcopy 的实现，驱动 DMA 或直接读写 |
| Transport Management | RDMA 类路径的连接管理；走 DMA 直写或 LD/ST 时不需要 |
| API | BM API、SHM API、Trans API，分别适用不同场景 |

**硬件后端**（DRAM 池三类硬件都支持，HBM 相关的池只有设备侧链路支持）：

| 硬件 | DRAM 池 | HBM 池、HBM + DRAM 混合池 |
| :-- | :-- | :-- |
| 昇腾 A3 超节点 | Device UB 1.0、Host RoCE | 仅 Device UB 1.0 |
| 昇腾 A2 服务器 | Device RoCE、Host RoCE | 仅 Device RoCE |
| 鲲鹏服务器 / 超节点 | Host RoCE / Host UB | 不支持 |

**使用者**：MemCache、Mooncake 传输引擎、SGLang HiCache（作为第三级缓存池）、vLLM-Ascend 的 KV 缓存池；官方列出的场景还有生成式推荐缓存、强化学习参数重切分、模型参数缓存、PD 传输。

------

## 二、MemCache：建在 MemFabric 上的 KV 存储引擎

**接口**：对象式的 put / get / exist / remove，支持批量和非批量，支持多层结构的 KV 块读写；一个对象可以多副本放到不同的本地服务上，默认单副本。

**两个组件**：

| 组件 | 职责 | 形态 |
| :-- | :-- | :-- |
| MetaService | 管理整个集群内存池的分配，处理本地服务的加入和退出 | 独立进程；Python 接口或二进制启动；单点模式，或基于 K8s ClusterIP 和 Lease 的多活模式 |
| LocalService | 既是加载进应用进程的客户端库，也是内存提供者，贡献一段连续内存给池子 | 随应用进程存在，支持动态加入和移除 |

**分级存储**：vLLM 自己的前缀缓存（HBM）→ 池化的 DRAM → 可选的 SSD 缓存。由高低两个水位线触发驱逐，默认 90% 开始驱逐、80% 停止；启用 SSD 时建议设为 70 和 60。

**两个配置文件**：

| 文件 | 主要内容 |
| :-- | :-- |
| `mmc-meta.conf` | 元数据服务地址（默认端口 5000）、配置存储地址（6000）、指标地址（8000）、日志级别、驱逐水位线 |
| `mmc-local.conf` | 通信协议、每张卡贡献的 DRAM 大小（上限 1 TB，按 die 计算）、是否启用 SSD、SSD 设备路径 |

通信协议按硬件选择：A2 推荐 `device_rdma`；A3 走 HCCS 推荐 `device_sdma`（需要灵衢计算网络 1.5 以上）；Ascend 950 的 UB 用 `device_urma`，UBOE 用 `device_uboe`；同机共享内存用 `host_shm`。

**两种部署形态**：

- 同进程：vLLM 进程自己贡献内存，配置简单。
- 分离部署（仅 A3）：先用独立进程把大内存池占好，再启动 vLLM，vLLM 侧的配置把贡献大小设为 0。原因是同进程模式下 vLLM 先加载权重再初始化连接器，池子可能占不到足够内存。

**实测参考**（昇腾社区文章：300I A2 两卡、256 GB 内存池、32B 稠密模型 w8a8 量化、50% 重复率的长文本）：

| 配置 | 总命中率 | 首 token 时延（ms） |
| :-- | --: | --: |
| 前缀缓存关、MemCache 关 | 0% | 3057.8 |
| 前缀缓存开、MemCache 关 | 17% | 2807 |
| 前缀缓存开、MemCache 开 | 48.8% | 2070.8 |

容量估算的粗略方法：用 vLLM 启动日志里的“可用 KV 缓存内存”除以“可缓存 token 数”，得到每千 token 占用的内存，再乘以目标数据集的 token 总量。文章的例子约为每千 token 0.25 GB，这个数值和模型相关。

------

## 三、AscendStore：vLLM-Ascend 的 KV 缓存池连接器

**作用**：把 KV 写到外部存储后端，让多个 vLLM 实例共享和复用 KV，避免相同前缀重复计算。PD 分离和 PD 混合两种场景都支持。支持的硬件为 A2、A3 和 Ascend 950 系列。

**三种后端**：

| 后端 | 选择依据 | 依赖 |
| :-- | :-- | :-- |
| Mooncake（默认） | 需要 SSD 卸载扩容，或多租户配额管理 | Mooncake 0.3.11.post1 以上 |
| Memcache | 需要 A3 的 HCCS 高速互联降低时延，或需要逐层传输 | memfabric-hybrid 和 memcache-hybrid 1.3.0 以上 |
| Yuanrong | 需要多节点部署、远端 H2D 传输，或与 openEuler 生态集成 | openyuanrong-datasystem |

**和 PD 分离的配合**：用 vLLM 的 `MultiConnector` 同时挂两个连接器，`MooncakeConnectorV1` 负责 P 到 D 的 KV 传输，`AscendStoreConnector` 负责前缀缓存复用。PD 混合场景只挂 `AscendStoreConnector`，`kv_role` 设为 `kv_both`。

**关键参数**（放在 `kv_connector_extra_config` 里）：

| 参数 | 默认值 | 含义 |
| :-- | :-- | :-- |
| `backend` | `mooncake` | 存储后端：mooncake / memcache / yuanrong |
| `enable_lookup` | producer 和 both 为 true，consumer 为 false | 是否查询池中可复用的 KV |
| `save_decode_cache` | false | D 侧保存完整的 Decode KV 块；首次保存时补齐池中缺失的 Prefill 前缀块，Prefill 阶段传来的 KV 默认不保存 |
| `use_layerwise` | false | 逐层保存和加载；D 侧使用时需要同时打开 `save_decode_cache` |
| `load_async` | false | 是否异步加载 |
| `kv_load_failure_policy` | `fail` | 加载失败时重算（`recompute`）还是终止请求；重算暂不支持 DeepSeek V4、Qwen 3.5 等混合注意力模型 |
| `qos_priority` | 不设置 | 传输优先级 0 到 7，数值越大优先级越高 |
| `lookup_rpc_port` | 必填 | 调度器与 worker 之间本地查询的进程间通信标识 |

旧参数名 `consumer_is_to_load`、`consumer_is_to_put`、`mooncake_rpc_port` 已废弃，启动时会报错。

**流量分离**：在 A3 和 Ascend 950 上，通过环境变量 `ASCEND_GLOBAL_RESOURCE_CONFIG` 把 PD 传输流量（顶层配置，对应 `MooncakeConnectorV1`）和缓存池流量（`store` 段，对应 `AscendStoreConnector`）指定到不同的物理链路。

**观察指标**：服务日志中的 `External prefix cache hit rate` 表示缓存池命中率。

------

## 四、与 LMCache-Ascend 分支的对应关系

两边的设计思路高度一致，差别主要在宿主和组件划分。

| LMCache-Ascend 分支（mp-pd-dev） | AscendStore |
| :-- | :-- |
| 一个连接器同时承担 L1 缓存和 PD 直传 | 拆成两个连接器：`MooncakeConnectorV1` 管传输，`AscendStoreConnector` 管缓存复用 |
| store-through：D 侧把落地前缀写入 L1，只存完整的 server chunk | `save_decode_cache`：D 侧保存 Decode KV，首次保存时补齐缺失的 Prefill 前缀块 |
| PD 缺块交给 vLLM 重算 | `kv_load_failure_policy=recompute` |
| 按 chunk 整页传输 | 默认按块传输，可选 `use_layerwise` 逐层传输 |
| lmcache server 进程作为 L1 | MemCache 的 MetaService 加 LocalService，或 Mooncake Store |
| 传输通道 hccl / hixl / mooncake | MemCache 底层的 MemFabric（Device UB、Device RoCE 等）或 Mooncake 传输引擎 |

如果后续转到 vLLM-Ascend，分支里的账本合并、到达集合、store-through 这些概念可以直接拿去对照 `AscendStoreConnector` 的实现。

------

## 五、部署注意事项（来自官方文档）

- 所有节点统一设置 `PYTHONHASHSEED=0`，保证各节点对相同内容算出相同的 key。
- 内存池依赖大页内存，启动前按池子大小配置大页数量；Ascend 950 上启动前先清理残留的 1 GB 和 2 MB 大页。
- 使用 `MooncakeConnectorV1` 加 `AscendStoreConnector` 时，TCP 端口分配可能与其他组件冲突，部署前核对端口预留。
- 开启缓存池的 Mooncake Store 建议先预热：HCCS 单边连接在实例启动后延迟建立，全互联一次性开销为每个连接 4 MB 设备内存。
- v0.23.0 的 KV 缓存池已知问题见 vllm-ascend issue #12390。
- 【待确认】本团队的目标方案是否就是 AscendStore 加 Memcache 后端；LMCache-Ascend 是停止维护还是只停止新功能。

------

## 六、资料来源

- vLLM-Ascend 文档，KV 缓存池（Ascend Store）：https://docs.vllm.ai/projects/ascend/zh-cn/latest/user_guide/feature_guide/kv_cache_pool_ascend_store.html
- 昇腾社区技术文章，基于 HBM + DRAM 的 KVCache 分级缓存实践（2026-03-11）：https://www.hiascend.com/developer/techArticles/20260311-1
- MemFabric：https://gitcode.com/Ascend/memfabric_hybrid
- MemCache：https://gitcode.com/Ascend/memcache
