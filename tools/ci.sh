#!/usr/bin/env bash
# ============================================================================
# WeakNet CI 自动化脚本（唯一入口）
#
# 编译 → 打包 → 部署 → 测试
#
# 用法:
#   ./tools/ci.sh                    # 日常：编译+部署+测试
#   ./tools/ci.sh --commit           # 归档后：commit+push+编译+部署+测试
#   ./tools/ci.sh --local-only       # 只编译不部署
#   ./tools/ci.sh --skip-push        # 不 push
#   ./tools/ci.sh --skip-deploy      # 不部署
#   ./tools/ci.sh --skip-test        # 不测试
#
# 环境变量:
#   SYSROOT_DIR - ARM64 Sysroot 路径（默认: /opt/sysroot-bullseye-arm64）
#   BOARD       - 开发板 SSH 地址（默认: radxa@radxa-cubie-a7a.local 或 board）
# ============================================================================
set -euo pipefail

# ---- 配置 ----
SYSROOT_DIR="${SYSROOT_DIR:-/opt/sysroot-bullseye-arm64}"
BOARD="${BOARD:-radxa@radxa-cubie-a7a.local}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST_DIR="${ROOT}/dist-arm64"
REPORT_DIR="${ROOT}/ci-reports"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)

# ---- 参数解析 ----
DO_COMMIT=false
LOCAL_ONLY=false
SKIP_PUSH=false
SKIP_DEPLOY=false
SKIP_TEST=false
ENABLE_GUARD=false
for arg in "$@"; do
    case $arg in
        --commit) DO_COMMIT=true ;;
        --local-only) LOCAL_ONLY=true; SKIP_PUSH=true; SKIP_DEPLOY=true; SKIP_TEST=true ;;
        --skip-push) SKIP_PUSH=true ;;
        --skip-deploy) SKIP_DEPLOY=true ;;
        --skip-test) SKIP_TEST=true ;;
        --enable-guard) ENABLE_GUARD=true ;;
        --help|-h)
            echo "用法: $0 [--commit] [--local-only] [--skip-push] [--skip-deploy] [--skip-test] [--enable-guard]"
            echo ""
            echo "  --commit      git commit + push（归档后使用）"
            echo "  --local-only  只编译不部署"
            echo "  --skip-push   不 push"
            echo "  --skip-deploy 不部署到开发板"
            echo "  --skip-test   不运行开发板测试"
            echo "  --enable-guard 落盘并 enable 系统健康看门狗（默认只落盘不启用）"
            echo ""
            echo "环境变量:"
            echo "  SYSROOT_DIR=路径   ARM64 Bullseye Sysroot（默认: /opt/sysroot-bullseye-arm64）"
            echo "  BOARD=主机或别名   开发板地址（默认: radxa@radxa-cubie-a7a.local 或 board）"
            exit 0
            ;;
        *) echo "未知参数: $arg"; exit 1 ;;
    esac
done

# ---- 颜色 ----
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
pass() { echo -e "${GREEN}✅ $1${NC}"; }
fail() { echo -e "${RED}❌ $1${NC}"; exit 1; }
info() { echo -e "${CYAN}ℹ️  $1${NC}"; }
warn() { echo -e "${YELLOW}⚠️  $1${NC}"; }

# ---- 创建报告目录 ----
mkdir -p "${REPORT_DIR}"
REPORT="${REPORT_DIR}/ci_${TIMESTAMP}.txt"
log() { echo "$1" | tee -a "$REPORT"; }

