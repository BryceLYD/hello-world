#!/usr/bin/env bash
# ============================================================================
# MP+PD 一键测试流程
#
# 运行位置：46 节点（Producer，10.50.85.46）的宿主机上，不是容器里。
#           45 节点的操作全部通过 SSH 完成，45 上不需要放新文件。
#           pd_aggregate.py 要和本脚本放在同一个目录。
#
# 用法：
#   bash pd_test.sh                  用 mp-pd-dev 分支跑一次完整流程
#   bash pd_test.sh batch            连续测试多个分支，每个分支跑多次，最后汇总平均结果
#   bash pd_test.sh <步骤名>          只跑某一步，步骤名见下面 [n/6] 的标题：
#                                    preflight / update / launch / proxy / test / collect
#
#   跑单次时，在命令前面加变量可以改分支和配置：
#     BRANCH=mp-pd-dev-concurrent    bash pd_test.sh   并发代理分支
#     BRANCH=mp-pd-pd-apc-baseline   bash pd_test.sh   PD+APC 基线分支，D 侧自动开启 APC
#     STORE_THROUGH=true             bash pd_test.sh   D 侧到货即存，单次运行默认 false
#     APC_D=1                        bash pd_test.sh   D 侧开启 vLLM 自带的前缀缓存（APC）
#
# 一次完整流程约 35 分钟。batch 的总时间 = 每轮的分支数 × 轮数 × 35 分钟。
# 建议放在后台运行：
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
BRANCH="${BRANCH:-mp-pd-dev}"          # 测试的分支，两个节点都更新到 origin/ 上的这个分支
STORE_THROUGH="${STORE_THROUGH:-false}"  # D 侧到货即存。PD+APC 基线分支固定关闭，这一项对它无效
APC_P="${APC_P:-0}"          # P 侧是否开启 vLLM 自带的前缀缓存（APC）：1 开，0 关
APC_D="${APC_D:-}"           # D 侧的 APC。留空时按分支取默认值
CONCURRENT="${CONCURRENT:-}"  # 代理是否同时发出 prefill 和 decode 请求：1 或 0。留空时按分支取默认值
SMOKE_TEST="${SMOKE_TEST:-1}"           # 压测前是否先发一条短请求检查链路
BENCH_TIMEOUT="${BENCH_TIMEOUT:-2700}"  # 压测最多运行多少秒，超过就强制停止（正常约 1260 秒）
BENCH_ARGS="--num-users 10 --num-rounds 8 --qps 0.3 --shared-system-prompt 3000 --user-history-prompt 3500 --answer-len 128 --model Qwen3-32B --time 1200 --base-url http://127.0.0.1:9100/v1"

# 各分支的默认配置
#   mp-pd-pd-apc-baseline：方案要求 D 侧开启 APC
#   mp-pd-dev-concurrent： 要测试的功能是代理同时发出两个请求
case "$BRANCH" in
    mp-pd-pd-apc-baseline)
        APC_D="${APC_D:-1}"
        CONCURRENT="${CONCURRENT:-0}"
        ;;
    mp-pd-dev-concurrent)
        APC_D="${APC_D:-0}"
        CONCURRENT="${CONCURRENT:-1}"
        ;;
    *)
        APC_D="${APC_D:-0}"
        CONCURRENT="${CONCURRENT:-0}"
        ;;
esac

# 代理
PROXY_PY="/mnt/nvme1n1/pd-proxy-venv/bin/python"
PROXY_PORT=9100

# ----------------------------------------------------------------------------
# batch（连续测试）的安排
#   BATCH_RUNS 的每一行是一组运行：先是分支名，后面跟要额外设置的变量，都可以不写。
#   运行顺序是轮流的：每行各跑一次算一轮，一共跑 BATCH_REPEATS 轮。
#   轮流运行可以让三个分支的测试时间交错开，减少节点负载随时间变化带来的偏差。
# ----------------------------------------------------------------------------
BATCH_REPEATS="${BATCH_REPEATS:-3}"    # 每个分支跑几次
BATCH_RUNS=(
    "mp-pd-dev STORE_THROUGH=true"
    "mp-pd-dev-concurrent STORE_THROUGH=true"
    "mp-pd-pd-apc-baseline"
)

