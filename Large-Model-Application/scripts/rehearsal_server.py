"""Minimal rehearsal server: the Phase 4a uplink + diagnosis slice only.

Why this exists
---------------
The full platform (`compose.lite.yaml`) brings up ~20 containers (Keycloak,
Vault, MinIO, OPA, Temporal, ClamAV, …) and the **full migration chain**,
which is far more than this cross-project rehearsal needs — and this host has
3 GB of RAM. The rehearsal's question is narrower and sharper:

    does a signed uplink from the board land in the four fact tables, and does
    the diagnosis default path then read them back?

That question needs exactly: this router, a database, the two services, and
the two lookup tables the platform's own service requires (``AssetRecord``'s
FK target ``tenants``). Nothing else is on the path, so nothing else is
started. The full-stack path remains the acceptance environment; this script
is the reachable one, and it says so rather than pretending to be the other.

Usage
-----
    ALEMBIC_DB_URL=... python scripts/rehearsal_server.py
"""

from __future__ import annotations

import logging
import os
import sys
from datetime import UTC, datetime, timedelta
from pathlib import Path

import uvicorn
from fastapi import FastAPI, Request
from sqlalchemy import create_engine
from sqlalchemy.orm import Session
from sqlalchemy.pool import StaticPool

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "src"))

# ``api.dependencies`` imports the entire platform (Presidio/spaCy, MLflow, Kafka,
# graph-RAG, …) because it is the composition root for every route. Only six
# accessors are actually needed by the route module under rehearsal, so this
# shim supplies them from ``app.state`` before the real module is imported.
# The router itself — request parsing, signature verification order, error
# mapping — remains the platform's own code, which is the part worth exercising.
import types  # noqa: E402

# ``industrial_ops_agent.api.__init__`` imports ``create_app``, which pulls in
# every route module. Stand up an empty package object with a real ``__path__``
# so submodule imports still resolve, then substitute the two module-level
# names the pieces we do import would otherwise have to load.
_api_pkg = types.ModuleType("industrial_ops_agent.api")
_api_pkg.__path__ = [str(REPO_ROOT / "src/industrial_ops_agent/api")]  # type: ignore[attr-defined]
sys.modules.setdefault("industrial_ops_agent.api", _api_pkg)

_api_deps = types.ModuleType("industrial_ops_agent.api.dependencies")


def _state_dep(attr: str):
    # FastAPI inspects dependant signatures: an unannotated parameter becomes a
    # *query* parameter, which is exactly the 422 this shim first produced
    # ("missing query.request"). ``Request`` must be importable from *this
    # module's* globals — PEP 563 string annotations are resolved there, not in
    # the function's local scope.
    async def _get(request: Request):
        value = getattr(request.app.state, attr, None)
        if value is None:
            raise RuntimeError(f"rehearsal server missing app.state.{attr}")
        if attr == "rehearsal_identity":
            override = request.headers.get("X-Rehearsal-Subject")
            if override and hasattr(value, "subject_id"):
                from dataclasses import replace

                return replace(value, subject_id=override)
        return value

    return _get


_api_deps.get_network_assurance_service = _state_dep("network_assurance_service")
_api_deps.get_edge_telemetry_verifier = _state_dep("edge_telemetry_verifier")
_api_deps.get_wireless_diagnosis_service = _state_dep("wireless_diagnosis_service")
_api_deps.get_network_copilot_service = _state_dep("network_copilot_service")
_api_deps.get_identity = _state_dep("rehearsal_identity")
_api_deps.get_authorizer = _state_dep("authorizer")


# 路线图 ③④⑤ 新增的三个依赖：和上面一样，shim 必须补齐路由模块的全部导入名，
# 否则 import router 会直接 ImportError（路由模块的 import 列表就是它的接口面）。
# 这里照抄真实 accessor 的"按请求新建服务"语义（服务本身无跨请求状态），
# 只用本地导入——真实 accessor 所在的 dependencies 模块会拉起整条平台链路。
async def _risk_prediction_service(request: Request):
    from industrial_ops_agent.network_assurance.risk_service import (
        RiskPredictionService,
    )

    return RiskPredictionService(request.app.state.database)  # type: ignore[attr-defined]


