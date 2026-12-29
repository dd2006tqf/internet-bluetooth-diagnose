# WSL 开发环境与开发板部署

本文档描述把日常开发环境落在**本机 Windows + WSL2** 之后的拓扑与操作方式。
2026-12-28 起，原来的「公网轻量云服务器」方案已废弃，全部构建与部署回到本机 WSL 完成。

> 前提阅读：`docs/交叉编译与开发板部署.md`（ARM64 交叉编译原理与日常循环）。
> 本文只描述**拓扑变化**：构建机从云端服务器换成本机 WSL2，以及由此带来的连通性差异。
> 原云端方案存档见文末「附录：已废弃的云端方案」。

---

## 一、拓扑

```
┌──────────────────────────────────────────────────────────┐
│  Windows 主机（WLAN 10.45.39.148/16，DHCP 会变）           │
│                                                          │
│  └─ WSL2  Ubuntu 22.04.5 LTS x86_64，8 核 / 7.4 GiB      │
│     eth0 172.27.14.96/20，网关 172.27.0.1（NAT 模式）      │
│                                                          │
│     /home/tqf/projects/个人学习/AI-powered-Network-Diagnostics/
│       ├── build-x86/          x86 快速编译 + 单元测试       │
│       ├── build-arm64-native/ ARM64 交叉编译（clang+sysroot）│
│       ├── dist-arm64/         部署产物                     │
│       └── tina-sdk/           Tina SDK（A733 板级固件，已 git 忽略）│
└──────────────────────────────────────────────────────────┘
        │ 出方向：直连（NAT 不限制）
        │ 入方向：需 Windows 端口转发
        ▼
┌──────────────────────────────────────────────────────────┐
│  开发板 Radxa Cubie A7A（ARM64），同一局域网 10.45.x.x      │
│  /home/radxa/weaknet/                                    │
│  weaknet-server.service ← eBPF 探针 + SLE 评估 + 上行遥测   │
└──────────────────────────────────────────────────────────┘
```

**关键差别**：板子和 Windows 主机现在处在**同一个局域网**，所以
「板子拨反向隧道回服务器」这套机制**不再需要**——WSL 可以直接出网连板子。

- **WSL → 板子**：直接 `ssh radxa@<板子局域网IP>`，出方向不受 NAT 限制。
- **板子 → WSL 的服务端口（8000 遥测入口）**：WSL2 是 NAT 网络，板子**连不进** WSL 的
  `172.27.x.x`。必须在 Windows 上做端口转发，把 Windows 的 `:8000` 转到 WSL。

---

## 二、与旧云端方案的差异

| 项 | 云端（旧） | WSL（新） |
|------|-----------|-----------|
| 主机 | `ubuntu@81.71.76.133`，Ubuntu 24.04 | Windows + WSL2 `Ubuntu-22.04`，用户 `tqf` |
| 规格 | 4 核 / 4 GB / 40 GB | 8 核 / 7.4 GiB / 1 TB（可用 870 GB） |
| 登录方式 | `ssh cloud-dev`（`~/.ssh/config`） | Windows 终端执行 `wsl -d Ubuntu-22.04` |
| 项目路径 | `~/个人学习/AI-powered-Network-Diagnostics` | `/home/tqf/projects/个人学习/AI-powered-Network-Diagnostics` |
| 板子 SSH | 经反向隧道 `127.0.0.1:22222` | 直连板子局域网 IP（同网段） |
| 板子上行遥测 | `http://81.71.76.133:8000/api/v1/...` | `http://<Windows 局域网IP>:8000/api/v1/...` + `netsh portproxy` |
| 隧道服务 | 必需（`weaknet-tunnel.service`） | **不需要**（保留 unit 仅作历史/异地调试用） |
| 带宽瓶颈 | 3 Mbps 上行，rsync 部署慢 | 局域网，部署快 |

---

## 三、当前环境实测状态（2026-12-28 20:00）

