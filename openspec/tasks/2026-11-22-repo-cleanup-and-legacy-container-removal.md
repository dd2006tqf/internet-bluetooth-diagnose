# 仓库冗余清理 + 旧容器构建路径彻底退场

> 日期：2026-11-22
> 分类：仓库维护 / 文档与代码同步（工作流外）
> 结果：已完成

## 构思

### 要解决的问题

一次全仓库巡检暴露了三类问题，它们在同一个方向上叠加：

1. **重复内容**。`docs/hardware/.../vin-references/` 下的 7 个 `.c/.h` 与
   `bsp-vin/` 同名文件**逐字一致**（sha256 比对），却在两份路径下同时维护。
   历史文档引用哪一份都有，读者无法判断哪个是权威。
2. **索引不可信**。`openspec/pitfalls/README.md` 有 **4 条指向从未存在过的文件**的链接
   （`git log --all --diff-filter=ADMR` 全无记录），同时**磁盘上 8 篇真实存在的
   pitfall 没进索引**。索引的 39 条 vs 磁盘 43 篇，两边都错。
3. **构建路径双轨**。旧 QEMU/Docker 容器路径（`build-arm64/`）已被原生交叉编译
   （`build-arm64-native/`）取代，`tools/ci.sh` / `tools/release.sh` 早已迁移，
   但**文档、CLAUDE.md、残留产物目录**仍把它当现行方案。

### 为什么不做进 OpenSpec change

三轮全是**删除 + 文档同步**，没有新增产品表面、没有行为变更、没有接口契约变化。
`docs/hardware/**` 与 `openspec/pitfalls/**` 均不在 `.ai-harness/manifest.json` 的
`managed_paths` 内，`ai_snapshot.json` 也是 `phase=idle`，不涉及任何 fingerprint。
按 `openspec/tasks/README.md` 的定义属于工作流外任务。

### 备选方案与取舍

| 方案 | 取舍 |
| --- | --- |
| 保留 `vin-references/` 副本，两边同步维护 | 双份维护必然漂移，且已漂移过（README 自己承认"与 bsp-vin 一致"） |
| 直接删 `vin-references/` 整个目录 | 会丢掉那个目录独有的导航价值（4 条关键结论的索引） |
| **删 7 个源码副本、保留并重写 README 为导航页** | **选它**：结论不丢，单一权威来源 |
| 为 4 条幽灵链接补写内容 | 其中 1 条（`ribbon-contact`）的主题**已被任务记录明确撤回**，补写等于散布已被证伪的结论 |
| **删幽灵链接，保留索引与磁盘双向一致** | **选它** |

## 实现方式

### 1. 删除重复源码（9 个文件）

| 文件 | 判据 |
| --- | --- |
| `AI_EDGE_DEPLOYMENT_PLAN.md` | 638 行；全仓库零引用；内容已被 `端侧AI部署与时序异常检测落地方案.md` 覆盖 |
| `vin-references/{imx219.c, sensor_helper.c, sensor_helper.h, vin.c, vin_core.c, vin_video.c, vin_video.h}` | 逐文件 sha256 与 `bsp-vin/` 同名文件一致 |
| `bsp-vin/vin_test/mplane_image/csi_test_mplane` | 0 字节；是 Makefile 的 `TARGET := csi_test_mplane` 同名产物被误入库 |

**删前先证明行号保真**：抽检 6 处历史锚点（`imx219.c:877`、`imx219.c:316`、
`imx219.c:966`、`sensor_helper.c:892`、`vin_video.c:2557`、`vin_video.c:2569`），
确认 `bsp-vin/` 路径下行号完全一致。这样 11 份历史文档里的锚点只需换路径、不需重算行号。

### 2. 锚点改指（7 个文件）

`vin-references/README.md` 重写为导航页（旧副本 → `bsp-vin/` 映射表 + 4 条关键结论）；
`bsp-vin/README.md` 分工表改为「仅导航 vs 完整原文 364 文件」；
`sunxi-vin-摄像头链路根因分析.md` 参考源表重写并补 `vin-tdm/tdm200/tdm200_reg.c` 行；
`pitfalls/` 3 篇与 `tasks/` 3 篇的代码锚点同步。

### 3. pitfalls 索引重建

**4 条幽灵链接已删**。删前逐条核实主题的真实材料去向：

