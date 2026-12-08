#!/usr/bin/env python3
"""Examples security lint — the four shared examples invariants.

The example trees are the reference curriculum: a pattern that ships there is a
pattern adopters copy. This checker enforces the four invariants the framework
wave agreed on, against any number of example roots:

  EXL-1  No unauthenticated mutation seam. Every route that mutates state is
         wrapped by an authorization gate, unless it is one of the documented
         public exchanges. A public mutation handler must also refuse
         authority-bearing request fields (plan, role, permissions, limits,
         ownership, billing, status): authority is a server decision, never a
         caller-supplied value.
  EXL-2  No public test seam. A shipped (non-test) example file may not read a
         test/debug/impersonation header and may not register a test/debug/seed
         route. Seams live in `_test.go` files, which this checker does not
         scan, or behind an explicitly reviewed allow-list entry.
  EXL-3  No middleware bypass. A middleware may not decide its own exemptions by
         comparing the request path to a literal; the decision must come from
         one shared allow-list helper. An HTTP entrypoint that serves a router
         must also apply a request-level rate limiter, so a public route is
         still counted and bounded.
  EXL-4  No hardcoded authorized guard. A function whose name promises an
         authorization answer may not answer `true` unconditionally.

Usage:
  scripts/examples/lint_examples.py [--root DIR]... [--suffix EXT] [--quiet]

Exit codes: 0 all four invariants hold; 1 at least one violation; 2 usage error.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

# Public mutation exchanges: the only routes allowed to mutate state without an
# authorization gate. Each entry carries the reason it is public.
PUBLIC_MUTATIONS: dict[tuple[str, str], str] = {
    ("POST", "/organizations"): "public signup: creates a free organization and its owner",
    ("POST", "/invitations/accept"): "public token exchange: the invitation token is the credential",
    ("POST", "/sessions"): "public credential exchange: email + password for a server-issued session",
}

# Field names that carry authority. A public mutation handler that accepts one
# must refuse it explicitly rather than honour it.
AUTHORITY_FIELDS = frozenset(
    {
        "plan",
        "tier",
        "role",
        "roles",
        "permissions",
        "limits",
        "status",
        "owner",
        "owner_id",
        "owner_role",
        "user_id",
        "org_id",
        "billing",
        "billing_info",
        "subscription_id",
        "verified",
    }
)

TEST_SEAM_HEADERS = re.compile(
    r"""Header\.Get\(\s*["'](?i:x-(?:test|debug|dev|internal|impersonat|sudo)[^"']*)["']""",
)
TEST_SEAM_ROUTES = re.compile(r"""(?i)["']/(?:[^"']*/)?(?:test|debug|dev-only|seed|impersonate|sudo)(?:/[^"']*)?["']""")

PATH_LITERAL_BRANCH = re.compile(r"r\.URL\.Path\s*==")
RATE_LIMIT_USE = re.compile(r"\.Use\(\s*[A-Za-z0-9_.]*[Rr]ate[Ll]imit")

# The one function allowed to decide which requests are public. The decision is
# reviewable there; everywhere else a path comparison is an ad-hoc exemption.
ALLOW_LIST_FUNCTIONS = frozenset(
    {"IsPublicRoute", "isPublicRoute", "publicRoutes", "isPublicExchange", "publicExchange", "isPublicRequest"}
)
ROUTER_BUILD = re.compile(r"\bNewRouter\(")


def _serves_shared_router(text: str) -> int:
    """Line number that serves the shared router, or 0.

    A definition (`func NewRouter`) and mux's own constructor are not
    entrypoints; `handlers.NewRouter(db)` and a bare `NewRouter(db)` call are.
    """
    for number, line in enumerate(text.splitlines(), start=1):
        if not ROUTER_BUILD.search(line):
            continue
        if line.lstrip().startswith("func NewRouter"):
            continue
        if "mux.NewRouter(" in line:
            continue
        return number
    return 0

ROUTE_REGISTRATION = re.compile(
    r"""\.HandleFunc\(\s*"([^"]+)"\s*,\s*([A-Za-z0-9_.]+)\s*\)\s*\.Methods\(([^)]*)\)""",
)
PROTECTED_HANDLER = re.compile(r"^(?:protected|require[A-Z][A-Za-z0-9_]*|[A-Za-z0-9_]+\.(?:protected|require[A-Z][A-Za-z0-9_]*))$")
MUTATING_METHODS = frozenset({"POST", "PUT", "PATCH", "DELETE"})

