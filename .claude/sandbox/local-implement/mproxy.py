# li-mproxy: the only way the sandbox reaches the local model server.
#
# Forwards POST /v1/messages and POST /v1/messages/count_tokens (a query string is allowed) to UPSTREAM and
# nothing else, so the model server's management and file endpoints are unreachable from the sandbox. It
# holds the real key (read once from KEY_FILE, a 0400 file in a volume only this container mounts); a stage
# container only ever has a dummy. Any client Authorization or x-api-key header is dropped and replaced with
# `Authorization: Bearer <key>`.
#
# Request framing is strict, so a body can never be smuggled past the path filter (R6-12): a missing,
# negative, non-integer or repeated Content-Length is refused, any Transfer-Encoding header is refused
# (case-insensitively), and the body is capped at 16 MB.
#
# Environment: UPSTREAM (required, e.g. http://host.docker.internal:8888), KEY_FILE (default /run/li/key),
# LISTEN (default 0.0.0.0), PORT (default 8080).
import http.server
import os
import re
import sys
import urllib.error
import urllib.request

ALLOW = ("/v1/messages", "/v1/messages/count_tokens")
MAX_BODY = 16 * 1024 * 1024
DROP_REQUEST_HEADERS = frozenset(
    (
        "host",
        "content-length",
        "connection",
        "keep-alive",
        "authorization",
        "proxy-authorization",
        "x-api-key",
        "transfer-encoding",
        "te",
        "trailer",
        "upgrade",
        "expect",
    )
)
DROP_RESPONSE_HEADERS = frozenset(
    ("transfer-encoding", "connection", "content-length", "keep-alive")
)
DIGITS = re.compile(r"[0-9]{1,12}")


class NoRedirect(urllib.request.HTTPRedirectHandler):
    """Never follow a redirect: urllib would resend the Authorization header (the key) to the redirect target."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


# No environment proxies, no redirects: the request goes to UPSTREAM and only there. A 3xx from the upstream is
# returned to the caller as it is (it surfaces as an HTTPError below) and nothing is fetched on its behalf.
OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect)


def load_key(path):
    with open(path, "r", encoding="utf-8") as fh:
        key = fh.read().strip()
    if not key or any(ch in key for ch in "\r\n\0"):
        raise SystemExit("li-mproxy: key file %s is empty or malformed" % path)
    return key


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "li-mproxy"
    sys_version = ""
    protocol_version = "HTTP/1.0"  # one request per connection: leftover bytes are never a second request

    def _reply(self, code, text):
        body = (text + "\n").encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True

    def _deny(self):
        self._reply(403, "denied")

    do_GET = do_PUT = do_DELETE = do_PATCH = do_HEAD = do_OPTIONS = _deny

    def do_POST(self):
        # The target is matched literally: no decoding, no normalisation, no absolute-form URIs.
        path = self.path.split("?", 1)[0]
        if path not in ALLOW:
            return self._deny()
        names = [name.strip().lower() for name in self.headers.keys()]
        if "transfer-encoding" in names:
            return self._reply(400, "Transfer-Encoding is not accepted")
        lengths = self.headers.get_all("Content-Length") or []
        if not lengths:
            return self._reply(411, "Content-Length required")
        if len(lengths) != 1 or not DIGITS.fullmatch(lengths[0].strip()):
            return self._reply(400, "bad Content-Length")
        n = int(lengths[0].strip())
        if n > MAX_BODY:
            return self._reply(413, "body too large")
        body = self.rfile.read(n)
        if len(body) != n:
            return self._reply(400, "short body")
        headers = {
            k: v
            for k, v in self.headers.items()
            if k.lower() not in DROP_REQUEST_HEADERS
        }
        headers["Authorization"] = "Bearer " + self.server.key
        req = urllib.request.Request(
            self.server.upstream + self.path, data=body, headers=headers, method="POST"
        )
        try:
            resp = OPENER.open(req, timeout=3600)
        except urllib.error.HTTPError as err:
            resp = err
        except Exception:
            return self._reply(502, "upstream unavailable")
        self.send_response(resp.status if hasattr(resp, "status") else resp.code)
        for k, v in resp.headers.items():
            if k.lower() not in DROP_RESPONSE_HEADERS:
                self.send_header(k, v)
        self.send_header("Connection", "close")
        self.end_headers()
        while True:
            chunk = resp.read(8192)
            if not chunk:
                break
            self.wfile.write(chunk)
            self.wfile.flush()

    def log_message(self, fmt, *args):
        # method, path without the query, status; never a header, never a body.
        try:
            sys.stderr.write(
                "%s %s %s\n"
                % (
                    self.command,
                    self.path.split("?", 1)[0],
                    args[1] if len(args) > 1 else "",
                )
            )
            sys.stderr.flush()
        except Exception:
            pass


def main():
    upstream = os.environ["UPSTREAM"].rstrip("/")
    key = load_key(os.environ.get("KEY_FILE", "/run/li/key"))
    server = http.server.ThreadingHTTPServer(
        (os.environ.get("LISTEN", "0.0.0.0"), int(os.environ.get("PORT", "8080"))),
        Handler,
    )
    server.daemon_threads = True
    server.upstream = upstream
    server.key = key
    server.serve_forever()


if __name__ == "__main__":
    main()
