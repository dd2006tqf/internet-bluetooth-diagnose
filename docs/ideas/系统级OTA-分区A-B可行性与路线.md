# 系统级 OTA（分区级 A/B）：可行性与落地路线

> 状态：孵化中（**未动工**，2026-11-21 完成板端可行性核实）
> 定位：**产品能力孵化**，与应用层目录双槽 OTA 构成分层 OTA 架构
> 关联：`docs/OTA固件更新与安全发布指南.md`（应用层 OTA，已落地）、
> `tools/weaknet-ota-ctl`、`tools/weaknet-ota-gate`、`tools/weaknet-ota-recover`、
> `tools/weaknet-health-guard.cpp`（健康判据可直接复用）、
> `openspec/tasks/2026-11-08-stage2-overlay-drill-playbook.md`（串口救援门槛）、
> `openspec/tasks/2026-11-03-p0c3-powercut-first-run.md`（断电语义现状）

## 一句话摘要

把 OTA 的翻转粒度从「软链指针」升级为「bootloader 槽位选择」，使内核、DTB、
rootfs 一起具备原子切换与掉电自愈能力。**本板不需要重编译 bootloader**——
vendor U-Boot 内置 Android A/B 机制，可直接复用。

---

## 一、为什么现在才谈这件事：应用层 OTA 的三条天花板

应用层 OTA（`releases/<ver>/` + `current` 软链）已经闭环，它能解决业务二进制的
快速迭代，但有三条结构性上不去的地方：

| 天花板 | 具体表现 | 应用层为何修不了 |
| :--- | :--- | :--- |
| **改不动内核** | 内核在 `/boot`（ext4 根分区内），重编译后要手工刷写 | 应用层只翻转软链，不碰 bootloader 的加载决策 |
| **改不动系统库与本机工具** | glibc、systemd、`/usr/local/lib/weaknet/` 下三个 OTA 控制器 | 同上；且这些必须留在包外（见指南 §1.0） |
| **rootfs 损坏即全损** | `releases/1.0.0` 与 `releases/1.1.0` 同在一个 ext4 分区 | 分区级故障会同时抹掉两个「槽位」 |

第三条是本质的：**应用层 A/B 是同一分区内的两份目录，不构成故障域隔离。**

---

## 二、板端核实结论（2026-11-21，全部实测）

这一节是本文档的地基。所有结论都有命令行证据，不是推断。

### 2.1 引导链与分区现状

```
sda   119.1G  GPT（无 MBR 混合）
├─sda1  128M  vfat  /config       ← 仅 rsetup 配置（config.txt + logo.bmp）
├─sda2  300M  vfat  /boot/efi     ← 实测为空目录
└─sda3 118.6G ext4  /            ← 根文件系统，已用 9.7G (9%)
```

- 引导方式：**U-Boot + extlinux**。`/sys/firmware/efi` 不存在，无 EFI 运行时。
- **`/boot` 不是独立分区**，它在 `sda3` 这个 ext4 里（`findmnt /boot` 无独立挂载）。
- 存储介质：**UFS 3.1 焊死**（`/sys/block/sda` → `4520000.ufs/host0`），**没有 SD 卡槽**。

### 2.2 U-Boot 能力（决定性证据）

版本：`U-Boot 2018.07-17-boot-aw2501-g4c7078cfdf7-dirty (Apr 29 2026)`，
来自 Debian 包 `u-boot-aw2501 2018.07-17` + `u-boot-radxa-a733`。
真正的 U-Boot 主体在 `/usr/lib/u-boot/radxa-cubie-a7a/boot_package.fex`（1.4 MB，明文）；
`boot0_ufs.bin` 是 `eGON.BT0` 一级引导，不是 U-Boot 本体。

**对 `boot_package.fex` 做字符串分析的结果：**

