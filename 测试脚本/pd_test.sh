#!/usr/bin/env bash
# ============================================================================
# MP+PD 一键测试流程
#
# 运行位置：46 节点（Producer，10.50.85.46）的宿主机上，不是容器里。
#           45 节点的操作全部通过 SSH 完成，45 上不需要放新文件。
#
# 用法：
#   bash pd_test.sh                  跑完整流程
#   bash pd_test.sh <步骤名>          只跑某一步，步骤名见下面 [n/6] 的标题：
#                                    preflight / update / launch / proxy / test / collect
#   STORE_THROUGH=true bash pd_test.sh   临时改本轮的到货即存开关（默认 false）
#
# 完整流程约 35 分钟，建议放在后台运行：
#   nohup bash pd_test.sh > pd_test_run.log 2>&1 &
#   tail -f pd_test_run.log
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
TRACE_SUMMARY="$ASCEND_REPO/examples/disagg_prefill/pd_trace_summary.py"

# 代码更新。只更新 LMCache-Ascend 仓库，LMCache 仓库保持现状不动
ASCEND_BRANCH="mp-pd-dev"
GIT_HTTP_PROXY="http://peulerosweb:EulerOS_123@proxyhk.huawei.com:8080"
GIT_HTTPS_PROXY="http://l00931607:LYDwj2839%3F@proxyhk.huawei.com:8080"
GIT_NO_PROXY="localhost,127.0.0.1,::1,.local,.localhost"

# 本轮测试的配置
STORE_THROUGH="${STORE_THROUGH:-false}"   # D 侧到货即存：true 或 false
SMOKE_TEST="${SMOKE_TEST:-1}"             # 压测前是否先发一条短请求检查链路
BENCH_ARGS="--num-users 10 --num-rounds 8 --qps 0.3 --shared-system-prompt 3000 --user-history-prompt 3500 --answer-len 128 --model Qwen3-32B --time 1200 --base-url http://127.0.0.1:9100/v1"

# 代理
PROXY_PY="/mnt/nvme1n1/pd-proxy-venv/bin/python"
PROXY_SCRIPT="$ASCEND_REPO/examples/disagg_prefill/pd_proxy.py"
PROXY_PORT=9100

# ----------------------------------------------------------------------------
# 基础工具
# ----------------------------------------------------------------------------
RUN_ID=$(date +%Y%m%d_%H%M%S)
PROXY_MODE=""

log()  { echo "[$(date '+%H:%M:%S')] $*"; }
step() { echo; echo "==================== $* ===================="; }
die()  { echo "!! 失败：$*" >&2; exit 1; }

# 在 D 节点(45)的宿主机上执行一条命令
to_d() {
    ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=10 \
        "root@$D_HOST" "$@"
}

# 在本机(46)的容器里执行一条命令。命令里不要用单引号以外的引号
p_exec() { docker exec "$C" bash -c "$1"; }

# 在 D 节点(45)的容器里执行一条命令。命令里不能有单引号
d_exec() { to_d "docker exec $C bash -c '$1'"; }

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

# 等两个节点的 vLLM 和 LMCache server 都能连上
wait_healthy() {
    local i ok
    for i in $(seq 1 30); do
        ok=1
        p_exec "curl -sf -o /dev/null http://127.0.0.1:8019/health" 2>/dev/null || ok=0
        p_exec "cat < /dev/null > /dev/tcp/127.0.0.1/8889" 2>/dev/null || ok=0
        d_exec "curl -sf -o /dev/null http://127.0.0.1:8019/health" 2>/dev/null || ok=0
        d_exec "cat < /dev/null > /dev/tcp/127.0.0.1/8889" 2>/dev/null || ok=0
        if [ "$ok" = 1 ]; then
            log "两个节点的 vLLM 和 LMCache server 都已就绪"
            return 0
        fi
        sleep 5
    done
    die "等待 150 秒后服务仍未全部就绪，请查看两个节点的 $WORK_DIR/vllm_server.log"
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
    step "[2/6] 更新代码：两个节点 -> origin/$ASCEND_BRANCH"
    local side old new
    for side in P D; do
        old=$(node_git "$side" "git -C $ASCEND_REPO rev-parse --short HEAD" 2>/dev/null)
        node_git "$side" "git config --global http.sslVerify false && cd $ASCEND_REPO && git fetch origin && git reset --hard origin/$ASCEND_BRANCH" \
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
    # 打点文件是追加写入的，上一轮留下的必须先挪走，否则会混进本轮的统计
    mkdir -p "$WORK_DIR/old/$RUN_ID" "$WORK_DIR/results"
    mv "$WORK_DIR/p.trace" "$WORK_DIR/proxy.trace" "$WORK_DIR/old/$RUN_ID/" 2>/dev/null
    to_d "mkdir -p $WORK_DIR/old/$RUN_ID && mv $WORK_DIR/d.trace $WORK_DIR/old/$RUN_ID/ 2>/dev/null; true"

    # 把本轮的到货即存开关写进 D 节点的 auto.sh，然后确认确实写进去了
    to_d "sed -i -E 's/(pd_store_through[^:]*:)(true|false)/\\1$STORE_THROUGH/' $AUTO_SH && grep -q 'pd_store_through[^:]*:$STORE_THROUGH' $AUTO_SH" \
        || die "没能把 pd_store_through=$STORE_THROUGH 写进 D 节点的 $AUTO_SH"
    log "D 侧到货即存（pd_store_through）= $STORE_THROUGH"

    # D 节点的 auto.sh 在最后一步会自动 SSH 到本机，执行 P 节点的 auto.sh
    log "先启动 D 节点，再由 D 节点带起 P 节点，大约需要 10 分钟"
    to_d "sed -i 's/\r\$//' $AUTO_SH && bash $AUTO_SH" \
        || die "D 节点的 auto.sh 执行失败，原因见上面的输出"
    wait_healthy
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
    cmd="$PROXY_PY $PROXY_SCRIPT $args"
    # 去掉 http_proxy / https_proxy：带着它们启动，代理访问 8019 的请求会被送到公司代理
    clean="env -u http_proxy -u https_proxy -u all_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY"

    # 代理用的 venv 可能建在宿主机上，也可能建在容器里：哪里能导入依赖就在哪里启动
    if "$PROXY_PY" -c "import fastapi, uvicorn, httpx" >/dev/null 2>&1; then
        PROXY_MODE="宿主机"
        $clean nohup $cmd > "$WORK_DIR/proxy.log" 2>&1 &
    else
        PROXY_MODE="容器"
        docker exec -d "$C" bash -c "$clean $cmd > $WORK_DIR/proxy.log 2>&1"
    fi
    log "代理已在$PROXY_MODE 上启动，日志：$WORK_DIR/proxy.log"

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
    sent=$(grep -c "kind=pd_send" "$WORK_DIR/p.trace" 2>/dev/null)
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
    local started
    log "python multi-round-qa.py $BENCH_ARGS"
    started=$(date +%s)
    # 先删掉上一次的结果文件，压测结束后才能确认这次确实生成了新结果
    p_exec "rm -f $BENCH_DIR/summary.csv"
    p_exec "cd $BENCH_DIR && python multi-round-qa.py $BENCH_ARGS" 2>&1 | tee "$WORK_DIR/multi_round_qa.log"
    p_exec "test -s $BENCH_DIR/summary.csv" \
        || die "压测没有生成 summary.csv，请查看 $WORK_DIR/multi_round_qa.log"
    log "压测结束，用时 $(( ($(date +%s) - started) / 60 )) 分钟"
}