| 幽灵条目 | 主题的真实证据 | 处置 |
| --- | --- | --- |
| `v4l2-ctl-all-kills-board` | 简历知识库 / 危险命令清单 | 删索引行 |
| `silent-return-and-sticky-state-bit` | `bsp-vin/vin-tdm/vin_tdm.c:929-938`（`tdm_rx->streaming` 粘滞位）+ `:1161` | 删索引行 |
| `kprobe-zero-count-false-negative` | `tasks/2026-11-16-bsp-vin-source-localization.md:164`「探针装不上 ≠ 函数没被调用」 | 删索引行；`empty-dir-grep-false-negative.md` 的 `[[wikilink]]` 改为指向该任务 |
| `ribbon-contact-zero-frame-looks-like-software` | **被反驳**：`tasks/2026-11-15-camera-zero-frame-imx219.md:140` 明确「撤回（无证据支持）」 | 删索引行；`tasks/2026-11-20-...:307` 的引用改为指向真实存在同族 pitfall |

**8 篇入索引**，其中 3 篇 vencoder 相关新建「视频编码器（vencoder，闭源 .so）」小节。
索引从 39 条补到 43 条，与磁盘 43 篇严格对齐。

### 4. 定位旧容器产物（关键：不能凭「目录存在」就删）

对每个 `build-*` 用 `compile_commands.json` 的 `directory` 字段判归属，而不是看名字：

```python
dirs = {x['directory'] for x in json.load(open(p/'compile_commands.json'))}
container = [d for d in dirs if d.startswith('/src')]
```

| 目录 | 容器路径条目 | 判定 |
| --- | --- | --- |
| `build-arm64` | **129 / 129** | 旧容器产物（`-v $PWD:/src` bind mount），`root:root` |
| `build-arm64-native` | 0 | 现行主路径 |
| `build-x86` | 0 | 现行 x86 本地验证 |

⚠️ 踩坑记录：第一版判据用了 `grep -c '/src/'`，得到 387/249 的假阳性——
因为 `server/src/` 本身含 `/src/`。**必须看 JSON 的 `directory` 字段，不能 grep 源文件名**。
这与 `openspec/pitfalls/` 里「判据无区分能力」是同一类错误。

### 5. 验证增量编译真的可用（删之前必须确认新路径可替代）

不能只因为「目录名叫 native、有 CMakeCache」就假定增量可用。实测三项：

| 测试 | 耗时 | 重编范围 |
| --- | --- | --- |
| 无改动空跑 | 0.11 秒 | 0 个 |
| `touch server/src/logger.cpp` | 2.08 秒 | 仅该文件 |
| `touch server/include/logger.hpp` | 数秒 | 精确 2 个（`logger.cpp`、`serializer.cpp`） |

并确认 `.o.d` 依赖文件存在（166 个）、`ci.sh` 无 `rm -rf build`、ccache 已挂为
`CMAKE_CXX_COMPILER_LAUNCHER`。

⚠️ 中途一次误判：`touch server/include/weaknet_config.hpp` 后重编 **0 个**，
一度以为头文件依赖失效。实际是该头文件不被 `weaknet_common` 这个 target 包含——
**选错了测试对象**，不是依赖追踪坏了。换成 `logger.hpp` 立刻得到预期结果。

### 6. 删除

| 目标 | 大小 | 依据 |
| --- | --- | --- |
| `build-arm64/` | 25M | 129/129 容器路径、`root:root`、容器已不存在无法重建、`tools/` 零引用、无进程占用 |
| `build-qt-arm64/` | 1.5M | 已废弃路径的产物：现行 `ci.sh:160` / `release.sh:107` / `release.yml:228` 全部输出到 `build-qt-dashboard-arm64`；该目录产物 mtime 比 `qt_dashboard/` 最新源码早 4 小时 |

⚠️ **纠正一处此前做出的错误结论**：我先前把 `build-qt-arm64` 判为「一次中断的构建」。
实际它有完整的 ARM64 可执行文件（`weaknet_dashboard` 518800 B，`NEEDED` 含
`libQt5Widgets/Gui/Core.so.5`），12 个 `.err` **全部 0 字节**（无编译错误），
没有 `CMakeCache.txt` 是因为生产者 `qt_dashboard/tools/build-arm64.sh` 是手写
`clang++` 脚本、不走 CMake，**不是构建失败**。它同样**与旧容器无关**（该脚本头注释
明写"不需要 Docker/QEMU"）。真正让它成为可删对象的是「已落后于源码且现行 CI 不再使用」。

### 7. 文档同步（5 份）