| 机制 | 命中数 | 结论 |
| :--- | ---: | :--- |
| `bootcount` | **0** | 不存在 |
| `bootlimit` | **0** | 不存在 |
| `altbootcmd` | **0** | 不存在 |
| `bootchooser` | **0** | 不存在 |
| `BOOT_ORDER` / `BOOT_A_LEFT` | **0** | RAUC bootchooser 变量不存在 |
| `saveenv` | 存在 | 环境变量可写 |
| `ANDROID: Loaded ABC` | 存在 | **Android A/B boot control block 存在** |
| `ANDROID: Invalid CRC-32 (expected %.8x, found %.8x)` | 存在 | ABC 有完整性校验 |
| `ANDROID: Attempting slot %c, tries remaining %d` | 存在 | 槽位重试计数存在 |
| `ANDROID: unbootable slot %d tries: %d` | 存在 | 耗尽后判不可启动 |
| `slot_suffix` | 存在并注入 cmdline | `androidboot.slot_suffix=_a/_b` |
| `ext4load` / `ext4ls` | 存在 | U-Boot 能读 ext4 |
| `boot_prefixes=/ /boot/` | 存在 | distro boot 扫描路径 |
| `boot_targets=fel usb0 mmc0 nvme0 sunxi_flash_ufs0 mmc1 mmc2 pxe` | 存在 | **`usb0` 排在 UFS 之前** ⇒ 插 U 盘可优先从 U 盘启动，这是离线重分区的可行入口 |

**两条推论：**

1. **RAUC 的 U-Boot 集成在这块板上不成立。** RAUC 的标准 U-Boot 后端依赖
   `bootchooser` + `bootcount` + `altbootcmd` 三件套，实测全无。要获得它们必须
   重新编译全志 vendor U-Boot 并刷写引导区——在 UFS 焊死、无卡可拔的板子上，
   这是**最高风险**的操作，不是「加一段脚本」。
2. **vendor U-Boot 已内置 Android A/B**（全志为 Android 产品线预留）。它用
   misc 分区里的 `bootloader_control` 结构（CRC-32 保护）记录两个槽位的优先级与
   剩余重试次数，由 U-Boot 在启动时决策。**这是本方案的落点，不需要改 bootloader。**

### 2.3 现状缺口

| 缺口 | 现状 | 影响 |
| :--- | :--- | :--- |
| **无 misc 分区** | `lsblk` 只有 3 段 | android_ab 没有落点 |
| **`/boot` 在 rootfs 内** | `vmlinuz`/`initrd`/`extlinux.conf` 都在 `sda3` | A/B 两个 rootfs 各带一份 `/boot` 时，U-Boot 只会读到第一个，无法区分槽位 |
| **`extlinux.conf` 六标签共用同一 `root=UUID`** | `l0`/`l0r`/`l1`/`l1r`/`l2`/`l2r` 全部指向 `18d8aae4-...` | 现有「多内核」只是内核不同，rootfs 始终是同一个 —— **这是内核回退，不是 A/B** |
| **应用数据在 rootfs 里** | `/home/radxa/weaknet/{releases,data,config}` 全在 `sda3` | 系统升级翻转 rootfs 会让历史数据分叉（见第四节） |
| **无分区工具** | 板上无 `sgdisk`/`parted`/`fdisk` | 重分区必须离线做 |
| **无 `fw_env.config`、无 `fw_printenv`** | `u-boot-tools` 未安装 | 环境变量分析需先装工具或走串口 |

### 2.4 救援通道现状（关键风险）

- **串口 uart0**：`/dev/ttyAS0`，115200n8，已被 `agetty` 占用（`PID 549`）。
  2026-11-09 已实测能进 U-Boot console 与启动菜单（`prompt 1` + `timeout 10`）。
- **无 SD 卡槽**：`openspec/tasks/2026-11-08-stage2-overlay-drill-playbook.md:441`
  明确记载「拔 eMMC/SD 卡挂到另一台机器改」这条通用退路**对本板不适用**。
- **最终退路**：USB 烧录（Allwinner FEL 模式）重刷整机镜像。这是唯一物理入口。