FUNC_START = re.compile(r"^func\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)\s*\(")
AUTH_GUARD_NAME = re.compile(r"(?i)(authoriz|allow|permit|can[A-Z_]|isallowed|checkauth|grant)")
JSON_TAG = re.compile(r'json:"([^",]+)')

RULE_TITLES = {
    "EXL-1": "unauthenticated mutation seam",
    "EXL-2": "public test seam",
    "EXL-3": "middleware bypass",
    "EXL-4": "hardcoded authorized guard",
}


@dataclass(frozen=True)
class Violation:
    rule: str
    path: str
    line: int
    message: str

    def render(self) -> str:
        return f"{self.rule} ({RULE_TITLES[self.rule]}) {self.path}:{self.line}: {self.message}"


def _iter_source_files(root: Path, suffix: str) -> list[Path]:
    files = [path for path in sorted(root.rglob(f"*{suffix}")) if path.is_file()]
    return [path for path in files if not path.name.endswith("_test.go")]


def _display(path: Path) -> str:
    return str(path)


def _function_bodies(text: str) -> list[tuple[str, int, str]]:
    """Return (name, start_line, body) for every top-level func in the file."""
    lines = text.splitlines()
    bodies: list[tuple[str, int, str]] = []
    index = 0
    while index < len(lines):
        match = FUNC_START.match(lines[index])
        if not match:
            index += 1
            continue
        name = match.group(1)
        start = index
        depth = 0
        collected: list[str] = []
        opened = False
        while index < len(lines):
            current = lines[index]
            collected.append(current)
            depth += current.count("{") - current.count("}")
            if "{" in current:
                opened = True
            if opened and depth <= 0:
                break
            index += 1
        bodies.append((name, start + 1, "\n".join(collected)))
        index += 1
    return bodies


def _strip_comments(body: str) -> str:
    without_block = re.sub(r"(?s)/\*.*?\*/", "", body)
    without_line = "\n".join(re.sub(r"//.*$", "", line) for line in without_block.splitlines())
    return "\n".join(line.strip() for line in without_line.splitlines() if line.strip())


def _braced_body(body: str) -> str:
    start = body.find("{")
    end = body.rfind("}")
    if start < 0 or end <= start:
        return ""
    return body[start + 1 : end]


def check_file(
    path: Path,
    text: str,
    bodies_by_name: dict[str, tuple[int, str]] | None = None,
) -> list[Violation]:
    violations: list[Violation] = []
    display = _display(path)
    lines = text.splitlines()

    # EXL-3: no ad-hoc path exemption. A path comparison is only legitimate
    # inside the single shared allow-list helper, where it is reviewable.
    function_bodies = _function_bodies(text)
    for number, line in enumerate(lines, start=1):
        if not PATH_LITERAL_BRANCH.search(line):
            continue
        owner_function = ""
        for name, start, body in function_bodies:
            end = start + body.count("\n")
            if start <= number <= end:
                owner_function = name
                break
        if owner_function in ALLOW_LIST_FUNCTIONS:
            continue
        violations.append(
            Violation(
                "EXL-3",
                display,
                number,
                "middleware decides its exemptions from a path literal; the decision must come "
                "from the single shared public-route allow-list so no route can be exempted ad hoc",
            )
        )

    # EXL-3: an entrypoint serving the router must apply a request-level limiter.
    router_line = _serves_shared_router(text)
    if router_line and not RATE_LIMIT_USE.search(text):
        line = router_line
        violations.append(
            Violation(
                "EXL-3",
                display,
                line,
                "an entrypoint that serves the shared router must also apply a request-level rate "
                "limiter, so public routes are bounded too",
            )
        )

    # EXL-2: no shipped test seam.
    for number, line in enumerate(lines, start=1):
        if TEST_SEAM_HEADERS.search(line):
            violations.append(
                Violation(
                    "EXL-2",
                    display,
                    number,
                    "a shipped file reads a test/debug header; a seam must live in a _test.go file "
                    "or behind a reviewed allow-list entry",
                )
            )
        if TEST_SEAM_ROUTES.search(line) and "HandleFunc" in line:
            violations.append(
                Violation(
                    "EXL-2",
                    display,
                    number,
                    "a shipped file registers a test/debug route; a seam must live in a _test.go "
                    "file or behind a reviewed allow-list entry",
                )
            )

    bodies = {name: (start, body) for name, start, body in function_bodies}
    if bodies_by_name:
        merged = dict(bodies_by_name)
        merged.update(bodies)
        bodies = merged

    # EXL-4: no unconditional authorization answer.
    for name, start, body in _function_bodies(text):
        stripped = _strip_comments(_braced_body(body))
        if not AUTH_GUARD_NAME.search(name):
            continue
        if stripped in {"return true", "return true;", "return (true)"}:
            violations.append(
                Violation(
                    "EXL-4",
                    display,
                    start,
                    f"authorization function {name} answers true unconditionally; an always-allowing "
                    "guard is a copyable bypass",
                )
            )

    # EXL-1: every mutation route is gated, or is a documented public exchange.
    for number, line in enumerate(lines, start=1):
        for match in ROUTE_REGISTRATION.finditer(line):
            route, handler, methods = match.group(1), match.group(2), match.group(3)
            parsed = {method.strip().strip('"') for method in methods.split(",") if method.strip()}
            if not parsed & MUTATING_METHODS:
                continue
            if PROTECTED_HANDLER.match(handler):
                continue
            method = sorted(parsed & MUTATING_METHODS)[0]
            if (method, route) in PUBLIC_MUTATIONS:
                violations.extend(_check_public_mutation(display, route, handler, bodies))
                continue
            violations.append(
                Violation(
                    "EXL-1",
                    display,
                    number,
                    f"{method} {route} reaches {handler} without an authorization gate; gate it or add "
                    "a reviewed PUBLIC_MUTATIONS entry with its reason",
                )
            )
    return violations


