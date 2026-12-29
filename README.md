# AI-powered Network Diagnostics (WeakNet)

本项目由“tanqf”开发。

**WeakNet 是面向工业现场的无线信号检测与诊断网关**：持续观测现场 Wi-Fi、Bluetooth 等无线链路及周边设备状态，识别单设备异常和区域性无线环境异常，并通过历史数据、链路事件和跨设备关联帮助运维人员判断"哪里出了问题、什么时候开始、影响了哪些设备、可能是什么原因"。产品只做**观测、检测、诊断、追溯**，不做设备控制与网络管理（产品定位与领域模型详见 [`docs/产品定位-工业无线诊断网关.md`](docs/产品定位-工业无线诊断网关.md)）。

产品承认运维人员的两种在场方式：**远端**（云端 Web，查历史、审工单）与**现场**（站在机柜前，秒级确认当前状态）。对应地，除了远端 Web 之外，网关本身还提供一块**板端现场交互终端**（HDMI 本地面板 + 触摸/鼠标，`qt_dashboard/`），用于无网络或不便打开笔记本时的现场查看。该终端是**展示平面**的一部分，能力受封闭白名单约束——只读、只切换展示态、只导出已存在的事实，**不能下发任何动作**（边界见产品定位文档第三节之二与五层权责契约第四节）。

---

## 📌 一句话理解系统

> 内核 `eBPF` + `内核模块` 采集事实 → C++ 服务端按**五层权责契约**组织成可判定事实 → 规则/纯函数做确定性归因 → 经 D-Bus 暴露给 CLI / 本地看板 / 云端平台 → 云端大模型只做**解释润色**、绝不改写事实。

系统由 **5 个可独立构建的运行单元** 组成：C++ 边缘服务端（含 12 个 eBPF 程序）、C 客户端库与 CLI、Qt 本地看板、实验性内核模块、Python 大模型云端平台。它们围绕"事实只增不改、判定与解释分离"这一条主线协作。

---

## 🏛️ 整体架构与五层权责契约

系统严格区分"谁收事实、谁算分、谁下判断、谁做解释、谁执行"，禁止一个模块同时扮演多层（详见 [`docs/架构设计-五层权责契约.md`](docs/架构设计-五层权责契约.md)）：

| 层 | 职责 | 在本项目中的体现 |
| --- | --- | --- |
| **L1 采集** | 只产原始事实，不做判定 | eBPF 探针、内核模块、Netlink/BlueZ D-Bus 读取、主动探测 |
| **L2 评估** | 把事实按证据门禁判成确定性状态 | `assurance/` SLE 评估、各类 `attributeXxx` 纯函数 |
| **L3 诊断** | 在事实之上给出受约束的因果假说 | `SiteIncidentCorrelator`、云端确定性规则引擎（Phase 4b） |
| **L4 解释** | 把机器结论翻译成可读语言 | 板载小时序模型 / 云端大模型（只润色、绑定证据 ID） |
| **L5 执行** | 下发动作、改网络状态 | **本产品不实现**（端口/VLAN 隔离等永久禁止；仅保留极少数白名单只读排查动作） |

**关键不变量**：事实与推断必须分开存储、分开出口；AI 解释属"顾问性质"，机器诊断才是"权威事实"；任何一条诊断结论都必须绑定到具体证据 ID（W1~W6 因果护栏）。

### 线程与进程模型
- 服务端单进程多线程：D-Bus 主循环（`looper` 派发，循环排空、`64` 轮上限）+ 每类监控器独立后台采集/评估线程（`server.cpp` 中 `ServerContext` 管理生命周期，`config.yaml` 逐项声明 `interval_ms`）。
- 评估循环与历史持久化线程分离：`quality` 线程产出 SLE 快照后交信号驱动落库（SQLite `network_history`），避免同步查询拖慢采集。
- 客户端 / 看板一律通过 `libweaknet.so`（同步 D-Bus）取数，看板把取数挪到独立 `QThread`，禁在 UI 线程阻塞。
- 服务由 systemd 托管（`weaknet-server.service`，经 `current/server` 软链寻址以支持 OTA 原子切换），**禁止 tmux/nohup 手工启动**。