async def _network_action_approval_service(request: Request):
    from industrial_ops_agent.network_assurance.network_action_approval import (
        NetworkActionApprovalService,
    )

    return NetworkActionApprovalService(request.app.state.database)  # type: ignore[attr-defined]


async def _network_council_service(request: Request):
    from industrial_ops_agent.network_assurance.council_model import (
        CouncilModelClient,
        prompt_bundle_hash,
    )
    from industrial_ops_agent.network_assurance.network_council import (
        NetworkCouncilRunner,
    )
    from industrial_ops_agent.network_assurance.network_council_service import (
        NetworkCouncilService,
    )

    gateway = getattr(request.app.state, "network_model_gateway", None)
    identity = getattr(request.app.state, "identity_context", None) or getattr(
        request.app.state, "rehearsal_identity", None
    )

    def _complete(role, payload):
        # 与平台自身 live 冒烟（tests/test_network_council_live.py::_live_complete）
        # 同款选择顺序：装配了治理网关就走治理路径（alias→release→deployment）；
        # 否则回落 UpstreamCouncilClient——直连 .env/热配置的中转站通道，
        # 与 copilot、wireless_diagnosis 同一通道。key 缺失/401/截断等任何
        # 异常都会以 CouncilModelResponseError → FAILURE_MODEL fail-closed
        # 记录，绝不产出半合法建议。
        if gateway is not None and identity is not None:
            return CouncilModelClient(gateway, identity)(role, payload)
        from industrial_ops_agent.network_assurance.council_model import (
            UpstreamCouncilClient,
        )

        return UpstreamCouncilClient()(role, payload)

    return NetworkCouncilService(
        request.app.state.database,  # type: ignore[attr-defined]
        NetworkCouncilRunner(complete=_complete),
        prompt_bundle_hash=prompt_bundle_hash(),
    )


_api_deps.get_risk_prediction_service = _risk_prediction_service
_api_deps.get_network_action_approval_service = _network_action_approval_service
_api_deps.get_network_council_service = _network_council_service
_api_deps.AccessTokenVerifier = object


# 下行签名器：与真实的 accessor 语义逐条一致——**可选**，未装配时返回 None，
# 而不是像 `_state_dep` 那样抛 RuntimeError。用 `_state_dep` 会让一个「未配置
# 下行密钥」的排练环境在**每个**上行请求上 500，而真实平台在同一种情况下
# 正常受理未签名响应（S1#1 的迁移语义，见 dependencies.py 该函数的 docstring）。
# 排练环境本来就没有生成下行密钥对，所以恒为 None 是它的真实状态。
async def _edge_downlink_signer(request: Request):
    return getattr(request.app.state, "edge_downlink_signer", None)


_api_deps.get_edge_downlink_signer = _edge_downlink_signer


# 数据库：与对象存储同一个道理——真实 accessor 在未装配时抛 503
# `database_unavailable`（**可重试**的依赖故障），不是 RuntimeError。
#
# 这个 shim **曾经漏掉过它**，代价是一次完整的服务不可用：路由模块在
# `from industrial_ops_agent.api.dependencies import get_database` 处
# 直接 ImportError，进程起不来，systemd 无限重启。错误信息是
# `(unknown location)`，因为那个模块名指向的是本文件造出来的桩，而不是
# 磁盘上的 dependencies.py——所以日志里看不到任何行号，很容易被误读成
# 「文件被改坏了」。
#
# 教训：这个桩的导入清单**就是**路由模块的接口面，两者必须逐名对齐。
# 新增路由依赖时，必须同时在这里补一个同名 accessor。
async def _database(request: Request):
    database = getattr(request.app.state, "database", None)
    if database is None:
        from industrial_ops_agent.api.errors import AppError

        raise AppError(
            status_code=503,
            code="database_unavailable",
            category="dependency",
            message="Database service unavailable",
            retryable=True,
        )
    return database


_api_deps.get_database = _database


# 对象存储：真实 accessor 在未装配时抛 503 `object_store_unavailable`
# （**可重试**的依赖故障），不是 RuntimeError。排练环境装一个真实实现
# （见 build_app 里的 InMemoryTenantObjectStore），所以这个兜底分支正常
# 不会被走到；保留它是为了语义一致——把「存储没装配」与「代码写错了」
# 区分开，前者板端可以重试，后者重试多少次都一样。
async def _object_store(request: Request):
    store = getattr(request.app.state, "object_store", None)
    if store is None:
        from industrial_ops_agent.api.errors import AppError

        raise AppError(
            status_code=503,
            code="object_store_unavailable",
            category="dependency",
            message="Object store unavailable",
            retryable=True,
        )
    return store


