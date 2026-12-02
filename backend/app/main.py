import logging
from contextlib import asynccontextmanager

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app.api.auth import router as auth_router
from app.api.matches import router as matches_router
from app.api.analytics import router as analytics_router
from app.core.config import MIN_SECRET_LENGTH, settings
from app.core.database import create_tables

API_VERSION = "4.0.0"
logger = logging.getLogger(__name__)


def check_secret() -> None:
    """JWTs (access, refresh, upload) are HS256-signed with SECRET_KEY: a shipped placeholder
    would let anyone mint tokens. Refuse to serve with one outside development."""
    if not settings.insecure_secret:
        return
    msg = (f"SECRET_KEY is a placeholder or shorter than {MIN_SECRET_LENGTH} characters; "
           "set a random one (e.g. `openssl rand -hex 32`)")
    if not settings.is_development:
        raise RuntimeError(msg + " - or ENVIRONMENT=development for local use only")
    logger.warning("%s (allowed because ENVIRONMENT=%s)", msg, settings.environment)


@asynccontextmanager
async def lifespan(app: FastAPI):
    check_secret()
    await create_tables()
    yield


app = FastAPI(
    title="Shuttl API",
    version=API_VERSION,
    lifespan=lifespan,
)

if settings.cors_origins:
    app.add_middleware(
        CORSMiddleware,
        allow_origins=settings.cors_origins,
        allow_credentials=True,
        allow_methods=["*"],
        allow_headers=["*"],
    )

app.include_router(auth_router, prefix="/auth", tags=["auth"])
app.include_router(matches_router, prefix="/matches", tags=["matches"])
app.include_router(analytics_router, prefix="/matches", tags=["analytics"])


@app.get("/health")
async def health():
    return {"status": "ok", "service": "shuttl-api", "version": API_VERSION}


def _model_readiness() -> dict[str, dict[str, bool]]:
    import os
    from pathlib import Path

    def _entry(env_key: str) -> dict[str, bool]:
        raw = os.environ.get(env_key, "").strip()
        if not raw:
            return {"configured": False, "present": False}
        p = Path(raw)
        return {"configured": True, "present": p.exists()}

    return {
        "weights_dir": _entry("SHUTTL_WEIGHTS_DIR"),
        "hitnet": _entry("SHUTTL_HITNET_WEIGHTS"),
        "bst": _entry("SHUTTL_BST_MANIFEST"),
        "rtmpose": _entry("SHUTTL_RTMPOSE_WEIGHTS"),
    }


@app.get("/ready")
async def ready():
    """Readiness checks real dependencies; liveness stays lightweight."""
    import asyncio
    import shutil
    from fastapi.responses import JSONResponse
    from sqlalchemy import text
    from redis.asyncio import Redis
    from app.core.database import engine
    from app.core.config import settings
    from app.services.storage.local_storage import media_root

    async def dependencies():
        async with engine.connect() as conn:
            await conn.execute(text("SELECT 1"))
        async with Redis.from_url(settings.redis_url, socket_connect_timeout=2, socket_timeout=2) as redis:
            await redis.ping()
        if settings.use_local_storage and shutil.disk_usage(media_root()).free < 1024**3:
            raise RuntimeError("storage reserve")

    try:
        await asyncio.wait_for(dependencies(), timeout=5)
    except Exception:
        return JSONResponse(status_code=503, content={"status": "unavailable"})
    return {"status": "ready", "models": _model_readiness()}