---

## 🌟 核心特性与架构亮点

### 1. 内核级单源可观测底座（eBPF CO-RE，12 个探针程序）
| 程序 | 挂载点 / 机制 | 产出 |
| --- | --- | --- |
| `tcp_connect` | `sock:inet_sock_set_state` | 握手耗时、三次握手丢包、连接生命周期 |
| `tcp_conn_stats` | socket 状态跟踪 | 连接级流量/状态统计 |
| `tcp_retransmit` | `tcp_retransmit_skb` 等 | 快速重传 / RTO 超时重传计数 |
| `tcp_rtt` | `tcp_rcv_established` 采样 | 内核 RTT 样本 |
| `skb_drop` | `kfree_skb` | 丢包 drop reason 代码 |
| `http_latency` | `tcp_sendmsg` / `tcp_recvmsg_locked` | 应用层 TTFB 时延 |
| `dns_monitor` | `ip_finish_output2`(query) / `udp_queue_rcv_skb`(response) | DNS 事务解析耗时（单源配对） |
| `wifi_packet_loss` | Wi-Fi 帧路径 | 帧级丢包 |
| `flow_rate` | 流统计 | 网卡流速率 / 活动流 |
| `bt_events` | 蓝牙 HCI 事件（ringbuf） | 设备断连原因等 Canonical 事件 |
| `bt_hci_traffic` | `kprobe/hci_send_frame`+`hci_recv_frame` | HCI ACL 净荷双向流量 |
| `a2dp_media` | legacy 音频探针 | 旧音频通道（默认停用，见"已知遗留"） |

- **单一事实源原则**：严禁跨探针 join 与脆弱内存跨域推断；每类事实必须来自唯一权威挂点。
- **回环抑制**：本端自采样（主动探测 / 自身流量）在进入被动管道前被识别并排除，避免"自己探测自己的流量"污染证据。
- **CO-RE 预置 BTF**：`board-assets/vmlinux.h` 随仓库分发，板端无需每次生成。

### 2. 多源指标与热调参（Metrics Registry）
- **插件化监控器**（`config.yaml` 统一声明周期与阈值）：
  - 常驻内置插件（9 个）：`rtt`、`rssi`、`tcp_loss`、`traffic`、`quality`、`host_pressure`、`bluetooth`、`iface`、`using_iface`。
  - eBPF 插件（11 个）：`dns`、`wifi_loss`、`http_latency`、`process_profiler`、`tcp_retrans`、`tcp_conn`、`skb_drop`、`tcp_connect`、`tcp_rtt`、`bt_events`、`bt_hci_traffic`。
- **RTT & Jitter**：ICMP 探测线程 + 滑动窗口，单次采样推导抖动，不做双倍探测。
- **Wi-Fi 射频态势**：优先 Netlink `nl80211` 读真实 RSSI，无射频接口时回落启发式评估，并支持 `wifi_loss` 帧级监测。
- **蓝牙**：BlueZ D-Bus 异步监测适配器/配对/连接/RSSI；HCI ACL 数据通道落 `bt_data_path_metrics`（7 天保留）并喂 L2 检测器。
- **主动测量**：`active_probe`（DNS/TCP/TLS/HTTP 探测包）与 `l2_probe`（以太网二层回流探测，自定义 EtherType `0x88B5`，≤20pps、单轮 ≤64 帧钳制）。两者都只产出事实、**不下发任何隔离动作**，且遵守"DNS 失败不再尝试该目标的 TCP"以杜绝连锁假故障。
- **配置化与热调参（weaknet-cli）**：YAML 持久化 + 运行时 D-Bus 动态调参，改动实时生效无需重启；调参与启停接口强校验（仅 UID 0 / root）。
- **观测者自证**：内核模块 `weaknet_cpu_stat`（per-CPU 忙闲）+ `weaknet_softirq`（软中断构成），让采集端区分"eBPF 掉证据是不是自己忙"，经 `weaknet-cli experience` 的 `observer_attribution` 字段输出。

### 3. 分层网络体验评价体系（Assurance v2 / SLE）
不把多指标加权成一个总分（那会让一个维度的好掩盖另一个维度的严重故障），而是分层判状态、留证据（详见 [`docs/网络体验评价体系.md`](docs/网络体验评价体系.md)）：

