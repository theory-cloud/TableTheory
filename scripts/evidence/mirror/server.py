#!/usr/bin/env python3
"""Serve a contained evidence run's package and advisory traffic from a pinned closure.

The accepted isolation contract requires a gate to execute with no egress. A gate
set that installs packages and reads advisory data cannot meet that on its own, so
the run is split into two declared phases:

* **capture** (the provision phase) may reach the declared upstream origins. The
  authority records every response it serves, keyed by the request it answered,
  and rewrites absolute artifact URLs onto itself so a client that follows a wheel
  or tarball link never leaves the host.
* **replay** (the execution phase) reaches nothing. It serves exactly the recorded
  responses, verifies each body against the pinned manifest before sending it, and
  refuses an unrecorded request by name instead of falling back to the network.

That is what makes "no egress" enforceable rather than aspirational: the only
process that ever spoke to the internet is this one, in a phase that is declared,
checksum-pinned and re-derived, and the execution phase can only obtain bytes that
phase already fetched and hashed.

The set of origins is closed by ``upstreams.json``, and it is closed however the
client addressed a request - which is the part that makes a lock file replayable.
A client that follows a link the authority rewrote asks for ``/<key>/<path>``, so
its first path segment names the origin. A client that follows an *absolute* URL
recorded in a lock file (``https://files.pythonhosted.org/...``) asks for the bare
artifact path and names its origin only in the ``Host`` header, so the authority
maps that host back onto the declared origin it serves. A request that does
neither is refused by name in both phases, so a gate cannot reach an origin that
was never provisioned for.

An absolute URL's scheme decides the port it is asked on, so the authority also
serves https - on the port the declaration names - with a certificate it mints into
the run's own closure on first use. No key material is committed, and every run
gets its own; the client is told to trust this one host (``UV_INSECURE_HOST``),
which narrows the exception to an origin the closure already contains.

Usage:
  server.py --mode capture|replay --data DIR [--port 8731] [--upstreams FILE]
            [--tls-port 443] [--tls-cert FILE] [--tls-key FILE]
  server.py finalize --data DIR
  server.py manifest --data DIR
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

DEFAULT_PORT = 8731
DEFAULT_UPSTREAMS = Path(__file__).resolve().parent / "upstreams.json"
MAX_REDIRECTS = 5
TEXTUAL = ("text/", "application/json", "application/xml", "application/xhtml", "application/vnd.pypi")


class Closure:
    """The on-disk closure: content-addressed bodies plus the request index."""

    def __init__(self, data: Path) -> None:
        self.data = data
        self.objects = data / "objects"
        self.index_path = data / "index.json"
        self.manifest_path = data / "manifest.json"
        self.misses_path = data / "misses.log"
        self._lock = threading.Lock()
        self.objects.mkdir(parents=True, exist_ok=True)
        self.index: Dict[str, Dict[str, Any]] = {}
        if self.index_path.is_file():
            self.index = json.loads(self.index_path.read_text(encoding="utf-8"))

    def key(self, method: str, path: str, body: bytes) -> str:
        if method == "GET":
            return "GET %s" % path
        return "%s %s %s" % (method, path, hashlib.sha256(body).hexdigest())

    def get(self, key: str) -> Optional[Dict[str, Any]]:
        with self._lock:
            entry = self.index.get(key)
            return dict(entry) if entry else None

    def put(self, key: str, status: int, content_type: str, body: bytes) -> Dict[str, Any]:
        digest = hashlib.sha256(body).hexdigest()
        target = self.objects / digest
        if not target.is_file():
            handle = tempfile.NamedTemporaryFile("wb", dir=self.objects, prefix=".object.", delete=False)
            try:
                handle.write(body)
                handle.flush()
                os.fsync(handle.fileno())
            finally:
                handle.close()
            os.replace(handle.name, target)
        entry = {"sha256": digest, "status": status, "contentType": content_type, "bytes": len(body)}
        with self._lock:
            self.index[key] = entry
            self._write_index()
        return entry

    def _write_index(self) -> None:
        payload = json.dumps(self.index, indent=2, sort_keys=True) + "\n"
        handle = tempfile.NamedTemporaryFile("w", dir=self.data, prefix=".index.", delete=False)
        try:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        finally:
            handle.close()
        os.replace(handle.name, self.index_path)

    def read(self, entry: Dict[str, Any]) -> bytes:
        body = (self.objects / str(entry["sha256"])).read_bytes()
        observed = hashlib.sha256(body).hexdigest()
        if observed != entry["sha256"]:
            raise ClosureCorrupt(
                "object %s does not match the recorded digest (observed %s)" % (entry["sha256"], observed)
            )
        return body

    def record_miss(self, key: str) -> None:
        with self._lock:
            with self.misses_path.open("a", encoding="utf-8") as handle:
                handle.write("%s\t%s\n" % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), key))

    def finalize(self) -> Dict[str, Any]:
        entries = sorted((key, value["sha256"]) for key, value in self.index.items())
        canonical = json.dumps(entries, separators=(",", ":"), sort_keys=True).encode("utf-8")
        document = {
            "schemaVersion": 1,
            "entryCount": len(entries),
            "digest": "sha256:" + hashlib.sha256(canonical).hexdigest(),
            "entries": [{"request": key, "sha256": value} for key, value in entries],
        }
        self.manifest_path.write_text(json.dumps(document, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return document


class ClosureCorrupt(Exception):
    pass


class Refused(Exception):
    def __init__(self, reason: str) -> None:
        super().__init__(reason)
        self.reason = reason


def load_upstreams(path: Path) -> Dict[str, Dict[str, Any]]:
    document = json.loads(path.read_text(encoding="utf-8"))
    upstreams = document.get("upstreams")
    if not isinstance(upstreams, dict) or not upstreams:
        raise SystemExit("mirror: upstreams file declares no origins")
    for key, value in upstreams.items():
        if not isinstance(value, dict) or not str(value.get("base", "")).startswith("https://"):
            raise SystemExit("mirror: upstream %r must declare an https base" % key)
        # A declared origin must name at least one host, otherwise a client that
        # addresses it at the root (an absolute URL has no key segment) cannot be
        # answered at all and the closure would hold an origin nothing can reach.
        served_hosts(value, key)
    headers = document.get("headers") or {}
    for key in upstreams:
        upstreams[key]["headers"] = headers
    return upstreams


def _hostname(value: str) -> str:
    """The host a Host header names, with any port and its case removed."""
    candidate = (value or "").strip()
    if not candidate:
        return ""
    try:
        return (urlsplit("//" + candidate).hostname or "").lower()
    except ValueError:
        return ""


def served_hosts(entry: Dict[str, Any], name: str) -> List[str]:
    """The closed list of host names one declared origin answers for.

    ``serves`` is declaration data rather than a rule derived from the base URL,
    so the authority and the runner that pins those names read the same list
    instead of each deriving one and drifting apart.
    """
    hosts = [str(item).strip().lower() for item in (entry.get("serves") or []) if str(item).strip()]
    if not hosts:
        derived = _hostname(str(entry.get("base", "")))
        if derived:
            hosts = [derived]
    if not hosts:
        raise Refused("upstream-host-missing: upstream %r declares no host to serve" % name)
    return hosts


def host_index(upstreams: Dict[str, Dict[str, Any]]) -> Dict[str, str]:
    index: Dict[str, str] = {}
    for name, entry in upstreams.items():
        for host in served_hosts(entry, name):
            index[host] = name
    return index


def resolve_target(
    path: str, host_header: Optional[str], upstreams: Dict[str, Dict[str, Any]]
) -> Tuple[str, str]:
    """Map one request onto the declared origin that answers it.

    Two spellings address the same origin, and both have to work or the closure is
    not replayable:

    * ``/<key>/<rest>`` - the spelling this authority rewrites links into, where
      the first path segment names the origin;
    * the bare artifact path an *absolute* URL carries (a lock file's
      ``https://files.pythonhosted.org/...`` wheel), where the ``Host`` header is
      the only thing that still names the origin.

    Anything else is refused by name in both phases. The refusal is the invariant:
    the set of reachable origins stays the set the declaration closed.
    """
    trimmed = path.lstrip("/")
    if not trimmed:
        raise Refused("no-origin: the request names no upstream origin")
    key, _, rest = trimmed.partition("/")
    if key in upstreams:
        return key, rest
    host = _hostname(host_header or "")
    if host:
        origin = host_index(upstreams).get(host)
        if origin:
            return origin, trimmed
    raise Refused(
        "undeclared-origin: %r names no declared upstream%s"
        % (key, "" if not host else " and Host %r serves none" % host)
    )


def rewrite_body(body: bytes, content_type: str, origin: str, upstreams: Dict[str, Dict[str, Any]]) -> bytes:
    """Point absolute artifact URLs back at this authority.

    A client that follows a link to a wheel, a tarball or a module zip must stay on
    the host it can reach, otherwise the no-egress invariant would depend on the
    client's cooperation rather than on the served document.
    """
    if not any(marker in content_type for marker in TEXTUAL):
        return body
    try:
        text = body.decode("utf-8")
    except UnicodeDecodeError:
        return body
    for key, value in sorted(upstreams.items(), key=lambda item: len(str(item[1]["base"])), reverse=True):
        base = str(value["base"])
        host = urlsplit(base).netloc
        target = "%s/%s" % (origin, key)
        # Every spelling a served document can use for the same origin: the
        # absolute URL, the same URL beside a longer one, and the protocol-
        # relative and bare-host forms some indexes emit. A form left behind is a
        # link that leaves this authority, which is exactly the failure this
        # rewrite exists to prevent - uv followed a bare
        # `files.pythonhosted.org/...` link out of the served page and the closed
        # resolver refused it, so the gate failed on a fetch rather than a result.
        for needle, replacement in (
            (base + "/", target + "/"),
            (base, target),
            ("//" + host, target),
            (host, target),
        ):
            if needle:
                text = text.replace(needle, replacement)
    return text.encode("utf-8")


def fetch(url: str, method: str, body: Optional[bytes], headers: Dict[str, str]) -> Tuple[int, str, bytes]:
    """Fetch one upstream response, following redirects here rather than at the client."""
    target = url
    for _ in range(MAX_REDIRECTS + 1):
        request = urllib.request.Request(target, data=body, method=method)
        for name, value in headers.items():
            request.add_header(name, value)
        opener = urllib.request.build_opener(NoRedirect)
        try:
            with opener.open(request, timeout=60) as response:
                return response.status, response.headers.get("Content-Type", "application/octet-stream"), response.read()
        except urllib.error.HTTPError as error:
            if error.code in (301, 302, 303, 307, 308):
                location = error.headers.get("Location", "")
                if not location:
                    return error.code, "text/plain", b""
                target = urllib.parse.urljoin(target, location)
                method = "GET" if error.code in (301, 302, 303) else method
                continue
            return error.code, error.headers.get("Content-Type", "text/plain"), error.read()
    raise Refused("redirect-limit: more than %d redirects for %s" % (MAX_REDIRECTS, url))


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: D401 - urllib contract
        return None


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    closure: Closure
    upstreams: Dict[str, Dict[str, Any]]
    mode: str
    served: list
    # A body rewritten for a client that reached this authority over https has to
    # carry https back, or the next link it follows is asked on the port the scheme
    # no longer implies. The scheme is a property of the listener, so it is bound
    # with the handler rather than inferred from the request.
    scheme: str = "http"

    def log_message(self, fmt: str, *args: Any) -> None:  # noqa: A003 - stdlib signature
        sys.stderr.write("mirror: " + (fmt % args) + "\n")

    def _origin(self) -> str:
        host = self.headers.get("Host") or "%s:%d" % (socket.gethostname(), self.server.server_port)
        return "%s://%s" % (self.scheme, host)

    def _health(self) -> bool:
        return self.path in ("/healthz", "/healthz/")

    def _manifest(self) -> bool:
        return self.path in ("/manifest", "/manifest.json")

    def do_GET(self) -> None:  # noqa: N802 - stdlib contract
        self._handle("GET", b"")

    def do_HEAD(self) -> None:  # noqa: N802 - stdlib contract
        self._handle("GET", b"")

    def do_POST(self) -> None:  # noqa: N802 - stdlib contract
        self._handle("POST", self._read_body())

    def _read_body(self) -> bytes:
        """Read the request body whatever framing the client chose.

        npm's auditor streams its advisory query, so the request arrives with
        chunked framing and no Content-Length. Reading only a declared length
        forwarded an empty body upstream and turned a real advisory answer into a
        400, which is why the framing is handled explicitly rather than assumed.
        """
        if (self.headers.get("Transfer-Encoding") or "").lower() == "chunked":
            chunks = []
            while True:
                line = self.rfile.readline().strip()
                if not line:
                    continue
                try:
                    size = int(line.split(b";", 1)[0], 16)
                except ValueError:
                    break
                if size == 0:
                    self.rfile.readline()
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.read(2)
            return b"".join(chunks)
        length = int(self.headers.get("Content-Length") or 0)
        return self.rfile.read(length) if length else b""

    def _handle(self, method: str, body: bytes) -> None:
        if self._health():
            self._send(200, "text/plain", b"ok\n")
            return
        if self._manifest():
            try:
                payload = self.closure.manifest_path.read_bytes()
            except OSError:
                self._send(409, "application/json", b'{"error":"closure-not-finalized"}\n')
                return
            self._send(200, "application/json", payload)
            return
        # The origin is resolved before the closure is consulted, so an address the
        # declaration does not name is refused in both phases rather than being
        # answered as a miss. Everything below is keyed by the canonical spelling,
        # which is what makes the two ways of addressing one artifact - the
        # rewritten link and the lock file's absolute URL - a single closure entry
        # that either phase can serve.
        try:
            origin_key, rest = resolve_target(self.path, self.headers.get("Host"), self.upstreams)
        except Refused as error:
            self.closure.record_miss("%s %s (%s)" % (method, self.path, error.reason))
            self._send(403, "text/plain", ("mirror: refused: %s\n" % error.reason).encode("utf-8"))
            return
        canonical = "/%s/%s" % (origin_key, rest) if rest else "/%s" % origin_key
        key = self.closure.key(method, canonical, body)
        entry = self.closure.get(key)
        try:
            if entry is not None:
                self._send(entry["status"], entry["contentType"], self.closure.read(entry))
                return
            if self.mode == "replay":
                self.closure.record_miss(key)
                self._send(
                    404,
                    "text/plain",
                    ("mirror: not-provisioned: %s\n" % key).encode("utf-8"),
                )
                return
            self._capture(method, key, origin_key, rest, body)
        except Refused as error:
            self.closure.record_miss("%s (%s)" % (key, error.reason))
            self._send(403, "text/plain", ("mirror: refused: %s\n" % error.reason).encode("utf-8"))
        except ClosureCorrupt as error:
            self.closure.record_miss("%s (%s)" % (key, error))
            self._send(409, "text/plain", ("mirror: closure-corrupt: %s\n" % error).encode("utf-8"))

    def _capture(self, method: str, key: str, origin_key: str, rest: str, body: bytes) -> None:
        base = str(self.upstreams[origin_key]["base"])
        url = base + "/" + rest if rest else base
        headers = {name: str(value) for name, value in (self.upstreams[origin_key].get("headers") or {}).items()}
        # The client's own framing headers travel with its request so the upstream
        # answers exactly the request that was asked. npm compresses its advisory
        # query, and forwarding the bytes without the matching Content-Encoding is
        # what turned a real advisory answer into a 400 during adoption; the body
        # is recorded verbatim, so replay serves the same answer for the same
        # request bytes.
        for name in ("content-type", "content-encoding", "accept"):
            value = self.headers.get(name)
            if value:
                headers[name] = str(value)
        status, content_type, payload = fetch(url, method, body if method == "POST" else None, headers)
        payload = rewrite_body(payload, content_type, self._origin(), self.upstreams)
        entry = self.closure.put(key, status, content_type, payload)
        self._send(entry["status"], entry["contentType"], payload)

    def _send(self, status: int, content_type: str, payload: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type or "application/octet-stream")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)


def ensure_certificate(cert: Path, key: Path) -> None:
    """Mint this run's own certificate into the closure, once.

    An https client verifies a chain; the authority cannot present a public one for
    a name it is impersonating, so the run tells that client to trust this one host
    (``UV_INSECURE_HOST``) and the authority presents a certificate it made for
    itself. Minting it here rather than committing one keeps key material out of the
    repository and gives every run its own, and a run whose image has no openssl
    fails closed rather than serving plaintext on a port a client expects to be
    encrypted.
    """
    if cert.is_file() and key.is_file():
        return
    openssl = shutil.which("openssl")
    if not openssl:
        raise SystemExit(
            "mirror: --tls-port needs openssl to mint the run's own certificate; "
            "refusing rather than serving an unencrypted port"
        )
    cert.parent.mkdir(parents=True, exist_ok=True)
    completed = subprocess.run(
        [
            openssl,
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-sha256",
            "-days",
            "2",
            "-nodes",
            "-keyout",
            str(key),
            "-out",
            str(cert),
            "-subj",
            "/CN=contained-evidence-authority",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0 or not (cert.is_file() and key.is_file()):
        raise SystemExit(
            "mirror: the run's certificate could not be minted: "
            + ((completed.stderr or "").strip() or (completed.stdout or "").strip())[-400:]
        )
    key.chmod(0o600)


def serve(args: argparse.Namespace) -> int:
    closure = Closure(Path(args.data))
    upstreams = load_upstreams(Path(args.upstreams))
    handler = type("BoundHandler", (Handler,), {"closure": closure, "upstreams": upstreams, "mode": args.mode})
    server = ThreadingHTTPServer(("0.0.0.0", int(args.port)), handler)
    secure: Optional[ThreadingHTTPServer] = None
    tls_port = int(getattr(args, "tls_port", 0) or 0)
    if tls_port > 0:
        data = Path(args.data)
        cert = Path(args.tls_cert) if getattr(args, "tls_cert", "") else data / "tls" / "cert.pem"
        key = Path(args.tls_key) if getattr(args, "tls_key", "") else data / "tls" / "key.pem"
        ensure_certificate(cert, key)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(str(cert), str(key))
        secure_handler = type(
            "SecureBoundHandler", (handler,), {"scheme": "https"}
        )
        secure = ThreadingHTTPServer(("0.0.0.0", tls_port), secure_handler)
        secure.socket = context.wrap_socket(secure.socket, server_side=True)
    print(
        "mirror: mode=%s port=%s tls-port=%s origins=%s recorded=%d upstream-hosts=%s"
        % (
            args.mode,
            args.port,
            tls_port,
            ",".join(sorted(upstreams)),
            len(closure.index),
            ",".join(sorted(host_index(upstreams))),
        ),
        file=sys.stderr,
    )
    # One helper thread carries the second listener, and it is joined before this
    # function returns: the repository's detached-work guard requires that every
    # launch is joined on every path, and a launch that outlived its caller would be
    # work this process started and never accounted for. The target checks `secure`
    # itself so the helper exists on both paths and the join is unconditional.
    def _serve_secure() -> None:
        if secure is not None:
            secure.serve_forever()

    worker = threading.Thread(target=_serve_secure, name="mirror-secure-listener")
    worker.start()
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        if secure is not None:
            secure.shutdown()
        worker.join()
        if secure is not None:
            secure.server_close()
        server.server_close()
    return 0


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command")
    run = sub.add_parser("serve", help="serve the closure")
    run.add_argument("--mode", choices=("capture", "replay"), required=True)
    run.add_argument("--data", required=True)
    run.add_argument("--port", default=str(DEFAULT_PORT))
    run.add_argument("--upstreams", default=str(DEFAULT_UPSTREAMS))
    run.add_argument(
        "--tls-port",
        default="0",
        help="port to answer https on, for an absolute artifact URL whose scheme implies it (0 disables)",
    )
    run.add_argument("--tls-cert", default="", help="certificate path (default: <data>/tls/cert.pem)")
    run.add_argument("--tls-key", default="", help="key path (default: <data>/tls/key.pem)")
    finalize = sub.add_parser("finalize", help="write the pinned manifest for a captured closure")
    finalize.add_argument("--data", required=True)
    manifest = sub.add_parser("manifest", help="print the pinned manifest")
    manifest.add_argument("--data", required=True)
    parser.add_argument("--mode", choices=("capture", "replay"))
    parser.add_argument("--data")
    parser.add_argument("--port", default=str(DEFAULT_PORT))
    parser.add_argument("--upstreams", default=str(DEFAULT_UPSTREAMS))
    parser.add_argument("--tls-port", default="0")
    parser.add_argument("--tls-cert", default="")
    parser.add_argument("--tls-key", default="")
    args = parser.parse_args(argv)

    if args.command == "finalize":
        document = Closure(Path(args.data)).finalize()
        print(json.dumps({"entries": document["entryCount"], "digest": document["digest"]}))
        return 0
    if args.command == "manifest":
        print((Path(args.data) / "manifest.json").read_text(encoding="utf-8"), end="")
        return 0
    if args.command == "serve" or (args.mode and args.data):
        return serve(args)
    parser.error("a command is required")


if __name__ == "__main__":
    raise SystemExit(main())
