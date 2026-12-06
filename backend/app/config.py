from functools import lru_cache

from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(env_file=".env", extra="ignore")

    supertokens_connection_uri: str = "http://supertokens:3567"
    supertokens_api_key: str = ""
    api_domain: str = "http://localhost:8000"
    allow_signup: bool = True
    dashboard_enabled: bool = False

    operator_name: str = ""
    support_email: str = ""
    governing_law: str = ""

    rate_limit_ingest_per_hour: int = 60
    rate_limit_ask_per_hour: int = 120
    rate_limit_search_per_hour: int = 600
    rate_limit_auth_per_hour: int = 30

    min_app_build: int = 0

    postgres_user: str = "memory"
    postgres_password: str = "memory"
    postgres_db: str = "memory_dump"
    postgres_host: str = "postgres"
    postgres_port: int = 5432

    db_pool_size: int = 10
    db_max_overflow: int = 10
    db_pool_timeout_s: float = 10
    db_statement_timeout_ms: int = 30_000
    db_idle_in_transaction_timeout_ms: int = 60_000

    redis_url: str = "redis://redis:6379/0"

    anthropic_api_key: str = ""
    voyage_api_key: str = ""

    free_monthly_usd: float = 3.0
    voyage_free_monthly_usd: float = 1.0
    keys_secret: str = ""
    rate_limit_keys_per_hour: int = 20

    anthropic_timeout_s: float = 300
    ask_timeout_s: float = 60
    voyage_timeout_s: float = 30
    anthropic_max_concurrency: int = 16
    voyage_max_concurrency: int = 16

    extract_timeout_s: float = 90
    extract_max_bytes: int = 5 * 1024 * 1024

    # Every call sets an effort level (app/ai/clients.py), which models before
    # Opus 4.5 and Sonnet 4.6 don't take; Haiku 4.5 doesn't either.
    claude_analysis_model: str = "claude-haiku-5-5"
    claude_synthesis_model: str = "claude-sonnet-5-5"
    claude_ask_model: str = "claude-opus-5-5"
    voyage_embed_model: str = "voyage-3-large"
    voyage_rerank_model: str = "rerank-2.5"

    # Multimodal backend for /ingest/file. Currently only "anthropic" is
    # implemented; see app/ai/providers.py for how to add another (e.g.
    # "openrouter") without changing call sites.
    ai_vision_provider: str = "anthropic"

    # Where uploaded files wait for the worker (app/storage.py). "local" keeps
    # them in uploads_dir, which must be the same volume in the api and worker
    # containers; "s3" keeps them in an S3-compatible bucket, so the two can
    # run on different hosts.
    storage_backend: str = "local"
    uploads_dir: str = "/uploads"
    s3_bucket: str = ""
    s3_endpoint_url: str = ""
    s3_region: str = ""
    s3_access_key_id: str = ""
    s3_secret_access_key: str = ""

    apns_key_path: str = ""
    apns_key_id: str = ""
    apns_team_id: str = ""
    apns_topic: str = "com.siddharthsingh.memorydump"

    log_level: str = "INFO"
    log_format: str = "json"
    sentry_dsn: str = ""
    sentry_environment: str = "development"
    metrics_token: str = ""
    worker_metrics_port: int = 9100

    @property
    def database_url(self) -> str:
        return (
            f"postgresql+asyncpg://{self.postgres_user}:{self.postgres_password}"
            f"@{self.postgres_host}:{self.postgres_port}/{self.postgres_db}"
        )

    @property
    def sync_database_url(self) -> str:
        return (
            f"postgresql+psycopg://{self.postgres_user}:{self.postgres_password}"
            f"@{self.postgres_host}:{self.postgres_port}/{self.postgres_db}"
        )


@lru_cache
def get_settings() -> Settings:
    return Settings()
