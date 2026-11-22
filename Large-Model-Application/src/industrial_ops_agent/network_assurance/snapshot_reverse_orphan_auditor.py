"""审计「有行、没对象」的**反向孤儿**静帧记录。

## 为什么需要它（与清扫器是镜像关系，判据不相交也互补不了）

整条留证链路有两个方向的失配，它们是**不同的事故**：

| 方向 | 形状 | 谁在管 | 后果 |
| --- | --- | --- | --- |
| 正向孤儿 | 有对象、没行 | ``SnapshotOrphanSweeper`` 删 | 白占磁盘 |
| **反向孤儿** | **有行、没对象** | **本模块只报告** | **证据丢了还声称送达** |

两个回收器谁也覆盖不到反向孤儿：

- **保留期回收器**按行查询，它**能看见**这一行，但它只在行过期时才动手。
  在过期之前，这一行会一直声称「证据已送达」，而取回时 500。
- **孤儿清扫器**枚举对象，反向孤儿**根本没有对象**，它连枚举都枚举不到。

所以这一格是真空。不补它，只会有一种发现方式：运营端点开某张图，看到
「取回失败」。那是**碰巧**，不是检测。

## 为什么只报告、绝不删除

删除这一行会把「证据丢了」伪装成「从来没有过这张证据」——比留着那行更糟。
但保留那行，运营端会一直看到一个指向不存在对象的引用。

这两难是**真实的两难**，不是设计缺陷：任何自动化的取舍都在替人做一个
「这次丢失算不算数」的判断，而那个判断需要人。所以本模块只产出事实清单，
处置（重传、标记损坏、接受永久缺失）由人决定。

这与 ``snapshot_deletion`` 模块头的立场一致——那条链路只负责**不制造**
反向孤儿，不负责**掩盖**已经存在的反向孤儿。

## 为什么不查对象大小或 sha256

一次 ``list_prefix`` 拿到对象键清单就够判「存在 / 不存在」。重算 sha256
需要对每个对象做一次 ``get`` + 哈希，那是取回路径（按需、单张）该做的事。
审计要能每天全量跑一遍，代价必须与「行数」而不是「字节数」成正比。

内容层面的损坏（对象在、但字节被改）由取回接口的 ``size_bytes`` 与
``content_sha256`` 双重校验拦截，那是一条已经在工作的路径。本模块只补
「对象整个不见了」这一格。

## 不做的事

- **不删行、不删对象**。见上。
- **不改判据去「顺手对齐」**。反向孤儿是数据完整性事故，不是待清理的垃圾。
- **不在请求路径上跑**。它要枚举前缀，与上传抢同一个存储。
"""

from __future__ import annotations

import logging
from dataclasses import dataclass
from datetime import datetime
from typing import Protocol

from sqlalchemy import select

from industrial_ops_agent.object_store.keys import ObjectZone
from industrial_ops_agent.persistence.database import Database
from industrial_ops_agent.persistence.models import NetworkSnapshotImageRecord
from industrial_ops_agent.persistence.tenant import TenantContext

LOGGER = logging.getLogger("industrial_ops_agent.snapshot_reverse_orphan_auditor")

#: 单轮最多核对多少行。与回收器的分批同理：不让单次执行占用数据库太久。
#: 核不完的下一轮接着核，``remaining`` 会如实报出剩余量。
MAX_AUDIT_ROWS = 1000


class SupportsListPrefix(Protocol):
    """审计只需要枚举能力。**不需要** ``delete``。

    这是刻意的窄契约：协议里没有删，实现里就不可能误删。正向清扫器的协议
    带 ``delete`` 是因为它真的要删；本模块不带，是因为它**永远**不删。
    """

    async def list_prefix(
        self,
        context: TenantContext,
        prefix: str,
    ) -> list[tuple[str, datetime]]:
        """返回 ``[(对象键, 最后修改时刻)]``。审计只用到键。"""
        ...


@dataclass(frozen=True, slots=True)
class SnapshotReverseOrphanAudit:
    """一次反向孤儿审计的结果。

    没有 ``apply`` 字段，因为这个操作**永远**不写。给它一个假的
    ``apply=False`` 只会让人以为「加上 --apply 就能修」。
    """

    #: 本租户当前的静帧行总数
    rows: int
    #: 本轮实际核对了多少行（受 ``max_rows`` 限制）
    checked: int
    #: 核对过的行里，对象在存储中不存在的那些
    missing: int
    #: 未核对的行数；> 0 表示需要再跑一轮
    remaining: int
    #: 缺失行的 ``image_id``（最多列出 ``max_rows`` 个，供人工核对）
    missing_image_ids: tuple[str, ...]


