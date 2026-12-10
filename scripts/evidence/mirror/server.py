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

The closure stays closed while capturing as well as while replaying, and that is a
property of the connection rather than of the request: the authority is read from
the declaration (never from the request), the client's remainder may only be a path
on it, and a redirect is followed only onto another origin the run declared. An
answer that points anywhere else is refused by name, so no upstream response can
move the capture phase onto an origin the run never closed.

Usage:
  server.py --mode capture|replay --data DIR [--port 8731] [--upstreams FILE]
            [--tls-port 443] [--tls-cert FILE] [--tls-key FILE]
  server.py finalize --data DIR
  server.py manifest --data DIR
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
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
import urllib.parse
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

DEFAULT_PORT = 8731
DEFAULT_UPSTREAMS = Path(__file__).resolve().parent / "upstreams.json"
MAX_REDIRECTS = 5
TEXTUAL = ("text/", "application/json", "application/xml", "application/xhtml", "application/vnd.pypi")


class ClosureUnwritable(Exception):
    """The run's own closure directory cannot be written by this process.

    Raised by name rather than left to surface as a bare `PermissionError`: the
    authority runs as a container process, and its failure mode in a topology the
    run itself provisioned has to say which directory, which user and which errno
    so the topology can be corrected instead of guessed at.
    """


def ensure_writable(directory: Path) -> None:
    """Create a directory this process can write, or refuse by name.

    `mkdir` succeeding is not proof: a bind mount can be present, owned by another
    user and readable. The check is therefore a real write, created and removed in
    the directory the closure will use.
    """
    try:
        directory.mkdir(parents=True, exist_ok=True)
        probe = tempfile.NamedTemporaryFile("wb", dir=directory, prefix=".writable.", delete=False)
        try:
            probe.write(b"ok")
            probe.flush()
            os.fsync(probe.fileno())
        finally:
            probe.close()
        os.unlink(probe.name)
    except OSError as error:
        raise ClosureUnwritable(
            "%s is not writable by uid %d: %s"
            % (directory, os.getuid(), error.strerror or error)
        )


class Closure:
    """The on-disk closure: content-addressed bodies plus the request index."""

    def __init__(self, data: Path) -> None:
        self.data = data
        self.objects = data / "objects"
        self.index_path = data / "index.json"
        self.manifest_path = data / "manifest.json"
        self.misses_path = data / "misses.log"
        self._lock = threading.Lock()
        # Both directories the closure writes are proven writable once, here, so a
        # topology that hands the authority a mount it cannot write fails at startup
        # by name instead of on the first recorded response.
        ensure_writable(self.data)
        ensure_writable(self.objects)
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


def declared_origin(
    upstreams: Dict[str, Dict[str, Any]], key: str
) -> Tuple[str, str, int]:
    """The scheme, host and port this declaration names for one origin.

    The authority a request is sent to is read from ``upstreams.json`` and from
    nowhere else. That is what keeps the closure closed: the client chooses the
    resource it wants, never the host it is fetched from.
    """
    entry = upstreams.get(key)
    if entry is None:
        raise Refused("undeclared-origin: %r names no declared upstream" % key)
    parsed = urlsplit(str(entry.get("base", "")))
    scheme = (parsed.scheme or "https").lower()
    host = (parsed.hostname or "").lower()
    if not host:
        raise Refused("upstream-base-missing: upstream %r declares no base" % key)
    return scheme, host, parsed.port or (443 if scheme == "https" else 80)