| 层级 | SLE | 回答的问题 |
| --- | --- | --- |
| **Core Network** | IP Reachability | 网络通不通 |
| **Core Network** | Responsiveness | 快不快、稳不稳 |
| **Core Network** | Reliability | 有没有真实传输损伤 |
| **Service** | DNS Service | DNS 事务是否可靠完成（`INTERNET_ACCESS` 下 required） |
| **Service** | TCP Connect | 解析出地址后能否建立连接 |
| **Advisory** | RF Health | 射频信号健康（仅参考，不参与 Overall 决策） |

- **Profile 驱动**：`NETWORK_ONLY`（纯局域网）/ `INTERNET_ACCESS`（互联网接入）动态调整 required service。
- **Evidence-First 证据门禁**：多维度置信度门限防止弱网误报。
- **归因纯函数族**：热节流（`attributeThermalState`）、CPU 压力（`attributeObserverDegradation`）、视频 QoE（`attributeVideoQoe`）、二层回流（`attributeL2Loop`）各自输出独立三字段，只归因、不改策略。
- **历史持久化**：SQLite 持久化全维度指标，配专用查询 CLI。

### 4. 边缘遥测与 AI 智能诊断平台闭环
- **边缘安全上报**：板端签名（Ed25519/HMAC）+ TLS，上送不可变评估快照。
- **无线事实上行（Phase 4a）**：设备事件 / 区域事故 / 链路基线经 `POST /api/v1/network/edge/wireless-events` 签名上报，按 `event_id`/`incident_id` 分域幂等；云端落四张租户事实表。
- **云端因果诊断（Phase 4b）**：确定性规则引擎先出 Canonical 结论，大模型仅做解释润色，W1~W6 因果护栏强制绑定证据 ID；结果独立落 `site_incident_diagnoses`，绝不回写事实表。
- **平台联动**：网关经资产桥进入平台资产域（S6）；新开区域事故自动建**工单草稿**入运营队列（S7），正式工单仍由人补证据确认——平台证据门禁不可绕过。
- **端侧离线诊断**（`client/weaknet-offline-diag`）：Phase A 确定性规则引擎秒级出事实（P99 < 5ms），Phase B 板载小模型补白话解释并严格 auditor 校验，失败自动回退模板。

### 5. 系统级保障栈：OTA + 健康看门狗 + 事故留证
- **OTA 固件更新**：A/B 软链接原子翻转 + ECDSA P-256 强制验签 + 180s 健康窗口自动回滚 + 升级事务持久化状态机（崩溃点可判定）+ fail-closed 启动门禁，支持云端下发升级（详见 [`docs/OTA固件更新与安全发布指南.md`](docs/OTA固件更新与安全发布指南.md)）。
- **系统健康看门狗**（`weaknet-health-guard`）：直接喂平台驱动导出的 `/dev/watchdog0`（`sunxi_wdt`），健康判据含「D-Bus 采集推进」；服务不在即拒绝喂狗触发硬件复位（约 16s）。带墙钟跳变豁免（本板无 RTC，每次开机 NTP 校正都是一次性大跳变）。
- **事故静帧留证链路**：板端拍 → 上传对象存储 → 插事实行 → 云端可查/可取回；三处回收器（板端按字节配额回收、云端按时长保留清扫、反向孤儿只读审计）缺一即不可逆证据损失。

---

## 📁 目录结构