# ----------------------------------------------------------------------------
# 基础工具
# ----------------------------------------------------------------------------
RUN_ID=$(date +%Y%m%d_%H%M%S)
PROXY_MODE=""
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

# 把一份 auto.sh 里的 APC 开关设成指定状态
APC_ON_RE='(^|[[:space:]])--enable-prefix-caching([[:space:]]|$)'
APC_OFF_RE='(^|[[:space:]])--no-enable-prefix-caching([[:space:]]|$)'
APC_SED_ON='s/(^|[[:space:]])--no-enable-prefix-caching([[:space:]]|$)/\1--enable-prefix-caching\2/'
APC_SED_OFF='s/(^|[[:space:]])--enable-prefix-caching([[:space:]]|$)/\1--no-enable-prefix-caching\2/'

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
        node_exec D "curl -sf -o /dev/null http://127.0.0.1/8019/health" 2>/dev/null || ok=0
        node_exec D "cat < /dev/null > /dev/tcp/127.0.0.1/8889" 2>/dev/null || ok=0
        if [ "$ok" = 1 ]; then
            log "两个节点的 vLLM 和 LMCache server 都已就绪"
            return 0
        fi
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
    to_d "sed -i -E 's/(pd_store_through[^:]*:)(true|false)/\\1$STORE_THROUGH/' $AUTO_SH && grep -q 'pd_store_through[^:]*:$STORE_THROUGH' $AUTO_SH" \
        || die "没能把 pd_store_through=$STORE_THROUGH 写进 D 节点的 $AUTO_SH"
    if [ "$BRANCH" = mp-pd-pd-apc-baseline ]; then
        log "PD+APC 基线分支固定关闭 D 侧的 L1 闭环，到货即存开关对它不起作用"
    else
        log "D 侧到货即存（pd_store_through）= $STORE_THROUGH"
    fi

    # APC 开关写进两个节点的 auto.sh。匹配时要求开关前面是行首或空格，
    # 这样不会把 --no-enable-prefix-caching 里的 --enable-prefix-caching 误当成开启状态
    if [ "$APC_D" = 1 ]; then
        to_d "sed -i -E '$APC_SED_ON' $AUTO_SH && grep -Eq '$APC_ON_RE' $AUTO_SH && ! grep -Eq '$APC_OFF_RE' $AUTO_SH" \
            || die "没能在 D 节点的 $AUTO_SH 里开启 APC"
    else
        to_d "sed -i -E '$APC_SED_OFF' $AUTO_SH && grep -Eq '$APC_OFF_RE' $AUTO_SH && ! grep -Eq '$APC_ON_RE' $AUTO_SH" \
            || die "没能在 D 节点的 $AUTO_SH 里关闭 APC"
    fi
    if [ "$APC_P" = 1 ]; then
        sed -i -E "$APC_SED_ON" "$AUTO_SH"
        { grep -Eq "$APC_ON_RE" "$AUTO_SH" && ! grep -Eq "$APC_OFF_RE" "$AUTO_SH"; } \
            || die "没能在本机的 $AUTO_SH 里开启 APC"
    else
        sed -i -E "$APC_SED_OFF" "$AUTO_SH"
        { grep -Eq "$APC_OFF_RE" "$AUTO_SH" && ! grep -Eq "$APC_ON_RE" "$AUTO_SH"; } \
            || die "没能在本机的 $AUTO_SH 里关闭 APC"
    fi
    log "APC：P 侧 $([ "$APC_P" = 1 ] && echo 开启 || echo 关闭)，D 侧 $([ "$APC_D" = 1 ] && echo 开启 || echo 关闭)"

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
    step "[5/6] 运行压测，大约需要 21 分钟"
    local started bench_pid
    log "python multi-round-qa.py $BENCH_ARGS"
    started=$(date +%s)
    # 清掉上一次运行可能残留的压测进程，以及上一次的结果文件。
    # 结果文件压测结束后才会写出，先删掉才能确认这次确实生成了新结果
    docker exec "$C" pkill -f "multi-round-qa.py" 2>/dev/null
    p_exec "rm -f $BENCH_DIR/summary.csv"
    p_exec "cd $BENCH_DIR && python multi-round-qa.py $BENCH_ARGS" 2>&1 | tee "$WORK_DIR/multi_round_qa.log" &
    bench_pid=$!
    # 压测卡住时不能一直等下去，否则后面的运行都无法开始
    while kill -0 "$bench_pid" 2>/dev/null; do
        sleep 15
        if [ $(( $(date +%s) - started )) -ge "$BENCH_TIMEOUT" ]; then
            docker exec "$C" pkill -f "multi-round-qa.py" 2>/dev/null
            sleep 5
            kill "$bench_pid" 2>/dev/null
            die "压测超过 $(( BENCH_TIMEOUT / 60 )) 分钟仍未结束，已强制停止。请查看 $WORK_DIR/multi_round_qa.log"
        fi
    done
    p_exec "test -s $BENCH_DIR/summary.csv" \
        || die "压测没有生成 summary.csv，请查看 $WORK_DIR/multi_round_qa.log"
    log "压测结束，用时 $(( ($(date +%s) - started) / 60 )) 分钟"
}

