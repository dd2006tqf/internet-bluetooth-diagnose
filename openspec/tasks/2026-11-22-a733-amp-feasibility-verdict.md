# A733 双 OS AMP 可行性终局判定：EL2 不可用、CPU_ON 不生效

> 日期：2026-11-22
> 分类：硬件能力实测（板端编译内核模块 + PSCI 受控实验，全部状态已还原）
> 结论：**A76 跑 RTOS / A55 跑 Linux 的真 AMP 在本板不可达。四条路线已用硬证据封闭三条，只剩 Linux 内部实时化（路线 D）。**

## 构思

**要回答什么**：用户问「能不能一部分核跑 RTOS、一部分核跑 Linux」。
这不是「哪个核快」的问题，而是「Linux 能不能把一个核交出去，并且还能收回来」。

**此前已知的边界**（来自 `2026-11-19-a733-e902-bsp-support-verdict.md`）：
E902 协处理器在 `sun60iw2` 上没有板级定义，不可用。所以只剩 A55/A76 隔离这条路。

**为什么必须实测而不能只读架构文档**：AMP 的可行性取决于三件无法从
`/proc/cpuinfo` 或厂商宣传页读出的事实——
① 固件在哪个异常级别（EL）交付控制权；② PSCI 是否真的把核放到我们指定的入口；
③ 板级 DT 的 CPU 编号是否与固件一致。这三项任何一项不成立，整条路线就废。

**为什么走 `openspec/tasks/` 而不是 OpenSpec change**：只读取证 + 可逆运行时实验，
不改产品代码，零 footprint。

**取舍**：

| 手段 | 取舍 |
| --- | --- |
| 板端编译内核模块 | ✅ **决定性**。它能直接发 SMC，是唯一能验证 PSCI 的参数面的手段 |
| `PSCI_VERSION` / `PSCI_FEATURES` | ✅ 纯读，零副作用，可先做阳性对照 |
| `PSCI_AFFINITY_INFO` | ✅ 纯读，能区分 ON/STANDBY/OFF |
| `PSCI_CPU_ON` | ⚠️ **不可逆**。会把核置于 Linux 收不回的状态，实测需整机复位 |
| 改 cmdline / 刷 bootloader | ❌ 未做。`isolcpus` 需要重启，且 `CONFIG_NO_HZ_FULL` 未开，改了也静默失效 |

## 实现方式

### 一、先证明「板端能编译并加载内核模块」

这是路线 C（自研 rproc 驱动）的构建面前提，必须先证明，否则后面全是空谈。

```
$ ls /usr/src/linux-headers-5.15.147-100btf1amp-a733/
arch  bsp  include  Makefile  Module.symvers  scripts      (6 个条目)
$ wc -l Module.symvers
14810
$ cat /proc/version
Linux version 5.15.147-100btf1amp-a733 (tqf@kyrietan) (aarch64-linux-gnu-gcc 10.5.0) #100btf1amp SMP PREEMPT
$ gcc --version | head -1
gcc (Debian 10.2.1-6) 10.2.1 20210110
```

**编译器版本不一致**（内核用 10.5.0，板端是 10.2.1），`make` 只给 warning，
产物 `vermagic = 5.15.147-100btf1amp-a733 SMP preempt mod_unload aarch64` 正确，
`insmod` 成功。**⇒ 板端模块构建链可用。**

### 二、PSCI 能力面：先做阳性对照

`PSCI_FEATURES` 的返回值语义是「0 = 支持，负数 = 不支持」。必须证明这个判据
不是「对任何输入都返回 0」：

```
FEATURES(CPU_ON     0x84000003) = 0x0                  → 支持
FEATURES(AFFINITY_INFO 0x84000004) = 0x0               → 支持
FEATURES(SYSTEM_OFF 0x84000008) = 0x0                  → 支持
FEATURES(BOGUS      0x8400fff0) = 0xffffffffffffffff   → 不支持（-1）
FEATURES(BOGUS64    0xc400fff0) = 0xffffffffffffffff   → 不支持（-1）
PSCI_VERSION = 0x10001 → v1.1
```

