"""The worker container's health check: what `arq --check` answers, without
importing the app to ask it. Reads REDIS_URL as arq does, which sends a
password's %40 as it is written."""

import faulthandler
import os
import socket
import sys
from io import BufferedRWPair
from urllib.parse import parse_qs, urlsplit

KEY = "arq:queue:health-check"
DEADLINE_S = 5.0


def _ask(redis: BufferedRWPair, *words: str) -> bytes:
    sent = [w.encode() for w in words]
    redis.write(b"*%d\r\n" % len(sent) + b"".join(b"$%d\r\n%b\r\n" % (len(w), w) for w in sent))
    redis.flush()
    reply = redis.readline()
    if reply and not reply.startswith((b"+", b"$")):
        raise ConnectionError(f"{words[0]}: {reply.decode(errors='replace').strip()}")
    size = max(int(reply[1:]), 0) if reply.startswith(b"$") else 0
    value = redis.read(size)
    if not reply or len(value) < size:
        raise ConnectionError(f"{words[0]}: Redis hung up")
    return value


def heartbeat(url: str) -> bytes:
    to = urlsplit(url)
    if to.scheme not in ("redis", "rediss"):
        raise ValueError("this check reads only redis:// and rediss:// addresses")
    host = to.hostname or "localhost"
    database = int(parse_qs(to.query).get("db", [to.path.strip("/") or "0"])[0])
    connection = socket.create_connection((host, to.port or 6379))
    if to.scheme == "rediss":
        import ssl

        context = ssl.create_default_context()
        context.check_hostname = False
        connection = context.wrap_socket(connection, server_hostname=host)
    with connection, connection.makefile("rwb") as redis:
        if to.username or to.password:
            _ask(redis, "AUTH", *([to.username] if to.username else []), to.password or "")
        if database:
            _ask(redis, "SELECT", str(database))
        return _ask(redis, "GET", KEY)


def main() -> None:
    # Socket timeouts don't cover a DNS lookup; this ends the process wherever it is.
    faulthandler.dump_traceback_later(DEADLINE_S, exit=True)
    found = heartbeat(os.environ["REDIS_URL"])
    if not found:
        sys.exit(f"{KEY} is not in Redis: the worker isn't renewing it")
    sys.stdout.buffer.write(found)


if __name__ == "__main__":
    main()