```
AI-powered-Network-Diagnostics/
├── server/                     # C++ 边缘服务端（主产物）
│   ├── src/                    # 实现：WeakNetMgr、D-Bus、Registry、监控器、assurance、边缘上行、视频、留证
│   │   ├── bpf/                # eBPF 内核态源码（bt_events / bt_hci_traffic / a2dp_media）
│   │   └── assurance/          # SLE 分层评价体系（五层权重 / L2 回环归因等纯函数）
│   ├── include/                # 服务端内部头文件
│   ├── test/                   # 单元/组件测试（Google Test，72 个套件）
│   └── CMakeLists.txt          # 服务端构建规则
├── client/                     # C 客户端库与命令行工具
│   ├── weaknet_client.h        # 纯 C 兼容 API（50+ 函数，统一 buffer/error 出参）
│   ├── weaknet_cli.cpp         # 运维调参 / 查询命令行（weaknet-cli）
│   ├── weaknet-offline-diag    # 端侧离线诊断 CLI（Python：规则引擎 + 板载 SLM）
│   ├── example_usage.cpp       # 二次集成交付示例
│   └── README_CLIENT.md        # 客户端库使用文档
├── qt_dashboard/               # 现场交互终端（Qt 本地看板，独立 CMake 工程，产物 weaknet_dashboard）
├── kmod/                       # 实验性内核模块（weaknet_cpu_stat / weaknet_softirq / hid_multitouch 触摸驱动）
├── Large-Model-Application/    # 云端平台（Next.js + FastAPI + LangGraph + LLM Agent，见其 README）
├── tools/                      # 部署、发布与运维工具（不入产品运行时）
│   ├── ci.sh                   # 唯一部署入口：编译 + 打包 + 部署 + 真机测试
│   ├── release.sh              # 官方固件：编译 + 打包 + ECDSA 签名
│   ├── weaknet-ota-{ctl,recover,gate} # OTA 事务状态机 / 开机恢复 / 启动门禁
│   ├── weaknet-health-guard*   # 系统健康看门狗
│   ├── weaknet-incident-forge  # 事故构造工具（复用生产判定链）
│   ├── snapshot-*.sh           # 事故静帧保留 / 孤儿清扫
│   └── weaknet-server.service  # systemd 服务单元
├── docs/                       # 项目全景文档（ai/ 工作流、hardware/ 板卡、ideas/ 孵化项、各专题指南）
├── openspec/                   # OpenSpec：changes/（变更）、pitfalls/（事实库/踩坑）、tasks/（工作流外任务记录）
├── scripts/                    # OpenSpec harness 脚本（不作为产品运行时）
├── board-assets/vmlinux.h      # 板端 BTF 头文件（CO-RE 预置）
├── config.yaml                 # 运行时监控器与边缘上报配置
├── CMakeLists.txt              # 根 CMake 配置
└── README.md
```

---

## 🧩 数据持久化与主要 D-Bus 接口

### SQLite 事实表（`/home/radxa/weaknet/data/history.db`，持久化，禁用 `/tmp`）
`network_history`（全维度指标时序）、`device_events`（规范化无线设备事件）、`device_baselines`（链路基线）、`site_incidents` / `site_incident_events`（区域事故与证据回链）、`bt_history`、`bt_data_path_metrics`（蓝牙 HCI 流量，7 天保留）、`l2_probe_rounds` / `l2_probe_frames`（二层探测账本）。

### 系统总线接口 `com.example.WeakNet`
只读查询：`HealthCheck`、`GetHistory`、`GetNetworkExperience`、`GetDiagnosis`、`QueryDeviceEvents`、`QuerySiteIncidents`、`QueryBtDataPath`、`Get*Stats`（dns/skb-drop/tcp-rtt/tcp-retrans/tcp-conn/http/wifi-loss/process/ebpf-health）、`GetMonitorParam`、`GetMonitorStatus`、`ListMonitors`、`ListInterfaces`、`GetUpdateStatus`。
受控写入（仅 root）：`SetMonitorParam`、`SaveMonitorOverrides`、`ExecuteAction`（白名单只读排查动作）。
接口安全策略见 `tools/com.example.WeakNet.conf`。

---

## 🚀 快速上手

### 环境依赖
- **开发宿主机（x86_64）**：Linux，Clang/LLVM 18、CMake 3.16+、Bullseye ARM64 Sysroot（`/opt/sysroot-bullseye-arm64`）、D-Bus、Glog、SQLite3、GTest。构建走**宿主机裸机原生交叉编译**，不依赖 Docker 容器与 QEMU 模拟。
- **目标设备（ARM64）**：Radxa Cubie A7A（Debian 11 Bullseye，内核 5.15+ 支持 BTF 与 eBPF，开启 mDNS / Avahi，预装 libdbus、libbpf、glibc 2.31+）。

