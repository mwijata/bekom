import os

from sqlalchemy.engine import URL


def _env_or_file(name: str, default: str | None = None) -> str | None:
    """Read NAME, or the contents of the file at NAME_FILE (Docker/Swarm secrets)."""
    path = os.getenv(f"{name}_FILE")
    if path and os.path.isfile(path):
        with open(path, encoding="utf-8") as fh:
            return fh.read().strip()
    return os.getenv(name, default)


class Settings:
    def __init__(self) -> None:
        self.db_host = os.getenv("DB_HOST", "localhost")
        self.db_port = int(os.getenv("DB_PORT", "5432"))
        self.db_name = os.getenv("DB_NAME", "bekom")
        self.db_user = os.getenv("DB_USER", "bekom")
        self.db_password = _env_or_file("DB_PASSWORD", "bekom")
        # disable | allow | prefer | require | verify-ca | verify-full
        self.db_sslmode = os.getenv("DB_SSLMODE", "prefer")
        self.db_sslrootcert = os.getenv("DB_SSLROOTCERT")

        self.admin_username = os.getenv("ADMIN_USERNAME", "admin").lower()
        self.admin_password = _env_or_file("ADMIN_PASSWORD")

        self.session_ttl_minutes = int(os.getenv("SESSION_TTL_MINUTES", "720"))
        self.max_failed_logins = int(os.getenv("MAX_FAILED_LOGINS", "5"))
        self.lockout_minutes = int(os.getenv("LOCKOUT_MINUTES", "15"))
        self.cors_origins = [o.strip() for o in os.getenv("CORS_ORIGINS", "").split(",") if o.strip()]

    @property
    def database_url(self) -> URL:
        return URL.create(
            "postgresql+psycopg",
            username=self.db_user,
            password=self.db_password,
            host=self.db_host,
            port=self.db_port,
            database=self.db_name,
        )

    @property
    def connect_args(self) -> dict:
        args = {"sslmode": self.db_sslmode, "connect_timeout": 5}
        if self.db_sslrootcert:
            args["sslrootcert"] = self.db_sslrootcert
        return args


settings = Settings()