---

## 三、修正后的目标布局

总容量 119.1G。按实测用量（9.7G）规划，不按「50G 一个槽」的常见模板：

```
sda1   128M   vfat   config      ← 保留（rsetup）
sda2   300M   vfat   efi         ← 保留（现为空，可能是固件升级路径约定，暂不动）
sda3   1G     raw    misc        ← 新建：android_ab bootloader_control
sda4   1.5G   vfat   boot_a      ← kernel + initrd + extlinux.conf + dtbo
sda5   1.5G   vfat   boot_b
sda6   20G    ext4   rootfs_a    ← 现系统迁入
sda7   20G    ext4   rootfs_b    ← 备用槽，平时空
sda8   ~74G   ext4   data        ← 应用层 + history.db + 快照 + 日志
```

**为什么 boot 分区用 vfat 而不是 ext4**：U-Boot 的 `ext4load` 虽然存在，但 vfat 在
U-Boot 里支持最成熟、且 `boot_prefixes` 默认就是 `/ /boot/`；FAT 无日志，但 boot
分区内容是不可变镜像，写入是一次性整块覆盖，不需要日志。

**为什么 rootfs 各 20G 而不是 50G**：实测只用了 9.7G。UFS 写入寿命有限，A/B 意味着
每次系统升级的写入量翻倍；多划的 30G 是纯浪费。

**为什么 `data` 要 74G**：见第四节，这是两层 OTA 解耦的关键。

---

## 四、真正的架构难点：应用层必须搬出 rootfs

这一点在多数「A/B 分区」教程里都不会提，但它决定方案成立与否。

### 4.1 现状的问题

```
现在：
sda3 (rootfs, 会被 A/B 翻转)
└── /home/radxa/weaknet/
    ├── releases/1.0.0/
    ├── releases/1.1.0/
    ├── current -> releases/1.1.0
    ├── data/history.db          ← 历史数据库
    ├── data/snapshots/          ← 事故静帧
    └── config/
```

一旦 rootfs 变成双份：

1. **历史数据分叉**：`rootfs_a` 与 `rootfs_b` 各有一份 `history.db`。系统切换一次
   槽位，产品「历史追溯」这条支柱就断一次——不是丢失，是**分裂成互不连续的两段**。
2. **应用版本被动回退**：切到 `rootfs_b` 时，`/home/radxa/weaknet/releases/` 是
   那份 rootfs 固化时的快照，可能比当前应用版本落后几周。
3. **跨分区回滚不可能**：应用层 OTA 的「上一版本」在另一个 rootfs 里，
   想回滚得先切系统槽位。

### 4.2 目标形态

```
sda8 (data, 永不被 A/B 翻转)
└── /data/weaknet/
    ├── releases/{1.0.0,1.1.0,...}
    ├── current -> releases/1.1.0
    ├── data/{history.db,snapshots,epoch,...}
    └── config/

rootfs_a / rootfs_b （系统层，可整份替换）
└── /home/radxa/weaknet -> /data/weaknet   （bind mount 或符号链接）
```

这样：

- 系统层翻转 rootfs 时，应用层与全部状态**完全不动**；
- 应用层升级时，`current` 软链翻转，系统层不受影响；
- 两层各自有独立的原子翻转点和回滚路径，故障域真正隔离。

### 4.3 这是一次数据迁移工程，不是改个分区表

涉及面（按影响排序）：

| 改动 | 位置 | 风险 |
| :--- | :--- | :--- |
| `history.db` 迁移 + 校验 | `/home/radxa/weaknet/data/` | **数据丢失**，须先备份并逐行计数核对 |
| `$ROOT` 常量与路径 | `tools/weaknet-local-update.sh` | 每个路径引用点都要过一遍 |
| `WorkingDirectory` / `ExecStart` | `tools/weaknet-server.service` 等单元 | 漏一个就起不来 |
| 静态资源、eBPF 对象路径 | 服务端代码中的绝对路径 | 编译期不报错，运行期才炸 |
| `manifest.sha256` 重生成 | release 布局 | 校验失败会拒绝升级 |
| 事件留证的对象存储路径 | snapshot 相关代码 | 静默失败风险 |
| `/var/lib/weaknet/` 与 `/var/lib/weaknet-ota/` | 状态文件 | **这两个必须留在 rootfs**（见 4.4） |