_api_deps.get_object_store = _object_store
sys.modules.setdefault("industrial_ops_agent.api.dependencies", _api_deps)

from industrial_ops_agent.api.routes.network_assurance import router  # noqa: E402
from industrial_ops_agent.network_assurance.service import (  # noqa: E402
    NetworkAssuranceService,
)
from industrial_ops_agent.network_assurance.wireless_diagnosis import (  # noqa: E402
    WirelessDiagnosisService,
)
from industrial_ops_agent.persistence.database import Database  # noqa: E402
from industrial_ops_agent.persistence.models import (  # noqa: E402
    Base,
    TenantRecord,
)

logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
LOGGER = logging.getLogger("rehearsal")

TENANT_ID = os.environ.get("REHEARSAL_TENANT", "tenant-m1-demo")
#: Rehearsal trust anchor. Generated for this run only; the key material is
#: created next to this script by the rehearsal driver and never committed.
PUBLIC_KEY_PATH = os.environ.get("REHEARSAL_EDGE_PUBLIC_KEY", "")
DEVICE_TOKEN = os.environ.get("REHEARSAL_EDGE_TOKEN", "")
KEY_ID = os.environ.get("REHEARSAL_EDGE_KEY_ID", "weaknet-edge-telemetry-v1")


def _build_database() -> Database:
    url = os.environ.get("ALEMBIC_DB_URL") or os.environ.get("REHEARSAL_DB_URL")
    if url:
        LOGGER.info("using database %s", url.split("@")[-1])
        return Database(url)
    LOGGER.warning("no database URL; falling back to in-memory SQLite (rehearsal only)")
    engine = create_engine(
        "sqlite:///:memory:",
        connect_args={"check_same_thread": False},
        poolclass=StaticPool,
    )
    Base.metadata.create_all(engine)
    return Database.from_engine(engine)


def _ensure_tenant(db: Database) -> None:
    """The platform's ``assets.tenant_id`` is a real FK to ``tenants``.

    A rehearsal database created from the model metadata alone has no tenants,
    and the FK would reject the bridged asset row. Creating the one tenant the
    rehearsal uses keeps the schema honest instead of dropping the constraint.
    """

    with Session(db.engine) as session:  # type: ignore[attr-defined]
        if session.get(TenantRecord, TENANT_ID) is None:
            session.add(
                TenantRecord(
                    id=TENANT_ID,
                    status="active",
                    display_name="Rehearsal tenant",
                    version=1,
                    created_at=datetime.now(UTC),
                    updated_at=datetime.now(UTC),
                )
            )
            session.commit()
            LOGGER.info("seeded tenant %s", TENANT_ID)


def _load_public_key() -> str | None:
    if not PUBLIC_KEY_PATH:
        return None
    path = Path(PUBLIC_KEY_PATH)
    if not path.exists():
        LOGGER.error("public key %s does not exist", path)
        return None
    return path.read_text(encoding="utf-8")


