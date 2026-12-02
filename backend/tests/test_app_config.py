"""Startup guards and public surface of the API process (no database needed)."""
import asyncio

import pytest
from fastapi.middleware.cors import CORSMiddleware

from app import main
from app.core.config import settings
from app.services import analysis_jobs
from app.services.tracking import tasks


@pytest.mark.parametrize("secret", ["change-me-in-production", "dev-secret-change-me", "", "short"])
def test_placeholder_secret_refused_outside_development(monkeypatch, secret):
    monkeypatch.setattr(settings, "secret_key", secret)
    monkeypatch.setattr(settings, "environment", "production")
    with pytest.raises(RuntimeError, match="SECRET_KEY"):
        main.check_secret()
    monkeypatch.setattr(settings, "environment", "development")
    main.check_secret()                     # allowed on a laptop, with a warning


def test_real_secret_starts_anywhere(monkeypatch):
    monkeypatch.setattr(settings, "secret_key", "9f" * 32)
    monkeypatch.setattr(settings, "environment", "production")
    main.check_secret()


def test_health_names_the_service_and_version():
    assert asyncio.run(main.health()) == {"status": "ok", "service": "shuttl-api", "version": main.API_VERSION}
    assert main.app.title == "Shuttl API" and main.app.version == main.API_VERSION


def test_no_cors_unless_origins_are_configured():
    has_cors = any(m.cls is CORSMiddleware for m in main.app.user_middleware)
    assert has_cors == bool(settings.cors_origins)


def test_job_errors_keep_verdicts_and_hide_server_internals():
    verdict = tasks.AnalysisUnusable(tasks.NO_RALLIES_REASON)
    assert analysis_jobs.public_error(verdict) == tasks.NO_RALLIES_REASON
    missing = FileNotFoundError("local video missing: /srv/shuttl/media/videos/u/m.mov")
    assert "/srv" not in analysis_jobs.public_error(missing)
    boom = ValueError("bad value at /srv/shuttl/backend/app/services/tracking/rally.py:812")
    text = analysis_jobs.public_error(boom)
    assert "/srv" not in text and "ValueError" in text