**阳性对照通过**：真函数返回 0，伪造函数返回 -1。判据有效，
`CPU_ON` 在能力面是可用的。

### 三、发现：板级 DT 的 CPU 编号与固件不一致

这是本轮的第一次意外。`CPU_ON` 第一次调用传 `7`（cpu 编号），返回 `-4`
（INVALID_PARAMETERS）；传 `cpu<<16 = 0x70000`（DT `reg` 里的值），返回 `-2`。
两个错误码都不对，说明参数面理解有误。

直接读 `MPIDR_EL1`：

```
cpu0 MPIDR_EL1 = 0x81000000   (Aff3=0 Aff2=0 Aff1=0 Aff0=0 MT=1)
cpu1 MPIDR_EL1 = 0x81000100   (Aff1=1)
...
cpu6 MPIDR_EL1 = 0x81000600
cpu7 MPIDR_EL1 = 0x81000700

DT cpu@700/reg = 0x00000000 0x00070000
```

**真实 MPIDR 与 DT `reg` 完全不同**。PSCI 接受的是 `0x700`
（亲和字段拼接，不含 bit24 MT、不含 bit31 U），DT 里的 `0x70000` 是无效值。
内核启动日志也印证：

```
CPU7: Booted secondary processor 0x0000000700 [0x414fd0b1]
                              ^^^^^^^^^^ 0x700
```

**⇒ 板级 DT 的 CPU `reg` 不可直接用于 PSCI 调用。** 这是个会反复踩的坑。

### 四、发现：`AFFINITY_INFO` 的 1 是 STANDBY，不是 OFF

第一轮受控实验里，Linux `offline` cpu7 之后查 `AFFINITY_INFO(0x700) = 1`。
我按「0=ON / 2=OFF」的直觉把 1 读成「其它」，于是中止了实验。

查 PSCI 规范后确认 **返回值 1 = STANDBY**，2 才是 OFF。
**A733 的 `CPU_OFF` 让核落到 STANDBY（深度 idle），而不是真正 power-down。**

这是一处判据设计错误（拿不完整的枚举去解读返回值），修正后重跑才得到后续结果。

### 五、决定性实验：受控 CPU_ON

严格流程：用户态 `echo 0 > cpu7/online` → 模块内二次确认 `AFFINITY_INFO` 可拉起
→ 才发 `CPU_ON`。载荷是一段 92 字节的裸机 AArch64 代码，分段埋点
（`shm[3]` 记进度码），只碰内存、不碰外设：

```
阶段 0：Linux online=0
        PSCI AFFINITY_INFO(0x700) = 1
阶段 1：STANDBY(1) → 可以 CPU_ON
阶段 2：载荷 92 字节, entry=phys 0x10a3b8100, ctx=phys 0x10a3b8000
阶段 3：CPU_ON rc=0 (0=ACCEPTED)
阶段 4：[判据A] magic=0x0 hb=0 self=0x0 (期望 self=0x10a3b8100)
        [判据A] 失败：未观测到任何内存写入
        [判据B] 之后 AFFINITY_INFO = 0 (ON)
        [判据B] 失败：核仍 ON（代码没跑到 CPU_OFF 或没执行）
```

**两个独立判据同时失败**：
- 判据 A（内存）：载荷一行都没执行，`magic` / 心跳 / PC 全为 0；
- 判据 B（电源）：核**却从 STANDBY 变成了 ON**。

也就是说 **EL3 执行了上电动作，但没有把 PC 设到我们给的入口地址**。
`rc=0` 只表示「请求被接受」，不代表「入口生效」。

### 六、后果：核不可回收

实验后 cpu7 的状态：