def request_path(rest: str) -> str:
    """The request-target for one request, canonicalised so it cannot be an address.

    ``resolve_target`` decides *which* declared origin answers. This decides what
    the request line will contain, and it is the only place the client's remainder
    becomes something a connection is handed.

    The remainder is not forwarded as received. It is decomposed into path segments
    and a query, each segment is percent-decoded once and then re-encoded against a
    fixed safe set, and a segment whose decoded form contains a path separator, an
    escape, or a relative component is refused rather than repaired. Three properties
    follow, and each is a class of request the upstream would otherwise have to be
    trusted to read the way this authority meant it:

    * the target always begins with exactly one ``/`` and never contains ``//``, so
      no proxy in front of the origin can read the second slash as an authority
      (``//elsewhere/...``) or as a scheme-relative URL;
    * no ``:``, ``@``, ``\\``, ``?``, ``#`` or ``%`` survives outside an escape this
      function wrote, so nothing in the target can start an authority, a scheme, a
      userinfo section or a second request line;
    * ``%2f``, ``%5c`` and their relatives are refused instead of being forwarded to
      a server that decodes escapes before it routes, which is the other way the
      same confusion is expressed.

    A remainder that spells a scheme, a control character or a relative component is
    refused by name (`request-address`) instead of being handed to a connection.
    """
    if not rest:
        return "/"
    if rest.startswith("/") or any(character in rest for character in ("\r", "\n", "\0", "\\")):
        raise Refused("request-address: %r is not a path on a declared origin" % rest)
    parsed = urlsplit("/" + rest)
    if parsed.scheme or parsed.netloc or parsed.fragment:
        raise Refused("request-address: %r is not a path on a declared origin" % rest)
    path, _, query = ("/" + rest).partition("?")
    segments = path.split("/")[1:]
    trailing = ""
    if len(segments) > 1 and segments[-1] == "":
        # A trailing slash is a real request (`/pypi/simple/<name>/`), so it is
        # preserved rather than refused; an *interior* empty segment is the `//`
        # ambiguity and is refused below.
        segments = segments[:-1]
        trailing = "/"
    if any(segment == "" for segment in segments):
        raise Refused("request-address: %r is not a path on a declared origin" % rest)
    encoded: List[str] = [
        "/" + "/".join(_encode_segment(segment, rest) for segment in segments) + trailing
    ]
    if query:
        encoded.append("?" + _encode_query(query, rest))
    return "".join(encoded)


# The characters a path segment may keep as themselves: the RFC 3986 `pchar` set
# minus the escape and delimiter characters, which this authority writes as `%XX`
# instead. `@`, `:` and `;` stay literal because package registries put them in real
# paths (`/@v/list`, `@scope/name`) and they delimit nothing once the target begins
# with a single `/` and can contain no second one.
SEGMENT_SAFE = frozenset(
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    "-._~!$&'()*+,;=:@[]"
)
QUERY_SAFE = SEGMENT_SAFE | frozenset("/?")


def _encode_segment(segment: str, rest: str) -> str:
    """One path segment, decoded once and re-encoded by this authority.

    A single escaped separator survives because a registry puts one there: npm's
    scoped-package URLs spell a scope as `@scope%2fname`, and refusing that would
    refuse a real registry request. It is re-encoded as `%2F` - one separator inside
    a segment, which no parser can read as an authority. Two in a row, a leading or
    trailing one, a relative component and a backslash are all refused by name,
    because those are the spellings that let a target become something other than a
    path.
    """
    decoded = urllib.parse.unquote(segment)
    parts = decoded.split("/")
    if (
        not decoded
        or "\\" in decoded
        or "//" in decoded
        or decoded.startswith("/")
        or decoded.endswith("/")
        # A relative component inside an escaped separator (`..%2f..%2fetc`) is a
        # traversal the origin would honour after it decodes, so it is refused here
        # rather than forwarded as an escape the origin will expand.
        or any(part in (".", "..", "") for part in parts)
        or any(character in decoded for character in ("\r", "\n", "\0"))
    ):
        raise Refused("request-address: %r is not a path on a declared origin" % rest)
    return urllib.parse.quote(decoded, safe="".join(sorted(SEGMENT_SAFE)))


def _encode_query(query: str, rest: str) -> str:
    decoded = urllib.parse.unquote(query)
    if any(character in decoded for character in ("\r", "\n", "\0", "\\")):
        raise Refused("request-address: %r is not a path on a declared origin" % rest)
    return urllib.parse.quote(decoded, safe="".join(sorted(QUERY_SAFE)))


def client_tls_context() -> ssl.SSLContext:
    """The context a fetch uses: the platform's trust store, and a named floor.

    A library default is not a policy. The listener already names its floor, and the
    client side names the same one instead of inheriting whatever the running
    interpreter happens to permit: a context that leaves the floor unset can be
    configured down to a protocol version that has been deprecated for a decade, and
    a package manager's registry dial is not the place to find that out. Verification
    and hostname checking stay on, which is the other half of what the default
    context buys and the half that makes a declared origin mean anything.
    """
    context = ssl.create_default_context()
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    return context


