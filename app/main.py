"""Small demo web service: /, /health, /metrics (+ /error to demo alerting)."""

import logging
import time
from contextlib import asynccontextmanager

import uvicorn
from fastapi import FastAPI, Request, Response
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest

from app.config import load_settings
from app.logging_config import setup_logging
from app.metrics import ERROR_COUNT, REQUEST_COUNT, REQUEST_LATENCY

settings = load_settings()
setup_logging(settings.log_level)
log = logging.getLogger("app")


@asynccontextmanager
async def lifespan(_: FastAPI):
    log.info("service starting", extra={"env": settings.environment, "version": settings.version})
    yield
    # Runs when uvicorn receives SIGTERM/SIGINT, after in-flight requests have drained.
    log.info("service shutting down gracefully")


app = FastAPI(title="devops-task", lifespan=lifespan)


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        elapsed = time.perf_counter() - start
        route = request.scope.get("route")
        path = route.path if route else "unmatched"  # template, not raw URL
        REQUEST_COUNT.labels(request.method, path, str(status)).inc()
        REQUEST_LATENCY.labels(request.method, path).observe(elapsed)
        if status >= 500:
            ERROR_COUNT.labels(request.method, path).inc()
        if path != "/metrics":  # don't flood logs with scrapes
            level = logging.ERROR if status >= 500 else logging.INFO
            log.log(
                level,
                "request handled",
                extra={
                    "method": request.method,
                    "path": request.url.path,
                    "status": status,
                    "duration_ms": round(elapsed * 1000, 2),
                },
            )


@app.get("/")
def root():
    return {"message": "Hello from DevOps Task!", "status": "running", "version": settings.version}


@app.get("/health")
def health():
    return {"status": "ok"}


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/error")
def error():
    """Deliberately fails so you can demo the error-rate alert and log investigation."""
    return JSONResponse({"detail": "simulated failure"}, status_code=500)


if __name__ == "__main__":
    uvicorn.run(
        "app.main:app",
        host="0.0.0.0",  # noqa: S104 - container workload
        port=settings.port,
        log_config=None,
        access_log=False,
        timeout_graceful_shutdown=20,
    )