# ---- 版本单一来源（仓库根 VERSION，OTA releases/<version> 与包名都用它） ----
VERSION="$(tr -d '[:space:]' < "${ROOT}/VERSION" 2>/dev/null || echo "")"
if ! [[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "仓库根 VERSION 缺失或非法（需一行 X.Y.Z）：'${VERSION}'"
fi

# ============================================================
log "=============================================="
log "  WeakNet CI — $(date)"
log "=============================================="

# ============================================================
# Step 1: Git commit + push（可选）
# ============================================================
if [ "$DO_COMMIT" = true ]; then
    log ""
    log "===== Step 1: Git 提交 ====="

    if [ -n "$(git status --porcelain)" ]; then
        cd "$ROOT"
        # S9 残留修复：本机常有多个会话共享同一 worktree，`git add -A` 会把
        # 其它会话的未跟踪文件（WIP 源码、临时二进制、VERSION 之类）一并扫进
        # 归档提交。改为两级：-u 只暂存已跟踪文件的改动/删除；新增文件仅放行
        # openspec/（归档把 changes/<name> 移动为 archive/<name> 时产生的新
        # 路径都在其下，含 ai_snapshot.json 之外的全部归档产物）。
        git add -u
        git add openspec/
        if ! git diff --cached --quiet; then
            git commit -m "chore: harness 归档后全量提交

$(git diff --cached --stat | tail -1)"
            pass "提交完成"
        else
            info "无已跟踪改动或 openspec 新增文件，无需提交"
        fi
    else
        info "工作区干净，无需提交"
    fi

    if [ "$SKIP_PUSH" = false ]; then
        BRANCH=$(git branch --show-current)
        cd "$ROOT"
        git push origin "$BRANCH" && pass "推送成功" || fail "推送失败"
    else
        info "跳过推送"
    fi
fi

# ============================================================
# Step 2: ARM64 编译 + 打包（宿主机原生交叉编译）
# ============================================================
log ""
log "===== Step 2: ARM64 编译 + 打包 ====="

# 使用宿主机裸机原生交叉编译（/opt/sysroot-bullseye-arm64 + clang -j$(nproc)），
# 完全脱离 QEMU 模拟与 Docker 容器，耗时从 ~15 分钟降至 ~40 秒。
BUILD_STATUS=0
if [ ! -d "${SYSROOT_DIR}" ] || [ ! -f "${ROOT}/cmake/toolchain-arm64-cross.cmake" ]; then
    fail "缺少 Sysroot (${SYSROOT_DIR}) 或工具链文件。请先运行 sudo ./scripts/setup_arm64_sysroot.sh 初始化"
fi

info "使用宿主机裸机原生交叉编译 (Clang + Bullseye Sysroot, -j$(nproc))"
(
    set -euo pipefail
    cd "${ROOT}"

    echo "--- CMake 配置（宿主机原生交叉编译）---"
    cmake -B build-arm64-native \
          -DCMAKE_TOOLCHAIN_FILE="${ROOT}/cmake/toolchain-arm64-cross.cmake" \
          -DCMAKE_BUILD_TYPE=Debug \
          -DBUILD_EBPF=ON 2>&1

    echo "--- 编译服务端 + eBPF + 客户端 (-j$(nproc)) ---"
    cmake --build build-arm64-native --target weaknet-dbus-server history_query_tool weaknet weaknet_cli weaknet_health_guard test_client_bin test_ebpf test_crash_handler ebpf -j"$(nproc)" 2>&1

    # ===== Qt 本地看板（可选产物）=====
    #
    # 独立 CMake project（见 qt_dashboard/CMakeLists.txt 头注释：不接入根构建，
    # 因为看板是可选人机界面，不是所有部署都装显示器）。
    #
    # **失败不中断主构建**：看板不参与任何业务链路，服务端/客户端/eBPF 才是
    # 发布主体。看板编不出来就跳过，发布照常（后面的 install 用 -f 判存在）。
    #
    # sysroot 里必须有 Qt5（实测 /opt/sysroot-bullseye-arm64/usr/lib/
    # aarch64-linux-gnu/cmake/Qt5 存在，板端也有运行时库 5.15.2）。
    DASHBOARD_BIN="build-qt-dashboard-arm64/weaknet_dashboard"
    echo "--- 交叉编译 Qt 看板 ---"
    if cmake -S qt_dashboard -B build-qt-dashboard-arm64 \
             -DCMAKE_TOOLCHAIN_FILE="${ROOT}/cmake/toolchain-arm64-cross.cmake" \
             -DCMAKE_BUILD_TYPE=Debug \
             -DWEAKN_DASHBOARD_WITH_UI=ON \
             -DWEAKNET_CLIENT_LIB="${ROOT}/build-arm64-native/client/lib/libweaknet.so" \
             >/dev/null 2>&1 \
       && cmake --build build-qt-dashboard-arm64 -j"$(nproc)" 2>&1; then
        if [ -f "${DASHBOARD_BIN}" ]; then
            echo "看板产物: $(file -b "${DASHBOARD_BIN}")"
        else
            echo "警告: 看板构建报告成功但找不到 ${DASHBOARD_BIN}——本次不含看板"
        fi
    else
        echo "警告: Qt 看板编译失败——本次发布不含看板（业务链路不受影响）"
    fi

    echo "--- 打包 dist-arm64 ---"
    rm -rf dist-arm64
    mkdir -p dist-arm64/server/bin dist-arm64/server/build dist-arm64/server/test \
             dist-arm64/client/bin dist-arm64/client/lib dist-arm64/lib dist-arm64/tools

    install -m 0755 build-arm64-native/server/weaknet-dbus-server dist-arm64/server/bin/
    install -m 0755 build-arm64-native/server/history_query_tool dist-arm64/server/bin/
    install -m 0755 build-arm64-native/server/test/test_ebpf dist-arm64/server/test/
    install -m 0755 build-arm64-native/server/test/test_crash_handler dist-arm64/server/test/
    for f in build-arm64-native/server/build/*.bpf.o; do install -m 0644 "$f" dist-arm64/server/build/ 2>/dev/null || true; done
    install -m 0755 build-arm64-native/client/bin/test_client_bin dist-arm64/client/bin/test-client
    install -m 0755 build-arm64-native/client/bin/weaknet_cli dist-arm64/client/bin/weaknet-cli
    install -m 0755 build-arm64-native/client/bin/weaknet_health_guard dist-arm64/client/bin/weaknet-health-guard
    install -m 0755 client/weaknet-offline-diag dist-arm64/client/bin/weaknet-offline-diag
    # 客户端库带 SONAME：产物是 libweaknet.so.1.1.0 + 软链 .so.1 / .so。
    # 必须用 cp -a 保留整条链——`install libweaknet.so` 只落一个同名真文件，
    # 而 weaknet-cli 的 DT_NEEDED 记的是 `libweaknet.so.1`，板上会
    # "cannot open shared object file"。RUNPATH 是 `$ORIGIN/../lib`，
    # 因此这三个条目必须一起躺在 client/lib 里。
    cp -a build-arm64-native/client/lib/libweaknet.so* dist-arm64/client/lib/
    # 看板与 weaknet-cli 同目录（client/bin），库在 ../lib —— RUNPATH 是
    # `$ORIGIN/../lib`，两者相对位置必须保持这个关系。
    if [ -f "${DASHBOARD_BIN}" ]; then
        install -m 0755 "${DASHBOARD_BIN}" dist-arm64/client/bin/weaknet-dashboard
    fi
    # 系统健康看门狗不需要额外脚本随包下发：方案 B 直接喂平台驱动导出的
    # /dev/watchdog，不加载自建模块、不改驱动绑定，因此没有「接管/归还」
    # 这一步。guard 本体在上一段已装到 client/bin。
    install -m 0755 "AI-assisted analysis/edge_network_rag.py" dist-arm64/edge_network_rag.py
    install -m 0644 "AI-assisted analysis/network_knowledge_base.py" dist-arm64/network_knowledge_base.py
    cp -a "${SYSROOT_DIR}/usr/local/lib/libbpf.so"* dist-arm64/lib/ 2>/dev/null || true

    # OTA 发布物：VERSION 与升级脚本随包下发；manifest.sha256 由板端 adopt
    # 现场按实际落地文件生成（包路径与板端部署内容必然一致）。
    install -m 0644 "${ROOT}/VERSION" dist-arm64/VERSION
    install -m 0755 "${ROOT}/tools/weaknet-local-update.sh" dist-arm64/weaknet-local-update.sh

    # 内核模块（观测面）：weaknet_cpu_stat 是 CPU 压力的数据来源，
    # 服务端 host_pressure 插件经 /dev/weaknet_cpu_stat 读取它。
    #
    # 为什么也要打进 OTA 包：模块与用户态消费者共享 kmod/weaknet_kmod_abi.h，
    # 两者的 ABI 版本必须同源发布。若模块靠板端就地编译，就会出现"用户态
    # 升了、模块还是旧的"这种跨版本错配，而 abi_mismatch 虽然能拦住错误数据，
    # 却会让观测能力静默失效。
    #
    # 编译失败**不中断**主构建：这是实验性观测模块，缺它业务链路照常运行
    # （host_pressure 报 unavailable），不该因为它让整个发布卡住。
    echo "--- 交叉编译 kmod（宿主机原生，vermagic 校验）---"
    if "${ROOT}/tools/kmod_cross_build.sh" --out dist-arm64/kmod 2>&1; then
        echo "kmod 产物:"
        ls -1 dist-arm64/kmod/*.ko 2>/dev/null || echo "  (无)"
    else
        echo "警告: kmod 交叉编译失败——本次发布不含内核模块，观测面将报 unavailable（不影响业务链路）"
        rm -rf dist-arm64/kmod
    fi

    echo "产物: $(find dist-arm64 -type f | wc -l) 个文件"
    file dist-arm64/server/bin/weaknet-dbus-server

    echo "--- ccache 统计 ---"
    if command -v ccache >/dev/null 2>&1; then
        ccache -s 2>/dev/null | grep -E "cache hit|cache miss|hit rate|files in cache|cache size" || true
    fi
) 2>&1 | tee -a "$REPORT" || BUILD_STATUS=${PIPESTATUS[0]}

if [ "$BUILD_STATUS" -ne 0 ]; then
    fail "ARM64 编译/打包失败（退出码 ${BUILD_STATUS}）——中止：不打印成功、不进入部署，板端保持旧版本"
fi
pass "编译 + 打包完成"

if [ "$LOCAL_ONLY" = true ]; then
    log ""
    pass "本地编译完成（跳过部署）"
    exit 0
fi

# ============================================================
# Step 3: 部署到开发板
# ============================================================
if [ "$SKIP_DEPLOY" = false ]; then
    log ""
    log "===== Step 3: 部署到开发板 ====="

    if [ "${BOARD}" != "board" ] && ! ping -c 1 -W 2 "${BOARD#*@}" >/dev/null 2>&1; then
        fail "开发板不可达"
    fi

    # ---- 部署期间暂停健康判据 ----
    #
    # 下面某一步要 stop weaknet-server，直到 adopt 完成才恢复，间隔可达
    # 数分钟 —— 远超 health-guard 的 12 秒容忍窗口（kInactiveGraceSec）。没有这个标记，每次
    # 部署都会把「服务被我停了」判成「服务死了」，然后在部署中途复位整机
    # （最坏落点是指针已翻、release 未转正）。标记由 guard 识别为
    # 「人工声明的受控过渡」，期间只喂狗不判定，且有 30 分钟自动过期。
    #
    # 必须在停服**之前**创建。清理走 EXIT 陷阱，覆盖所有失败/中断路径。
    ssh "${BOARD}" "sudo install -d -m 0755 /var/lib/weaknet && \
        sudo touch /var/lib/weaknet/health-guard-maintenance" \
        || warn "无法创建健康判据维护标记（若 health-guard 已启用，本次部署可能触发误复位）"
    DEPLOY_MAINT_ARMED=true
    cleanup_maint_flag() {
        if [ "${DEPLOY_MAINT_ARMED:-false}" = true ]; then
            # 先确保服务在跑，再解除标记。
            #
            # 顺序不能反：若部署在中途失败（服务已被 stop、adopt 未完成），
            # 先清标记就会让 guard 立刻看到一个不在的服务，12 秒后复位整机。
            # 那时运维看到的是「板子自己重启了」而不是「部署失败了」，
            # 真因被复位抹掉。
            #
            # 尽力而为：start 失败也照样清标记 —— 标记残留等于永久暂停
            # 保护（虽然 30 分钟会自动过期），比误复位更糟。服务真起不来时，
            # guard 判失败并复位反而是正确的自愈路径。
            ssh "${BOARD}" "systemctl is-active -q weaknet-server 2>/dev/null || \
                sudo systemctl start weaknet-server 2>/dev/null || true" || true
            ssh "${BOARD}" "sudo rm -f /var/lib/weaknet/health-guard-maintenance" 2>/dev/null || true
            DEPLOY_MAINT_ARMED=false
        fi
    }
    trap cleanup_maint_flag EXIT INT TERM

    # 停服 + 清理 __pycache__（root 属主 .pyc，radxa 用户无法 unlink，
    # 曾导致 rsync --delete 恒失败，实测踩过 3 次）。
    # 不再删除旧扁平布局的 server/client 子目录：首次 adopt 会把整个旧布局
    # 归档为 releases/legacy-flat——在兼容软链建立后直接 rm server/build
    # 会经软链误删当前 release 的 .bpf.o（OTA 布局切换期的坑）。
    ssh "${BOARD}" "sudo systemctl stop weaknet-server 2>/dev/null || true; sudo killall weaknet-dbus-server 2>/dev/null || true; sudo rm -rf /home/radxa/weaknet/__pycache__ 2>/dev/null || true"

    # 整个暂存区清空（2026-11-01 完整 ci.sh 实跑暴露的第二个缺陷）。
    #
    # 暂存区是纯粹的**中转目录**：rsync 把 dist-arm64 灌进来，adopt 再把内容
    # 搬进 releases/<ver>，中间没有任何东西需要跨次保留。但历史遗留会在里面
    # 攒下 root 属主文件——服务曾把 .deploy-staging/server 当工作目录写日志，
    # 于是留下 server/server/log、server/logs（Oct 22 的 52MB 日志）。
    # radxa 用户的 rsync --delete 删不掉 root 属主文件，于是**每次部署都恒败**：
    #   rsync: delete_file: unlink(...log) failed: Permission denied (13)
    #   rsync error: some files/attrs were not transferred (code 23)
    # 之前只清了 __pycache__，属于打地鼠；这里直接整目录移除，radxa 重新创建。
    ssh "${BOARD}" "sudo rm -rf /home/radxa/weaknet/.deploy-staging" \
        || warn "暂存区清空失败——若含 root 属主残留，本轮 rsync 可能失败"

    # 只同步 dist-arm64 编译产物到暂存目录（不碰 releases/current/data/config），
    # 由下方 weaknet-local-update.sh adopt 原子迁入 releases/${VERSION}。
    # 旧版遗留的 data/、config/、日志与本次 rsync 彻底解耦（不再依赖 exclude 保护）。
    rsync -az --delete -e ssh "${DIST_DIR}/" "${BOARD}:/home/radxa/weaknet/.deploy-staging/" \
        || fail "rsync 部署失败——板端可能仍是旧产物"

    # 旧 web-dashboard 已废弃删除：前端统一由 Large-Model-Application（Next.js）承载，
    # 开发板只保留 eBPF + C++ 底座。此处顺带停用并清理板上遗留的 weaknet-web 服务，
    # 避免旧 unit 继续拉起已失去部署来源的旧网关。
    ssh "${BOARD}" "sudo systemctl disable --now weaknet-web 2>/dev/null || true; \
        sudo rm -f /etc/systemd/system/weaknet-web.service 2>/dev/null || true; \
        sudo rm -rf /home/radxa/weaknet/web 2>/dev/null || true; \
        sudo systemctl daemon-reload 2>/dev/null || true"

    # 部署 systemd 单元、D-Bus 系统总线策略、运行时配置并启动服务实例
    scp "${ROOT}/tools/weaknet-server.service" "${BOARD}:/tmp/weaknet-server.service" 2>/dev/null
    scp "${ROOT}/tools/com.example.WeakNet.conf" "${BOARD}:/tmp/com.example.WeakNet.conf" 2>/dev/null
    # S5：Edge 预共享令牌通过安全通道渲染并直接安装到 /etc/weaknet/config.yaml（0600），
    # 绝不写入 /tmp（消除世界可读窗口），且 token 绝不进入远程命令 argv（ps 可见风险）。
    EDGE_TOKEN_FILE="${ROOT}/secrets/edge_token"
    [[ -s "${EDGE_TOKEN_FILE}" ]] || fail "缺少 ${EDGE_TOKEN_FILE}（edge 上行预共享令牌），先创建该文件再部署"
    EDGE_TOKEN="$(tr -d '[:space:]' < "${EDGE_TOKEN_FILE}")"
    [[ "${EDGE_TOKEN}" =~ ^[A-Za-z0-9_-]+$ ]] || fail "secrets/edge_token 含非法字符（仅允许 [A-Za-z0-9_-]）"
    RENDERED_CONFIG="$(mktemp "${ROOT}/.ci-config-XXXXXX.yaml")"
    chmod 0600 "${RENDERED_CONFIG}"
    sed "s|^  token: \"\"$|  token: \"${EDGE_TOKEN}\"|" config.yaml > "${RENDERED_CONFIG}"
    ssh "${BOARD}" "sudo mkdir -p /etc/weaknet && sudo install -m 0600 /dev/stdin /etc/weaknet/config.yaml" < "${RENDERED_CONFIG}" || {
        shred -u "${RENDERED_CONFIG}" 2>/dev/null || rm -f "${RENDERED_CONFIG}"
        fail "edge token 注入板端失败（stdin → /etc/weaknet/config.yaml）"
    }
    shred -u "${RENDERED_CONFIG}" 2>/dev/null || rm -f "${RENDERED_CONFIG}"
    pass "edge token 已安全注入 /etc/weaknet/config.yaml（0600，不进 argv/tmp）"

    # 客户端动态库安装到系统路径，供 weaknet-cli 链接（服务端走 unit 内 LD_LIBRARY_PATH）
    #
    # 带 SONAME 的库必须连软链一起搬：运行期 DT_NEEDED 是 `libweaknet.so.1`，
    # 只落 `/usr/local/lib/libweaknet.so` 会在启动时报
    # "error while loading shared libraries: libweaknet.so.1"。
    #
    # 这里**不**用 `scp -r` 传软链：scp 对软链的处理随实现而变（有的跟随、
    # 有的保留），而本步必须可预测。传真实文件（SONAME 指向的那个名字），
    # 再在板端用 ln -sfn 显式重建两条相对软链，最后 ldconfig 建缓存。
    LIB_REAL="libweaknet.so.$(tr -d '[:space:]' < "${ROOT}/VERSION")"
    scp "${DIST_DIR}/client/lib/${LIB_REAL}" "${BOARD}:/tmp/${LIB_REAL}" 2>/dev/null \
        || fail "客户端动态库上传失败（${LIB_REAL}）"
    # OTA Phase 2：分发发布公钥到板端 config 目录（供 weaknet-local-update 强制验签）
    if [ -f "${ROOT}/certs/release_pub.pem" ]; then
        scp "${ROOT}/certs/release_pub.pem" "${BOARD}:/tmp/release_pub.pem" 2>/dev/null
        ssh "${BOARD}" "sudo mkdir -p /home/radxa/weaknet/config && sudo cp /tmp/release_pub.pem /home/radxa/weaknet/config/release_pub.pem && sudo chmod 644 /home/radxa/weaknet/config/release_pub.pem"
        pass "发布公钥已同步到板端 config/release_pub.pem"
    fi
    # 注意：weaknet-server.service 本身**不在这里**落盘——它的 Unit 段带
    # `Requires=weaknet-ota-gate.service`，必须等门禁单元先安装（见下方
    # P0-C1 一段），否则 daemon-reload 后即出现"依赖单元不存在"。
    ssh "${BOARD}" "sudo cp /tmp/com.example.WeakNet.conf /etc/dbus-1/system.d/com.example.WeakNet.conf && \
        sudo cp /tmp/${LIB_REAL} /usr/local/lib/${LIB_REAL} && \
        sudo ln -sfn ${LIB_REAL} /usr/local/lib/libweaknet.so.1 && \
        sudo ln -sfn ${LIB_REAL} /usr/local/lib/libweaknet.so && \
        sudo ldconfig && \
        sudo chmod o+rx /home/radxa/weaknet/data 2>/dev/null || true && \
        sudo systemctl daemon-reload && sudo systemctl reload dbus 2>/dev/null || true"
    # 注意：此处刻意不 restart——重启由 adopt 在 current 翻转之后执行，
    # 否则新 unit（current/server 路径）在布局未就位时会拉起失败。

    # 反向隧道单元：仓库里有唯一权威版本（tools/weaknet-tunnel.service），
    # 部署时顺手清掉板端历史遗留的 cloud-tunnel.service —— 两个单元会互抢
    # 端口，后启动者必报 "Address already in use" 反复重启，
    # 云端 22222 反向端口随之失效（表现为 ssh board 全面连不上）。
    #
    # 顺序要求：隧道单元的重启会短暂掐断 SSH 反向通道，本条命令的后半段
    # （adopt → 重启服务 → 健康窗口）都走同一条 SSH 通道，必须放在**隧道
    # 重启之前**完成，否则连接会在通道重建途中被掐断（实测：Connection
    # closed by remote host，后续 adopt 步骤整段没跑，服务停在 inactive）。
    # 所以这里只做"清历史单元 + 落盘新单元"，隧道重启放到本次部署的**收尾**
    # 处（见下方"反向隧道收尾重启"），那里所有不能被掐断的步骤都已经跑完。
    if [ -f "${ROOT}/tools/weaknet-tunnel.service" ]; then
        scp "${ROOT}/tools/weaknet-tunnel.service" "${BOARD}:/tmp/weaknet-tunnel.service" 2>/dev/null
        ssh "${BOARD}" "sudo cp /tmp/weaknet-tunnel.service /etc/systemd/system/weaknet-tunnel.service && \
            sudo systemctl disable --now cloud-tunnel.service 2>/dev/null || true; \
            sudo rm -f /etc/systemd/system/cloud-tunnel.service && \
            sudo systemctl daemon-reload && \
            sudo systemctl enable weaknet-tunnel.service" \
            || warn "反向隧道单元落盘失败（板端 tunnel 可能仍连不上云端）"
        pass "反向隧道单元已落盘（cloud-tunnel 历史单元已清理）"
    fi

    # 板端转发层探针：`Restart=always` 只覆盖"进程退出"，覆盖不了
    # "进程在、TCP ESTAB、但 -R 转发通道已死"。云端 tunnel_guard 只能从
    # 云端视角发现，且实测杀掉会话后有大量情况下板端不会自行重连。
    # 这一对 timer+service 补的就是板端视角的那一半，见
    # tools/weaknet-tunnel-probe.service 头部说明。
    #
    # 探针脚本装到 /usr/local/bin（不引用仓库路径：仓库目录名含中文且在
    # 用户家目录下，systemd 引用它会在仓库移动/重命名时直接打挂）。
    if [ -f "${ROOT}/tools/tunnel_probe.sh" ]; then
        scp "${ROOT}/tools/tunnel_probe.sh" "${BOARD}:/tmp/weaknet-tunnel-probe" 2>/dev/null
        scp "${ROOT}/tools/weaknet-tunnel-probe.service" "${BOARD}:/tmp/weaknet-tunnel-probe.service" 2>/dev/null
        scp "${ROOT}/tools/weaknet-tunnel-probe.timer" "${BOARD}:/tmp/weaknet-tunnel-probe.timer" 2>/dev/null
        ssh "${BOARD}" "sudo install -m 0755 /tmp/weaknet-tunnel-probe /usr/local/bin/weaknet-tunnel-probe && \
            sudo install -m 0644 /tmp/weaknet-tunnel-probe.service /etc/systemd/system/weaknet-tunnel-probe.service && \
            sudo install -m 0644 /tmp/weaknet-tunnel-probe.timer /etc/systemd/system/weaknet-tunnel-probe.timer && \
            sudo systemctl daemon-reload && \
            sudo systemctl enable --now weaknet-tunnel-probe.timer" \
            || warn "板端转发层探针落盘失败（隧道半死时板端将无法自救）"
        pass "板端转发层探针已落盘（每 2 分钟自检 -R 通道）"
    fi

    # OTA 事务控制器（P0-A）：装在 $ROOT 之外的系统路径。
    #
    # 为什么不能随 release 走：事务 schema 由它写入，若它随版本升级，
    # 旧版恢复服务读到的就是新版 schema，语义对不上。控制器必须是不随
    # OTA 制品变化的那一份——升级的可靠性不能依赖被升级的东西本身。
    scp "${ROOT}/tools/weaknet-ota-ctl" "${BOARD}:/tmp/weaknet-ota-ctl" 2>/dev/null \
        || fail "OTA 事务控制器上传失败（升级脚本已改为 fail-closed，缺控制器无法升级）"
    ssh "${BOARD}" "sudo install -d -m 0755 /usr/local/lib/weaknet && \
        sudo install -m 0755 /tmp/weaknet-ota-ctl /usr/local/lib/weaknet/weaknet-ota-ctl && \
        sudo install -d -m 0700 /var/lib/weaknet-ota" \
        || fail "OTA 事务控制器安装失败"
    pass "OTA 事务控制器已就位（/usr/local/lib/weaknet/weaknet-ota-ctl）"

    # OTA 开机恢复服务（P0-B）：与控制器同样住在 $ROOT 之外。
    #
    # 恢复服务必须比被恢复的对象更"独立"：它不能等 weaknet-server——
    # 那可能正是起不来的那个。它只读事务状态，做判定与指针操作。
    scp "${ROOT}/tools/weaknet-ota-recover" "${BOARD}:/tmp/weaknet-ota-recover" 2>/dev/null \
        || fail "OTA 恢复服务上传失败"
    scp "${ROOT}/tools/weaknet-ota-recover.service" "${BOARD}:/tmp/weaknet-ota-recover.service" 2>/dev/null \
        || fail "OTA 恢复服务单元上传失败"
    ssh "${BOARD}" "sudo install -m 0755 /tmp/weaknet-ota-recover \
        /usr/local/lib/weaknet/weaknet-ota-recover && \
        sudo cp /tmp/weaknet-ota-recover.service /etc/systemd/system/weaknet-ota-recover.service && \
        sudo systemctl daemon-reload && \
        sudo systemctl enable weaknet-ota-recover.service && \
        sudo systemctl restart weaknet-ota-recover.service" \
        || warn "OTA 恢复服务安装/启动失败——升级仍可用，但失去开机自动恢复能力"
    pass "OTA 开机恢复服务已就位（weaknet-ota-recover.service）"

    # OTA 启动门禁（P0-C1）：独立 oneshot 单元，weaknet-server 用
    # Requires+After 依赖它。门禁失败 → 业务服务根本不被启动，且**没有
    # 重启循环**（实测：Requires 依赖失败 → result=dependency，NRestarts=0）。
    #
    # 顺序要求：门禁单元必须先落盘并 enable，再改 weaknet-server 的依赖
    # ——否则新装的 weaknet-server 会因为找不到 gate 单元而起不来。
    scp "${ROOT}/tools/weaknet-ota-gate" "${BOARD}:/tmp/weaknet-ota-gate" 2>/dev/null \
        || fail "OTA 启动门禁上传失败"
    scp "${ROOT}/tools/weaknet-ota-gate.service" "${BOARD}:/tmp/weaknet-ota-gate.service" 2>/dev/null \
        || fail "OTA 启动门禁单元上传失败"
    ssh "${BOARD}" "sudo install -m 0755 /tmp/weaknet-ota-gate \
        /usr/local/lib/weaknet/weaknet-ota-gate && \
        sudo cp /tmp/weaknet-ota-gate.service /etc/systemd/system/weaknet-ota-gate.service && \
        sudo systemctl daemon-reload && \
        sudo systemctl enable weaknet-ota-gate.service" \
        || fail "OTA 启动门禁安装失败"
    pass "OTA 启动门禁已就位（weaknet-ota-gate.service）"

    # 业务服务单元必须在门禁单元之后落盘：新 unit 的 [Unit] 段写着
    # `Requires=weaknet-ota-gate.service`，先装它会得到一个指向不存在单元的
    # 依赖，daemon-reload 后 weaknet-server 直接起不来。
    ssh "${BOARD}" "sudo cp /tmp/weaknet-server.service /etc/systemd/system/weaknet-server.service && \
        sudo systemctl daemon-reload && \
        sudo systemctl enable weaknet-server"
    pass "weaknet-server 单元已落盘（依赖 weaknet-ota-gate.service）"

    # ---- 系统健康看门狗单元：落盘；enable 需显式开关 ----
    #
    # 为什么落盘：单元、二进制、接管脚本必须同源同版本发布，否则会出现
    # 「新单元引用旧脚本路径」这类跨版本错配。
    #
    # 为什么**默认不 enable**：这是行为改变型能力——它会在判定不健康时
    # 复位整机。启用与否是一个运维决策，不该由一次常规部署静默完成。
    #
    # 但「默认不启用」不等于「没有启用路径」。历史问题是：新板走完 ci.sh
    # 部署后拿不到任何保护，而文档只在注释里写了「需人工 systemctl enable」，
    # 换一台新板就得靠人记住这件事。--enable-guard 把这条路径显式化，
    # 并且**强制先跑 dry-run 观察判据**，不允许盲启。
    #
    # 已经 enable 过的板子不受影响：cp 只覆盖文件，enable 状态在
    # /etc/systemd/system/*.wants/ 里独立存在，不会被这次 cp 改变。
    if [ -f "${ROOT}/tools/weaknet-health-guard.service" ]; then
        scp "${ROOT}/tools/weaknet-health-guard.service" \
            "${BOARD}:/tmp/weaknet-health-guard.service" 2>/dev/null \
            || warn "health-guard 单元上传失败（不影响业务）"
        if ssh "${BOARD}" "sudo install -m 0644 /tmp/weaknet-health-guard.service \
                /etc/systemd/system/weaknet-health-guard.service && sudo systemctl daemon-reload" 2>/dev/null; then
            if ssh "${BOARD}" "systemctl is-enabled -q weaknet-health-guard 2>/dev/null"; then
                pass "health-guard 单元已更新（当前为启用状态，会在下次服务重启后生效）"
            elif [ "$ENABLE_GUARD" = true ]; then
                # 显式启用路径：先 dry-run 观察判据，再 enable。
                #
                # dry-run 的作用不是「测试」，而是让人在**不打开硬件**的前提下
                # 看到四项判据在真实板子上的取值。判据若持续失败，说明这台板子
                # 的采集形态与守卫假设不符；此时直接 enable 会导致 16 秒后复位。
                # 因此 dry-run 失败就**中止启用**，但不算部署失败（业务已就绪）。
                info "启用前先 dry-run 观察判据（不打开看门狗设备）..."
                #
                # 必须跑够时长：dry-run 前 12 秒是 WARMUP 期（见 kRestartWarmupSec），
                # 期间判定被挂起、只打 WARMUP 行。跑几秒就 grep 只会看到 WARMUP，
                # 等于没检查。20 秒 = 12 秒预热 + 至少 4 轮真实判据。
                # timeout 兜底：万一判据卡住也不会把部署挂死。
                GUARD_DRY=""
                GUARD_DRY=$(ssh "${BOARD}" \
                    "sudo timeout 20 /home/radxa/weaknet/current/client/bin/weaknet-health-guard --dry-run" \
                    2>&1 || true)

                # 至少要看得到判据行，否则「没看到 FAIL」就成了假绿灯。
                if ! printf '%s' "$GUARD_DRY" | grep -q 'wal_mtime='; then
                    warn "dry-run 未产出任何判据行，**拒绝自动启用**（无法确认板端判据健康）"
                    warn "dry-run 原始输出（末尾 6 行）："
                    printf '%s\n' "$GUARD_DRY" | tail -6 | sed 's/^/    /'
                elif printf '%s' "$GUARD_DRY" | grep -q '=FAIL'; then
                    warn "dry-run 观察到判据失败，**拒绝自动启用**（启用后会 16 秒复位）"
                    printf '%s\n' "$GUARD_DRY" | grep '=FAIL' | tail -4 | sed 's/^/    /'
                    warn "请先排查上面 FAIL 的判据，确认无误后手工："
                    warn "  ssh board 'sudo systemctl enable --now weaknet-health-guard'"
                else
                    pass "dry-run 判据全绿：$(printf '%s' "$GUARD_DRY" | grep -c 'wal_mtime=ok') 轮通过"
                    if ssh "${BOARD}" "sudo systemctl enable weaknet-health-guard" 2>/dev/null; then
                        # 不 --now：当前进程是临时 dry-run 拉起的短命进程，
                        # 直接 start 会与 OTA 收尾的 restart 抢设备（内核 single-open）。
                        pass "health-guard 已 enable（下次启动生效；如需立即生效：sudo systemctl start weaknet-health-guard）"
                    else
                        warn "health-guard enable 失败（不影响业务）"
                    fi
                fi
            else
                info "health-guard 单元已落盘但未启用（需人工 systemctl enable --now weaknet-health-guard）"
                info "  或下次部署加 --enable-guard（会先 dry-run 观察判据再启用）"
            fi
        else
            warn "health-guard 单元落盘失败（不影响业务；看门狗功能不可用）"
        fi
    fi

    # 观测用内核模块加载单元：**可选能力**，失败不阻塞 weaknet-server。
    #
    # 依赖方向要看清：本单元 Wants/After=weaknet-server（等它先起），
    # 而 weaknet-server **不**引用本单元。这正是"可选"的结构表达——
    # 模块没加载，服务端 host_pressure 插件报 unavailable，业务照常。
    #
    # 模块文件本身随 release 走（dist-arm64/kmod/*.ko → releases/<ver>/kmod/），
    # 单元里经 current 软链寻址，OTA 翻链后自动跟着翻。
    # 这里只做"落盘 + enable"，实际加载在 adopt 翻链之后单独触发——
    # 因为翻链前 current 还指向旧版本，此时 insmod 会拿到旧的 .ko。
    if [ -f "${ROOT}/tools/weaknet-kmod.service" ]; then
        scp "${ROOT}/tools/weaknet-kmod.service" "${BOARD}:/tmp/weaknet-kmod.service" 2>/dev/null \
            && ssh "${BOARD}" "sudo cp /tmp/weaknet-kmod.service /etc/systemd/system/weaknet-kmod.service && \
                sudo systemctl daemon-reload && \
                sudo systemctl enable weaknet-kmod.service" \
            || warn "kmod 加载单元落盘失败（观测能力缺失，业务不受影响）"
        pass "kmod 加载单元已落盘（weaknet-kmod.service，可选能力）"
    fi

    # 触摸屏按需加载规则：**与上面那个单元是两种加载模型**。
    #
    #   weaknet-kmod.service  → 开机无条件加载观测模块（只读内核数据，无副作用）
    #   本规则                 → 只有插上多点触控设备才加载（改变输入绑定行为）
    #
    # hid-multitouch 一旦在内核里，HID 核心会把所有 HID_GROUP_MULTITOUCH
    # 设备优先绑给它而不是内建的 hid-generic。对触摸屏是改善（拿到
    # ABS_MT_SLOT / ABS_MT_TRACKING_ID），但这是全局输入行为变更——
    # 不带触摸屏的网关没理由承担。所以开关由「设备是否存在」驱动，
    # 而不是由开机顺序驱动。
    #
    # 规则只匹配 g0002（HID_GROUP_MULTITOUCH）与 g0004（WIN_8 变体），
    # 键盘鼠标是 g0001（GENERIC），不会触发。板端已双向实测。
    #
    # 落盘失败不影响任何业务：没有触摸屏时这条规则本就不会触发。
    if [ -f "${ROOT}/tools/weaknet-hid-multitouch.rules" ]; then
        scp "${ROOT}/tools/weaknet-hid-multitouch.rules" "${BOARD}:/tmp/weaknet-hid-multitouch.rules" 2>/dev/null \
            && ssh "${BOARD}" "sudo cp /tmp/weaknet-hid-multitouch.rules /etc/udev/rules.d/99-weaknet-hid-multitouch.rules && \
                sudo udevadm control --reload-rules" \
            || warn "触摸屏 udev 规则落盘失败（触摸功能不可用，键盘鼠标不受影响）"
        pass "触摸屏按需加载规则已落盘（99-weaknet-hid-multitouch.rules）"
    fi

    # OTA 布局迁移/切换（板端重启唯一入口）：暂存产物 → releases/${VERSION}
    # →（首次）旧扁平布局归档 legacy-flat → 原子翻转 current + 兼容软链
    # → 重启 → 健康窗口（失败自动回滚上一版）→ .committed 转正。
    #
    # adopt 之前先做一次 bootstrap：老设备没有事务状态文件，控制器需要
    # 从现有 current + .committed 推断稳定版本，建立 schema v1 记录。
    # bootstrap 拒绝覆盖已存在的状态，所以只在首次执行（状态文件不存在时）。
    # 失败不阻断部署：adopt 的 begin 会在空状态上开新事务，但此时
    # previous_stable_version 未知，回滚退路会退化——所以要显式告警。
    if ! ssh "${BOARD}" "sudo test -f /var/lib/weaknet-ota/transaction.json" 2>/dev/null; then
        if ! ssh "${BOARD}" "sudo python3 /usr/local/lib/weaknet/weaknet-ota-ctl \
            --root /home/radxa/weaknet --state-dir /var/lib/weaknet-ota bootstrap"; then
            warn "OTA 事务 bootstrap 失败（设备可能缺 .committed 标记）——升级仍可进行，但回滚退路不完整"
        else
            pass "OTA 事务状态已建立（bootstrap 接管现有布局）"
        fi
    fi
    scp "${ROOT}/tools/weaknet-local-update.sh" "${BOARD}:/tmp/weaknet-local-update.sh" 2>/dev/null

    # ===== 停掉常驻恢复服务，避免与 adopt 抢同一个 OTA 事务 =====
    #
    # 缺陷（2026-11-01 完整 ci.sh 实跑暴露）：weaknet-ota-recover 是常驻轮询
    # （30s 一次），看到 TRIAL + 服务健康就**自动 commit**——这是 P0-B 的正确
    # 设计（开机自愈），但它与 adopt 的「翻转→健康窗口→commit」是同一件事。
    # 两者抢同一个事务时恢复服务先赢了，adopt 的 commit 撞上
    # 「当前阶段 COMMITTED 不允许该操作（要求：TRIAL）」→ rc=3，
    # 被 ci.sh 判为部署失败并**跳过后续全部步骤**（隧道收尾重启、板端测试），
    # 而实际上部署已经成功。板端 journal 实锤：
    #   13:45:41 recover 判定 action=commit → 已转正（COMMITTED）
    #   13:45:41 ci.sh  健康窗口通过 → commit 被拒 → 报 adopt 失败
    #
    # 修法：部署是**人工主动操作**，期间由 ci.sh 独占事务；恢复服务的职责是
    # 「开机自愈」，不该在人工部署时抢跑。停掉它，部署结束再拉起。
    #
    # 必须配 trap：fail() 是 exit 1，中途失败会直接终止脚本，若不兜底，
    # 恢复服务将**永久停着**——下次真出事（升级后起不来）就没人自愈了。
    OTA_RECOVER_WAS_ACTIVE=false
    if ssh "${BOARD}" "systemctl is-active --quiet weaknet-ota-recover.service" 2>/dev/null; then
        OTA_RECOVER_WAS_ACTIVE=true
        ssh "${BOARD}" "sudo systemctl stop weaknet-ota-recover.service" 2>/dev/null \
            || warn "停止 weaknet-ota-recover 失败——可能与 adopt 争抢事务"
        pass "恢复服务已暂停（部署期间由 ci.sh 独占 OTA 事务）"
    fi

    # 无论成功、失败还是 Ctrl-C，都把恢复服务拉回来。
    restore_ota_recover() {
        if [ "${OTA_RECOVER_WAS_ACTIVE}" = "true" ]; then
            ssh "${BOARD}" "sudo systemctl start weaknet-ota-recover.service" 2>/dev/null \
                || echo -e "${YELLOW}⚠️  恢复服务未能自动拉起，请手工：ssh board 'sudo systemctl start weaknet-ota-recover'${NC}"
        fi
    }
    trap 'restore_ota_recover' EXIT INT TERM

    ssh "${BOARD}" "sudo install -m 0755 /tmp/weaknet-local-update.sh /home/radxa/weaknet/weaknet-local-update.sh && \
        sudo WEAKNET_ROOT=/home/radxa/weaknet /home/radxa/weaknet/weaknet-local-update.sh adopt /home/radxa/weaknet/.deploy-staging ${VERSION}" \
        || {
            # adopt 返回非零，但**不等于部署失败**：事务可能已被别的东西推进。
            # 典型是恢复服务抢跑（本次已用 trap 停掉，但仍有复活窗口），
            # 或有人手工 commit 过。判据只看客观事实——权威阶段已终结 +
            # release 已转正（.committed 存在）+ 服务在跑：
            #   * 三条都满足 → 部署其实成功了，降级为告警并**继续后续步骤**
            #     （否则会跳过隧道收尾重启与板端测试，制造"假失败"）
            #   * 否则 → 真失败，保持原来的 fail
            ota_phase=$(ssh "${BOARD}" "sudo python3 /usr/local/lib/weaknet/weaknet-ota-ctl \
                --root /home/radxa/weaknet --state-dir /var/lib/weaknet-ota status 2>/dev/null" \
                | sed -n 's/.*"phase": *"\([^"]*\)".*/\1/p' | head -1)
            has_committed=$(ssh "${BOARD}" "sudo test -f /home/radxa/weaknet/releases/${VERSION}/.committed \
                && echo yes || echo no")
            svc_state=$(ssh "${BOARD}" "systemctl is-active weaknet-server 2>/dev/null || echo unknown")
            if [ "${ota_phase}" = "COMMITTED" ] && [ "${has_committed}" = "yes" ] \
               && [ "${svc_state}" = "active" ]; then
                warn "adopt 返回非零，但事务已是 COMMITTED、releases/${VERSION} 已转正、服务正常——判定为成功"
                warn "（多为恢复服务抢跑同一事务；本次已加暂停机制，若复现请查 journalctl -u weaknet-ota-recover）"
            else
                fail "adopt 失败（phase=${ota_phase:-未知} committed=${has_committed} service=${svc_state}）——依据上方输出排查，必要时 sudo weaknet-cli update rollback"
            fi
        }
    pass "部署完成（releases/${VERSION} 已转正）"

    # 观测用内核模块加载：**必须在 adopt 之后**。
    #
    # 单元里的 ExecStart 走 /home/radxa/weaknet/current/kmod/*.ko，
    # 而 current 直到 adopt 成功那一刻才指向新版本。提前加载会拿到上一个
    # 版本的 .ko，造成「用户态新版 + 模块旧版」的跨版本错配。
    #
    # 失败**绝不**影响部署结论：这是可选观测能力，模块没加载时服务端
    # host_pressure 插件会报 unavailable，业务链路行为不变。
    if [ -f "${ROOT}/tools/weaknet-kmod.service" ]; then
        if ssh "${BOARD}" "sudo systemctl restart weaknet-kmod.service" 2>/dev/null; then
            # 只做事实播报，不做通过/失败判定：模块能不能加载取决于
            # 目标板内核与发布包里 .ko 的匹配情况，不是本次部署的对错。
            KMOD_STATE=$(ssh "${BOARD}" "lsmod 2>/dev/null | awk '\$1==\"weaknet_cpu_stat\"{print \"loaded\"}' | head -1" 2>/dev/null || true)
            if [ "$KMOD_STATE" = "loaded" ]; then
                pass "观测内核模块已加载（weaknet_cpu_stat，CPU 压力归因生效）"
            else
                warn "观测内核模块未加载——host_pressure 将报 unavailable（业务不受影响；看 sudo journalctl -u weaknet-kmod）"
            fi
        else
            warn "kmod 加载单元执行异常（业务不受影响）"
        fi
    fi

    # 部署已完成，立即恢复常驻服务（不必等脚本整体结束——后面还有隧道重启
    # 与板端测试，那些阶段同样需要恢复服务在位）。
    restore_ota_recover
    pass "恢复服务已恢复运行"

    # 部署主流程已完成、服务在跑，可以解除维护标记了。
    # 位置：必须在服务真正 active 之后 —— 提前清掉会让 guard 在服务尚未
    # 起来时开始判定，等于把「部署还没结束」当成「服务死了」。
    cleanup_maint_flag
    trap - EXIT INT TERM

    # 反向隧道收尾重启（I5，full-code-review 2026-11-01）。
    #
    # 上面落盘隧道单元时只 `enable`，注释写的"隧道重启交给 deploy 收尾"
    # 却从来没有实现——全仓 `systemctl restart weaknet-tunnel` 零处。
    # 后果：首次装机的板子要等下次重启才有反向隧道（云端 22222 不可达），
    # 改过 unit 之后改动也不生效。在"SSH 靠隧道"的拓扑下这是运维级隐患。
    #
    # 位置必须在这里（adopt 之后）：隧道重启会掐断 SSH 反向通道，
    # 而 adopt → 健康窗口 → 转正全程都走同一条通道。放在收尾处，
    # 让所有"不能被掐断"的步骤先跑完。
    #
    # **重启后必须等通道真的回来**（2026-11-01 完整 ci.sh 实跑暴露）：
    # 单元是 `Restart=always` + `RestartSec=3` + `-R 22222:127.0.0.1:22`，
    # 重启后云端 sshd 要重新绑定 22222，实测约 **50 秒**才可用。原先重启完
    # 立刻往下走，紧接着的 scp 与板端测试全部撞在断链窗口里：
    #   ssh: connect to host 127.0.0.1 port 22222: Connection refused
    # 表现为"上传失败 / chmod 失败 / 测试失败（退出码 255）"，而板端其实完好
    # ——纯属自己把通道掐了还立刻要用。这里改成轮询等待，超时才告警。
    if [ -f "${ROOT}/tools/weaknet-tunnel.service" ]; then
        # 这条 ssh 会**掐断它自己**：命令经反向隧道下发，重启隧道 = 断掉
        # 承载本次连接的通道，于是必然看到
        #   Connection to 127.0.0.1 closed by remote host.
        # ssh 因此返回 255。这是设计的必然结果（自指），不是失败信号。
        # 所以**不用返回码判定成功**，改用「重启后通道能否恢复」作准据
        # ——下方轮询才是真正的判据。这里只记录，不告警。
        ssh "${BOARD}" "sudo systemctl restart weaknet-tunnel.service" \
            && pass "反向隧道重启命令已下发" \
            || info "反向隧道已断开（预期：重启隧道必然掐断本次连接），等待其自行重建"

        # 轮询等通道恢复。总预算 90s（实测 50s 上下），每 5s 探一次。
        # 判据用一次**真正走完整 SSH 握手**的探测，不是只看端口 listen
        # ——端口早就由云端 sshd 监听着，但转发链路要等隧道会话建立后才通，
        # 只看端口会得到"假可用"。
        tunnel_wait=0
        tunnel_ok=false
        while [ "$tunnel_wait" -lt 90 ]; do
            if ssh -o ConnectTimeout=5 "${BOARD}" "true" >/dev/null 2>&1; then
                tunnel_ok=true
                break
            fi
            sleep 5
            tunnel_wait=$((tunnel_wait + 5))
        done
        if [ "$tunnel_ok" = true ]; then
            pass "反向通道已恢复（等待 ${tunnel_wait}s）"
        else
            warn "反向通道 90s 内未恢复——后续板端步骤可能全部失败"
            warn "手工检查：ssh board 是否可达；板端 systemctl status weaknet-tunnel"
        fi
    fi

    # 测试脚本上传失败不能让 set -e 在部署收尾处静默杀死整个脚本
    # （真机踩过：板端残留 root 属主旧文件 → scp EACCES → 后续步骤全没跑）
    scp "${ROOT}/tools/weaknet-test-full.sh" "${BOARD}:/home/radxa/weaknet/weaknet-test-full.sh" 2>/dev/null \
        || warn "weaknet-test-full.sh 上传失败（板端文件可能属主异常：rm 后重试）"
    ssh "${BOARD}" "chmod +x /home/radxa/weaknet/weaknet-test-full.sh" 2>/dev/null \
        || warn "weaknet-test-full.sh chmod 失败"
    # 视频留证的 MP4 封装是**运行时**依赖（调 ffmpeg 命令行，不链接 libav*）。
    # 缺它不会让服务起不来、录制也正常，只有真出事故要封装时才发现——
    # 所以要在部署时就报出来，而不是等一次真实事故之后。
    # 只告警不失败：改传裸 H.264 仍是可交付的证据（云端下载端点按字节嗅探
    # ftyp 决定 Content-Type），不足以阻断一次部署。
    if ssh "${BOARD}" "command -v ffmpeg >/dev/null 2>&1"; then
        pass "板端 ffmpeg 就位（视频留证可封装 MP4）"
    else
        warn "板端缺 ffmpeg：视频留证将改传裸 H.264（仍可用，但浏览器不能拖进度条）"
        warn "  安装：ssh ${BOARD} 'sudo apt-get install -y ffmpeg'"
    fi

    pass "部署完成"
else
    info "跳过部署"
fi

# ============================================================
# Step 4: 开发板测试
# ============================================================
if [ "$SKIP_TEST" = false ]; then
    log ""
    log "===== Step 4: 开发板测试 ====="

    # 上传测试脚本（失败不致命：下面的运行会因文件缺失显式报错）
    scp "${ROOT}/tools/weaknet-test-full.sh" "${BOARD}:/home/radxa/weaknet/weaknet-test-full.sh" 2>/dev/null \
        || warn "weaknet-test-full.sh 上传失败（板端文件可能属主异常：rm 后重试）"
    ssh "${BOARD}" "chmod +x /home/radxa/weaknet/weaknet-test-full.sh" 2>/dev/null \
        || warn "weaknet-test-full.sh chmod 失败"

    # 运行测试（weaknet-test-full.sh 以 FAIL 条数作为退出码）
    #  - 完整输出存报告，控制台只显示前 80 行（截断只是显示，不再是取证上限）
    #  - 退出码必须捕获：旧写法 `|| true` 会吞掉失败，然后无条件打印
    #    "测试完成"，冒烟挂了 CI 也报成功——与构建失败同级的发布可信度缺陷
    FUNC_RESULT=""
    TEST_EXIT=0
    FUNC_RESULT=$(ssh -t "${BOARD}" "sudo /home/radxa/weaknet/weaknet-test-full.sh" 2>&1) || TEST_EXIT=$?
    printf '%s\n' "$FUNC_RESULT" >> "$REPORT"
    # head 提前退出会让 printf 吃 SIGPIPE(141)；pipefail + set -e 会因此误报失败，
    # 所以显示用的管道必须放行（报告里已有完整输出，截断只是显示）
    printf '%s\n' "$FUNC_RESULT" | head -80 || true

    # 解析结果
    # 显示用解析：grep 无匹配时不能让 set -e 把已通过的测试判成失败
    HEALTH_JSON=$(echo "$FUNC_RESULT" | grep "健康检查结果" | head -1 | sed 's/.*: //' || true)
    if [ -n "$HEALTH_JSON" ]; then
        log ""
        log "功能测试结果:"
        log "  接口: $(echo "$HEALTH_JSON" | grep -o '"interface":"[^"]*"' | cut -d'"' -f4)"
        log "  质量分数: $(echo "$HEALTH_JSON" | grep -o '"quality_score":[0-9.]*' | cut -d: -f2)"
        log "  RTT: $(echo "$HEALTH_JSON" | grep -o '"rtt_ms":[0-9-]*' | cut -d: -f2) ms"
        log "  RSSI: $(echo "$HEALTH_JSON" | grep -o '"rssi_dbm":[0-9-]*' | cut -d: -f2) dBm"
    fi

    # 双保险：退出码 + 输出里的 FAIL 计数
    FAIL_COUNT=$(printf '%s' "$FUNC_RESULT" | grep -oE 'FAIL: [0-9]+' | grep -oE '[0-9]+' | tail -1 || true)
    if [ "${TEST_EXIT}" -ne 0 ] || [ "${FAIL_COUNT:-0}" -gt 0 ]; then
        fail "开发板测试失败（退出码 ${TEST_EXIT}，FAIL=${FAIL_COUNT:-未知}）"
    fi
    pass "测试完成"
else
    info "跳过测试"
fi

# ============================================================
log ""
log "=============================================="
pass "全部完成"
log "=============================================="