环境已装齐：`./tools/ci.sh --local-only` 全流程跑通（含 Qt 看板与 kmod），
8000 控制台已作为 systemd 服务常驻，数据从旧云端完整迁来。

| 组件 | 实测版本 / 位置 |
|------|-----------------|
| clang | 14.0.0（`/usr/bin/clang`，apt 源；云端是 18.1.3） |
| gcc | 11.4.0 |
| cmake | 4.5.2（`~/.local/bin`，pip 装的；另有 `/usr/bin/cmake` 3.22） |
| ninja | 1.13.2 |
| ccache | 4.5.1 |
| pkg-config | 0.29.2 |
| sysroot | `/opt/sysroot-bullseye-arm64`，1.4 G，glibc 2.31 基线，含 Qt5 5.15 与 `opt/weaknet-{libcurl,openssl-1.1}` |
| 宿主机 Qt 工具 | `qtbase5-dev-tools` → `/usr/lib/qt5/bin/{moc,rcc,uic}`（交叉编译时 Automoc 必须用宿主版本） |
| kmod 头文件缓存 | `~/.cache/weaknet-kmod-headers/`，62 M（`5.15.147-99btf1-a733` 板端内核头文件，从旧云端拷来） |
| Python（控制台） | `uv` 0.14.0 + 独立 Python 3.12.16（`~/.local/share/uv/python/`）；`Large-Model-Application/.venv` 按 `uv.lock --frozen` 重建，1.2 G |
| PostgreSQL | 16.16（PGDG 源），systemd 常驻，库 `industrial_ops` 181 M，已从旧云端恢复（44987 条 snapshot、118844 条 baseline_history） |
| 控制台服务 | `/etc/systemd/system/weaknet-cloud-api.service`（`WeakNet Network Assurance Cloud API Service (WSL)`），`active`，听 `0.0.0.0:8000` |
| 对象存储 | `/var/lib/weaknet-cloud/objects`（712 K，从旧云端拷来；`REHEARSAL_OBJECT_STORE_DIR` 指向此） |
| 板子资料 | `~/.ssh/id_board`（板端密钥，来自旧云端）；`~/.ssh/config` 已有 `Host board`；`~/board-baseline-20261109-1213/`（板端基线快照） |
| 其他拷贝 | `~/kbuild/linux-a733/`（Radxa 内核打包模板仓）；`artifacts/`（1.0.0 / 1.1.0 发布 tarball + 签名，校验通过） |
| 项目与 Git | 分支 `dev/feature`，`tina-sdk/` 已加入 `.git/info/exclude` |

依赖清单（一次性装好，已执行过）：

```bash
sudo apt install -y build-essential cmake ninja-build pkg-config ccache \
  clang lld llvm libdbus-1-dev libgoogle-glog-dev libsqlite3-dev libgtest-dev \
  libssl-dev libcurl4-openssl-dev libnl-3-dev libnl-genl-3-dev \
  libelf-dev libbpf-dev ripgrep qemu-user-static debootstrap qtbase5-dev-tools
```

### 3.1 迁移时踩到的三个坑（已在仓库里修掉）

1. **eBPF 头文件版本**：Ubuntu 22.04 自带 `libbpf-dev` 0.5，`BT_KPROBE` 六参数宏
   （`___bpf_kprobe_args6`）不存在，`bt_events.bpf.c` 直接编不过。解决办法是从
   旧云端同步 `/usr/include/bpf/`（libbpf 1.x）覆盖。
2. **`CMAKE_TOOLCHAIN_FILE` 相对路径**：`ci.sh` 原来传的是
   `cmake/toolchain-arm64-cross.cmake`，CMake 4.x 会相对**构建目录**解析，于是报
   `Could not find toolchain file`。已改成 `${ROOT}/cmake/...` 绝对路径。
