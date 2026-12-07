## 1. Motivation

Prefill/decode (PD) disaggregation splits inference across two instances: the prefill instance (P) computes the prompt KV cache and ships it to the decode instance (D). On Ascend, KV cache also lives in an LMCache MP server: each node runs an lmcache server that holds an L1 pool, and the engines read and write it through `LMCacheMPConnector`.

Serving PD traffic with LMCache today means composing two connectors in vLLM's `MultiConnector`: one for the P→D transfer (for example `MooncakeConnector`) and `LMCacheMPConnector` for the L1 pool. We validated this composition on two Ascend nodes and found that a request does not get the benefit of both legs (Section 2).

This RFC proposes a single connector for LMCache-Ascend that provides both. It keeps the MP connector's L1 leg unchanged and adds a direct PD transfer leg, and it coordinates the two per request with a small ledger. An implementation is on the `mp-pd-dev` branch ([PR #TBD], replacing #362). This RFC describes the design, the measurements that shaped it, and the changes we propose to make before it is ready for review.

## 2. Known gaps in the MultiConnector composition

| Gap | What we observed | Cause |
|---|---|---|
| One leg per request | A request is served by either the transfer connector or the MP connector, never by both. | `MultiConnector` assigns each request to the first child that reports a non-zero match. The other child only receives `update_state_after_alloc(request, blocks, 0)`. A prefix that is in L1 and a suffix that could be transferred cannot be combined for one request. |
| No L1 store under `MultiConnector` | With this composition the MP connector never stores, so the L1 pool stays empty. | A writer child that is not selected gets no block ids from `_process_new_requests`. Its store metadata then covers zero tokens and is dropped without an error. A minimal fix is in [BryceLYD/LMCache@mp-multiconnector-compat](https://github.com/BryceLYD/LMCache/tree/mp-multiconnector-compat) (`2faecdc4`). |
| The decoder cannot reuse transferred KV | KV that arrives over the transfer connector is used once. It is not written to the decoder's L1 pool, so the next request with the same prefix is transferred again. | The upstream MP connector never stores from a decoder (`_can_store` is producer-only), and its store range is bounded by the tokens the engine computed itself. |

A similar failure of LMCache under `MultiConnector` in PD mode is reported in [vllm-project/vllm#20609](https://github.com/vllm-project/vllm/issues/20609).

## 3. Design

### 3.1 One connector with two legs

`LMCacheAscendMPPDConnectorV1Dynamic` subclasses the upstream `LMCacheMPConnector`. Every MP hook (ZMQ lookup, retrieve, store, preemption handling) is inherited without a fork. The PD leg is added as an explicitly assembled `AscendPDBackend` (a sender mixin and a receiver mixin) instead of a storage backend registered through `CreateStorageBackends`, because in MP mode storage belongs to the lmcache server. The transfer channel is pluggable; the branch adds `MooncakeChannel` next to the existing HCCL and HIXL channels.

### 3.2 Per-request ledger

Each request owns a `RequestLedger` with three cumulative prefix coverages:

- **APC**: vLLM's own prefix cache, passed in as `num_computed_tokens`.
- **L1**: the hit length of the lookup against the node's lmcache server.
- **PD_IN**: chunks that arrived from the producer.

The ledger resolves them into disjoint segments with the fixed priority APC > L1 > PD_IN and recomputes the segments from scratch on every lookup, so no incremental state can become stale.

Example: for a 1000-token prompt with APC = 300, L1 = 500 and PD_IN = 800, the ledger yields `[0,300)` from APC, `[300,500)` from L1, `[500,800)` from PD_IN and `[800,1000)` to compute. The connector reports 500 external tokens to vLLM.

### 3.3 Transfer

Chunks are content-addressed (256 tokens by default). The producer ships chunk-aligned ranges out of its paged pool into the receiver's buffer, a region of NPU memory per TP rank that is registered with the transfer channel. The decoder then lands the arrived chunks in its paged pool with a device-to-device copy. The producer worker, the decoder worker and the decoder scheduler derive the same chunk key for the same tokens through one function. On the decoder, the scheduler learns of arrivals only from reports that the workers attach to their step outputs.

### 3.4 Decoder-side L1 reuse loop

- **Store-through.** After a PD landing, the decoder injects a STORE for the landed prefix into the upstream store flow, so that its L1 pool holds the prefix.
- **Allocation-time L1 dedup.** During the allocation handshake, the receiver asks its lmcache server which chunks it already holds and reports them, and the producer skips those chunks.

### 3.5 Hybrid models

Models that mix attention layers with MLA/DSA or recurrent layers register more than one KV group with different shapes. The transfer derives one geometry per group from the registered KV caches and carries every group's slice in one object per chunk boundary. A layout that cannot be classified falls back to the legacy single-shape path.

### 3.6 Frozen snapshot

The LMCache v0.5.6 modules that the PD code depends on are kept verbatim under `lmcache_ascend/v1/lmcache_v056/` (only import paths differ), so that the PD leg does not follow upstream refactors. The rest of the connector tracks LMCache dev; the validated pin is `61faa902`.

## 4. Validation results

**Setup.** Two Ascend nodes with 4 NPUs each, one as P and one as D, TP = 4, one lmcache server per node. Model: Qwen3-32B. PD chunk size: 256 tokens. LMCache dev at `61faa902`. Transfer mode: `lmcache_driven`. [Hardware model: to be confirmed.]

**Workload.** LMCache's `multi_round_qa` benchmark: 10 users with 8 rounds each, a 3000-token shared system prompt, a 3000-token user-history prompt, 128-token answers, 0.3 requests per second, temperature 0, cold start for every run.

**Average time to first token.**

| Configuration | Average TTFT |
|---|---|
| This connector, PD + APC only (store-through and L1 dedup off) | 0.44 s |
| `MultiConnector` (Mooncake + LMCacheMP, with the store fix) | 0.50 s |
| This connector, full | 0.61 s |
| This connector, store-through off | 0.50 s |

With the fixes in Section 6, the decoder's external prefix cache hit rate stays at 100% throughout a run.

**Where the time goes in the full configuration.** The connector can record the latency of each stage (`pd_trace`). Means over 51 requests:

| Stage | Mean |
|---|---|
| Producer: L1 lookup and queueing | 10 ms |
| Producer: waiting for the L1 retrieve (40 of 51 requests) | 133 ms |
| Producer: from first scheduling to the response (prefill, PD send, store submit) | 380 ms |
| &nbsp;&nbsp;&nbsp;&nbsp;of which PD send: gather / allocation handshake / network write | 131 / 42 / 10 ms |
| Decoder: L1 lookup (p50 8 ms, p90 75 ms) | 21 ms |
| Decoder: waiting for the KV load (L1 retrieve p50 53 ms, PD landing 6 ms) | 80 ms |
| Decoder: first decode step | 39 ms |
| HTTP and front end, both legs | 98 ms |
| Total, as seen by the proxy | 736 ms |

Two findings follow from these numbers:

1. **On the decoder, reading a prefix from L1 is slower than using the chunks that arrived over PD, and it is on the path to the first token.** It accounts for about 90 ms of the decoder's 142 ms. Turning store-through off removes it, which is the difference between 0.61 s and 0.50 s.
2. **On the producer, the largest costs outside prefill compute are waiting for the L1 retrieve and the allocation handshake.** The handshake grows with the number of chunks.

## 5. Proposed changes

The measurements above motivate three changes to the design in Section 3.

1. **Use L1 on the decoder only as a fallback.** Chunks that arrived over PD are landed and used first. The decoder reads from L1 only for the range that neither APC nor the transfer covers. L1 then protects against prefix-cache eviction without being on the common path.
2. **Store when a request ends, and delay freeing its blocks.** Storing at the end includes the generated tokens, so the decoder's L1 pool covers the whole conversation. The request's KV blocks must stay allocated until the server has read them. This also closes a hazard in the current store-through: the blocks are freed when the request finishes, even if the server is still reading them.
3. **Shorten the allocation handshake and overlap the two legs.** The proxy sends the decode leg only after the producer has responded, which adds about 98 ms of HTTP and front-end time per request. Sending both legs concurrently needs a way for the decoder to know that a transfer is expected.

## 6. Issues found and fixed during bring-up

| Issue | Effect | Fix |
|---|---|---|
| The producer built send orders on idle steps | While a request waited for its L1 retrieve, an order for the L1-hit range was recorded but never executed. Only the rest of the prompt was shipped, and the decoder recomputed whole prompts. The external hit rate fell below 1%. | Build send orders only on steps that schedule the request. |
| A decoder load order was issued once, with no bound | A request whose order was never executed waited for remote KV indefinitely. | Fail closed to a local recompute after `pd_load_timeout`. |
| The arrival walk started at the L1 reach only | A request whose L1 reach was shorter than its prefix cache hit could not use the chunks that had arrived. | Start the walk at the longer of the L1 reach and the APC reach. |

In two runs a request did not complete. The cause is still under investigation.

## 7. Testing

- **CPU-only unit tests** (76): the ledger, the group geometry classifier, the wire messages, and the latency tracing. They run without an NPU, a server or a network. Static gates: pyflakes, an import-closure check against the LMCache pin, a symbol-existence check and the 88-column limit.
- **End to end**: the 1P1D setup in Section 4 on Qwen3-32B with TP = 4, the `multi_round_qa` benchmark, and per-stage latency records (`pd_trace`, `pd_trace_file`, `pd_trace_summary.py`).
- [Multi-group transfer on hybrid models: to be completed.]

## 8. Open questions

1. **Priority on the decoder.** Should a chunk that arrived over PD take precedence over L1? The measurements say yes for TTFT in this setup; we would like to confirm it on other workloads.
2. **Skipping chunks the decoder already holds.** Skipping them saves network bandwidth but makes the allocation handshake longer. Should the producer always ship the full prompt instead?
3. **Transfer mode.** All results are for `lmcache_driven`. The engine-driven mode has not been validated with this connector.
4. **Topology.** The current flow assumes one producer and one decoder with a static peer. Supporting several of each needs a routing layer.

## References

- Implementation: [PR #TBD] (replaces #362); design notes in `docs/mp_mode/mp_pd_dev_port.md` on the branch.
- Store fix for the MP connector under `MultiConnector`: [BryceLYD/LMCache@mp-multiconnector-compat](https://github.com/BryceLYD/LMCache/tree/mp-multiconnector-compat).
- Related failure report: [vllm-project/vllm#20609](https://github.com/vllm-project/vllm/issues/20609).
- Related RFCs: #345 (HIXL transfer channel), #354 (CacheBlend in MP mode), roadmap #342.