### 1. 本地快速构建与测试（x86 验证）
```bash
# 生成 x86 构建目录（跳过 eBPF 探针）
cmake -B build-x86 -DCMAKE_BUILD_TYPE=Debug -DBUILD_EBPF=OFF
cmake --build build-x86 -j$(nproc)

# 运行本地全量单元测试（72 个套件，实测 72/72 通过，约 22 秒）
ctest --test-dir build-x86/server --output-on-failure
```

### 2. ARM64 原生交叉编译与一键部署
采用**宿主机裸机原生 Clang 交叉编译**，脱离 Docker/QEMU，`-j$(nproc)` 多核满血并发，全量 ~40 秒。

```bash
# 首次：初始化 Bullseye ARM64 Sysroot（仅需一次）
sudo ./scripts/setup_arm64_sysroot.sh

# 一键：编译 + 打包 + 部署 + 真机冒烟
./tools/ci.sh
./tools/ci.sh --local-only   # 只编译打包不连板（~40 秒）
./tools/ci.sh --commit       # 归档后：commit + push + 编译 + 部署 + 测试
```

流水线自动完成：多核原生交叉编译 C++ 核心与 12 个 eBPF 探针 → 打包 `dist-arm64/`（含服务端、客户端、`libweaknet.so`、内核模块、可选 Qt 看板）→ rsync 增量到板端 `releases/<version>` 布局（保留持久化数据库与配置）→ 注入 edge token 并热重启 systemd 服务 → 远程真机冒烟（`health`/`get`/`test-basic`/`test-network`/`test-ping`）。

---

## 💻 运维与管理（weaknet-cli）

统一人机入口（无参数或 `--help` 输出完整用法）。

### 配置查询与热调参
```bash
weaknet-cli list                       # 列出所有可查询/配置目标
weaknet-cli get rtt                    # 查询监控器当前参数（JSON）
weaknet-cli get all                    # 查看全部运行中配置

sudo weaknet-cli set rtt.interval 5s   # 实时调参（需 root）
sudo weaknet-cli set rtt.target 8.8.8.8
sudo weaknet-cli monitor restart bt_events   # 动态启停/重启插件
sudo weaknet-cli monitor save
```

### 事实查询（只读出口）
```bash
weaknet-cli experience                 # 当前网络体验权威快照（NetworkExperience JSON，含各维度归因）
weaknet-cli diagnosis --ai             # 网络诊断事实（--ai 联动端侧 RAG + 板载模型）
weaknet-cli events --type LINK_DEGRADED        # 规范化无线设备事件
weaknet-cli incidents --state OPEN             # 区域级 SiteIncident
weaknet-cli stats dns                  # eBPF/观测统计（dns/wifi-loss/http/process/skb-drop/tcp-rtt/tcp-retrans/tcp-conn/ebpf-health/history）
weaknet-cli bt-traffic --device <MAC>  # 工业蓝牙 HCI ACL 数据通道指标
sudo weaknet-cli action CHECK_RESOLVER_CONFIG  # 白名单只读排查动作
```

### 历史数据查询工具
```bash
sudo /home/radxa/weaknet/server/bin/history_query_tool --info
sudo /home/radxa/weaknet/server/bin/history_query_tool --iface wlan0 --last 1h
sudo /home/radxa/weaknet/server/bin/history_query_tool --events --type LINK_DEGRADED
```

### 工业蓝牙 L2 异常诊断
`bt_hci_traffic` 经 `ioctl(HCIGETCONNLIST)` 绑定连接句柄与设备 MAC（含三元组代次隔离与死句柄清理），规则驱动 L2 检测器评估三类确定性异常（`BT_DATAPATH_STALL_SUSPECTED` / `BT_DATAPATH_THROUGHPUT_DEGRADED` / `BT_DATAPATH_ATTRIBUTION_LOST`），派生为 `LINK_DEGRADED` 设备事件。旧 A2DP 音频探针默认停用（`bluetooth.a2dp_fusion_enabled=false`）。

---

## 🔄 OTA 固件更新与发布

A/B 软链接原子翻转、ECDSA P-256 强制验签、健康窗口自动回滚；升级事务与崩溃恢复由独立状态机保证（详见 [`docs/OTA固件更新与安全发布指南.md`](docs/OTA固件更新与安全发布指南.md)）。

