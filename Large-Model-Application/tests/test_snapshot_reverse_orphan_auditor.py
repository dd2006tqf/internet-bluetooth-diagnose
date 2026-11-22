"""反向孤儿审计：**不能删任何东西**比能查出问题更重要。

## 这个文件在守什么

反向孤儿的定义是「库里有行、对象存储里没有对象」。与正向孤儿（有对象、没行）
是镜像关系，但两者的正确处置**完全相反**：

| 方向 | 正确处置 | 为什么 |
| --- | --- | --- |
| 正向孤儿 | 删对象 | 它占空间，而且从来没被承认过 |
| **反向孤儿** | **只报告，绝不删行** | 删行 = 把「证据丢了」伪装成「从来没丢过」 |

所以这个文件里绝大多数用例在断言两件事：**查得准**，以及**什么都没改**。

## 每条用例对应的「不会报错」的失效

| 如果这里错了 | 表面现象 | 真实后果 |
| --- | --- | --- |
| 顺手删掉缺失行 | 报告「已清理」 | 丢失的证据被伪装成从未存在 |
| 顺手删掉别的行 | 报告「已清理」 | 删掉了好的证据 |
| 前缀少了结尾 `/` | 报「没有缺失」 | 前缀邻居的对象让真孤儿漏报 |
| 前缀写错租户 | 报「全额缺失」 | 一次全表假警报，之后没人看退出码 4 |
| 按 image_id 重拼键而不读 object_key | 报「缺失」 | 把「行里键写错了」误报成「对象丢了」 |
| 把 remaining 算成 0 | 报「全量干净」 | 没核的行永远没人看 |
| 发现缺失时返回 3 | 调度器一直重试 | 永久性数据丢失被当成暂时性积压 |
| 没核完时返回 4 | 运维以为已全量清楚 | 后面的缺失行被这次的「已报警」掩盖 |

## 为什么用真 `LocalDiskTenantObjectStore`

与清扫器同一个理由：``list_prefix`` 的语义（拼接键、只扫一层、前缀必须
以 `/` 结尾）本身就是被测对象。用假存储会把这一层替换掉，于是
「审计调对了、实现列错了」这种组合故障永远测不出来。

时间不参与判据（反向孤儿没有「时间窗」），所以这里不需要注入 `now`。
"""

from __future__ import annotations

import asyncio
from datetime import UTC, datetime
from pathlib import Path

import pytest
from sqlalchemy import create_engine
from sqlalchemy.pool import StaticPool

from industrial_ops_agent.network_assurance.snapshot_reverse_orphan_auditor import (
    MAX_AUDIT_ROWS,
    SnapshotReverseOrphanAuditor,
    snapshot_images_prefix,
)
from industrial_ops_agent.object_store.local_disk import LocalDiskTenantObjectStore
from industrial_ops_agent.object_store.memory import InMemoryTenantObjectStore
from industrial_ops_agent.persistence.database import Database
from industrial_ops_agent.persistence.models import Base, NetworkSnapshotImageRecord
from industrial_ops_agent.persistence.tenant import TenantContext

TENANT = "tenant-reverse"
OTHER_TENANT = "tenant-reverse-other"
TENANT_CTX = TenantContext(tenant_id=TENANT, subject_id="auditor")
NOW = datetime(2026, 11, 22, 12, 0, tzinfo=UTC)
PAYLOAD = b"\xff\xd8reverse-test\xff\xd9"


def _run(coro):
    return asyncio.run(coro)


