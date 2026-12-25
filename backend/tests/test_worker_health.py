import socket
import socketserver
import ssl
import subprocess
import sys
import threading
import time
from collections.abc import Iterator
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

import pytest
import yaml
from arq.connections import RedisSettings, create_pool
from arq.worker import Worker, async_check_health, get_kwargs

from app.config import get_settings
from app.workers import health

BACKEND = Path(__file__).resolve().parent.parent
COMPOSE = yaml.safe_load((BACKEND / "docker-compose.yml").read_text())
HEALTHCHECK = COMPOSE["services"]["worker"]["healthcheck"]
ALIVE = b"$5\r\nalive\r\n"


def _run(url: str, *command: str, **env: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command or HEALTHCHECK["test"][1:],
        cwd=BACKEND,
        env={"PATH": str(Path(sys.executable).parent), "REDIS_URL": url, **env},
        capture_output=True,
        text=True,
        timeout=30,
    )


class _Redis(socketserver.ThreadingTCPServer):
    daemon_threads = True
    tls: ssl.SSLContext | None = None

    def __init__(self) -> None:
        super().__init__(("127.0.0.1", 0), _Client)
        self.replies = {"GET": ALIVE, "PING": b"+PONG\r\n"}
        self.heard: list[list[str]] = []

    def get_request(self) -> tuple[Any, Any]:
        connection, address = super().get_request()
        if self.tls:
            connection = self.tls.wrap_socket(connection, server_side=True)
        return connection, address

    def took(self) -> list[list[str]]:
        heard, self.heard = self.heard, []
        return [words for words in heard if words[0] in ("AUTH", "SELECT", "GET")]


class _Client(socketserver.StreamRequestHandler):
    server: _Redis

    def handle(self) -> None:
        while line := self.rfile.readline():
            words = []
            for _ in range(int(line[1:])):
                size = int(self.rfile.readline()[1:])
                words.append(self.rfile.read(size + 2)[:-2].decode())
            self.server.heard.append(words)
            reply = self.server.replies.get(words[0], b"+OK\r\n")
            self.wfile.write(reply)
            if not reply.endswith(b"\r\n"):
                return


@pytest.fixture
def redis() -> Iterator[_Redis]:
    with _Redis() as server:
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        yield server
        server.shutdown()


async def test_reads_the_heartbeat_the_worker_writes() -> None:
    from app.workers.worker import WorkerSettings

    # A database of its own: the stack's worker may be renewing the key in 0.
    url = urlsplit(get_settings().redis_url)._replace(path="/15").geturl()
    pool = await create_pool(RedisSettings.from_dsn(url))
    worker = Worker(**get_kwargs(WorkerSettings) | {"redis_pool": pool, "handle_signals": False})
    try:
        assert worker.health_check_key == health.KEY
        await worker.record_health()
        found = _run(url)
        assert (found.returncode, found.stderr) == (0, "")
        assert found.stdout == (await pool.get(health.KEY)).decode()
        await pool.delete(health.KEY)
        gone = _run(url)
        assert gone.returncode == 1 and health.KEY in gone.stderr
    finally:
        await pool.delete(health.KEY)
        await pool.aclose()


@pytest.mark.parametrize(
    "url",
    [
        "redis://127.0.0.1:{port}",
        "redis://:pw@127.0.0.1:{port}/0",
        "redis://:pw@127.0.0.1:{port}/7",
        "redis://127.0.0.1:{port}?db=3",
        "redis://worker:pw@127.0.0.1:{port}/2",
        "redis://:a%40b 'c\"$d:é+=&*%41@127.0.0.1:{port}/1",
    ],
)
async def test_asks_redis_what_arq_asks(redis: _Redis, url: str) -> None:
    url = url.format(port=redis.server_address[1])
    assert await async_check_health(RedisSettings.from_dsn(url)) == 0
    arqs = redis.took()
    checked = _run(url)
    assert (checked.returncode, checked.stdout) == (0, "alive"), checked.stderr
    assert redis.took() == arqs


def test_rediss_wants_a_trusted_certificate(redis: _Redis, tmp_path: Path) -> None:
    key, cert = str(tmp_path / "key.pem"), str(tmp_path / "cert.pem")
    subprocess.run(
        ["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256"]
        + ["-nodes", "-subj", "/CN=redis", "-keyout", key, "-out", cert],
        check=True,
        capture_output=True,
    )
    redis.tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    redis.tls.load_cert_chain(cert, key)
    url = f"rediss://:pw@127.0.0.1:{redis.server_address[1]}/1"
    trusted = _run(url, SSL_CERT_FILE=cert)
    assert (trusted.returncode, trusted.stdout) == (0, "alive"), trusted.stderr
    assert redis.took() == [["AUTH", "pw"], ["SELECT", "1"], ["GET", health.KEY]]
    stranger = _run(url)
    assert stranger.returncode == 1 and "CERTIFICATE_VERIFY_FAILED" in stranger.stderr
    assert redis.took() == []


@pytest.mark.parametrize(
    ("command", "reply", "reason"),
    [
        ("AUTH", b"-WRONGPASS invalid username-password pair\r\n", "AUTH: -WRONGPASS"),
        ("SELECT", b"-ERR DB index is out of range\r\n", "SELECT: -ERR DB index"),
        ("GET", b"-LOADING Redis is loading the dataset in memory\r\n", "GET: -LOADING"),
        ("GET", b"$-1\r\n", health.KEY),
        ("GET", b"HTTP/1.1 400 Bad Request\r\n", "GET: HTTP/1.1 400 Bad Request"),
        ("GET", b"$50\r\nDec-25 01:0", "GET: Redis hung up"),
        ("GET", b"", "GET: Redis hung up"),
    ],
)
def test_unhealthy_says_why(redis: _Redis, command: str, reply: bytes, reason: str) -> None:
    redis.replies[command] = reply
    checked = _run(f"redis://:pw@127.0.0.1:{redis.server_address[1]}/1")
    assert (checked.returncode, checked.stdout) == (1, "")
    assert reason in checked.stderr.splitlines()[-1]


def test_unhealthy_when_redis_is_down() -> None:
    with socket.create_server(("127.0.0.1", 0)) as listener:
        port = listener.getsockname()[1]
    checked = _run(f"redis://127.0.0.1:{port}")
    assert checked.returncode == 1 and "Connection refused" in checked.stderr


def test_refuses_an_address_it_cannot_read() -> None:
    checked = _run("unix:///run/redis.sock?db=1")
    assert checked.returncode == 1 and "only redis:// and rediss://" in checked.stderr


def test_gives_up_on_a_silent_redis_before_docker_does() -> None:
    assert int(HEALTHCHECK["timeout"].removesuffix("s")) > health.DEADLINE_S
    hurried = "from app.workers import health; health.DEADLINE_S = 0.3; health.main()"
    with socket.create_server(("127.0.0.1", 0)) as listener:
        started = time.monotonic()
        checked = _run(
            f"redis://127.0.0.1:{listener.getsockname()[1]}", sys.executable, "-c", hurried
        )
        assert time.monotonic() - started < 5
    assert checked.returncode == 1 and "Timeout" in checked.stderr


def test_needs_only_the_standard_library() -> None:
    without_packages = _run("", sys.executable, "-S", "-c", "import app.workers.health")
    assert without_packages.returncode == 0, without_packages.stderr