```bash
# 板端：查询版本/布局/转正状态（只读）
ssh board '/home/radxa/weaknet/client/bin/weaknet-cli update status'
# 板端：升级 / 回滚 / 校验
ssh board 'sudo /home/radxa/weaknet/client/bin/weaknet-cli update apply <pkg|URL>'
ssh board 'sudo /home/radxa/weaknet/client/bin/weaknet-cli update rollback'
# 云端下发：平台排 system.ota_upgrade_url 动作（value=固件 URL），板端异步拉包升级并回传 APPLIED/REJECTED
# 宿主机：构建发布固件（原生编译 + ECDSA 签名 + 生成 artifacts/ 与 SHA256SUMS）
./tools/release.sh [version]
# 事务权威状态 / 崩溃点判定 / 启动门禁（板端）
ssh board 'sudo python3 /usr/local/lib/weaknet/weaknet-ota-ctl --root /home/radxa/weaknet --state-dir /var/lib/weaknet-ota status'
ssh board 'sudo python3 /usr/local/lib/weaknet/weaknet-ota-ctl --root /home/radxa/weaknet --state-dir /var/lib/weaknet-ota reconcile --dry-run'
ssh board 'sudo python3 /usr/local/lib/weaknet/weaknet-ota-gate --root /home/radxa/weaknet --state-dir /var/lib/weaknet-ota; echo rc=$?'
```

> ⚠️ **停/重启 `weaknet-server` 前必须建维护标记**，否则 `weaknet-health-guard` 因健康判据（含 D-Bus 采集推进）失败而停止喂狗，`sunxi_wdt` 约 16s 后复位整板：
> ```bash
> ssh board 'sudo touch /var/lib/weaknet/health-guard-maintenance'
> # ... 停服务 / 换二进制 / 排障 ...
> ssh board 'sudo rm /var/lib/weaknet/health-guard-maintenance'
> ```
> `./tools/ci.sh` 已内置该步骤，仅手工操作需自行加。

---

## 🌐 云端协同：Large-Model-Application 大模型平台

`Large-Model-Application/` 是**企业级多模态工业设备智能运维与售后 Agent 平台**（Next.js 前端 + FastAPI 后端 + LangGraph Agent + 大语言模型），接收边缘上报数据，提供暗黑风态势大屏、拓扑下钻、一站式 AI 根因诊断、预测性维护与维修履约全链路。技术栈、业务闭环、部署与训练细节详见 [`Large-Model-Application/README.md`](Large-Model-Application/README.md)。

```bash
# 方式一：仓库根一键启动（推荐）
./start_platform.sh               # 仅拉起并检查中心云全套服务
./start_platform.sh --deploy-edge # 中心云 + 编译部署开发板

# 方式二：在 Large-Model-Application/ 内手动分步
cd Large-Model-Application
./scripts/dev_lite.sh init && ./scripts/dev_lite.sh up -d   # PG/Redis/MinIO/Keycloak/OPA/FastAPI
web/node_modules/.bin/pnpm --dir web dev                    # 前端 → http://localhost:3000
```

---

## 🖥️ 现场交互终端（Qt 本地看板）

`qt_dashboard/` 为独立 CMake 工程，产物 `weaknet_dashboard`（发布链 install 为 `client/bin/weaknet-dashboard`），接 HDMI 时在板端本地查看实时诊断。能力受**展示态白名单**约束：只读、只切换趋势指标（综合分/RTT/抖动/RSSI/TCP 丢包率）与时间窗、只导出已存在的事实（截图到 U 盘），**不能下发任何动作**。数据层复用 `libweaknet.so`（不重写 D-Bus），取数在后台线程，图表 QPainter 自绘，未测量值用哨兵而非 `0` 以免"最好看的假象"。详见 [`qt_dashboard/README.md`](qt_dashboard/README.md)。

---

## 🔌 C / C++ 客户端二次集成

`libweaknet.so` + `weaknet_client.h`（纯 C ABI，50+ 函数，统一 `(char* buffer, size_t size, char* err, size_t errsize)` 签名，返回 JSON）为第三方提供极简接入（完整见 `client/example_usage.cpp`）：