### 4.4 必须留在 rootfs 的例外

`/var/lib/weaknet-ota/transaction.json`（升级事务）与 `/var/lib/weaknet/`
（守卫状态、维护标记）**不能**搬到 data 分区。理由：

- 事务状态描述的是「当前 rootfs 处于什么状态」，它属于系统层；
- 门禁与恢复器要在应用层起不来时工作，不能依赖 data 分区挂载成功。

**这条边界要写进实现时的注释，否则后人会觉得「状态文件应该统一放 data」而搬错。**

---

## 五、升级流程（android_ab 路线）

```
1. 【系统侧】把新 rootfs 镜像写入 rootfs_b，新内核+initrd+extlinux 写入 boot_b
   写完后对两个分区做完整性校验（镜像自带 digest + 读回比对）

2. 【系统侧】写 misc 分区的 bootloader_control（CRC-32 必须正确）：
     slot_b: priority=15, tries_remaining=3, successful=0
     slot_a: priority=14, tries_remaining=3, successful=1

3. 【重启】U-Boot 读 misc → 选 slot_b → 从 boot_b 加载内核
   → cmdline 携带 androidboot.slot_suffix=_b

4. 【新系统】跑健康检查（直接复用现有四项判据 + D-Bus 采集推进）

5. 【收敛】
   健康  → 写 misc: slot_b successful=1（等价 mark-good），清 slot_a 的高优先级
   不健康 → 硬件看门狗复位 → U-Boot 把 slot_b 的 tries 减 1
            → 归零后自动回 slot_a，无需任何系统侧代码参与
```

**与 bootcount 方案的关键差别**：`tries_remaining` 由 **U-Boot 自己递减**，
系统侧不需要维护任何启动计数器。这消除了「系统没起来，谁来计数」这个死结
——正是 bootcount 方案的经典失败点。

**健康判据可复用**：`weaknet-health-guard` 的四项判据（含墙钟跳变豁免）已经过
真机验证，直接作为 mark-good 的决策依据，不需要另写一套。

---

## 六、落地阶段（每步可回退，阶段 5 是分水岭）

| 阶段 | 内容 | 风险 | 回退方式 |
| :--- | :--- | :--- | :--- |
| **0** | 接串口，确认能进 U-Boot console、`printenv` 可读、菜单可操作 | 无 | — |
| **1** | 整盘备份（`dd` + 压缩到外部存储，118G 压缩后约 10-20G） | 无 | — |
| **2** | **离线**重分区（U 盘启动 / U-Boot 内存启动 / FEL 启动一个临时系统） | **高** | 仅在阶段 1 备份有效时可用 |
| **3** | 迁回 rootfs_a = 原系统内容；`/boot` 拆到 `boot_a` | 中 | 从备份恢复 |
| **4** | 建 misc 分区，写「两槽都指向 rootfs_a」的合法 bootloader_control | 中 | 删 misc 分区 |
| **5** | **验证 U-Boot 真的读 misc 并注入 `slot_suffix`** | 低 | 改 misc 回单槽 |
| **6** | 写系统升级工具：写 rootfs_b + boot_b + 改 misc | 中 | 不切换即无效 |
| **7** | 应用层迁移到 data 分区 | 中 | 迁回 |
| **8** | 健康检查接 mark-good | 低 | — |

**阶段 5 是整个方案的分水岭。** 在此之前一切可撤销；在此之后槽位逻辑才真正
接管启动决策。**必须在阶段 5 拿到真实输出**：

