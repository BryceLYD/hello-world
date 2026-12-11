#!/usr/bin/env bash
# ============================================================================
# MP+PD 一键测试流程
#
# 运行位置：46 节点（Producer，10.50.85.46）的宿主机上，不是容器里。
#           45 节点的操作全部通过 SSH 完成，45 上不需要放新文件。
#           pd_aggregate.py 要和本脚本放在同一个目录。
#
# 用法：
#   正式测试：三个分支 × 两种前缀长度（约 6.5k、12k），每个组合跑 3 次，每次压测 1200 秒
#     bash pd_test.sh batch                共 18 次，约 10 小时
#   功能验证：所有组合各跑 1 次，每次压测 120 秒
#     BATCH_REPEATS=1 BENCH_TIME=120 bash pd_test.sh batch
#   只跑其中几个分支（例：另外两个分支），并把以前 batch 的结果并入汇总
#     BATCH_ONLY="mp-pd-dev-concurrent mp-pd-pd-apc-baseline" \
#     EXTRA_MANIFESTS=/mnt/nvme1n1/lyd/xx/lmcache_ssd_dir/results/batch_<以前的时间> \
#     bash pd_test.sh batch
#   换一种压测工具：vllm bench serve 是 vLLM 自带的压测命令，发的是一批互相独立的单轮请求，
#   用来补充 TPOT、ITL、吞吐这些标准指标。其余步骤（更新代码、拉起服务、代理、收集）都一样
#     BENCH_TOOL=vllm_bench bash pd_test.sh           只跑一次，请求数 = 压测时长 × QPS
#     BENCH_TOOL=vllm_bench bash pd_test.sh batch     连续测试，18 次，约 10 小时
#     BATCH_TOOLS="multi_round_qa vllm_bench" bash pd_test.sh batch
#                                                    两种工具各跑一遍，36 次，约 20 小时
#   只跑一次完整流程，约 33 分钟
#     bash pd_test.sh
#   只跑某一步，步骤名见下面 [n/6] 的标题
#     bash pd_test.sh preflight|update|launch|proxy|test|collect
#
#   在命令前面加变量，可以改这一次运行的分支和配置：
#     BRANCH=mp-pd-dev-concurrent   bash pd_test.sh   并发代理分支
#     BRANCH=mp-pd-pd-apc-baseline  bash pd_test.sh   PD+APC 基线分支
#     STORE_THROUGH=false           bash pd_test.sh   关闭 D 侧到货即存（默认开启）
#     BENCH_TIME=120                bash pd_test.sh   压测 120 秒
#
#   固定不变的一条：APC（vLLM 自带的前缀缓存）在 P、D 两侧一律关闭。
#
# 连续测试时间长，建议放在后台运行：
#   nohup bash pd_test.sh batch > pd_batch.log 2>&1 &
#   tail -f pd_batch.log
# ============================================================================

set -u -o pipefail

# ----------------------------------------------------------------------------
# 配置：一般只需要改这一段
# ----------------------------------------------------------------------------
D_HOST="10.50.85.45"            # D 节点（Consumer）。P 节点就是运行本脚本的本机
P_HOST="10.50.85.46"            # P 节点（本机）的 IP，代理用它访问本机的 vLLM
C="vllm-ascend-lydv23"          # 容器名，两个节点相同

WORK_DIR="/mnt/nvme1n1/lyd/xx/lmcache_ssd_dir"    # 打点文件、日志、结果都在这里
ASCEND_REPO="/mnt/nvme1n1/LMCache-Ascend"
LMCACHE_REPO="/mnt/nvme1n1/LMCache"
BENCH_DIR="/mnt/nvme1n1/LMCache/benchmarks/multi_round_qa"
AUTO_SH="$WORK_DIR/auto.sh"     # 两个节点上各有一份，内容不同
PROXY_SCRIPT="$ASCEND_REPO/examples/disagg_prefill/pd_proxy.py"
TRACE_SUMMARY="$ASCEND_REPO/examples/disagg_prefill/pd_trace_summary.py"
CONN_FILE="$ASCEND_REPO/lmcache_ascend/integration/vllm/lmcache_ascend_mp_pd_connector.py"

# 访问 GitHub 用的公司代理，只在 git fetch 时使用
GIT_HTTP_PROXY="http://peulerosweb:EulerOS_123@proxyhk.huawei.com:8080"
GIT_HTTPS_PROXY="http://l00931607:LYDwj2839%3F@proxyhk.huawei.com:8080"
GIT_NO_PROXY="localhost,127.0.0.1,::1,.local,.localhost"

# ----------------------------------------------------------------------------
# 单次运行的配置
# ----------------------------------------------------------------------------
BRANCH="${BRANCH:-mp-pd-dev}"           # 测试的分支，两个节点都更新到 origin/ 上的这个分支
STORE_THROUGH="${STORE_THROUGH:-true}"  # D 侧到货即存。PD+APC 基线分支在代码里固定关闭，这一项对它无效
CONCURRENT="${CONCURRENT:-}"            # 代理是否同时发出 prefill 和 decode 请求：1 或 0。留空时按分支取默认值
SMOKE_TEST="${SMOKE_TEST:-1}"           # 压测前是否先发一条短请求检查链路
BENCH_TIME="${BENCH_TIME:-1200}"        # 压测持续多少秒。功能验证时可以设为 120
BENCH_TIMEOUT="${BENCH_TIMEOUT:-$(( BENCH_TIME + 600 ))}"   # 压测最多运行多少秒，超过就强制停止
BENCH_SHARED="${BENCH_SHARED:-3000}"    # 所有请求共用部分的长度（token）：multi_round_qa 里是共享系统提示词，vllm bench 里是共用前缀
BENCH_HISTORY="${BENCH_HISTORY:-3500}"  # 每个请求独有部分的长度（token）：multi_round_qa 里是用户自己的历史提示词，vllm bench 里是随机内容
BENCH_QPS="${BENCH_QPS:-0.3}"           # 每秒发出多少个请求
BENCH_ANSWER="${BENCH_ANSWER:-128}"     # 每个请求生成多少个 token
BENCH_MODEL="${BENCH_MODEL:-Qwen3-32B}" # 请求里填的模型名，即 vLLM 启动时的 --served-model-name
BENCH_TOOL="${BENCH_TOOL:-multi_round_qa}"   # 压测工具：multi_round_qa（多轮对话）或 vllm_bench（vllm bench serve，单轮请求）
BENCH_MODEL_PATH="${BENCH_MODEL_PATH:-/mnt/nvme1n1/models/Qwen3-32B}"   # 模型在本机的路径，vllm bench serve 用它加载分词器来统计 token 数
BENCH_ARGS="--num-users 10 --num-rounds 8 --qps $BENCH_QPS --shared-system-prompt $BENCH_SHARED --user-history-prompt $BENCH_HISTORY --answer-len $BENCH_ANSWER --model $BENCH_MODEL --time $BENCH_TIME --base-url http://127.0.0.1:9100/v1"

