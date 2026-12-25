FROM python:3.12-slim AS base

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        curl \
        ffmpeg \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Uids far from the system's (Postgres and Redis run as 999) and a host's own
# users, whose processes would count against the same per-user limits.
RUN for i in 0 1 2 3 4 5 6 7; do \
        groupadd --system --gid "6100$i" "sandbox$i" \
        && useradd --system --uid "6100$i" --gid "6100$i" --no-create-home \
            --shell /usr/sbin/nologin "sandbox$i"; \
    done

RUN pip install uv==0.5.7

WORKDIR /app

COPY pyproject.toml requirements.lock ./
ARG INSTALL_DEV=false
RUN uv pip install --system --require-hashes -r requirements.lock \
    && if [ "$INSTALL_DEV" = "true" ]; then \
         uv pip install --system -r pyproject.toml --extra dev; \
       fi

# Or every process compiles its libraries again at each start. twilio's REST
# client and phonenumbers' data are big and hardly loaded. checked-hash: an
# edited library never runs its old .pyc; -f redoes the ones pip left.
RUN python -W ignore -m compileall -q -f -j 0 --invalidation-mode checked-hash \
        -x '/(twilio/rest|phonenumbers/.*data)/' \
        "$(python -c 'import sysconfig; print(sysconfig.get_path("stdlib"))')"

ENV HF_HOME=/opt/huggingface
RUN python -c "import faster_whisper; faster_whisper.download_model('base')"
ENV HF_HUB_OFFLINE=1

COPY . .
RUN chmod -R a+rX /app/app

ENV PYTHONPATH=/app

EXPOSE 8000

CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