3. **Qt 看板宿主工具**：交叉编译时 sysroot 里的 `moc/rcc/uic` 是 aarch64 二进制，
   在 x86 上跑不起来（`cannot open shared object file`）。装 `qtbase5-dev-tools`
   后由 `qt_dashboard/CMakeLists.txt` 里的 `CMAKE_CROSSCOMPILING` 分支自动替换成宿主版本。
4. **kmod 缓存里的宿主工具 glibc 太新**：旧云端是 Ubuntu 24.04，缓存里预编译的
   x86-64 `scripts/mod/modpost` 要 `GLIBC_2.38`，WSL 22.04 只有 2.35，跑起来
   `version 'GLIBC_2.38' not found`。`tools/kmod_cross_build.sh` 的 `need_rebuild`
   原来只看 `file` 是否 x86-64；已补上 `ldd | grep 'not found'` 判据，自动重编
   成宿主本机的 x86-64 工具。缓存目录本身仍放在 `~/.cache/weaknet-kmod-headers/`。

### 3.2 构建结果

```
产物: 30 个文件（dist-arm64/，含 kmod/ 3 个 .ko）
weaknet-dbus-server: ELF 64-bit LSB pie executable, ARM aarch64
GLIBC 依赖最高 2.30（板端 2.31，兼容）
Qt 看板 weaknet_dashboard: ELF 64-bit ARM aarch64（交叉编译通过）
kmod: weaknet_cpu_stat.ko / weaknet_softirq.ko / hid-multitouch.ko
      （vermagic=5.15.147-99btf1-a733 校验通过，无需板子在线）
```

---

## 四、板子与 WSL 的连通性

### 4.1 WSL 连板子（出方向，直接可用）

先找板子 IP（板子当前不在线时这一步会扫空，属正常）：

```bash
./tools/find_board.sh                 # 默认扫 192.168.137.0/24 和 10.45.39.0/24
./tools/find_board.sh 192.168.2       # 指定网段
```

脚本只做两件事：免密钥 `bash /dev/tcp` 探 22 端口、读 SSH banner 确认是不是板子。
不 ping、不装包、不改任何配置。

`~/.ssh/config` 里已经配好了 `Host board`（2026-12-28 从旧云端拷来 `id_board` 密钥）：

```
Host board
    HostName 192.168.137.212      # 板子 2026-11-22 最后上报的地址；DHCP 可能变
    User radxa
    IdentityFile ~/.ssh/id_board
    StrictHostKeyChecking accept-new
```

`HostName` 取自旧云端数据库 `network_assets` 的最后一次上报（ip 192.168.137.212 /
网关 192.168.137.1，Windows 热点 ICS 网段）。板子上线后先跑 `./tools/find_board.sh`
确认地址，变了就改这一行即可。

```bash
ssh board 'uname -m'              # 期望 aarch64
```

> **不要依赖 `radxa-cubie-a7a.local`**：mDNS 链路本地解析在 WSL2 NAT 下基本不可用，
> 本机实测被代理软件（Clash TUN）劫持成 `198.18.0.18` 这样的 fake-ip，
> `ci.sh` 的 `ping ${BOARD#*@}` 会直接失败。统一用 IP 或上面的 `board` 别名。

板端公钥：`~/.ssh/id_board.pub` 是旧云端时代板端已经信任的那把（`cloud-to-board`），
不用再 `ssh-copy-id`。若板子烧了新系统导致不认，再补：

```bash
ssh-copy-id -i ~/.ssh/id_board.pub radxa@<板子IP>
```

### 4.2 板子连 WSL 的 8000（入方向，需要 Windows 端口转发）

先明确 8000 上是谁在听：不是 `weaknet-dbus-server`，而是
`Large-Model-Application` 里的 FastAPI 控制台（模块 `industrial_ops_agent`，
路由在 `src/industrial_ops_agent/api/routes/network_assurance.py` 的
`/edge/telemetry`）。板端遥测打到它上面，`weaknet-dbus-server` 走的是 D-Bus。

板端的 `edge.url` 指向 Windows 的局域网地址，由 Windows 转发进 WSL。