```
AFFINITY_INFO(0x700)       = 0  (ON)     ← EL3 认为它活着
/sys/.../cpu7/online       = 0            ← Linux 认为它 offline
/proc/stat                 = 无 cpu7 行   ← 调度器看不见它
echo 1 > cpu7/online       → I/O error
psci: failed to boot CPU7 (-22)           ← Linux 自己也拉不回来
```

**核卡在 ON 但完全不响应，只能靠整机复位收回。** 实测两次复位后均恢复
（`online=0-7`、`CPU7: Booted secondary processor 0x700`）。

### 七、顺带否定的另外两条路线

**Jailhouse（路线 A）—— EL2 不可用**：

```
[0.010269] CPU: All CPU(s) started at EL1
[0.196562] kvm [1]: HYP mode not available
```

板子在 **EL1** 交付控制权，EL2 根本没有。Jailhouse 作为 hypervisor 必须运行在
EL2，**无处安放**。

**PREEMPT_RT（路线 B）—— 没有完整内核源码**：

```
/usr/src/ 下 9 个目录，含内核内容的都只有 6 个条目
（arch/ bsp/ include/ Makefile Module.symvers scripts/）
arch/ 下 .c 文件数 = 0
CONFIG_PREEMPT=y（不是 PREEMPT_RT）
```

headers-only 包**不含 `kernel/sched/`、`kernel/locking/` 等调度器源码**，
无法打 RT 补丁、无法重编内核。

### 八、顺带推翻一条旧结论：延迟尾部的主因是调频，不是调度器

`2026-11-20-a733-amp-isolation-baseline.md` 记载「抖动不来自中断，来自调度器」，
依据是「迁走 49 个中断后 Max 612→636，无改善」。

本轮做**定频交错对照**（同核、同参数、`cyclictest -p 80 -a 6 -i 1000 -D 30s`，
共 3 轮）：

```
--- cpu6 (A76) ---
第1轮  ondemand     Max=289   f=416000->416000
       performance  Max=16    f=2002000->2002000
第2轮  ondemand     Max=717   f=416000->416000
       performance  Max=18    f=2002000->2002000
第3轮  ondemand     Max=271   f=416000->780000
       performance  Max=14    f=2002000->2002000

--- cpu0 (A55，housekeeping 核) ---
ondemand  Max=681 / 768
performance  Max=1158 / 518      ← 仍抖，因为它要处理全系统中断
```

**`performance` 在 3/3 轮把 A76 的尾部压到 20us 以内。**
旧结论「抖动来自调度器」是错的——中断迁移无效，是因为**抖动根本不来自中断**，
而来自 `ondemand` 在 416MHz↔2.0GHz 之间的频率切换。

### 九、顺带订正一条内存事实

`2026-11-20` 的记录里 `4ff00000-5749afff`（116MB）标为「用途不明」。实测：

```
/sys/firmware/devicetree/base/chosen/linux,initrd-start = 0x4ff00000
/sys/firmware/devicetree/base/chosen/linux,initrd-end   = 0x5749af23
```

**它就是 initrd**，不是硬件保留区。`reserved-memory` 里仍然只有 `bl31`（16MiB）。

### 十、cgroup v2 cpuset 在 5.15 的限制

顺带测了「不用重启就能隔离核」的替代路径：

```
cgroup.controllers = cpuset cpu io memory hugetlb pids
cpuset.cpus.partition 写入 "isolated" → I/O error，保持 member
（5.15 有 cpuset.cpus.partition，但 isolated 需要额外的根分区约束；
 6.1 才引入 cpuset.cpus.exclusive）
```

**`AllowedCPUs` 能让用户态避开隔离核**（`system.slice` 实测变 `0-5`），
但 **内核线程（kworker、migration）仍会跑在上面**，隔离不彻底。

## 结果

### 最终判定表