stage_collect() {
    step "[6/6] 收集、分析并归档结果"
    local out errors p_ad d_ad p_lm d_lm a b v
    sleep 5    # 等最后几条打点记录写完
    out="$WORK_DIR/results/${RUN_ID}_${LABEL}"
    mkdir -p "$out/extra"

    # 1. 用 test.py 读出压测结果
    p_exec "cd $BENCH_DIR && python test.py" > "$out/multi_round_qa_result.txt" 2>&1 \
        || log "警告：test.py 报错了，内容见 $out/multi_round_qa_result.txt"
    log "压测结果：$out/multi_round_qa_result.txt"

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
    p_exec "cat $BENCH_DIR/summary.csv" > "$out/extra/summary.csv" 2>/dev/null
    cp "$WORK_DIR/multi_round_qa.log" "$out/extra/" 2>/dev/null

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
    errors=$(grep -cE "raised (APIError|ReadTimeout|RemoteProtocolError|TimeoutError)" \
        "$WORK_DIR/multi_round_qa.log" 2>/dev/null)
    hc "压测工具报错的请求" "$errors"

    # 供参考的两项，不属于异常
    v=$(to_d "grep -o 'Prefix cache hit rate: [0-9.]*%' $WORK_DIR/vllm_server.log | awk '{s+=\$5; n++} END {print (n>0)? s/n : 0}'" 2>/dev/null)
    APC_HIT="${v:-0}"
    v=$(count_t "kind=l1_store_submit" "$WORK_DIR/d.trace")
    L1_STORE_D="${v:-0}"
    echo "供参考：D 侧 vLLM 日志里 APC 命中率的平均值为 $(printf '%.1f' "$APC_HIT")%；D 侧写入 L1 的打点记录共 $L1_STORE_D 条"

    # 6. 记录本轮的代码版本和配置
    p_ad=$(p_exec "git -C $ASCEND_REPO rev-parse --short HEAD")
    d_ad=$(node_exec D "git -C $ASCEND_REPO rev-parse --short HEAD")
    p_lm=$(p_exec "git -C $LMCACHE_REPO rev-parse --short HEAD")
    d_lm=$(node_exec D "git -C $LMCACHE_REPO rev-parse --short HEAD")
    {
        echo "运行编号: $RUN_ID"
        echo "分支: $BRANCH"
        echo "LMCache-Ascend 提交: P 节点 $p_ad，D 节点 $d_ad"
        echo "LMCache 提交: P 节点 $p_lm，D 节点 $d_lm"
        echo "代理: $PROXY_MODE"
        echo "代理运行位置: ${PROXY_RUN_AT:-未记录}"
        echo "D 侧 APC: $([ "$APC_D" = 1 ] && echo 开启 || echo 关闭)"
        echo "P 侧 APC: $([ "$APC_P" = 1 ] && echo 开启 || echo 关闭)"
        echo "D 侧到货即存: $STORE_THROUGH"
        echo "测试命令: python multi-round-qa.py $BENCH_ARGS"
        echo "D 节点: $D_HOST    P 节点: $P_HOST"
    } > "$out/extra/run_info.txt"

    step "本次运行完成"
    log "结果文件夹：$out"
    echo "$out" > "$WORK_DIR/last_result_dir"
    ls -l "$out" | grep -v "^total"
    echo
    cat "$out/pd_trace_summary.txt"
}