**推荐做法**：管理员 PowerShell 里跑仓库自带的脚本（自动查 WSL IP、幂等重建规则、
放行防火墙）：

```powershell
.\tools\win-portproxy.ps1
```

手工等价命令：

```powershell
# 在 Windows（管理员）执行，先查 WSL 的 IP
wsl -d Ubuntu-22.04 -- hostname -I
# 假设 WSL IP 是 172.27.14.96

netsh interface portproxy add v4tov4 listenport=8000 listenaddress=0.0.0.0 `
  connectport=8000 connectaddress=172.27.14.96
# 放行防火墙
New-NetFirewallRule -DisplayName "WSL 8000" -Direction Inbound -LocalPort 8000 `
  -Protocol TCP -Action Allow
```

**注意两点**：

1. WSL 的 `172.27.x.x` 每次重启可能变化，转发规则要跟着改。检查与刷新：
   `netsh interface portproxy show v4tov4`。
2. 板端验证可达：
   `curl -s -o /dev/null -w "%{http_code}" http://<Windows局域网IP>:8000/api/v1/network/edge/telemetry`
   期望 `401`（端点存在、缺签名），而不是 `000`。
3. WSL 侧确认控制台在听 8000：`ss -ltnp | grep :8000`，
   绑的必须是 `0.0.0.0`/`*`，只绑 `127.0.0.1` 时 portproxy 转不进来。
4. 控制台已经在 WSL 里常驻（systemd 服务 `weaknet-cloud-api`，见第三节），
   日志 `journalctl -u weaknet-cloud-api -n 20`；本地自检
   `curl -s -o /dev/null -w "%{http_code}" -X POST http://127.0.0.1:8000/api/v1/network/edge/telemetry`
   应得 `401`。
5. 控制台的环境变量都在 `Large-Model-Application/.env` 里（DB URL、端口、
   验签公钥路径 `secrets/edge_pub.pem`、对象存储目录），systemd 用
   `EnvironmentFile` 注入；手工跑是 `set -a; . ./.env; set +a; .venv/bin/python scripts/rehearsal_server.py`。

### 4.3 为什么反向隧道不再需要

旧方案里板子在家庭 NAT 后、云端在公网，只能由板子拨出去。
现在板子与 Windows 主机同网段，直接连即可；`tools/weaknet-tunnel.service`
保留在仓库里作为**历史实现与异地调试备选**，默认不再部署。

如果将来又需要「板子在外网、开发机在本地」，把该 unit 的
`ubuntu@81.71.76.133` 换成「能接受 SSH 的落点主机」，并在落点补 `Host board` 指向
`127.0.0.1:22222`；其余参数（`KillMode=control-group`、`StartLimitIntervalSec=0`、
只做 `-R` 不加 `-L`）的取舍原因见 unit 内的注释，不要凭直觉改。

---

## 五、日常循环（WSL）

```bash
wsl -d Ubuntu-22.04                      # 从 Windows 进入
cd /home/tqf/projects/个人学习/AI-powered-Network-Diagnostics

# x86 快速验证
cmake -B build-x86 -DCMAKE_BUILD_TYPE=Debug -DBUILD_EBPF=OFF
cmake --build build-x86 -j8
ctest --test-dir build-x86/server --output-on-failure

# ARM64 编译 + 打包 + 部署 + 真机冒烟（唯一入口）
export BOARD=radxa@<板子IP>              # 必须显式指定，默认 mDNS 名不可用
export SYSROOT_DIR=/opt/sysroot-bullseye-arm64
./tools/ci.sh
./tools/ci.sh --local-only               # 只编译不部署
```

手动 ARM64 编译：

```bash
cmake -B build-arm64-native \
      -DCMAKE_TOOLCHAIN_FILE=cmake/toolchain-arm64-cross.cmake \
      -DCMAKE_BUILD_TYPE=Debug -DBUILD_EBPF=ON \
      -DSYSROOT_DIR=/opt/sysroot-bullseye-arm64
cmake --build build-arm64-native -j8
```