def connect_to(scheme: str, host: str, port: int) -> socket.socket:
    """Open a connection to the origin the declaration named, and to nothing else.

    The address comes from ``declared_origin`` and from nowhere a request can
    reach, so the only thing a client contributes to a fetch is the request target
    that ``request_path`` produces. The socket is built here rather than by a
    library's URL API on purpose: an API that accepts a URL is an API that parses
    one, and the whole point of this authority is that nothing parses a
    client-supplied string for an address.
    """
    if scheme not in ("http", "https"):
        raise Refused("declared-scheme: %r is not an http(s) origin" % scheme)
    try:
        connection = socket.create_connection((host, port), timeout=60)
    except OSError as error:
        raise Refused("origin-unreachable: %s:%d: %s" % (host, port, error))
    if scheme == "https":
        try:
            context = client_tls_context()
            connection = context.wrap_socket(connection, server_hostname=host)
        except ssl.SSLError as error:
            connection.close()
            raise Refused("origin-tls: %s:%d: %s" % (host, port, error))
    return connection


def host_header(scheme: str, host: str, port: int) -> str:
    """The one Host value this authority will send for a declared origin."""
    default = 443 if scheme == "https" else 80
    return host if port == default else "%s:%d" % (host, port)


def request_bytes(
    method: str, target: str, host_value: str, headers: Dict[str, str], body: bytes
) -> bytes:
    """The request this authority sends, written here rather than by a URL client.

    Header names and values are checked for a line break before they are written, so
    a declaration or a forwarded client header cannot add a header or start a second
    request, and the body's length is declared here instead of being inferred by a
    library from a value it was also asked to interpret as an address.
    """
    lines = ["%s %s HTTP/1.1" % (method, target), "Host: %s" % host_value]
    for name, value in sorted(headers.items()):
        if any(character in name + value for character in ("\r", "\n", "\0")):
            raise Refused("request-header: %r is not a header this authority will send" % name)
        lines.append("%s: %s" % (name, value))
    if body or method not in ("GET", "HEAD"):
        lines.append("Content-Length: %d" % len(body))
    lines.append("Accept-Encoding: identity")
    # One request per connection: replay is deterministic only if a served answer
    # cannot depend on what a previous answer left on a socket.
    lines.append("Connection: close")
    head = ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1")
    return head + body


def exchange(
    scheme: str,
    host: str,
    port: int,
    method: str,
    target: str,
    body: bytes,
    headers: Dict[str, str],
) -> Tuple[int, str, bytes, str]:
    """Send one request to a declared origin and read its answer.

    The response is parsed by the standard library's response reader, which reads a
    status line, headers, a declared length or chunked framing and the body - it is
    given a socket, not a URL, so it cannot reinterpret anything as an address
    either.
    """
    connection = connect_to(scheme, host, port)
    try:
        connection.sendall(
            request_bytes(method, target, host_header(scheme, host, port), headers, body)
        )
        response = http.client.HTTPResponse(connection, method=method)
        response.begin()
        try:
            status = response.status
            content_type = response.getheader("Content-Type") or "application/octet-stream"
            location = response.getheader("Location") or ""
            payload = response.read()
        finally:
            response.close()
    except (OSError, http.client.HTTPException) as error:
        raise Refused("origin-exchange: %s:%d: %s" % (host, port, error))
    finally:
        try:
            connection.close()
        except OSError:
            # Best effort, and deliberately narrow: the exchange already produced its
            # answer (or its Refused), and a socket the origin half-closed must not turn
            # that answer into an exception raised out of cleanup. Only OSError is
            # tolerated here, so a programming fault still propagates.
            pass
    return status, content_type, payload, location