```cpp
#include <iostream>
#include "client/weaknet_client.h"

int main() {
    if (!weaknet_init()) {
        std::cerr << "WeakNet 客户端初始化失败" << std::endl;
        return -1;
    }
    char result_buf[2048] = {0};
    char error_buf[256] = {0};
    if (weaknet_health_check(result_buf, sizeof(result_buf), error_buf, sizeof(error_buf))) {
        std::cout << "当前健康状态快照:\n" << result_buf << std::endl;
    } else {
        std::cerr << "健康检查失败: " << error_buf << std::endl;
    }
    weaknet_cleanup();
    return 0;
}
```

---

## 🧱 实验性内核模块（kmod）

`kmod/` 把观测能力从用户态/eBPF 延伸到内核态：`weaknet_cpu_stat`（per-CPU 忙闲，`/dev/weaknet_cpu_stat`）、`weaknet_softirq`（软中断构成，`/dev/weaknet_softirq`）两者互补回答"采集端忙不忙 / 忙在哪"，均已进入生产链路（随 OTA 分发、由 `weaknet-kmod.service` 各自 insmod、服务端 `host_pressure_monitor` 消费），但**都不是 `IMonitorPlugin`、不新增 D-Bus 方法**，缺失时只让对应指标报 `unavailable`、绝不阻塞服务。另有 `hid_multitouch` 触摸驱动供本地看板按需加载。详见 [`kmod/README.md`](kmod/README.md)。

---

## 🛠️ 工程规范与 Harness 纪律

严格遵循 **OpenSpec 规范驱动开发**（`Planner → Generator → Evaluator` 三权分立）与 **Superpowers Skills** 流程（详见 [`docs/ai/工作流使用指南.md`](docs/ai/工作流使用指南.md)、[`docs/skills-and-openspec-guide.md`](docs/skills-and-openspec-guide.md)）：
1. **单一事实源**：OpenSpec 变更（`openspec/changes/`）是需求、设计、任务拆解的唯一标准。
2. **证据先于声明**：行为变更需完整 RED→GREEN→REFACTOR 证据链，严禁未冻结基线改代码。
3. **真实真机闭环**：改动须经 x86 单元测试、ARM64 原生交叉编译、Radxa 真机部署测试全绿后方可合并。

---

## 📚 文档索引

| 文档 | 内容 |
| --- | --- |
| [`docs/产品定位-工业无线诊断网关.md`](docs/产品定位-工业无线诊断网关.md) | 产品语义唯一权威（做什么/不做什么、主动测量边界、实现状态） |
| [`docs/架构设计-五层权责契约.md`](docs/架构设计-五层权责契约.md) | L1~L5 分层与权责边界 |
| [`docs/架构设计-模块与代码结构.md`](docs/架构设计-模块与代码结构.md) | 全局架构、线程模型、模块职责 |
| [`docs/网络体验评价体系.md`](docs/网络体验评价体系.md) | SLE 分层评价模型 |
| [`docs/网关动作目录版本契约.md`](docs/网关动作目录版本契约.md) | 白名单动作目录与版本契约 |
| [`docs/交叉编译与开发板部署.md`](docs/交叉编译与开发板部署.md) / [`docs/WSL开发环境与开发板部署.md`](docs/WSL开发环境与开发板部署.md) | 构建与部署（WSL 环境） |
| [`docs/OTA固件更新与安全发布指南.md`](docs/OTA固件更新与安全发布指南.md) | OTA 全链路与安全发布 |
| [`docs/蓝牙监控优化实现方案.md`](docs/蓝牙监控优化实现方案.md) | 蓝牙子系统设计史与板端实测结论 |
| [`docs/weaknet_cli_usage.md`](docs/weaknet_cli_usage.md) | 调参 CLI 使用手册 |
| [`docs/学习路线图.md`](docs/学习路线图.md) | 代码阅读与学习路线 |

---

## 📄 许可证与权利声明

- 本项目开发与核心维护者：“tanqf”。
- 开源协议：本项目遵循 [MIT 许可证](LICENSE)。