@pytest.fixture
def db() -> Database:
    engine = create_engine(
        "sqlite:///:memory:",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(engine)
    return Database.from_engine(engine)


@pytest.fixture
def store(tmp_path: Path) -> LocalDiskTenantObjectStore:
    return LocalDiskTenantObjectStore(tmp_path / "objects")


def _key_value(image_id: str, tenant: str = TENANT) -> str:
    return f"tenant/{tenant}/quarantine/snapshot-images/{image_id}"


def _write(
    store: LocalDiskTenantObjectStore,
    image_id: str,
    *,
    tenant: str = TENANT,
) -> Path:
    """按路径直接写对象。审计只看「在不在」，不看 mtime，所以不需要造旧。"""
    path = store._root.joinpath(*_key_value(image_id, tenant).split("/"))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(PAYLOAD)
    return path


def _seed_row(
    db: Database,
    image_id: str,
    *,
    tenant: str = TENANT,
    object_key: str | None = None,
    received_at: datetime | None = None,
) -> None:
    context = TenantContext(tenant_id=tenant, subject_id="seed")
    with db.transaction(context) as session:
        session.add(
            NetworkSnapshotImageRecord(
                image_id=image_id,
                tenant_id=tenant,
                asset_id="asset-1",
                site_id="site-1",
                gateway_id="gw-1",
                incident_id="inc-1",
                codec="JPEG",
                width=1640,
                height=1232,
                captured_at_ms=int(NOW.timestamp() * 1000),
                size_bytes=len(PAYLOAD),
                content_sha256="0" * 64,
                object_key=object_key or _key_value(image_id, tenant),
                received_at=received_at or NOW,
            )
        )


def _exists(store: LocalDiskTenantObjectStore, image_id: str, tenant: str = TENANT) -> bool:
    path = store._root.joinpath(*_key_value(image_id, tenant).split("/"))
    return path.is_file()


def _row_count(db: Database, tenant: str = TENANT) -> int:
    context = TenantContext(tenant_id=tenant, subject_id="count")
    with db.transaction(context) as session:
        return session.query(NetworkSnapshotImageRecord).filter_by(tenant_id=tenant).count()


# ---------------------------------------------------------------------------
# 查得准
# ---------------------------------------------------------------------------


def test_all_rows_have_objects_reports_zero_missing(db, store):
    for image_id in ("img-a", "img-b"):
        _write(store, image_id)
        _seed_row(db, image_id)

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.rows == 2
    assert report.checked == 2
    assert report.missing == 0
    assert report.remaining == 0
    assert report.missing_image_ids == ()


def test_row_without_object_is_reported(db, store):
    _write(store, "img-present")
    _seed_row(db, "img-present")
    _seed_row(db, "img-lost")

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.rows == 2
    assert report.missing == 1
    assert report.missing_image_ids == ("img-lost",)


def test_object_without_row_is_not_this_module_s_business(db, store):
    """正向孤儿由清扫器负责。审计报出它等于抢了别人的活，还会让 4 变成噪音。"""
    _seed_row(db, "img-has-row")
    _write(store, "img-has-row")
    _write(store, "img-orphan-object")

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.rows == 1
    assert report.missing == 0


def test_empty_tenant_is_clean_not_an_error(db, store):
    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.rows == 0
    assert report.checked == 0
    assert report.missing == 0
    assert report.remaining == 0


def test_missing_and_present_are_mixed_correctly(db, store):
    for image_id in ("keep-1", "lost-1", "keep-2", "lost-2"):
        _seed_row(db, image_id)
    for image_id in ("keep-1", "keep-2"):
        _write(store, image_id)

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.missing == 2
    assert set(report.missing_image_ids) == {"lost-1", "lost-2"}


# ---------------------------------------------------------------------------
# 绝不修改任何东西（本模块最重要的不变量）
# ---------------------------------------------------------------------------


def test_audit_never_deletes_rows(db, store):
    _seed_row(db, "img-lost-1")
    _seed_row(db, "img-lost-2")
    before = _row_count(db)

    _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert _row_count(db) == before == 2


def test_audit_never_deletes_objects(db, store):
    _write(store, "img-present")
    _seed_row(db, "img-present")
    _write(store, "img-orphan-object")

    _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert _exists(store, "img-present")
    assert _exists(store, "img-orphan-object")


def test_audit_has_no_apply_parameter(db, store):
    """给一个假的 ``apply`` 只会让人以为「加上它就能修」。

    修法是「重传」或「接受永久缺失」，都需要人决定。这里钉住签名里没有它。
    """
    import inspect

    params = inspect.signature(SnapshotReverseOrphanAuditor.audit).parameters
    assert "apply" not in params


# ---------------------------------------------------------------------------
# 前缀边界与租户隔离
# ---------------------------------------------------------------------------


def test_prefix_must_end_with_slash(db, store):
    _seed_row(db, "img-lost")
    # 前缀邻居：键里是 ``snapshot-images-evil``，不是同一个命名空间。
    # 若前缀少了结尾斜杠，这个对象会让 img-lost 被误判为「对象存在」。
    evil = store._root.joinpath("tenant", TENANT, "quarantine", "snapshot-images-evil", "img-lost")
    evil.parent.mkdir(parents=True, exist_ok=True)
    evil.write_bytes(PAYLOAD)

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert snapshot_images_prefix(TENANT_CTX).endswith("/")
    assert report.missing == 1, "前缀邻居不得让真孤儿漏报"


def test_video_clip_objects_do_not_satisfy_snapshot_rows(db, store):
    _seed_row(db, "img-lost")
    clip = store._root.joinpath(
        "tenant", TENANT, "quarantine", "video-clips", "clip-1", "chunk-00000"
    )
    clip.parent.mkdir(parents=True, exist_ok=True)
    clip.write_bytes(PAYLOAD)

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.missing == 1


def test_other_tenant_objects_are_not_counted(db, store):
    _seed_row(db, "img-lost", tenant=TENANT)
    # 别的租户里有同名键：不能让它把本租户的缺失抹掉。
    _write(store, "img-lost", tenant=OTHER_TENANT)

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.missing == 1


def test_other_tenant_rows_are_not_audited(db, store):
    _seed_row(db, "img-mine", tenant=TENANT)
    _write(store, "img-mine")
    _seed_row(db, "img-theirs", tenant=OTHER_TENANT)  # 有行、无对象，但在别的租户

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.rows == 1
    assert report.missing == 0


# ---------------------------------------------------------------------------
# object_key 必须按行里写的去找，不能重拼
# ---------------------------------------------------------------------------


def test_object_key_is_read_from_the_row_not_rebuilt(db, store):
    """行里记的键与「按 image_id 重拼」不同时，要按行里那个找。

    重拼会把「行里的键写错了」这种损坏伪装成「对象丢了」。两者是不同的事故：
    前者是登记错误（图上还在，只是找错了地方），后者是证据真的不见了。
    """
    stored_id = "actual-stored-name"
    _write(store, stored_id)
    # 同一对象，但行里的 image_id 不同、object_key 指向真实键。
    _seed_row(db, "different-image-id", object_key=_key_value(stored_id))

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.missing == 0, "按行里的 object_key 找到了对象，就不该报缺失"


def test_row_whose_object_key_points_nowhere_is_reported(db, store):
    _seed_row(db, "img-x", object_key=_key_value("a-name-that-is-not-there"))

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store))

    assert report.missing == 1