# 并发代理分支要测试的功能就是“代理同时发出两个请求”，所以这个分支默认开启并发
if [ -z "$CONCURRENT" ]; then
    if [ "$BRANCH" = mp-pd-dev-concurrent ]; then CONCURRENT=1; else CONCURRENT=0; fi
fi

# 代理
PROXY_PY="/mnt/nvme1n1/pd-proxy-venv/bin/python"
PROXY_PORT=9100

# ----------------------------------------------------------------------------
# batch（连续测试）的安排
#   要跑的组合 = BATCH_BRANCHES 里的每个分支 × BATCH_LENGTHS 里的每种前缀长度 × BATCH_TOOLS 里的每种压测工具。
#   前缀长度写成“共享系统提示词的长度 + 用户历史的长度”，单位是 token。
#   运行顺序是轮流的：每一轮把所有组合各跑一次，一共跑 BATCH_REPEATS 轮。
#   轮流运行可以让各组合的测试时间交错开，减少节点负载随时间变化带来的偏差。
# ----------------------------------------------------------------------------
BATCH_REPEATS="${BATCH_REPEATS:-3}"    # 每个组合跑几次
BATCH_BRANCHES="${BATCH_BRANCHES:-mp-pd-dev mp-pd-dev-concurrent mp-pd-pd-apc-baseline}"
BATCH_LENGTHS="${BATCH_LENGTHS:-3000+3500 3000+9000}"
BATCH_TOOLS="${BATCH_TOOLS:-$BENCH_TOOL}"  # 用哪些压测工具，用空格分开。默认只用在命令前设置的 BENCH_TOOL
BATCH_ONLY="${BATCH_ONLY:-}"           # 只跑其中几个分支时，把分支名写在这里，用空格分开；留空表示全部
EXTRA_MANIFESTS="${EXTRA_MANIFESTS:-}" # 以前 batch 的结果目录，用空格分开；它们会并入本次的汇总报告

# ----------------------------------------------------------------------------
# 基础工具
# ----------------------------------------------------------------------------
RUN_ID=$(date +%Y%m%d_%H%M%S)
PROXY_MODE=""
PROXY_RUN_AT=""
HEALTH_FILE=""

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
step() { echo; echo "==================== $* ===================="; }
die()  { echo "!! 失败：$*" >&2; exit 1; }

# 在 D 节点(45)的宿主机上执行一条命令
to_d() {
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
        "root@$D_HOST" "$@"
}

# 在本机(46)的容器里执行一条命令
p_exec() { docker exec "$C" bash -c "$1"; }

# 在指定节点的容器里执行一条命令。$1 是 P 或 D；D 节点的命令里不能有单引号
node_exec() {
    if [ "$1" = P ]; then
        docker exec "$C" bash -c "$2"
    else
        to_d "docker exec $C bash -c '$2'"
    fi
}

# 在指定节点的容器里执行 git 命令（带公司代理）。$1 是 P 或 D
node_git() {
    if [ "$1" = P ]; then
        docker exec \
            -e "http_proxy=$GIT_HTTP_PROXY" \
            -e "https_proxy=$GIT_HTTPS_PROXY" \
            -e "no_proxy=$GIT_NO_PROXY" \
            -e GIT_TERMINAL_PROMPT=0 \
            "$C" bash -c "$2"
    else
        to_d "docker exec -e 'http_proxy=$GIT_HTTP_PROXY' -e 'https_proxy=$GIT_HTTPS_PROXY' -e 'no_proxy=$GIT_NO_PROXY' -e GIT_TERMINAL_PROMPT=0 $C bash -c '$2'"
    fi
}

# 确认节点上的代码确实是要测试的分支
check_markers() {
    local side=$1 ok
    case "$BRANCH" in
        mp-pd-pd-apc-baseline)
            ok=$(node_exec "$side" "grep -q ^PD_DECODER_L1_BASELINE: $CONN_FILE && ! grep -q pd_expected_timeout $CONN_FILE && echo ok") ;;
        mp-pd-dev-concurrent)
            ok=$(node_exec "$side" "grep -q pd_expected_timeout $CONN_FILE && grep -q -- --concurrent $PROXY_SCRIPT && ! grep -q ^PD_DECODER_L1_BASELINE: $CONN_FILE && echo ok") ;;
        mp-pd-dev)
            ok=$(node_exec "$side" "! grep -q pd_expected_timeout $CONN_FILE && ! grep -q ^PD_DECODER_L1_BASELINE: $CONN_FILE && echo ok") ;;
        *) return 0 ;;
    esac
    [ "$ok" = ok ] \
        || die "[$side 节点] 代码里没有 $BRANCH 分支应有的标记。请先运行 bash pd_test.sh update，或确认 origin/$BRANCH 是否正确"
}