| 文档 | 改动 |
| --- | --- |
| `docs/交叉编译与开发板部署.md` | §4.4 改为说明性质 + 旧脚本收进 `<details>` 存档；§5 步骤与预期输出改写；§7.1 整节从「容器问题」改为「工具链与 sysroot 问题」；§7.2 cc1 崩溃/libbpf 节降级为历史并新增主路径专属节；§8 编译提速补实测数据、容器管理节标废弃；附录 A 目录树、附录 C 快速命令、附录 D 说明全部更新；§10 eBPF 部署详解 4 处 `build-arm64` → `build-arm64-native` |
| `docs/架构设计-模块与代码结构.md` | 第十节标题与命令改为原生交叉编译；目录树 `.docker/` 与 `build-arm64/` 注释更正 |
| `docs/云端开发环境与开发板部署.md` | 架构图容器行改为 `build-arm64-native` + sysroot；手动编译节去容器化；成本表「无 KVM 纯 QEMU」改为「无需虚拟化」；构建依赖表的「ARM64 容器」行改写 |
| `docs/ci-测试使用指南.md` | 环境变量表删除已不存在的 `CONTAINER` |
| `CLAUDE.md` | 「正确的工作流程」第 3 步改为原生交叉编译命令 |

## 结果

### 验证

```
pitfalls 索引：磁盘 43 篇 / 索引 43 篇，差集为空
悬空 [[wikilink]]：0
幽灵名残留（排除说明性引用）：0
5 份改动文档代码围栏全部配对（136/40/14/18/10，均为偶数）
<details> 标签 1:1 配对
字面 \n 转义残留：0
cmake 配置阶段仍正常（Configuring done / Generating done）
```

### 磁盘

| 目录 | 状态 |
| --- | --- |
| `build-arm64/` | 已删除（-25M） |
| `build-qt-arm64/` | 已删除（-1.5M） |
| `build-arm64-native/` 363M | 保留（主路径，含增量缓存） |
| `build-x86/` 592M | 保留（x86 本地验证） |
| `build-qt-dashboard-arm64/` 32M | 保留（现行看板构建） |
| `dist-arm64/` 36M | 保留（部署产物） |

### 明确未做的事（等用户决策）

- **未删** `docker` 镜像 `debian:bullseye`（200MB）：它是通用基础镜像，
  本机无容器使用它，且本项目从未在本地构建过 `weaknet-builder`（`Dockerfile`
  用的是 `debian@sha256:6cb68b1b...` 固定摘要）。删除它会影响其他项目。
- **未删** `Large-Model-Application/.env.bak.2026*` 凭据备份、`.ruff_cache/`。
- **未改** `skills/verification-before-completion/SKILL.md:68` 里的
  `docker exec weaknet-arm64-dev ... -j1` 示例 —— 那是**技能文档的通用示例**，
  不是本项目现行路径说明。

### 遗留技术债（本次发现，未处理）

`.github/workflows/release.yml:193-210` 的 CI 发布链仍用 `docker exec arm64-builder`
在容器内从 `build-arm64/` 取产物，而本地 `tools/release.sh:84` 用 `build-arm64-native`。
两条路径靠 `release.yml:180` 的注释人工对齐（C2 要求）。注意：**CI 里的 `build-arm64/`
是容器内现场重建的，与本次删除的本地目录无关**，所以不影响 CI。但「同版本号固件由两条
不同构建路径产出」仍是发布可信度风险，建议后续统一。

## 教训

1. **判断「是不是旧产物」要看生产者的指纹，不是目录名。**
   `compile_commands.json` 的 `directory` 字段、CMakeCache 的编译器路径、
   `file` 的 ELF 架构、文件所有者，这四项里任一项都能独立定性。名字会骗人。
2. **删之前先验证替代品真的能替代。** 「新路径存在」不等于「新路径能做增量」。
   必须实测空跑、改 `.cpp`、改头文件三种场景。
3. **测试对象选错会伪装成被测系统故障。** `touch` 一个不被该 target 包含的头文件，
   得到「重编 0 个」，看起来像依赖追踪失效，实际是测了个无关文件。
4. **索引与内容必须双向对账。** 只检查「索引里的文件是否存在」会漏掉
   「磁盘上的文件是否进了索引」；两侧都要查，且用集合差集而不是肉眼扫。
5. **已被证伪的知识不要为了补齐索引而重新写进去。** `ribbon-contact` 那条的
   主题在任务记录里已明确撤回，补写等于给错误结论续命——删链接比补内容正确。
6. **文档里的每一条命令都要与代码逐字核对。** 本次核对发现文档写的 target 列表、
   `--local-only` 语义、「本地保存 libweaknet.so 单文件」等细节都已经漂移过。