def snapshot_images_prefix(context: TenantContext) -> str:
    """本租户的静帧对象前缀。**必须以 ``/`` 结尾**。

    与 ``snapshot_orphan_sweeper.snapshot_images_prefix`` 是同一个边界规则：
    不结尾会匹到 ``snapshot-images-evil/...``，于是「对象存在」这个判断会被
    一个前缀邻居的键满足，反向孤儿就被漏报了。
    """

    return f"tenant/{context.tenant_id}/{ObjectZone.QUARANTINE.value}/snapshot-images/"


class SnapshotReverseOrphanAuditor:
    """核对每一行静帧是否在对象存储里真的有对象。只报告，不修改。"""

    def __init__(self, database: Database) -> None:
        self._database = database

    async def audit(
        self,
        context: TenantContext,
        object_store: SupportsListPrefix,
        *,
        max_rows: int = MAX_AUDIT_ROWS,
        now: datetime | None = None,
    ) -> SnapshotReverseOrphanAudit:
        """核对静帧行与对象的一致性。

        ``now`` 只用于日志时间戳，不参与判据——反向孤儿没有「时间窗」这个
        概念：一行只要没有对象，它在任何时候都是同一件事故。给时间窗只会
        让年轻的反向孤儿被漏报，而那恰恰是最该被看见的那些。
        """

        if not 1 <= max_rows <= MAX_AUDIT_ROWS:
            raise ValueError(f"max_rows must be between 1 and {MAX_AUDIT_ROWS}")

        prefix = snapshot_images_prefix(context)
        listed = await object_store.list_prefix(context, prefix)
        # 键集合：判定「对象存在」的唯一依据。不用 mtime，也不用大小。
        present: set[str] = {raw_value for raw_value, _ in listed}
        LOGGER.info(
            "snapshot reverse-orphan audit begin: tenant=%s prefix=%s objects=%d max_rows=%d",
            context.tenant_id,
            prefix,
            len(present),
            max_rows,
        )

        rows, total = self._select_rows(context, max_rows)
        missing: list[str] = []
        for image_id, object_key in rows:
            # 用行里记的 object_key 而不是重新拼：重拼会把「行里的键写错了」
            # 这种损坏伪装成「对象丢了」，那是两个不同的事故。行里写什么，
            # 就按什么去找——找不到才是真话。
            if object_key not in present:
                missing.append(image_id)

        LOGGER.info(
            "snapshot reverse-orphan audit done: tenant=%s rows=%d checked=%d "
            "missing=%d remaining=%d",
            context.tenant_id,
            total,
            len(rows),
            len(missing),
            max(total - len(rows), 0),
        )
        return SnapshotReverseOrphanAudit(
            rows=total,
            checked=len(rows),
            missing=len(missing),
            remaining=max(total - len(rows), 0),
            missing_image_ids=tuple(missing),
        )

    # ------------------------------------------------------------------

    def _select_rows(
        self,
        context: TenantContext,
        max_rows: int,
    ) -> tuple[list[tuple[str, str]], int]:
        """取本租户的静帧行 ``[(image_id, object_key)]``，以及行总数。

        只查两列：审计不需要宽度、高度、sha256。行总数单独 count 一次，
        用它算 ``remaining``——否则「正好核完最后一批」与「还有一大批没核」
        会得到同一个 ``remaining=0``。
        """

        from sqlalchemy import func

        with self._database.transaction(context) as session:
            total = session.scalar(
                select(func.count())
                .select_from(NetworkSnapshotImageRecord)
                .where(NetworkSnapshotImageRecord.tenant_id == context.tenant_id)
            )
            stmt = (
                select(
                    NetworkSnapshotImageRecord.image_id,
                    NetworkSnapshotImageRecord.object_key,
                )
                .where(NetworkSnapshotImageRecord.tenant_id == context.tenant_id)
                .order_by(NetworkSnapshotImageRecord.received_at)
                .limit(max_rows)
            )
            rows = [(image_id, object_key) for image_id, object_key in session.execute(stmt)]

        return rows, int(total or 0)