# 等两个节点的 vLLM 和 LMCache server 都能连上
wait_healthy() {
    local i ok
    for i in $(seq 1 30); do
        ok=1
        p_exec "curl -sf -o /dev/null http://127.0.0.1:8019/health" 2>/dev/null || ok=0
        p_exec "cat < /dev/null > /dev/tcp/127.0.0.1/8889" 2>/dev/null || ok=0
        node_exec D "curl -sf -o /dev/null http://127.0.0.1:8019/health" 2>/dev/null || ok=0
        node_exec D "cat < /dev/null > /dev/tcp/127.0.0.1/8889" 2>/dev/null || ok=0
        if [ "$ok" = 1 ]; then
            log "两个节点的 vLLM 和 LMCache server 都已就绪"
            return 0
        fi
        [ $(( i % 6 )) -eq 0 ] && log "还在等待两个节点的服务就绪（已等 $(( i * 5 )) 秒）"
        sleep 5
    done
    die "等待 150 秒后服务仍未全部就绪，请查看两个节点的 $WORK_DIR/vllm_server.log"
}

# 代理的端口在宿主机和容器里都连不上，才算空出来
port_free() {
    ! (cat < /dev/null > "/dev/tcp/127.0.0.1/$PROXY_PORT") 2>/dev/null \
        && ! p_exec "cat < /dev/null > /dev/tcp/127.0.0.1/$PROXY_PORT" 2>/dev/null
}

# 停掉正在运行的代理（宿主机和容器里都查），并等它释放端口
kill_proxy() {
    local i
    pkill -f "pd_proxy.py" 2>/dev/null
    docker exec "$C" pkill -f "pd_proxy.py" 2>/dev/null
    for i in $(seq 1 15); do
        port_free && return 0
        sleep 1
    done
    echo "下面这些进程还占用着端口 $PROXY_PORT："
    ss -lptn 2>/dev/null | grep ":$PROXY_PORT "
    docker exec "$C" ss -lptn 2>/dev/null | grep ":$PROXY_PORT "
    die "旧代理没有被停掉。请手动结束它，再运行 bash pd_test.sh proxy"
}

# 统计一段日志里某个字符串出现的次数
count_p() { grep -c -- "$1" "$WORK_DIR/vllm_server.log" 2>/dev/null || true; }   # P 侧 vLLM 日志
count_d() { to_d "grep -c -- '$1' $WORK_DIR/vllm_server.log" 2>/dev/null || true; }   # D 侧 vLLM 日志
count_t() { grep -c -- "$1" "$2" 2>/dev/null || true; }   # 本机的一个文件

# 记录一项检查结果。$1 是名称，$2 是出现次数
hc() {
    printf '%s\t%s\n' "$1" "${2:-0}" >> "$HEALTH_FILE"
    printf '  %-36s %s\n' "$1" "${2:-0}"
}