stage_collect() {
    step "[6/6] 收集、分析并归档结果"
    local out errors p_ad d_ad p_lm d_lm
    sleep 5    # 等最后几条打点记录写完
    out="$WORK_DIR/results/${RUN_ID}_store-through-$STORE_THROUGH"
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

    # 附带保存：压测的原始数据和日志，下次运行会被覆盖；以及本轮的代码版本和配置
    cp "$BENCH_DIR/summary.csv" "$WORK_DIR/multi_round_qa.log" "$out/extra/" 2>/dev/null
    errors=$(grep -cE "raised (APIError|ReadTimeout|RemoteProtocolError|TimeoutError)|EngineCore encountered" \
        "$WORK_DIR/multi_round_qa.log" 2>/dev/null)
    p_ad=$(p_exec "git -C $ASCEND_REPO rev-parse --short HEAD")
    d_ad=$(d_exec "git -C $ASCEND_REPO rev-parse --short HEAD")
    p_lm=$(p_exec "git -C $LMCACHE_REPO rev-parse --short HEAD")
    d_lm=$(d_exec "git -C $LMCACHE_REPO rev-parse --short HEAD")
    {
        echo "运行编号: $RUN_ID"
        echo "D 节点: $D_HOST    P 节点: $P_HOST"
        echo "D 侧到货即存 pd_store_through: $STORE_THROUGH"
        echo "LMCache-Ascend 分支: $ASCEND_BRANCH"
        echo "LMCache-Ascend 提交: P 节点 $p_ad    D 节点 $d_ad"
        echo "LMCache 提交:        P 节点 $p_lm    D 节点 $d_lm"
        echo "代理运行位置: ${PROXY_MODE:-未记录}"
        echo "测试命令: python multi-round-qa.py $BENCH_ARGS"
        echo "压测日志中的请求异常: ${errors:-0} 处"
    } > "$out/extra/run_info.txt"
    [ "${errors:-0}" -gt 0 ] && log "警告：压测日志里有 $errors 处请求异常，建议检查后再使用这组数据"

    step "全部完成"
    log "结果文件夹：$out"
    ls -l "$out" "$out/extra" | grep -v "^total"
    echo
    cat "$out/pd_trace_summary.txt"
}

# ----------------------------------------------------------------------------
# 入口
# ----------------------------------------------------------------------------
case "$STORE_THROUGH" in
    true|false) ;;
    *) die "STORE_THROUGH 只能是 true 或 false，现在是：$STORE_THROUGH" ;;
esac

cmd="${1:-all}"
log "运行编号 $RUN_ID，D 侧到货即存 = $STORE_THROUGH，执行步骤：$cmd"
case "$cmd" in
    preflight) stage_preflight ;;
    update)    stage_preflight; stage_update ;;
    launch)    stage_preflight; stage_launch ;;
    proxy)     stage_proxy ;;
    test)      stage_test ;;
    collect)   stage_collect ;;
    all)
        stage_preflight
        stage_update
        stage_launch
        stage_proxy
        stage_test
        stage_collect
        ;;
    *) die "不认识的步骤：$cmd。可用步骤：preflight update launch proxy test collect" ;;
esac