# ----------------------------------------------------------------------------
# 连续测试：按 BATCH_RUNS 和 BATCH_REPEATS 轮流运行，最后汇总
# ----------------------------------------------------------------------------
stage_batch() {
    local total round spec branch extra n dir manifest batch_dir
    total=$(( ${#BATCH_RUNS[@]} * BATCH_REPEATS ))
    batch_dir="$WORK_DIR/results/batch_$(date +%Y%m%d_%H%M%S)"
    mkdir -p "$batch_dir"
    manifest="$batch_dir/manifest.tsv"
    : > "$manifest"
    log "连续测试开始：${#BATCH_RUNS[@]} 组运行，每组 $BATCH_REPEATS 次，共 $total 次，预计约 $(( total * 35 )) 分钟"
    log "运行顺序是轮流的：每一轮把各组各跑一次。汇总结果将写入 $batch_dir"

    n=0
    for round in $(seq 1 "$BATCH_REPEATS"); do
        for spec in "${BATCH_RUNS[@]}"; do
            n=$((n + 1))
            branch="${spec%% *}"
            extra="${spec#* }"
            [ "$extra" = "$spec" ] && extra=""
            step "连续测试：第 $n/$total 次（第 $round 轮），分支 $branch${extra:+，设置 $extra}"
            # 每次运行都是一个完整的流程：更新代码、拉起服务、代理、压测、收集
            if env $extra BRANCH="$branch" bash "$0" all; then
                dir=$(cat "$WORK_DIR/last_result_dir" 2>/dev/null)
                printf '%s\tok\t%s\n' "$branch" "$dir" >> "$manifest"
            else
                printf '%s\tfailed\t\n' "$branch" >> "$manifest"
                log "第 $n 次运行失败，继续下一次"
            fi
        done
    done

    step "汇总 $total 次运行的结果"
    cp "$(dirname "$0")/pd_aggregate.py" "$WORK_DIR/pd_aggregate.py" \
        || die "找不到 pd_aggregate.py，它要和 pd_test.sh 放在同一个目录"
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
case "$APC_P$APC_D" in
    00|01|10|11) ;;
    *) die "APC_P 和 APC_D 只能是 0 或 1，现在是：$APC_P 和 $APC_D" ;;
esac
case "$CONCURRENT" in
    0|1) ;;
    *) die "CONCURRENT 只能是 0 或 1，现在是：$CONCURRENT" ;;
esac
LABEL="${BRANCH}_apcD-${APC_D}_apcP-${APC_P}_store-through-${STORE_THROUGH}"
[ "$CONCURRENT" = 1 ] && LABEL="${LABEL}_concurrent"

cmd="${1:-all}"
log "运行编号 $RUN_ID，分支 $BRANCH，D 侧到货即存 = $STORE_THROUGH，D 侧 APC = $APC_D，P 侧 APC = $APC_P，代理并发 = $CONCURRENT，执行：$cmd"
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
