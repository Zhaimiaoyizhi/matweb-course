"""Start the local read-only API. Connection settings never reach the browser."""
import os
from pathlib import Path
import secrets

from flask import request
from waitress import serve
from live_db import pg
from matweb_fetcher.material_review.web import create_app


def create_live_app():
    os.environ["COURSE_LIVE_CONFIG"] = str(Path(__file__).resolve().parents[1] / "live.local.toml")
    os.environ["MATREVIEW_SESSION_KEY"] = secrets.token_hex(32)
    for key in ("AUTH_DSN", "READ_DSN", "REBUILT_MANIFEST", "REBUILT_ROOT", "RAW_ARCHIVE", "PUBLIC_BASE"):
        os.environ.pop("MATREVIEW_" + key, None)
    app = create_app()
    app.config["TRUSTED_HOSTS"] = ["127.0.0.1", "localhost"]

    @app.before_request
    def readonly():
        if request.method != "GET":
            return {"error": "read_only"}, 405
        if request.endpoint not in {"material_list", "material_detail", "evidence_json"}:
            return {"error": "unknown_api"}, 404

    @app.errorhandler(pg.Error)
    @app.errorhandler(OSError)
    def disconnected(error):
        return {"error": "database_unavailable"}, 503

    @app.after_request
    def private(response):
        response.headers["Cache-Control"] = "no-store"
        return response

    return app


if __name__ == "__main__":
    app = create_live_app()
    serve(app, host="127.0.0.1", port=5087, threads=3, expose_tracebacks=False)