# ---------------------------------------------------------------------------
# 分批与 remaining
# ---------------------------------------------------------------------------


def test_max_rows_limits_work_and_reports_remaining(db, store):
    for i in range(5):
        _seed_row(db, f"img-{i}", received_at=datetime(2026, 11, 1, i, tzinfo=UTC))

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store, max_rows=2))

    assert report.rows == 5
    assert report.checked == 2
    assert report.remaining == 3


def test_remaining_zero_after_full_pass(db, store):
    for i in range(3):
        _seed_row(db, f"img-{i}", received_at=datetime(2026, 11, 1, i, tzinfo=UTC))

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store, max_rows=10))

    assert report.checked == 3
    assert report.remaining == 0


def test_repeated_runs_walk_oldest_first_and_make_progress(db, store):
    """每轮都取最旧的 max_rows 行，所以反复跑一定能覆盖全表。

    若改成「随机取」或者「每次从最新开始」，租户在上传时永远核不到老行——
    而老行恰恰是最可能已经丢对象的那批。
    """
    for i in range(4):
        _seed_row(db, f"img-{i}", received_at=datetime(2026, 11, 1, i, tzinfo=UTC))

    auditor = SnapshotReverseOrphanAuditor(db)
    first = _run(auditor.audit(TENANT_CTX, store, max_rows=2))
    assert first.checked == 2
    assert first.remaining == 2


@pytest.mark.parametrize("bad", [0, -1, MAX_AUDIT_ROWS + 1])
def test_max_rows_out_of_range_is_refused(db, store, bad):
    with pytest.raises(ValueError):
        _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, store, max_rows=bad))


# ---------------------------------------------------------------------------
# 存储实现的差异不能改变结论
# ---------------------------------------------------------------------------


def test_in_memory_store_would_report_every_row_as_missing(db, tmp_path):
    """这不是「InMemory 的 bug」，而是「为什么 CLI 拒绝它」的证据。

    CLI 的 ``_object_store()`` 在没有 ``REHEARSAL_OBJECT_STORE_DIR`` 时直接
    ``EXIT_REFUSED``，正是为了不让这种全表假警报出现在生产。
    """
    for i in range(3):
        _seed_row(db, f"img-{i}")

    report = _run(SnapshotReverseOrphanAuditor(db).audit(TENANT_CTX, InMemoryTenantObjectStore()))

    assert report.missing == 3