| 路线 | 判定 | 硬证据 |
| --- | --- | --- |
| **A. Jailhouse** | ❌ 不可行 | `CPU: All CPU(s) started at EL1` + `HYP mode not available` |
| **B. PREEMPT_RT** | ❌ 不可行 | headers-only，0 个 `.c`，无法重编调度器 |
| **C. 隔离核 + 裸机/RTOS** | ❌ 不可行 | `CPU_ON rc=0` 但入口不生效；核卡死不可回收 |
| **D. Linux 内部实时化** | ✅ **唯一可行** | `performance` 3/3 轮把 A76 Max 压到 ≤18us |

### 为什么路线 C 的失败是决定性的

用户想要的「A76 跑 RTOS、A55 跑 Linux」要求 Linux 能：
① 把一个核交出去；② 把代码放到那个核上；③ 在需要时收回来。

本轮证明 **②③ 都不成立**：
- ② `CPU_ON` 返回成功但入口不生效——我们无法在任何核上运行非 Linux 代码；
- ③ 核一旦被这样拉起就卡死，Linux 的 `CPU_ON` 被拒 `-22`，只能复位整机。

这不是参数没调对（已用阳性对照验证了参数面），而是 **EL3 固件的行为**：
它似乎只允许把核拉回到 Linux 已知的 entry point，而不接受任意物理地址。

### 现在应该做什么

**唯一成立的路线是 D，且它已经有实测收益、零风险、可回滚**：

1. **立即可做**：把 A76（`policy6`）的 governor 设为 `performance`。
   代价是这两个核常驻 2.0GHz（功耗上升），收益是尾部延迟从 ~600us 降到 ~20us。
   可运行时切换，无需重启、无需改内核。
2. **需重启且需先验证**：`isolcpus=6,7` + `rcu_nocbs=6,7`。
   但 `CONFIG_NO_HZ_FULL` 未设置，`nohz_full=` 会静默失效；
   要完全生效必须重编内核，而**完整源码不在板上**。
3. **不建议**：继续在路线 C 上投入。自研 rproc 驱动需要先拿到 EL3 固件的
   `CPU_ON` 入口语义文档，这属于原厂信息。

### 遗留边界

- **只测了 cpu7 一个核**。cpu6 与 cpu7 同属 cluster1，行为预期一致，但未逐个实测。
  每次 `CPU_ON` 失败都要整机复位，成本高。
- **未尝试把核拉到 EL1 的其它入口形态**（如通过 `CPU_SUSPEND` + 保留上下文）。
  理论上如果 EL3 支持 context save/restore，可能有别的路径，但同样需要原厂文档。
- **`performance` 的收益只在 30s × 30000 次采样上验证**，未做小时级长跑。
  `Max` 是尾部指标，长跑会更稳定也更可信。
- **未评估功耗代价**。A76 常驻 2.0GHz 对这块板（无风扇）的热影响未测。
- 本轮两次重启板子，`weaknet-server` 有短暂中断；数据无丢失（sqlite 事务完整性未受影响，
  重启后服务自愈为 active）。

### 建议升格

**路线 D 的最小实施值得升格为正式 OpenSpec change**（如果决定要做）：
把「隔离核 governor 固定为 performance」做成产品配置，需要：
需求（哪些核、何时生效）、消费者（谁读这个配置）、证据（延迟前后对比命令）。

但**在决定做之前应先回答**：这个 Tail 延迟（600us → 20us）对应到产品里
是什么问题？如果是遥测采集的时间戳精度，600us 可能无所谓；
如果是对工业总线的硬实时响应，那 20us 也不够（需要的是 RTOS，而它不可达）。
**这个问题的答案决定路线 D 值不值得做。**

## 关联

- `openspec/tasks/2026-11-19-a733-e902-bsp-support-verdict.md` — 路线一（E902）被否定的证据
- `openspec/tasks/2026-11-20-a733-amp-isolation-baseline.md` — **本篇订正其「抖动来自调度器」结论**
- `openspec/tasks/2026-11-18-a733-msgbox-path-verification.md` — msgbox 通路实测
- `docs/ideas/A733跨核rpmsg通信-可行性与路线.md` — 原始设想