def build_app() -> FastAPI:
    app = FastAPI(title="WeakNet Network Assurance Gateway", version="0.1.0")
    database = _build_database()
    _ensure_tenant(database)

    from industrial_ops_agent.auth.policy import Authorizer  # noqa: PLC0415
    from industrial_ops_agent.security_audit import (  # noqa: PLC0415
        InMemorySecurityAuditSink,
        SecurityAuditor,
    )

    authorizer = Authorizer(
        SecurityAuditor(
            InMemorySecurityAuditSink(),
            hash_key=b"weaknet-rehearsal-audit-key",
        )
    )
    service = NetworkAssuranceService(
        database,
        auto_incident_draft_enabled=False,  # 排练不触发草稿（无主体/无审批链）
        incident_draft_service_factory=None,
    )

    verifier = None
    public_key_pem = _load_public_key()
    if public_key_pem and DEVICE_TOKEN:
        from cryptography.hazmat.primitives.serialization import (  # noqa: PLC0415
            load_pem_public_key,
        )

        from industrial_ops_agent.network_assurance.signing import (  # noqa: PLC0415
            EdgeTelemetryVerifier,
        )

        verifier = EdgeTelemetryVerifier(
            load_pem_public_key(public_key_pem.encode()),
            key_id=KEY_ID,
            device_token=DEVICE_TOKEN,
        )
        LOGGER.info("edge trust anchor loaded (key_id=%s)", KEY_ID)
    else:
        LOGGER.error(
            "no edge trust anchor: set REHEARSAL_EDGE_PUBLIC_KEY and REHEARSAL_EDGE_TOKEN"
        )

    app.state.database = database
    app.state.authorizer = authorizer
    app.state.network_copilot_service = None
    # 平台自己的错误边界。不注册的话，路由抛出的 AppError / 领域 NotFound
    # 会一路冒到 ASGI，变成没有错误码的裸 500——2026-10-05 实机冒烟里
    # `/incidents/x/council/proposals` 就这样把 404 答成了 500。
    # 正式 create_app 同样调用这个函数，桩环境里它可导入（只依赖 fastapi）。
    from industrial_ops_agent.api.errors import register_error_handlers  # noqa: PLC0415

    register_error_handlers(app)
    # A real IdentityContext so the operator routes run their real authorization
    # path (the authorizer below is the platform's own policy engine) instead of
    # being stubbed out.
    from industrial_ops_agent.auth.identity import IdentityContext, Role  # noqa: PLC0415

    now = datetime.now(UTC)
    app.state.rehearsal_identity = IdentityContext(
        subject_id="rehearsal-operator",
        oidc_subject="rehearsal-operator",
        tenant_id=TENANT_ID,
        # 验收完成：收回临时排练的 TENANT_ADMIN 权限，恢复为正式生产最小权限
        # AFTER_SALES_ENGINEER（两权分离由正式角色边界与 Authorizer 策略层守护）。
        roles=frozenset({Role.AFTER_SALES_ENGINEER}),
        asset_ids=frozenset(),
        site_ids=frozenset(),
        issued_at=now,
        expires_at=now + timedelta(minutes=30),
    )
    app.state.network_assurance_service = service
    app.state.edge_telemetry_verifier = verifier
    app.state.wireless_diagnosis_service = WirelessDiagnosisService(database)

    # 视频留证分片与事故静帧的落点是对象存储。排练环境用**真实**的实现，
    # 不是 None 也不是桩：路由的执行顺序是「对象存储 → 数据库」，
    # 装配 None 就只能验证到 503，验不到写入顺序与幂等这两条真正要守的约束。
    #
    # 默认仍是 InMemory：排练服务的存在意义是「一条最小闭环」，为它拉起
    # MinIO 会让「想跑一下」变成一个部署任务。但 InMemory 有一个**它掩盖
    # 掉的语义**——对象永不写入失败、重启即丢，于是「取回对象再重算 sha256」
    # 这条留证链路的最后一步根本做不了。
    #
    # 所以给出 ``REHEARSAL_OBJECT_STORE_DIR``：设了这个变量就切到落盘实现，
    # 对象跨重启存活，取回校验才有意义。不设则维持 InMemory 的老行为，
    # 现场与 CI 的既有跑法一个字都不用改。
    from industrial_ops_agent.object_store.memory import (  # noqa: PLC0415
        InMemoryTenantObjectStore,
    )

    object_store_dir = os.environ.get("REHEARSAL_OBJECT_STORE_DIR", "")
    if object_store_dir:
        from industrial_ops_agent.object_store.local_disk import (  # noqa: PLC0415
            LocalDiskTenantObjectStore,
        )

        app.state.object_store = LocalDiskTenantObjectStore(object_store_dir)
        LOGGER.info("object store: local disk at %s", object_store_dir)
    else:
        app.state.object_store = InMemoryTenantObjectStore()
        LOGGER.info("object store: in-memory (objects lost on restart)")

    # 下行签名器：本排练环境没有生成下行密钥对，诚实置 None。
    # 真实平台在同一种情况下的行为就是「不受理签名、回未签名响应」。
    app.state.edge_downlink_signer = None

    app.include_router(router, prefix="/api/v1")
    return app


app = build_app()


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("REHEARSAL_PORT", "8000")))
