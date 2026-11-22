# 云端排练服务导入桩缺 get_database（服务不可用）+ 反向孤儿补齐

> 日期：2026-11-22
> 分类：快速修复
> 结果：已完成

## 构思

### 起点是「处置一个反向孤儿」

上一轮新增的反向孤儿审计在生产库上稳定报出 `snap-1795230105190-7478`
（库里有行、对象存储里没有），退出码 4。要决定怎么处置，先查了它的来历，
结果推翻了「证据丢失」这个判断。

### 这个反向孤儿不是丢失，是进程内存储的必然结果

| 证据 | 内容 |
| --- | --- |
| 板端日志 2026-11-21 03:01:46 | `静帧已送达 image_id=snap-1795230105190-7478 jpeg_bytes=119573` |
| 上传时云端存储实现 | **InMemoryTenantObjectStore** |
| 对象目录 Birth | `2026-11-21 14:58:39.055`，晚于上传时刻 03:01 |
| 同期另一行 | `snap-realmachine-1795244318`，同事故、`captured_at_ms` 差 5ms、同 sha256 |

`rehearsal_server.py` 在 `REHEARSAL_OBJECT_STORE_DIR` 未设置时用 InMemory：
`put` 把字节写进进程内存、`insert` 把行写进 Postgres，两者都成功于是回 200。
06:58 服务重启（该变量正是在那次重启才配上），字节随进程消失，行却留在库里
继续声称「已送达」。

所以字节从未写到本地盘上。而那份字节同时存在于 `snap-realmachine-1795244318`
的对象里，sha256 逐字相同（`5fc7b202…0ce3e7a5`），可以直接补回。

### 为什么备选方案都不如补齐

- **删掉那条行**：会把「这条证据曾送达过」伪装成「从来没存在过」，
  而这份字节本来就能补回来。
- **接受永久缺失**：在字节可补的前提下没有理由。
- 补回的合法性依据：内容与库中登记的 `content_sha256` **逐位相同**，
  是同一份证据的同一份字节，不是伪造。取回接口的 length + digest 双重校验
  会自动证明这次修复是真的。

### 为什么不做成 OpenSpec change

用户明确指示直接处置、不走工作流。这是数据处置加一处导入桩修复，
没有需要独立验收的行为契约。

## 实现方式

### 一、补齐对象（数据处置，不改代码）

```bash
sudo install -o ubuntu -g ubuntu -m 600 \
  snap-realmachine-1795244318 snap-1795230105190-7478
```

用 `install -m 600` 而不是 `cp`：正常 `put` 写出的对象是 `0600`，
必须与它一致，否则同一目录里会出现两种权限的证据文件。

### 二、修导入桩（这个才是真正的阻塞）

处置过程中重启服务，暴露出一个既有故障：

```
ImportError: cannot import name 'get_database'
from 'industrial_ops_agent.api.dependencies' (unknown location)
```

`rehearsal_server.py` 为了绕开整条平台依赖链，用
`sys.modules.setdefault("industrial_ops_agent.api.dependencies", _api_deps)`
造了一个桩模块。路由模块 `network_assurance.py` 从这个名字导入 **12 个**
accessor，桩里只给了 **11 个**——缺 `get_database`。进程在导入阶段就崩，
systemd 无限重启（累计 48 次），8000 端口不监听。

`(unknown location)` 这个后缀是误导源：模块名指向的是桩而不是磁盘上的
`dependencies.py`，所以 traceback 里没有任何行号，很容易被误读成
「文件被改坏了」。

修法是补一个 `_database`，语义与真实 `get_database` 一致（未装配时抛
503 `database_unavailable`、可重试），而不是抛 RuntimeError——后者会把
「依赖没装配」与「代码写错了」混为一谈，前者板端可以重试，后者重试多少次
都一样。

### 改动的文件

| 文件 | 说明 |
| --- | --- |
| `Large-Model-Application/scripts/rehearsal_server.py` | 补 `_database` accessor + 说明注释 |

### 验证手段

- 名字对齐自检：路由需要 12 个，桩提供 13 个（多 `AccessTokenVerifier`），缺失为空
- `ruff check` 通过；`ast.parse` 语法通过
- 服务重启后 `systemctl is-active` = active，`NRestarts=0`，`ss -lntp` 见
  `0.0.0.0:8000` 监听
- 连续观察 30 秒无重启

**四条静帧逐条取回（真实 HTTP）：**

| image_id | HTTP | 字节 | sha256 前 16 位 |
| --- | --- | --- | --- |
| `snap-1795230105190-7478` | **200** | 119573 | `5fc7b202a5742f49` |
| `snap-realmachine-1795244318` | 200 | 119573 | `5fc7b202a5742f49` |
| `snap-1795313290428-3060` | 200 | 112341 | `aa9c0f78ffe885c1` |
| `snap-1795313697947-980` | 200 | 107576 | `45c1af508e593220` |

与库中登记的 `content_sha256` 逐项一致。

**两个方向的回收器都不再报问题：**

- 反向孤儿审计：`missing: 0`、`remaining: 0`、**rc=0**
- 正向孤儿清扫器干跑：`orphans: 0`、`scanned: 4`

### 一次判断失误（记录在案）

最初把导入错误归因到自己刚改的一行日志上，理由是「重启前 active、重启后崩」，
并判断「回滚大概率恢复服务」。**回滚后错误完全相同**，证明这个归因是错的：
那次 `restart` 只是把既有的导入错误暴露出来，之前跑着的是更早的、还能工作的
进程。教训是：只凭「改动前后」的时间关系做归因，会把早就存在的故障算到自己头上。

## 结果

### 最终状态

- `snap-1795230105190-7478` 的对象已补齐并通过真实取回接口的全部校验
- 该租户 4 行 4 对象全部一致，正反两个方向都干净
- 云端 API 服务恢复可用（此前因导入桩缺 `get_database` 处于完全不可用状态）
- 导入桩与路由的 12 个依赖名已逐名对齐

### 遗留问题

1. **`REHEARSAL_OBJECT_STORE_DIR` 未设置时仍静默降级为 InMemory**，日志只有一行
   `LOGGER.info("object store: in-memory (objects lost on restart)")`。本次曾尝试
   把它升为 WARNING 并写明后果，但因同时撞上导入故障而回滚，该项未落地。
   这条分支的必然后果是「重启一次就丢掉该进程生命周期内的全部静帧证据」，
   建议后续单独处理。
2. **导入错误是何时引入的未查明**：某个提交给路由加了 `get_database` 依赖
   却没有同步补桩。值得单独查，因为它让服务不可用了一段未知长度的时间。
3. 板端反向隧道 `ssh board`（`127.0.0.1:22222`）本次全程不通，处置未依赖它。
4. `rehearsal_server.py:303` 存在既有 `ruff format` 偏差（长行），
   改动前即存在，本次未动。

### 是否值得升格

不建议。这是数据处置 + 一处导入桩补齐，行为面只有「服务能起来」。
若后续要处理遗留问题 1（InMemory 降级告警），那涉及启动期行为，
届时再考虑。