```bash
cat /proc/cmdline | grep -o 'androidboot.slot_suffix=[^ ]*'
# 期望：androidboot.slot_suffix=_a   （然后手工改 misc 切到 _b，再看是否变成 _b）
```

### 阶段 4 的低成本验证技巧

先写一个**两槽都指向同一份 rootfs 内容**的 `bootloader_control`：

- slot_a: priority=15, tries=3, successful=1
- slot_b: priority=14, tries=3, successful=0

两者共用同一个 `root=UUID`，只是 `slot_suffix` 不同。让 U-Boot 在 A/B 之间来回切换，
实际启动的是完全相同的系统。**这样能验证槽位机制真的生效，而完全不影响可用性**。
验证通过后再把 slot_b 的内容换成真正的备用 rootfs。

---

## 七、关键风险与避坑点

### 7.1 最高风险：离线重分区

- **不能在运行中的系统上改 GPT**。`sda3` 的位置或大小变化会让正在运行的系统失去根。
- 必须从外部介质启动。三条可行入口，按实操便利度排序：
  1. **U 盘**：`boot_targets` 里 `usb0` 排在 `sunxi_flash_ufs0` **之前**，插上 U 盘
     （带可启动 rootfs + extlinux）就能优先从 U 盘启动，全程不碰 UFS，最安全；
  2. **FEL/USB 烧录模式**：`fel` 排在 `boot_targets` **第一位**，是最终退路；
  3. **U-Boot 命令行 `ext4load`**：把一个临时内核加载到内存后 `bootm`，
     不依赖 U 盘，但要求先能进 console 且知道内核在哪个 LBA。
- **重分区期间断电 = 变砖**（只能靠 FEL 救）。备份必须先完成并验证可读。

### 7.2 两条容易搞错的语义

| 陷阱 | 正确理解 |
| :--- | :--- |
| 「`extlinux.conf` 里有 `l0/l1/l2` 三个内核 = 已经是 A/B」 | **不是**。六个标签共用同一个 `root=UUID`，只是内核不同。这是**内核回退**，rootfs 始终唯一 |
| 「`/boot/efi` 300M 是 boot 分区」 | **不是**。实测为空目录，且无 EFI 运行时。`/boot` 实际在 ext4 根分区里 |

### 7.3 bootloader 不能碰的部分

- **`boot0_ufs.bin`（`eGON.BT0`）是 BROM 加载的一级引导**，位于 UFS 的 boot0 分区，
  不经 GPT，**无法通过 OTA 修改，也不该尝试**。好消息是：即使 U-Boot 坏了，
  BROM 仍能进 FEL 模式重刷。
- 本方案**完全不动 bootloader**——这正是它比「重编译 U-Boot 加 bootcount」优越的地方。

### 7.4 内核、DTB、rootfs 必须绑定升级

本项目有现成的反面教材：sunxi-vin 的 VIN/ISP 私有驱动与内核版本强绑定，
`vmlinuz` 换了而 rootfs 里的内核模块没换，摄像头直接失效（见
`docs/hardware/radxa-cubie-a7a/sunxi-vin-摄像头链路根因分析.md`）。
因此 `boot_a` 与 `rootfs_a` 必须作为**一个整体**切换，不能单独升级 boot 分区。

### 7.5 分区表损坏的检测

GPT 有主备两份（头部 + 尾部）。重分区后必须验证两份一致：

```bash
sgdisk -v /dev/sda      # 校验 GPT 一致性
```

### 7.6 misc 分区的大小

U-Boot 的报错串里有两条：
`ANDROID: Boot control block not block aligned.` 和
`ANDROID: boot control partition too small. Need at ...`。

`bootloader_control` 结构本身只有几百字节，但必须**按块对齐**。留 1G 是保守选择
（AOSP 惯例 misc 为 4-64M，1G 足够且便于未来扩展）。

---

## 八、与现有应用层 OTA 的关系：分层而非替代

