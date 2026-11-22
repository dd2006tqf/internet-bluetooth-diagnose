# sunxi-vin BSP 源码参考（导航页）

> 来源：`radxa/allwinner-bsp` 分支 `cubie-aiot-v1.4.6`（与板端内核
> `5.15.147-99btf1-a733` 对应的 VIN 驱动）
> 用途：**只读参考**。逐行对照板端 dmesg 与 ioctl 行为，定位摄像头链路根因。
> 这些文件**不参与编译**，也不属于任何构建目标。

## 2026-11-22 变更：源码副本已删除，本页保留导航

本目录原先存放 7 份关键文件的只读副本（424 KB）。2026-11-16 完整
`drivers/vin` 子树入库后（见 `../bsp-vin/`，364 个文件），这 7 份副本
与 `bsp-vin/` 中的同名文件**逐字一致**（sha256 核对），属于纯重复，
因此已删除。

**本页保留原因**：历史结论里的代码锚点需要一张「旧路径 → 新路径」的映射表，
否则读者按旧文档去 `vin-references/xxx.c` 会找不到文件。

## 文件路径映射（旧副本 → `bsp-vin/`）

| 原文件名 | 现在的位置 | 行号是否一致 |
| --- | --- | --- |
| `imx219.c` | `../bsp-vin/modules/sensor/imx219.c` | 一致 |
| `sensor_helper.c` | `../bsp-vin/modules/sensor/sensor_helper.c` | 一致 |
| `sensor_helper.h` | `../bsp-vin/modules/sensor/sensor_helper.h` | 一致 |
| `vin.c` | `../bsp-vin/vin.c` | 一致 |
| `vin_core.c` | `../bsp-vin/vin-video/vin_core.c` | 一致 |
| `vin_video.c` | `../bsp-vin/vin-video/vin_video.c` | 一致 |
| `vin_video.h` | `../bsp-vin/vin-video/vin_video.h` | 一致 |

「行号一致」是实测结果：删除前抽查了 `imx219.c:877`、`imx219.c:316`、
`sensor_helper.c:892`、`vin_video.c:2557`、`vin_video.c:2569` 五处锚点，
在 `bsp-vin/` 副本中均落在同一行。

## 为什么当初要有这个目录

摄像头 bring-up 的每一次结论都必须能回到源码行。板端 dmesg 给出的
只有 `EINVAL` / `width is 1869` 这类结果，没有源码就无法判断那是
「参数不对」还是「驱动缺陷」。2026-11-10 ~ 11-11 的多轮排查里，
正是因为能逐行读这些文件，才把三条错误结论（sensor 未上电、
PHY 无时钟、lane 数错）逐一推翻。

现在同样的能力由 `../bsp-vin/` 提供，且覆盖面更大：任何一层都能查到，
不再受「摘录范围」限制。

## 已从这些源码得到的关键结论

1. **必须调 `VIDIOC_S_INPUT`**：`pipe.sd[VIN_IND_SENSOR]` 的唯一填充入口是
   `vin_video.c` 的 `__vin_s_input`（`../bsp-vin/vin-video/vin_video.c:2372`）；
   不调它，`S_FMT` 必 `EINVAL`。
2. **私有参数走 `S_PARM.reserved[]`**：`reserved[0]` = `use_current_win`
   （en-awisp）、`reserved[1]` = `isp_wdr_mode`、`reserved[2]` = `large_image`
   （en-largemode）。
3. **`dma_merge_mode == 1` 会强制覆盖 `reserved[2] = 3`**
   （`../bsp-vin/vin-video/vin_video.c:2570`，判据在同文件 `:2569`），
   即使应用填 0 也无效。这是目前唯一已定位的「把宽度改小」机制，
   与 TDM 实测 `1869x1063 ≠ 1920x1080` 相关。
4. **TDM 的 `frame error` 两个数是硬件寄存器原值**，不是软件几何：
   `csic_tdm_rx_get_size()` 读 `TDM_RX_FRAME_ERR_REG_OFF`
   （`../bsp-vin/vin-tdm/tdm200/tdm200_reg.c`）。

详细推导见 `../sunxi-vin-摄像头链路根因分析.md`。

## 更新方式

`../bsp-vin/` 是上游原文的完整副本，**不要就地修改**。上游有新分支时
另建 `bsp-vin-<branch>/`：结论必须能追溯到确切版本，覆盖会让旧结论失去锚点。
