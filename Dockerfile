# syntax=docker/dockerfile:1
# ═══════════════════════════════════════════════════════════════════════
# AI Telegram News Bot — python-telegram-bot polling worker
#
# The bot runs long-polling against Telegram (no inbound HTTP port) and
# maintains a local SQLite cache (bot_cache.db) plus a log file, so the
# container needs a writable data volume mounted at /app/data.
#
# Usage:
#   docker build -t ai-news-bot .
#   docker compose up -d
# ═══════════════════════════════════════════════════════════════════════

# ── Base stage ─────────────────────────────────────────────────────────
FROM python:3.15-slim@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a AS base

LABEL org.opencontainers.image.title="AI Daily Telegram News Bot"
LABEL org.opencontainers.image.description="AI-powered daily intelligence Telegram bot with 2-hour auto-refresh"
LABEL org.opencontainers.image.version="1.0.0"
LABEL org.opencontainers.image.vendor="AI-Daily"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    DEBIAN_FRONTEND=noninteractive

# tini: proper PID-1 signal handling so SIGTERM reaches the bot process
# libzstd1 is listed explicitly so apt upgrades the copy inherited from
# the base image: python:3.15-slim ships 1.5.7+dfsg-1, which Trivy flags
# as CVE-2026-124851 (HIGH, fixed in 1.5.7+dfsg-1+deb13u1).
RUN apt-get update && apt-get install -y --no-install-recommends \
        tini \
        libzstd1 \
    && rm -rf /var/lib/apt/lists/* \
    && rm -rf /usr/lib/python3/dist-packages/urllib3*

WORKDIR /app

# ── Deps stage ─────────────────────────────────────────────────────────
FROM base AS deps

COPY requirements.txt ./
RUN pip install --upgrade pip && \
    pip install --no-cache-dir -r requirements.txt && \
    # Upgrade pip-space packages flagged by the CI trivy gate:
    #   - wheel CVE-2026-24049 (fixed 0.46.2); trivy also reads the copy
    #     VENDORED inside setuptools (_vendor/wheel-0.45.1), so setuptools
    #     must be >= 83.0.0, which vendors fixed jaraco.context/wheel.
    #   - setuptools CVE-2025-47273 (fixed 78.1.1).
    # Debian SYSTEM copies under /usr/lib/python3/dist-packages (setuptools
    # 70.3.0, msgpack 1.1.2) are apt-managed and handled via .trivyignore.
    pip install --no-cache-dir --upgrade \
        "setuptools>=83.0.0" \
        "wheel>=0.46.2" \
        "urllib3>=2.8.0"

# ── Runtime stage ──────────────────────────────────────────────────────
FROM deps AS prod

# Non-root runtime user
RUN useradd --create-home --uid 10001 botuser && \
    mkdir -p /app/data /app/logs && \
    chown -R botuser:botuser /app

COPY config/ ./config/
COPY scrapers/ ./scrapers/
COPY services/ ./services/
COPY utils/ ./utils/
COPY run_bot.py ./
COPY get_chat_id.py ./

USER botuser

# Data lives on a named volume so the SQLite cache survives restarts.
# The bot also writes ai_daily_bot.log — point LOG_FILE at /app/logs via
# the compose env override or a bind mount if persistence is wanted.
VOLUME ["/app/data"]

# No EXPOSE — this is an outbound-only polling worker.
# Liveness probe: verifies the run_bot.py process is actually alive by
# scanning /proc cmdlines (no extra packages needed on Debian slim).
HEALTHCHECK --interval=60s --timeout=10s --start-period=30s --retries=3 \
    CMD python -c "import glob; \
        alive = any('run_bot.py' in open(f, 'rb').read().decode(errors='ignore') \
                    for f in glob.glob('/proc/[0-9]*/cmdline')); \
        exit(0 if alive else 1)" || exit 1

ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["python", "run_bot.py"]

# ── Dev stage ──────────────────────────────────────────────────────────
FROM deps AS dev

RUN useradd --create-home --uid 10001 botuser && \
    mkdir -p /app/data /app/logs && \
    chown -R botuser:botuser /app

# Dev tooling: pytest + test deps for running the test suite in-container
RUN pip install --no-cache-dir pytest pytest-asyncio pytest-cov flake8

COPY config/ ./config/
COPY scrapers/ ./scrapers/
COPY services/ ./services/
COPY utils/ ./utils/
COPY run_bot.py ./

USER botuser

CMD ["python", "run_bot.py"]