| 维度 | 系统层 OTA（本文档） | 应用层 OTA（已落地） |
| :--- | :--- | :--- |
| 翻转粒度 | bootloader 槽位选择 | `current` 软链（`renameat2`） |
| 覆盖范围 | 内核、DTB、rootfs、系统库 | 业务二进制、eBPF 对象、kmod |
| 迭代频率 | 数月一次 | 数天一次 |
| 停机 | 需要重启 | 服务重启数秒到数十秒 |
| 回滚 | U-Boot 自动（tries 耗尽） | 事务状态机 + 健康窗口 |
| 掉电安全 | A/B 分区保证（理论） | 意图先持久化 + 崩溃点可判定 |
| 数据影响 | 不碰 data 分区 | 不碰 data 目录（同分区内） |

**分层的关键前提就是第四节的 data 分区**。没有它，两层会互相踩。

---

## 九、明确未做的事（边界声明）

截至 2026-11-21，本方案**只有可行性核实，没有任何实施**：

- ❌ 没有重分区（当前板子是原始三分区布局）
- ❌ 没有建 misc 分区
- ❌ 没有验证 U-Boot 真的会读 misc 并注入 `slot_suffix`
- ❌ 没有写过任何 `bootloader_control`
- ❌ 没有做过系统级升级
- ❌ 应用层数据仍在 rootfs 里，未迁移

**因此不能主张**：

| 不能说 | 实际 |
| :--- | :--- |
| 「实现过分区级 A/B OTA」 | 只做了可行性核实与方案设计 |
| 「用过 RAUC」 | RAUC 的 U-Boot 后端在本板不成立，未采用 |
| 「做过 bootloader OTA」 | 方案明确不碰 bootloader |
| 「系统级 OTA 已落地」 | 未实施 |
| 「本板支持无缝系统升级」 | 关键验证（`slot_suffix`）尚未做 |

可以主张的是：**实测确认 vendor U-Boot 不含 bootcount/bootchooser 但内置 Android A/B，
据此否决了 RAUC 路线并给出可复用 android_ab 的替代方案；同时识别出应用层与 rootfs
的耦合是分层 OTA 的真正难点。** 这是分析能力，不是实施能力。

---

## 十、参考资料

### 仓库内

- `docs/OTA固件更新与安全发布指南.md` — 应用层 OTA 完整实现（10 阶段事务状态机、
  启动门禁、两段式回执）
- `openspec/tasks/2026-11-08-stage2-overlay-drill-playbook.md` — 串口救援、
  U-Boot 菜单实测、UFS 焊死无卡可拔的边界
- `openspec/tasks/2026-11-03-p0c3-powercut-first-run.md` — 断电自愈现状边界
- `docs/hardware/radxa-cubie-a7a/sunxi-vin-摄像头链路根因分析.md` — 私有驱动与
  内核强绑定的实例
- `tools/weaknet-health-guard.cpp` — 健康判据（可复用于 mark-good）

### 外部概念

- **AOSP A/B（`bootloader_control`）**：misc 分区结构，含槽位优先级、
  `tries_remaining`、`successful` 标志与 CRC-32，由 U-Boot 决策
- **RAUC**：工业嵌入式 OTA 框架，U-Boot 后端依赖 `bootchooser` 三件套
- **Mender**：另一套 A/B 方案，同样需要 bootloader 配合
- **OSTree / rpm-ostree**：原子文件树快照，单分区即可，但 Debian 生态适配成本高

---

## 优先级/状态

- [ ] 阶段 0：串口确认 U-Boot console（**下一步，零风险**）
- [ ] 阶段 1：整盘备份
- [ ] 阶段 2-5：重分区与槽位验证（关键分水岭）
- [ ] 阶段 6-8：升级工具与 mark-good 闭环
- [ ] 应用层数据迁移到 data 分区（可独立于系统层先行）

**建议顺序**：先做阶段 0 确认可行性，同时可以并行做「应用层数据迁移到独立目录」
的预研（即使不做分区 A/B，这个改动本身也能降低 rootfs 损坏的影响面）。
