"""反向孤儿静帧的审计入口（**只读，永不删除**）。

    industrial-ops-snapshot-reverse-audit --tenant-id <tid>

## 为什么这个命令没有 ``--apply``

回收器与清扫器都有 ``--apply``，因为它们的默认行为是「只看」，加上它才删。
本命令**没有删除模式，一行代码都没有**。给它一个 ``--apply`` 只会让人以为
「加上它就能把反向孤儿修好」，而修法是二选一：重传那张图，或者接受这条证据
永久缺失并标记——两个都需要人决定，不是一条命令能做的。

同类的取舍在 ``snapshot_deletion`` 模块头里写过：删了就把「证据丢了」伪装成
「从来没有过」，比留着那行更糟。

## 退出码：用 4 表示「发现了反向孤儿」

| 退出码 | 含义 | 调度器的正确反应 |
| --- | --- | --- |
| 0 | 全部一致（含「没有行」） | 没事 |
| 1 | 参数被拒绝（上限越界、没有对象存储） | 别重试，改配置 |
| 2 | 用法错误（``argparse`` 自己抛的） | 别重试，改配置 |
| 3 | 本轮没核完（``remaining > 0``） | 再跑一轮 |
| **4** | **核对完了，发现了反向孤儿** | **报警，等人处置** |

为什么「发现反向孤儿」必须与「还有剩余」用不同的退出码：两者的正确反应完全
相反。前者是「再跑一轮就好」，后者是「再跑一万轮也不会变，得有人去看」。
用同一个码会让调度器对一个永久性数据丢失事故做无意义的循环重试。

为什么不用 1：1 已经被「配置错误」占用，而配置错误的正确反应是改配置——
把数据完整性事故报成配置错误，会让人去翻配置文件。

## 对象存储为什么必须是真的

与清扫器同因，但后果更隐蔽：用 InMemory 跑审计，``list_prefix`` 恒返回空，
于是**每一行都会被报成反向孤儿**——一次全量假警报。假警报的代价不是多看一眼，
是让人开始忽略这个命令的 4。

## 为什么这个命令不能替代取回路径的校验

本命令只判「对象在不在」，不判「字节对不对」。对象在、但内容被改或截断，
仍然要靠 ``GET .../content`` 的 ``size_bytes`` + ``content_sha256`` 双重校验
才会暴露。两者是不同的一格，不能互相覆盖。
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import sys

from industrial_ops_agent.config import get_settings
from industrial_ops_agent.network_assurance.snapshot_reverse_orphan_auditor import (
    MAX_AUDIT_ROWS,
    SnapshotReverseOrphanAuditor,
)
from industrial_ops_agent.object_store.local_disk import LocalDiskTenantObjectStore
from industrial_ops_agent.persistence.database import Database
from industrial_ops_agent.persistence.tenant import TenantContext
from industrial_ops_agent.secrets import SecretName, build_secret_provider

EXIT_OK = 0
EXIT_REFUSED = 1
# ``argparse`` 把用法错误固定成 2，由 ``parse_args`` 直接抛 ``SystemExit``。
EXIT_MORE_WORK = 3
#: 核对完成且发现了反向孤儿。**必须**与 3 区分：那个要再跑一轮，这个要人介入。
EXIT_INTEGRITY_LOSS = 4


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="industrial-ops-snapshot-reverse-audit",
        description=(
            "Report snapshot database rows whose object is missing from object "
            "storage. This command is read-only: it never deletes rows or objects, "
            "because deleting a row would disguise lost evidence as evidence that "
            "never existed."
        ),
    )
    parser.add_argument("--tenant-id", required=True)
    parser.add_argument(
        "--max-rows",
        type=int,
        default=MAX_AUDIT_ROWS,
        help=(
            f"max rows to check per run (1..{MAX_AUDIT_ROWS}); use remaining to loop. "
            "Rows are walked oldest-first so repeated runs make progress even when "
            "the tenant keeps uploading"
        ),
    )
    parser.add_argument(
        "--subject-id",
        default="snapshot-reverse-audit",
        help="tenant subject recorded by the tenant guard",
    )
    return parser


def _object_store() -> LocalDiskTenantObjectStore:
    directory = os.environ.get("REHEARSAL_OBJECT_STORE_DIR", "").strip()
    if not directory:
        print(
            "error: REHEARSAL_OBJECT_STORE_DIR is not set. Refusing to run: an "
            "in-memory store would see zero objects and report every row as a "
            "reverse orphan, which is a false alarm on the whole table.",
            file=sys.stderr,
        )
        raise SystemExit(EXIT_REFUSED)
    return LocalDiskTenantObjectStore(directory)


def main(argv: list[str] | None = None) -> int:
    args = _parser().parse_args(argv)

    # 与清扫器同一个顺序：先做最便宜的拒绝，连数据库都不该碰。
    store = _object_store()

    settings = get_settings()
    secrets = build_secret_provider(settings)
    database = Database(secrets.get(SecretName.DATABASE_URL).reveal())
    context = TenantContext(tenant_id=args.tenant_id, subject_id=args.subject_id)
    auditor = SnapshotReverseOrphanAuditor(database)

    try:
        report = asyncio.run(auditor.audit(context, store, max_rows=args.max_rows))
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return EXIT_REFUSED

    print(
        json.dumps(
            {
                "tenant_id": args.tenant_id,
                "rows": report.rows,
                "checked": report.checked,
                "missing": report.missing,
                "remaining": report.remaining,
                "missing_image_ids": list(report.missing_image_ids),
            },
            ensure_ascii=False,
            sort_keys=True,
        )
    )

    # 顺序要紧：**先**报「没核完」，再报「发现丢失」。
    # 如果把丢失判断放前面，一个还没核完的租户在核到的部分里恰好有缺失时，
    # 会返回 4 而遮蔽「还有 800 行没看」这件事——运维会以为已经全量清楚了。
    if report.remaining > 0:
        return EXIT_MORE_WORK
    if report.missing > 0:
        return EXIT_INTEGRITY_LOSS
    return EXIT_OK


def run() -> None:
    raise SystemExit(main())


if __name__ == "__main__":
    run()
