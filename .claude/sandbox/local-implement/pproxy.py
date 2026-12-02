# li-pproxy: CONNECT-only egress proxy for stage A, with a host allow-list.
#
# Only `CONNECT <host>:443` to a host named exactly in ALLOW (comma separated, compared lower-case) is
# tunnelled. Every other method, host or port gets 403. Every decision is logged to stdout as one line:
#   ALLOW <host>            the request passed the allow-list and a tunnel is attempted
#   DENY <host> <port>      CONNECT to a host or port that is not allowed
#   DENY non-CONNECT <req>  any other method
#   ERR <host> <reason>     the upstream connection failed after an ALLOW (client gets 502)
# The report for a run quotes the DENY lines: a miss fails the install, the list is never widened silently.
#
# Environment: ALLOW (required), LISTEN (default 0.0.0.0), PORT (default 3128).
import os
import select
import socket
import threading

ALLOW = frozenset(
    h.strip().lower() for h in os.environ["ALLOW"].split(",") if h.strip()
)
IDLE_SECONDS = 300


def log(*parts):
    print(*parts, flush=True)


def pipe(a, b):
    try:
        while True:
            ready, _, _ = select.select([a, b], [], [], IDLE_SECONDS)
            if not ready:
                return
            for s in ready:
                data = s.recv(65536)
                if not data:
                    return
                (b if s is a else a).sendall(data)
    except OSError:
        pass
    finally:
        a.close()
        b.close()


def refuse(conn, code=b"403 Forbidden"):
    try:
        conn.sendall(b"HTTP/1.1 " + code + b"\r\nConnection: close\r\n\r\n")
    except OSError:
        pass
    conn.close()


def handle(conn):
    try:
        req = b""
        while b"\r\n\r\n" not in req and len(req) < 8192:
            data = conn.recv(4096)
            if not data:
                conn.close()
                return
            req += data
        line = req.split(b"\r\n", 1)[0].decode("latin1")
        parts = line.split()
        if len(parts) < 2 or parts[0] != "CONNECT":
            log("DENY non-CONNECT", line[:120])
            return refuse(conn)
        host, _, port = parts[1].rpartition(":")
        host = host.lower()
        if host not in ALLOW or port != "443":
            log("DENY", host, port)
            return refuse(conn)
        log("ALLOW", host)
        try:
            upstream = socket.create_connection((host, 443), timeout=30)
        except OSError as err:
            log("ERR", host, type(err).__name__)
            return refuse(conn, b"502 Bad Gateway")
        conn.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
        pipe(conn, upstream)
    except Exception as err:  # never let one connection take the proxy down
        log("ERR", "-", type(err).__name__)
        try:
            conn.close()
        except OSError:
            pass


def main():
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((os.environ.get("LISTEN", "0.0.0.0"), int(os.environ.get("PORT", "3128"))))
    srv.listen(64)
    while True:
        conn, _ = srv.accept()
        threading.Thread(target=handle, args=(conn,), daemon=True).start()


if __name__ == "__main__":
    main()