def _check_public_mutation(
    display: str,
    route: str,
    handler: str,
    bodies: dict[str, tuple[int, str]],
) -> list[Violation]:
    """A documented public mutation must still refuse authority-bearing fields."""
    name = handler.rsplit(".", 1)[-1]
    entry = bodies.get(name)
    if entry is None:
        return []
    start, body = entry
    fields: list[str] = []
    for tag in JSON_TAG.findall(body):
        field = tag.split(",")[0].strip()
        if field and field != "-" and field in AUTHORITY_FIELDS:
            fields.append(field)
    if not fields:
        return []
    if "http.StatusForbidden" in body:
        return []
    return [
        Violation(
            "EXL-1",
            display,
            start,
            f"public mutation {route} accepts authority-bearing field(s) {', '.join(sorted(set(fields)))} "
            "without refusing them; authority is a server decision",
        )
    ]


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--root", action="append", default=[], help="example root to scan (repeatable)")
    parser.add_argument("--suffix", default=".go", help="source suffix (default .go; fixtures use .go.fixture)")
    parser.add_argument("--quiet", action="store_true", help="print only the summary")
    args = parser.parse_args(argv)

    if not args.root:
        print("examples-lint: at least one --root is required", file=sys.stderr)
        return 2

    violations: list[Violation] = []
    scanned = 0
    sources: list[tuple[Path, str]] = []
    for raw_root in args.root:
        root = Path(raw_root)
        if not root.is_dir():
            print(f"examples-lint: {raw_root} is not a directory", file=sys.stderr)
            return 2
        for path in _iter_source_files(root, args.suffix):
            scanned += 1
            try:
                text = path.read_text(encoding="utf-8")
            except (OSError, UnicodeDecodeError) as exc:
                print(f"examples-lint: cannot read {path}: {exc}", file=sys.stderr)
                return 2
            sources.append((path, text))

    # A route table and its handlers usually live in different files, so the
    # handler bodies are resolved across every scanned file.
    bodies_by_name: dict[str, tuple[int, str]] = {}
    for _, text in sources:
        for name, start, body in _function_bodies(text):
            bodies_by_name.setdefault(name, (start, body))

    for path, text in sources:
        violations.extend(check_file(path, text, bodies_by_name))

    if not args.quiet:
        for violation in violations:
            print(violation.render())

    rules = sorted({violation.rule for violation in violations})
    print(
        f"examples-lint: files={scanned} violations={len(violations)} rules={','.join(rules) if rules else 'none'}"
    )
    return 1 if violations else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