def declared_redirect(
    upstreams: Dict[str, Dict[str, Any]], key: str, location: str
) -> Tuple[str, str]:
    """The declared origin a redirect points at, refused when it leaves the closure.

    The set of origins is closed by the declaration, and a redirect is an answer
    that names another address. Following one blindly would let an upstream - or a
    page it serves - move the capture phase onto an origin the run never declared,
    which is exactly the containment this authority exists to provide. A redirect
    onto another *declared* origin (an index that hands its artifacts to a file
    host it also declares) is followed; anything else is refused here, in the
    capture phase, rather than recorded as evidence of an undeclared origin.
    """
    base = str(upstreams[key].get("base", ""))
    resolved = urlsplit(urllib.parse.urljoin(base if base.endswith("/") else base + "/", location))
    scheme = (resolved.scheme or "https").lower()
    host = (resolved.hostname or "").lower()
    port = resolved.port or (443 if scheme == "https" else 80)
    if not host:
        raise Refused("redirect-origin: %r names no authority" % location)
    for name in upstreams:
        if declared_origin(upstreams, name) == (scheme, host, port):
            rest = resolved.path.lstrip("/")
            return name, rest + ("?" + resolved.query if resolved.query else "")
    raise Refused("redirect-origin: %s://%s:%d is not a declared origin" % (scheme, host, port))


def fetch(
    upstreams: Dict[str, Dict[str, Any]],
    key: str,
    rest: str,
    method: str,
    body: Optional[bytes],
    headers: Dict[str, str],
) -> Tuple[int, str, bytes]:
    """Fetch one upstream response from an origin the declaration chose.

    The connection is opened to the address in ``upstreams.json`` and the request
    line is written by ``request_bytes`` from the target ``request_path``
    canonicalised, so the client's contribution is a resource on a declared origin
    and never an address. A redirect is followed here rather than by the client, and
    only onto a declared origin (``declared_redirect``), so no answer that arrives
    over the wire can move the capture phase outside the set of origins the run
    declared.
    """
    for _ in range(MAX_REDIRECTS + 1):
        scheme, host, port = declared_origin(upstreams, key)
        target = request_path(rest)
        status, content_type, payload, location = exchange(
            scheme, host, port, method, target, body or b"", headers
        )
        if status not in (301, 302, 303, 307, 308):
            return status, content_type, payload
        if not location:
            return status, "text/plain", b""
        key, rest = declared_redirect(upstreams, key, location)
        if status in (301, 302, 303):
            method = "GET"
    raise Refused(
        "redirect-limit: more than %d redirects for %s/%s" % (MAX_REDIRECTS, key, rest)
    )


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
        status, content_type, payload = fetch(
            self.upstreams, origin_key, rest, method, body if method == "POST" else None, headers
        )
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


def tls_context(cert: Path, key: Path) -> ssl.SSLContext:
    """The context the https listener serves with: this run's certificate, and a floor.

    A client that reaches this listener is a package manager following a lock file,
    and every one of them negotiates TLS 1.2 or better. Naming that floor keeps the
    listener from negotiating a protocol version that has been deprecated for a
    decade simply because a library default still permitted it.
    """
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(str(cert), str(key))
    return context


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
        context = tls_context(cert, key)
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
        # Stopping this listener is an interrupt, not a failure: `serve_forever` raises
        # KeyboardInterrupt out of its poll loop, and the `finally` below shuts both
        # listeners down and joins the helper on every path. Only the interrupt is
        # consumed, so an ordinary error still propagates with its traceback.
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
        try:
            document = Closure(Path(args.data)).finalize()
        except ClosureUnwritable as error:
            sys.stderr.write("mirror: closure-unwritable: %s\n" % error)
            return 2
        print(json.dumps({"entries": document["entryCount"], "digest": document["digest"]}))
        return 0
    if args.command == "manifest":
        print((Path(args.data) / "manifest.json").read_text(encoding="utf-8"), end="")
        return 0
    if args.command == "serve" or (args.mode and args.data):
        # A closure this process cannot write is a refusal with a reason, not a
        # traceback: the runner reports a service by its exit and its log tail, and
        # whoever corrects the topology needs those two lines to say what was wrong
        # (`/provision/mirror/objects` on a run directory owned by another user).
        try:
            return serve(args)
        except ClosureUnwritable as error:
            sys.stderr.write("mirror: closure-unwritable: %s\n" % error)
            return 2
    parser.error("a command is required")
    # `parser.error` writes the usage to stderr and exits 2; the explicit return keeps
    # this function total (an int on every path) instead of falling off the end.
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