宿主机是 8 核实机（不是 QEMU），全量编译比云端 4 核快，可以放心 `-j8`。

---

## 六、配置清单（按顺序做）

已完成 ✅：

1. ✅ 装依赖（第三节那行 `apt install`）。
2. ✅ 装 `clang` 与 `pkg-config`（clang 14，够用）。
3. ✅ 准备 sysroot：`/opt/sysroot-bullseye-arm64`（从旧云端 rsync 过来，1.4 G）。
4. ✅ 覆盖 `/usr/include/bpf` 为 libbpf 1.x（否则 eBPF 编不过）。
5. ✅ 拷来 kmod 头文件缓存（`~/.cache/weaknet-kmod-headers/`，62 M）→
   `./tools/ci.sh --local-only` 跑通，30 个产物（含 3 个 `.ko`），GLIBC ≤ 2.30。
6. ✅ 板子 SSH 资料：`~/.ssh/id_board` + `Host board`（HostName 暂用云端 DB 里
   最后上报的 192.168.137.212）；基线快照 `~/board-baseline-20261109-1213/`。
7. ✅ 控制台环境：`uv` + Python 3.12.16 → `Large-Model-Application/.venv`（uv.lock）；
   PostgreSQL 16 + 恢复 `industrial_ops` 库（181 M）；`.env` 路径改成 WSL 路径；
   systemd 服务 `weaknet-cloud-api` 已启用，`0.0.0.0:8000` 实测 `401`。

等板子上线再做 ⏳：

8. ⏳ 板子 SSH 验证：`./tools/find_board.sh` 确认 IP（不对就改 `~/.ssh/config`
   的 `HostName`）→ `ssh board 'uname -m'`。
9. ⏳ 端口转发：Windows 上跑 `tools/win-portproxy.ps1` 放行 8000（第四节 4.2）。
10. ⏳ 自检：

```bash
clang --version | head -1
ls /opt/sysroot-bullseye-arm64/usr/include/stdio.h
ssh board 'uname -m'
curl -s -o /dev/null -w "%{http_code}\n" -X POST http://127.0.0.1:8000/api/v1/network/edge/telemetry
```

---

## 七、资源与限制

| 项 | 现状 | 说明 |
|----|------|------|
| CPU | 8 核（宿主机） | 交叉编译用 `-j8`；同时跑 ESP-IDF/Tina 构建时注意内存 |
| 内存 | 7.4 GiB（WSL 默认取宿主一半） | 如需调大，在 `C:\Users\<用户>\.wslconfig` 写 `[wsl2] memory=12GB` |
| 磁盘 | 1 TB 虚拟盘，已用 86 G | `ext4.vhdx` 只涨不缩；构建产物多了要主动清 |
| 网络 | NAT（`172.27.0.0/20`） | 出方向通；入方向要 portproxy；想省事可开 Windows 11 的 mirrored 模式 |

---

## 附录：已废弃的云端方案（2026-12-28 前）

原方案把构建机放在公网轻量云服务器（`ubuntu@81.71.76.133`，Ubuntu 24.04，4C/4G/40G），
板子在家庭 NAT 后，由板端 `ssh -R 22222:127.0.0.1:22` 主动拨入，云端用
`127.0.0.1:22222` 访问板端 22 端口。放弃它的原因：

- 带宽 3 Mbps，`rsync` 部署与全量镜像传输慢；
- 4 核 / 4 GB，和 Tina SDK、ESP-IDF 这类重构建抢资源；
- 板子与开发机分离，调试链路多一跳隧道，故障面更大（2026-11-10 的隧道事故即此类）。

旧方案里仍然**成立**的经验（换到本地也适用）：

- 只做 `-R`、不加 `-L`，避免次要转发把运维通道带崩；
- `KillMode=control-group`，隧道重启必须彻底；
- 健康判据是「读到板端 sshd banner」，不是「端口在 listen」。