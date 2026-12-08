# syntax=docker/dockerfile:1.7

# ---- Stage 1: install dependencies into an isolated directory ----
# TODO: pin by digest for full reproducibility, e.g. python:3.11.11-slim-bookworm@sha256:...
#       (get it with: docker buildx imagetools inspect python:3.11.11-slim-bookworm)
FROM python:3.11.11-slim-bookworm AS builder
WORKDIR /build
COPY requirements.txt .
RUN pip install --no-cache-dir --target=/deps -r requirements.txt

# ---- Stage 2: distroless runtime (no shell, no package manager), non-root ----
# Python minor version (3.11) matches the builder so compiled wheels are compatible.
# TODO: pin by digest: gcr.io/distroless/python3-debian12:nonroot@sha256:...
FROM gcr.io/distroless/python3-debian12:nonroot

ARG APP_VERSION=0.0.0-dev
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Demo web service for the DevOps assessment" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.source="https://github.com/rakibwdev/devops-task" \
      org.opencontainers.image.licenses="MIT"

WORKDIR /app
COPY --from=builder /deps /deps
COPY app/ /app/app/

ENV PYTHONPATH=/deps:/app \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    APP_VERSION=${APP_VERSION} \
    PORT=8080

USER nonroot
EXPOSE 8080

# No curl/wget in distroless, so the health probe is a tiny Python one-liner.
HEALTHCHECK --interval=15s --timeout=3s --start-period=10s --retries=3 \
  CMD ["/usr/bin/python3", "-c", "import os,urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:'+os.environ.get('PORT','8080')+'/health', timeout=2).status==200 else 1)"]

ENTRYPOINT ["/usr/bin/python3", "-m", "app.main"]