# 找到 vllm bench serve 这次写出的结果文件（JSON）。同名前缀的 .pytorch.json 是另一种格式，不取
bench_json() {
    ls "$VBENCH_OUT"/*.json 2>/dev/null | grep -v '\.pytorch\.json$' | head -n 1
}

# 读出 vllm bench serve 结果文件里的一个数值。$1 是文件在容器里的路径，$2 是键名
bench_value() {
    docker exec -i "$C" python3 - "$1" "$2" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        print(json.load(handle).get(sys.argv[2], 0))
except (OSError, ValueError) as exc:
    sys.exit(f"读不出结果文件：{exc}")
PY
}

# 确认压测工具的名字写对了
check_tool() {
    case "$1" in
        multi_round_qa|vllm_bench) ;;
        *) die "压测工具只能是 multi_round_qa 或 vllm_bench，现在是：$1" ;;
    esac
}

# 取出 vllm bench serve 的完整帮助信息，保存在 BENCH_HELP 里。已经取过就不再取
# （容器里导入 vllm 要十几秒）。
# vLLM 0.23.0 起，--help 只列出参数的分组，完整的参数列表要用 --help=all；
# 更旧的版本用 --help 就能列出全部参数
bench_help() {
    local more
    [ -n "${BENCH_HELP:-}" ] && return 0
    BENCH_HELP=$(p_exec "vllm bench serve --help 2>&1") || return 1
    echo "$BENCH_HELP" | grep -q -- '--save-result' && return 0
    more=$(p_exec "vllm bench serve --help=all 2>&1") || true
    BENCH_HELP="$BENCH_HELP
$more"
}

# 新版 vllm 默认不在结果文件里保存逐条请求的数据，要加 --save-detailed；旧版没有这个参数，也不需要它。
# 检查结果记在 BENCH_DETAILED_CHECKED 里，每次运行只检查一次。
# 注意：要直接调用它，不能放在 $(...) 里调用，那样加上的参数留不到外层
bench_add_detailed() {
    [ -z "${BENCH_DETAILED_CHECKED:-}" ] || return 0
    BENCH_DETAILED_CHECKED=1
    bench_help \
        || die "在容器里执行 vllm bench serve --help 失败，输出如下：
$BENCH_HELP"
    if echo "$BENCH_HELP" | grep -q -- '--save-detailed'; then
        VBENCH_ARGS="$VBENCH_ARGS --save-detailed"
    fi
}

# 确认容器里的 vllm 带有 vllm bench serve，并且认识我们要用的每一个参数
bench_check() {
    local arg unknown=""
    bench_help \
        || die "在容器里执行 vllm bench serve --help 失败，输出如下：
$BENCH_HELP"
    echo "$BENCH_HELP" | grep -q '^usage: vllm bench serve' \
        || die "容器里的 vllm 没有 vllm bench serve 这个子命令（vLLM 0.8.0 起才有）。vllm bench serve --help 的输出如下：
$BENCH_HELP"
    # 参数在帮助信息里是这样列出来的：“--backend BACKEND”“--ignore-eos”，前面是空格
    for arg in $VBENCH_ARGS; do
        case "$arg" in
            --*) echo "$BENCH_HELP" | grep -qEq "(^|[[:space:],])$arg([[:space:]]|$)" || unknown="$unknown $arg" ;;
        esac
    done
    [ -z "$unknown" ] \
        || die "容器里的 vllm bench serve 不认识这些参数：$unknown。用下面的命令可以查看它支持的参数：docker exec $C vllm bench serve --help=all"
    p_exec "test -f $BENCH_MODEL_PATH/tokenizer_config.json" \
        || die "容器里找不到 $BENCH_MODEL_PATH/tokenizer_config.json。vllm bench serve 用模型目录里的分词器统计 token 数，模型在别的位置时用 BENCH_MODEL_PATH 指定"
    bench_add_detailed
    log "容器里的 vllm bench serve 可以使用"
}

# ----------------------------------------------------------------------------
# 各步骤
# ----------------------------------------------------------------------------

stage_preflight() {
    step "[1/6] 检查"
    docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null | grep -q true \
        || die "本机的容器 $C 没有在运行"
    [ -f "$AUTO_SH" ] || die "本机没有 $AUTO_SH（P 节点的 auto.sh）"
    to_d "docker inspect -f '{{.State.Running}}' $C" 2>/dev/null | grep -q true \
        || die "连不上 D 节点，或 D 节点的容器 $C 没有在运行。本机需要能免密 SSH 到 root@$D_HOST"
    to_d "test -f $AUTO_SH" \
        || die "D 节点没有 $AUTO_SH（D 节点的 auto.sh）"
    log "两个节点的容器和 auto.sh 都在"
    # 在拉起服务之前就确认压测工具可用，免得白等 10 分钟
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        bench_check
    fi
}

stage_update() {
    step "[2/6] 更新代码：两个节点 -> origin/$BRANCH"
    local side old new
    for side in P D; do
        old=$(node_git "$side" "git -C $ASCEND_REPO rev-parse --short HEAD" 2>/dev/null)
        node_git "$side" "git config --global http.sslVerify false && cd $ASCEND_REPO && git fetch origin && git reset --hard origin/$BRANCH" \
            || die "[$side 节点] 代码更新失败"
        new=$(node_git "$side" "git -C $ASCEND_REPO rev-parse --short HEAD")
        # 代码变了以后清掉旧的字节码缓存，避免加载到旧代码
        node_git "$side" "find $ASCEND_REPO -name __pycache__ -type d -prune -exec rm -rf {} +"
        log "[$side 节点] LMCache-Ascend: $old -> $new"
        if [ "$old" != "$new" ] && ! node_git "$side" "git -C $ASCEND_REPO diff --quiet $old $new -- csrc"; then
            echo "   警告：这次更新改动了 csrc，c_ops 可能需要重新编译"
        fi
    done
    log "LMCache 仓库没有改动"
}

stage_launch() {
    step "[3/6] 拉起两个节点的服务"
    check_markers P
    check_markers D
    log "两个节点上的代码都是 $BRANCH 分支"

    # 打点文件是追加写入的，上一轮留下的必须先挪走，否则会混进本轮的统计
    mkdir -p "$WORK_DIR/old/$RUN_ID" "$WORK_DIR/results"
    mv "$WORK_DIR/p.trace" "$WORK_DIR/proxy.trace" "$WORK_DIR/old/$RUN_ID/" 2>/dev/null
    to_d "mkdir -p $WORK_DIR/old/$RUN_ID && mv $WORK_DIR/d.trace $WORK_DIR/old/$RUN_ID/ 2>/dev/null; true"

    # D 侧到货即存开关写进 D 节点的 auto.sh
    if [ "$BRANCH" = mp-pd-pd-apc-baseline ]; then
        log "PD+APC 基线分支在代码里固定关闭 D 侧的 L1 闭环，到货即存开关对它不起作用"
    else
        log "D 侧到货即存（pd_store_through）= $STORE_EFFECTIVE"
    fi
    to_d "sed -i -E 's/(pd_store_through[^:]*:)(true|false)/\\1$STORE_EFFECTIVE/' $AUTO_SH && grep -q 'pd_store_through[^:]*:$STORE_EFFECTIVE' $AUTO_SH" \
        || die "没能把 pd_store_through=$STORE_EFFECTIVE 写进 D 节点的 $AUTO_SH"

    # APC 一律关闭。匹配时要求开关前面是行首或空格，
    # 这样不会把 --no-enable-prefix-caching 里的 --enable-prefix-caching 误当成开启状态
    to_d "sed -i -E '$APC_SED_OFF' $AUTO_SH && grep -Eq '$APC_OFF_RE' $AUTO_SH && ! grep -Eq '$APC_ON_RE' $AUTO_SH" \
        || die "没能在 D 节点的 $AUTO_SH 里关闭 APC"
    sed -i -E "$APC_SED_OFF" "$AUTO_SH"
    { grep -Eq "$APC_OFF_RE" "$AUTO_SH" && ! grep -Eq "$APC_ON_RE" "$AUTO_SH"; } \
        || die "没能在本机的 $AUTO_SH 里关闭 APC"
    log "APC：P 侧和 D 侧都关闭"

    # D 节点的 auto.sh 在最后一步会自动 SSH 到本机，执行 P 节点的 auto.sh
    log "先启动 D 节点，再由 D 节点带起 P 节点，大约需要 10 分钟"
    to_d "sed -i 's/\r\$//' $AUTO_SH && bash $AUTO_SH" \
        || die "D 节点的 auto.sh 执行失败，原因见上面的输出"
    wait_healthy
}

stage_proxy() {
    step "[4/6] 重启代理（端口 $PROXY_PORT）"
    local i args cmd clean
    # 代理必须重新启动：时延记录写进哪个文件，是启动时由 --trace-file 决定的，
    # 已经在运行的代理不会开始记录
    kill_proxy

    # 上一轮的 proxy.trace 先挪走。新文件里出现启动记录，才能说明新代理确实在记录
    mkdir -p "$WORK_DIR/old/$RUN_ID"
    mv "$WORK_DIR/proxy.trace" "$WORK_DIR/old/$RUN_ID/" 2>/dev/null

    args="--host 0.0.0.0 --port $PROXY_PORT --prefiller-host $P_HOST --prefiller-port 8019 --decoder-host $D_HOST --decoder-port 8019 --trace-file $WORK_DIR/proxy.trace"
    if [ "$CONCURRENT" = 1 ]; then
        args="$args --concurrent"
        PROXY_MODE="同时发出 prefill 和 decode 请求"
    else
        PROXY_MODE="先等 P 响应，再发 decode 请求"
    fi
    cmd="$PROXY_PY $PROXY_SCRIPT $args"
    # 去掉 http_proxy / https_proxy：带着它们启动，代理访问 8019 的请求会被送到公司代理
    clean="env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY"

    # 代理用的 venv 可能建在宿主机上，也可能建在容器里：哪里能导入依赖就在哪里启动
    if "$PROXY_PY" -c "import fastapi, uvicorn, httpx" >/dev/null 2>&1; then
        PROXY_RUN_AT="宿主机"
        $clean nohup $cmd > "$WORK_DIR/proxy.log" 2>&1 &
    else
        PROXY_RUN_AT="容器"
        docker exec -d "$C" bash -c "$clean $cmd > $WORK_DIR/proxy.log 2>&1"
    fi
    log "代理已在${PROXY_RUN_AT}上启动：$PROXY_MODE。日志：$WORK_DIR/proxy.log"

    for i in $(seq 1 30); do
        p_exec "cat < /dev/null > /dev/tcp/127.0.0.1/$PROXY_PORT" 2>/dev/null && break
        sleep 2
    done
    p_exec "cat < /dev/null > /dev/tcp/127.0.0.1/$PROXY_PORT" 2>/dev/null \
        || die "代理没有在端口 $PROXY_PORT 上监听，请查看 $WORK_DIR/proxy.log"

    # 新代理启动时会在 proxy.trace 里写一条启动记录，写不出来就是没有在记录时延
    for i in $(seq 1 10); do
        grep -q "kind=start" "$WORK_DIR/proxy.trace" 2>/dev/null && break
        sleep 1
    done
    grep -q "kind=start" "$WORK_DIR/proxy.trace" 2>/dev/null \
        || die "新代理没有把时延记录写入 $WORK_DIR/proxy.trace，请查看 $WORK_DIR/proxy.log"
    log "代理已重启，时延记录写入 $WORK_DIR/proxy.trace"

    if [ "$SMOKE_TEST" = 1 ]; then
        smoke_test
    fi
}

# 发一条短请求，确认“代理 -> P -> PD 传输 -> D -> 回答”整条链路是通的
smoke_test() {
    log "冒烟检查：通过代理发一条短请求"
    local body reply sent loaded
    body='{"model":"Qwen3-32B","messages":[{"role":"user","content":"你好 '"$RUN_ID"'"}],"max_tokens":16,"temperature":0}'
    reply=$(p_exec "curl -s --max-time 120 http://127.0.0.1:$PROXY_PORT/v1/chat/completions -H 'Content-Type: application/json' -d '$body'")
    echo "$reply" | grep -q '"choices"' \
        || die "冒烟请求没有得到回答。代理日志：$WORK_DIR/proxy.log"
    sleep 3
    sent=$(count_t "kind=pd_send" "$WORK_DIR/p.trace")
    loaded=$(to_d "grep -c 'kind=pd_load' $WORK_DIR/d.trace" 2>/dev/null)
    if [ "${sent:-0}" -gt 0 ] && [ "${loaded:-0}" -gt 0 ]; then
        log "PD 链路正常：P 侧已发送，D 侧已落地"
    else
        die "冒烟请求没有经过 PD 传输（P 侧发送记录 ${sent:-0} 条，D 侧落地记录 ${loaded:-0} 条）"
    fi
    # 清空冒烟请求留下的记录，让打点统计只包含压测的数据
    : > "$WORK_DIR/p.trace"
    : > "$WORK_DIR/proxy.trace"
    to_d ": > $WORK_DIR/d.trace"
}

stage_test() {
    step "[5/6] 运行压测，大约需要 $(( BENCH_TIME / 60 + 1 )) 分钟"
    local started bench_pid beat=0
    started=$(date +%s)
    # 清掉上一次运行可能残留的压测进程，以及上一次的结果文件。
    # 结果文件压测结束后才会写出，先删掉才能确认这次确实生成了新结果
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        # 分步运行时“检查”那一步可能没有执行过，所以这里也要确认一次参数
        bench_add_detailed
        log "vllm bench serve $VBENCH_ARGS"
        log "共 $VBENCH_NUM 个请求，每个请求 = 共用前缀 $BENCH_SHARED + 独有内容 $BENCH_HISTORY 个 token，生成 $BENCH_ANSWER 个 token"
        docker exec "$C" pkill -f "$BENCH_TOOL_NAME" 2>/dev/null
        p_exec "rm -rf $VBENCH_OUT && mkdir -p $VBENCH_OUT"
        # 去掉 http_proxy 等变量：带着它们，发往 127.0.0.1 的请求会被送到公司代理
        p_exec "env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY vllm bench serve $VBENCH_ARGS" 2>&1 | tee "$WORK_DIR/$BENCH_LOG" &
    else
        log "python multi-round-qa.py $BENCH_ARGS"
        docker exec "$C" pkill -f "$BENCH_TOOL_NAME" 2>/dev/null
        p_exec "rm -f $BENCH_DIR/summary.csv"
        p_exec "cd $BENCH_DIR && python multi-round-qa.py $BENCH_ARGS" 2>&1 | tee "$WORK_DIR/$BENCH_LOG" &
    fi
    bench_pid=$!
    # 压测卡住时不能一直等下去，否则后面的运行都无法开始
    while kill -0 "$bench_pid" 2>/dev/null; do
        sleep 15
        # vllm bench serve 在结束前不输出进度，这里每分钟报告一次。
        # 代理每处理完一个请求的首个响应，会在 proxy.trace 里写一条 first_chunk 记录
        if [ "$BENCH_TOOL" = vllm_bench ] && [ $(( $(date +%s) - started )) -ge $(( (beat + 1) * 60 )) ]; then
            beat=$((beat + 1))
            log "压测已运行 $beat 分钟，代理累计处理了 $(count_t 'kind=first_chunk' "$WORK_DIR/proxy.trace") 个请求"
        fi
        if [ $(( $(date +%s) - started )) -ge "$BENCH_TIMEOUT" ]; then
            docker exec "$C" pkill -f "$BENCH_TOOL_NAME" 2>/dev/null
            sleep 5
            kill "$bench_pid" 2>/dev/null
            die "压测超过 $(( BENCH_TIMEOUT / 60 )) 分钟仍未结束，已强制停止。请查看 $WORK_DIR/$BENCH_LOG"
        fi
    done
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        VBENCH_JSON=$(bench_json)
        [ -n "$VBENCH_JSON" ] && [ -s "$VBENCH_JSON" ] \
            || die "压测没有生成结果文件（JSON），请查看 $WORK_DIR/$BENCH_LOG"
    else
        p_exec "test -s $BENCH_DIR/summary.csv" \
            || die "压测没有生成 summary.csv，请查看 $WORK_DIR/$BENCH_LOG"
    fi
    log "压测结束，用时 $(( ($(date +%s) - started) / 60 )) 分钟"
}

stage_collect() {
    step "[6/6] 收集、分析并归档结果"
    local out errors p_ad d_ad p_lm d_lm a b v bad
    sleep 5    # 等最后几条打点记录写完
    out="$WORK_DIR/results/${RUN_ID}_${LABEL}"
    mkdir -p "$out/extra"

    # 1. 取出压测工具的结果
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        VBENCH_JSON=$(bench_json)
        [ -n "$VBENCH_JSON" ] && [ -s "$VBENCH_JSON" ] \
            || die "找不到 vllm bench serve 的结果文件，请先运行 bash pd_test.sh test"
        # vllm bench serve 的汇总表在压测日志的最后。原始结果（JSON）里还有每条请求的数据
        sed -n '/Serving Benchmark Result/,$p' "$WORK_DIR/$BENCH_LOG" > "$out/vllm_bench_result.txt"
        [ -s "$out/vllm_bench_result.txt" ] || cp "$WORK_DIR/$BENCH_LOG" "$out/vllm_bench_result.txt"
        log "压测结果：$out/vllm_bench_result.txt"
    else
        p_exec "cd $BENCH_DIR && python test.py" > "$out/multi_round_qa_result.txt" 2>&1 \
            || log "警告：test.py 报错了，内容见 $out/multi_round_qa_result.txt"
        log "压测结果：$out/multi_round_qa_result.txt"
    fi

    # 2. 把 D 节点的打点文件取到本机
    scp -q -o BatchMode=yes -o StrictHostKeyChecking=no \
        "root@$D_HOST:$WORK_DIR/d.trace" "$WORK_DIR/d.trace" \
        || die "没能从 D 节点取回 d.trace"
    log "已取回 D 节点的 d.trace"

    # 3. 汇总三个打点文件
    p_exec "cd $WORK_DIR && python $TRACE_SUMMARY d.trace p.trace proxy.trace" \
        > "$out/pd_trace_summary.txt" 2>&1 \
        || die "打点汇总失败，内容见 $out/pd_trace_summary.txt"
    log "打点汇总：$out/pd_trace_summary.txt"

    # 4. 把三个原始文件和两个结果文件放进同一个文件夹
    cp "$WORK_DIR/d.trace" "$WORK_DIR/p.trace" "$WORK_DIR/proxy.trace" "$out/"

    # 附带保存压测的原始数据和日志（下次运行会被覆盖）
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        cp "$VBENCH_JSON" "$out/extra/vllm_bench.json"
    else
        p_exec "cat $BENCH_DIR/summary.csv" > "$out/extra/summary.csv" 2>/dev/null
    fi
    cp "$WORK_DIR/$BENCH_LOG" "$out/extra/" 2>/dev/null

    # 5. 结果检查：统计几类异常的出现次数，正常情况下都应该为 0
    echo "结果检查（下面的次数都应该为 0）："
    : > "$out/extra/health.tsv"
    HEALTH_FILE="$out/extra/health.tsv"
    hc "P 侧引擎崩溃" "$(count_p 'EngineCore encountered a fatal error')"
    hc "D 侧引擎崩溃" "$(count_d 'EngineCore encountered a fatal error')"
    a=$(( $(count_p "alloc_failed") + $(count_p "allocation failed") ))
    b=$(( $(count_d "alloc_failed") + $(count_d "allocation failed") ))
    hc "PD 缓冲区分配失败，P 侧" "$a"
    hc "PD 缓冲区分配失败，D 侧" "$b"
    hc "D 侧 PD 到货不完整，改为重算" "$(count_d 'PD arrival partial')"
    hc "D 侧 PD 落地没有被确认" "$(count_d 'PD load not acknowledged')"
    hc "D 侧丢弃了 KV 加载完成的信号" "$(count_d 'dropped finished_recving')"
    if [ "$CONCURRENT" = 1 ]; then
        hc "D 侧等待预告的传输超时" "$(count_d 'announced PD transfer incomplete')"
    fi
    if [ "$BENCH_TOOL" = vllm_bench ]; then
        # vllm bench serve 把失败的请求数记在结果文件里
        errors=$(bench_value "$VBENCH_JSON" failed) \
            || die "读不出 vllm bench serve 的结果文件 $VBENCH_JSON"
    else
        errors=$(grep -cE "raised (APIError|ReadTimeout|RemoteProtocolError|TimeoutError)" \
            "$WORK_DIR/$BENCH_LOG" 2>/dev/null)
    fi
    hc "压测工具报错的请求" "$errors"

    # 供参考的一项：APC 关闭时，D 侧日志里的 APC 命中率应该接近 0
    v=$(to_d "grep -o 'Prefix cache hit rate: [0-9.]*%' $WORK_DIR/vllm_server.log | awk '{s+=\$5; n++} END {print (n>0)? s/n : 0}'" 2>/dev/null)
    v=${v:-0}
    echo "供参考：D 侧 vLLM 日志里 APC 命中率的平均值为 $(printf '%.1f' "$v")%，APC 关闭时应接近 0"

    # 有异常时，把两侧的 vLLM 日志和代理日志保存下来，方便事后排查
    bad=$(awk -F'\t' '{s += $2} END {print s + 0}' "$out/extra/health.tsv")
    if [ "$bad" -gt 0 ]; then
        mkdir -p "$out/extra/logs"
        cp "$WORK_DIR/vllm_server.log" "$out/extra/logs/p_vllm_server.log" 2>/dev/null
        cp "$WORK_DIR/proxy.log" "$out/extra/logs/proxy.log" 2>/dev/null
        scp -q -o BatchMode=yes -o StrictHostKeyChecking=no \
            "root@$D_HOST:$WORK_DIR/vllm_server.log" "$out/extra/logs/d_vllm_server.log" 2>/dev/null
        log "检测到 $bad 处异常，两侧的 vLLM 日志和代理日志已保存到 $out/extra/logs"
    fi

    # 6. 记录本轮的代码版本和配置
    p_ad=$(p_exec "git -C $ASCEND_REPO rev-parse --short HEAD")
    d_ad=$(node_exec D "git -C $ASCEND_REPO rev-parse --short HEAD")
    p_lm=$(p_exec "git -C $LMCACHE_REPO rev-parse --short HEAD")
    d_lm=$(node_exec D "git -C $LMCACHE_REPO rev-parse --short HEAD")
    # 分步运行时“检查”那一步可能没有执行过，所以记录命令之前再确认一次参数
    [ "$BENCH_TOOL" = vllm_bench ] && bench_add_detailed
    {
        echo "运行编号: $RUN_ID"
        echo "分支: $BRANCH"
        echo "LMCache-Ascend 提交: P 节点 $p_ad，D 节点 $d_ad"
        echo "LMCache 提交: P 节点 $p_lm，D 节点 $d_lm"
        echo "代理: $PROXY_MODE"
        echo "代理运行位置: ${PROXY_RUN_AT:-未记录}"
        echo "APC: P 侧和 D 侧都关闭"
        echo "D 侧到货即存: $STORE_EFFECTIVE"
        echo "压测工具: $BENCH_TOOL_NAME"
        echo "压测时长（秒）: $BENCH_TIME"
        echo "前缀长度: 共享 $BENCH_SHARED + 用户历史 $BENCH_HISTORY"
        if [ "$BENCH_TOOL" = vllm_bench ]; then
            echo "请求数: $VBENCH_NUM（压测时长 × 每秒请求数 $BENCH_QPS）"
            echo "每个请求: 共用前缀 $BENCH_SHARED + 独有内容 $BENCH_HISTORY 个 token，生成 $BENCH_ANSWER 个 token"
            echo "测试命令: vllm bench serve $VBENCH_ARGS"
        else
            echo "测试命令: python multi-round-qa.py $BENCH_ARGS"
        fi
        echo "D 节点: $D_HOST    P 节点: $P_HOST"
    } > "$out/extra/run_info.txt"

    step "本次运行完成"
    log "结果文件夹：$out"
    echo "$out" > "$WORK_DIR/last_result_dir"
    echo "$LABEL" > "$WORK_DIR/last_result_label"
    ls -l "$out" | grep -v "^total"
    echo
    cat "$out/pd_trace_summary.txt"
}

# ----------------------------------------------------------------------------
# 连续测试：按 BATCH_BRANCHES、BATCH_LENGTHS 和 BATCH_REPEATS 轮流运行，最后汇总
# ----------------------------------------------------------------------------
stage_batch() {
    local total round spec branch lengths tool name bshared bhist n dir group manifest batch_dir m
    local -a combos=()
    # 用到 vllm bench serve 时，开始之前先确认它可用。
    # 它不可用（或者不认识我们用的参数）时，每一次运行都会在“检查”这一步失败，没有必要再开始
    case " $BATCH_TOOLS " in
        *" vllm_bench "*) step "连续测试开始之前，先确认 vllm bench serve 可以使用"; bench_check ;;
    esac
    # 组合：分支 × 前缀长度 × 压测工具；BATCH_ONLY 不为空时只保留其中列出的分支
    for tool in $BATCH_TOOLS; do
        for branch in $BATCH_BRANCHES; do
            if [ -n "$BATCH_ONLY" ] && [[ " $BATCH_ONLY " != *" $branch "* ]]; then
                continue
            fi
            for lengths in $BATCH_LENGTHS; do
                combos+=("$branch $lengths $tool")
            done
        done
    done
    total=$(( ${#combos[@]} * BATCH_REPEATS ))
    batch_dir="$WORK_DIR/results/batch_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$batch_dir"
    manifest="$batch_dir/manifest.tsv"
    : > "$manifest"
    # 每次运行的时间 ≈ 拉起服务和收集结果共 13 分钟 + 压测时长
    log "连续测试开始：${#combos[@]} 个组合（分支 × 前缀长度 × 压测工具），压测工具：$BATCH_TOOLS，每个组合 $BATCH_REPEATS 次，共 $total 次，每次压测 $BENCH_TIME 秒，预计约 $(( total * (13 + BENCH_TIME / 60) )) 分钟"
    log "运行顺序是轮流的：每一轮把所有组合各跑一次。汇总结果将写入 $batch_dir"

    n=0
    for round in $(seq 1 "$BATCH_REPEATS"); do
        for spec in "${combos[@]}"; do
            n=$((n + 1))
            branch="${spec%% *}"
            lengths="${spec#* }"
            tool="${lengths##* }"
            lengths="${lengths% *}"
            bshared="${lengths%%+*}"
            bhist="${lengths#*+}"
            name="$branch 前缀 ${bshared}+${bhist}"
            [ "$tool" = vllm_bench ] && name="$name，vllm bench"
            step "连续测试：第 $n/$total 次（第 $round 轮），分支 $branch，前缀长度 ${bshared}+${bhist}，压测工具 $tool"
            # 每次运行都是一个完整的流程：更新代码、拉起服务、代理、压测、收集
            if env BENCH_TOOL="$tool" BENCH_SHARED="$bshared" BENCH_HISTORY="$bhist" BRANCH="$branch" bash "$0" all; then
                dir=$(cat "$WORK_DIR/last_result_dir" 2>/dev/null)
                # 用运行标签（含分支、长度等配置）作为汇总时的分组名，
                # 这样同一分支的不同长度不会被平均到一起
                group=$(cat "$WORK_DIR/last_result_label" 2>/dev/null)
                printf '%s\tok\t%s\n' "${group:-$name}" "$dir" >> "$manifest"
            else
                printf '%s\tfailed\t\n' "$name" >> "$manifest"
                log "第 $n 次运行失败，继续下一次"
            fi
        done
    done

    # 以前 batch 的运行结果并入本次汇总。注意：只指定本次没有重跑的组合，
    # 同一个组合重复出现在两份结果里会被重复计算
    for m in $EXTRA_MANIFESTS; do
        [ -d "$m" ] && m="$m/manifest.tsv"
        if [ -f "$m" ]; then
            cat "$m" >> "$manifest"
            log "已并入以前的运行结果：$m"
        else
            log "警告：找不到 $m，没有并入"
        fi
    done

    step "汇总 $total 次运行的结果"
    local agg_src agg_dst
    agg_src="$(dirname "$0")/pd_aggregate.py"
    agg_dst="$WORK_DIR/pd_aggregate.py"
    # 内容相同（包括脚本本来就放在这个目录里的情况）就不复制
    cmp -s "$agg_src" "$agg_dst" 2>/dev/null \
        || cp "$agg_src" "$agg_dst" \
        || die "没能把 pd_aggregate.py 复制到 $WORK_DIR，它要和 pd_test.sh 放在同一个目录"
    p_exec "python3 $WORK_DIR/pd_aggregate.py $manifest $batch_dir" \
        || die "汇总失败，各次运行的结果仍然保存在 $WORK_DIR/results 里"
    log "汇总报告：$batch_dir/汇总.md，明细数据：$batch_dir/汇总.csv"
}

# ----------------------------------------------------------------------------
# 入口
# ----------------------------------------------------------------------------
case "$STORE_THROUGH" in
    true|false) ;;
    *) die "STORE_THROUGH 只能是 true 或 false，现在是：$STORE_THROUGH" ;;
esac
case "$CONCURRENT" in
    0|1) ;;
    *) die "CONCURRENT 只能是 0 或 1，现在是：$CONCURRENT" ;;
esac
case "$BENCH_TIME" in
    ''|*[!0-9]*) die "BENCH_TIME 应该是秒数，现在是：$BENCH_TIME" ;;
esac
check_tool "$BENCH_TOOL"
for tool in $BATCH_TOOLS; do
    check_tool "$tool"
done

# vllm bench serve 的参数。它发出的是互相独立的单轮请求，没有“用户数”和“轮数”：
#   请求数 = 压测时长 × 每秒请求数，按这个请求数发完，正好用完压测时长
#   每个请求 = 共用前缀（BENCH_SHARED 个 token）+ 只属于这个请求的内容（BENCH_HISTORY 个 token），
#   相当于 multi_round_qa 里每个用户第 1 轮的请求
VBENCH_OUT="$WORK_DIR/vllm_bench_out"    # vllm bench serve 的结果文件（JSON）放在这里
VBENCH_NUM=$(awk -v t="$BENCH_TIME" -v q="$BENCH_QPS" 'BEGIN { printf "%.0f", t * q }')
case "$VBENCH_NUM" in
    ''|*[!0-9]*|0) die "压测时长 × 每秒请求数应该大于 0，现在算出的请求数是：$VBENCH_NUM（BENCH_TIME=$BENCH_TIME，BENCH_QPS=$BENCH_QPS）" ;;
esac
VBENCH_ARGS="--backend openai --base-url http://127.0.0.1:$PROXY_PORT --endpoint /v1/completions --model $BENCH_MODEL --tokenizer $BENCH_MODEL_PATH --dataset-name random --random-prefix-len $BENCH_SHARED --random-input-len $BENCH_HISTORY --random-output-len $BENCH_ANSWER --num-prompts $VBENCH_NUM --request-rate $BENCH_QPS --temperature 0 --ignore-eos --disable-tqdm --metric-percentiles 50,90,99 --save-result --result-dir $VBENCH_OUT"

# 基线分支在代码里固定关闭 D 侧的 L1 闭环，所以对它按 false 处理
if [ "$BRANCH" = mp-pd-pd-apc-baseline ]; then
    STORE_EFFECTIVE=false
else
    STORE_EFFECTIVE=$STORE_THROUGH
fi

# 把 auto.sh 里的 APC 开关改成“关闭”的替换规则
APC_ON_RE='(^|[[:space:]])--enable-prefix-caching([[:space:]]|$)'
APC_OFF_RE='(^|[[:space:]])--no-enable-prefix-caching([[:space:]]|$)'
APC_SED_OFF='s/(^|[[:space:]])--enable-prefix-caching([[:space:]]|$)/\1--no-enable-prefix-caching\2/'

LABEL="${BRANCH}_store-through-${STORE_EFFECTIVE}_p${BENCH_SHARED}+${BENCH_HISTORY}"
[ "$CONCURRENT" = 1 ] && LABEL="${LABEL}_concurrent"
# vllm bench 的结果在汇总里单独成组，不和 multi_round_qa 的结果平均到一起
if [ "$BENCH_TOOL" = vllm_bench ]; then
    LABEL="${LABEL}_vllm-bench"
    BENCH_TOOL_NAME="vllm bench serve"    # 也是用来识别压测进程的字符串
    BENCH_LOG="vllm_bench.log"
else
    BENCH_TOOL_NAME="multi-round-qa.py"
    BENCH_LOG="multi_round_qa.log"
fi

cmd="${1:-all}"
if [ "$cmd" = batch ]; then
    # batch 本身不运行测试，只打印这一行，避免把默认配置误认为要测试的配置
    log "运行编号 $RUN_ID，执行：batch"
else
    log "运行编号 $RUN_ID，分支 $BRANCH，D 侧到货即存 = $STORE_EFFECTIVE，APC 关闭，代理并发 = $CONCURRENT，压测工具 $BENCH_TOOL_NAME，压测 $BENCH_TIME 秒，执行：$cmd"
fi
case "$cmd" in
    preflight) stage_preflight ;;
    update)    stage_preflight; stage_update ;;
    launch)    stage_preflight; stage_launch ;;
    proxy)     stage_proxy ;;
    test)      stage_test ;;
    collect)   stage_collect ;;
    batch)     stage_batch ;;
    all)
        stage_preflight
        stage_update
        stage_launch
        stage_proxy
        stage_test
        stage_collect
        ;;
    *) die "不认识的步骤：$cmd。可用步骤：preflight update launch proxy test collect batch" ;;
esac
