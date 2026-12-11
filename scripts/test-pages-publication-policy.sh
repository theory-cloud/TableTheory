#!/usr/bin/env bash
set -euo pipefail

# TTSEC2-M3-T2: durable Pages publication trust-boundary regression test.
#
# Fails if ANY workflow can deploy GitHub Pages while it is triggered by a
# `pull_request` event. Publication/deployment must stay reserved for the
# environment-policy-authorized publication refs (a `staging` branch push, or
# the release.yml tag / manual `workflow_dispatch` handoff); a pull request
# builds the same tree but must never publish.
#
# The checker evaluates each Pages-deploying job's effective eligibility over a
# matrix of synthetic GitHub event contexts, so a composite `if:` expression
# (`a && b || c`, nested parentheses, negations) cannot hide a pull_request
# deployment path. It is a source-controlled structural gate: it does not read
# or mutate hosted repository/environment settings and never contacts GitHub.
#
# The gate fails closed rather than guessing: a condition it cannot reduce to
# the modeled context properties (an unknown identifier, a function call, an
# unparseable token) is a finding, not a falsy value; a Pages deploy sink the
# structural walk cannot attribute to a job, and a deploying job no modeled
# event can reach, are findings too. The repository scan additionally asserts
# that it reviewed at least one deploy job, so a rename or reformat cannot turn
# the gate into a silent no-op.
#
# It also asserts the inverse (ordinary success control): the trusted
# `staging`/tag publication journey must remain eligible, and build-only
# (pull_request) runs must not share the publication concurrency queue.

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmpdirs=()

cleanup() {
  local tmpdir
  for tmpdir in ${tmpdirs[@]+"${tmpdirs[@]}"}; do
    rm -rf "${tmpdir}"
  done
}
trap cleanup EXIT

# run_checker WORKFLOWS_DIR -> prints findings, exit 0 when clean, 1 otherwise.
run_checker() {
  local workflows_dir="$1"
  # A fixture may carry its own declaration beside its workflows; otherwise the
  # repository's encoded authority applies.
  local declaration="${2:-}"
  if [[ -z "${declaration}" ]]; then
    if [[ -f "${workflows_dir}/publication-lanes.json" ]]; then
      declaration="${workflows_dir}/publication-lanes.json"
    elif [[ -f "${workflows_dir}/../publication-lanes.json" ]]; then
      declaration="${workflows_dir}/../publication-lanes.json"
    elif [[ -f "${repo_root}/.github/publication-lanes.json" ]]; then
      declaration="${repo_root}/.github/publication-lanes.json"
    fi
  fi
  python3 - "${workflows_dir}" "${declaration}" <<'PY'
import re
import sys
from pathlib import Path

# Synthetic event contexts. The first two are the trust-boundary cases that
# must never reach a Pages deploy; the rest are the trusted publication journey
# (the environment-policy-authorized `staging` push and release/tag dispatch
# handoff) plus a `main` push, which the environment policy refuses.
def _context(event, ref, ref_name, ref_type, base_ref=""):
    return {
        "github.event_name": event,
        "github.ref": ref,
        "github.ref_name": ref_name,
        "github.ref_type": ref_type,
        "github.base_ref": base_ref,
        "github.head_ref": "",
    }


CONTEXTS = [
    ("pull_request to staging", _context("pull_request", "refs/pull/11/merge", "11/merge", "branch", "staging")),
    ("pull_request to main", _context("pull_request", "refs/pull/12/merge", "12/merge", "branch", "main")),
    ("push to staging", _context("push", "refs/heads/staging", "staging", "branch")),
    ("push to main", _context("push", "refs/heads/main", "main", "branch")),
    ("push to feature branch", _context("push", "refs/heads/feature/docs", "feature/docs", "branch")),
    ("push to release tag", _context("push", "refs/tags/v9.9.9", "v9.9.9", "tag")),
    ("dispatch on main", _context("workflow_dispatch", "refs/heads/main", "main", "branch")),
    ("dispatch on staging", _context("workflow_dispatch", "refs/heads/staging", "staging", "branch")),
    ("dispatch on feature branch", _context("workflow_dispatch", "refs/heads/feature/docs", "feature/docs", "branch")),
    ("dispatch on release tag", _context("workflow_dispatch", "refs/tags/v9.9.9", "v9.9.9", "tag")),
]
# Candidate authorization, not publication authority: a pull request builds the
# tree and must never publish it.
UNSAFE_CONTEXTS = {"pull_request to staging", "pull_request to main"}

# Exactly the context properties the synthetic matrix models. A condition that
# reads any other property cannot be evaluated here, and an unknown property
# would look falsy while GitHub could evaluate it true on a staging push, so the
# gate fails closed instead of guessing.
MODELED_IDENTIFIERS = frozenset(CONTEXTS[0][1])

# Publication authority is declared, not inferred. Each lane names an event and a
# ref shape; a deploy job may publish for a context only when a lane matches it,
# and a lane marked required must stay reachable. Without a declaration the gate
# assumes the strictest policy: a release tag, pushed or dispatched.
DEFAULT_LANES = [
    {"id": "release-tag-push", "identity": "release", "event": "push", "ref": "refs/tags/v*", "required": True},
    {"id": "release-tag-dispatch", "identity": "release", "event": "workflow_dispatch", "ref": "refs/tags/v*", "required": True},
]
REQUIRED_PERMISSIONS = {"pages": "write", "id-token": "write"}
REQUIRED_ENVIRONMENT = "github-pages"


def load_declaration(path):
    if not path.is_file():
        return {
            "lanes": DEFAULT_LANES,
            "environment": REQUIRED_ENVIRONMENT,
            "requiredJobPermissions": REQUIRED_PERMISSIONS,
            "refusedEvents": ["pull_request", "pull_request_review"],
            "declared": False,
        }
    import json

    declaration = json.loads(path.read_text(encoding="utf-8"))
    lanes = declaration.get("lanes")
    if not isinstance(lanes, list) or not lanes:
        raise SystemExit(f"pages-publication-policy: FAIL ({path} declares no publication lanes)")
    for lane in lanes:
        for field in ("id", "event", "ref", "identity"):
            if not isinstance(lane.get(field), str) or not lane[field]:
                raise SystemExit(
                    f"pages-publication-policy: FAIL ({path} lane {lane!r} is missing {field})"
                )
    if not any(lane.get("required") for lane in lanes):
        raise SystemExit(
            f"pages-publication-policy: FAIL ({path} declares no required publication lane)")
    declaration["declared"] = True
    return declaration


def lane_matches(lane, name, ctx):
    if lane["event"] != ctx["github.event_name"]:
        return False
    pattern = lane["ref"]
    ref = ctx["github.ref"]
    if pattern.endswith("*"):
        return ref.startswith(pattern[:-1])
    return ref == pattern


def authorized_contexts(declaration):
    authorized = {}
    for name, ctx in CONTEXTS:
        for lane in declaration["lanes"]:
            if lane_matches(lane, name, ctx):
                authorized[name] = lane
                break
    return authorized


def required_contexts(declaration):
    required = {}
    for name, ctx in CONTEXTS:
        for lane in declaration["lanes"]:
            if lane.get("required") and lane_matches(lane, name, ctx):
                required[name] = lane
                break
    return required


class Unsupported(Exception):
    pass


def strip_comment(line: str) -> str:
    out = []
    quote = None
    for i, ch in enumerate(line):
        if quote:
            out.append(ch)
            if ch == quote:
                quote = None
        elif ch in "'\"":
            quote = ch
            out.append(ch)
        elif ch == "#" and (i == 0 or line[i - 1] in " \t"):
            break
        else:
            out.append(ch)
    return "".join(out).rstrip()


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def min_indent(lines, begin, end):
    """Indentation of the shallowest content line in lines[begin:end].

    YAML nesting depth is what matters here, not a fixed column. Deriving child
    indentation from the document itself keeps the gate working when a workflow
    is reformatted with a different but valid indent width, instead of silently
    reviewing zero jobs.
    """
    shallowest = None
    for i in range(begin, end):
        s = strip_comment(lines[i])
        if not s.strip():
            continue
        ind = indent_of(s)
        if shallowest is None or ind < shallowest:
            shallowest = ind
    return shallowest


def parse_top_level(lines):
    entries = []
    for i, raw in enumerate(lines):
        s = strip_comment(raw)
        if not s.strip():
            continue
        if indent_of(s) == 0:
            m = re.match(r"^([^:\s][^:]*):\s*(.*)$", s)
            if m and not s.lstrip().startswith("-"):
                entries.append((m.group(1).strip().strip("'\""), i, m.group(2)))
    result = {}
    for idx, (key, start, inline) in enumerate(entries):
        end = entries[idx + 1][1] if idx + 1 < len(entries) else len(lines)
        result.setdefault(key, (start, end, inline))
    return result


def parse_on(lines, start, end, inline):
    triggers = {}
    if inline.strip():
        value = inline.strip()
        if value.startswith("[") and value.endswith("]"):
            for item in value[1:-1].split(","):
                item = item.strip().strip("'\"")
                if item:
                    triggers[item] = {}
        else:
            triggers[value.strip("'\"")] = {}
        return triggers

    event_indent = min_indent(lines, start + 1, end)
    if event_indent is None:
        return triggers

    current = None
    sub = {}
    last_key = None
    for i in range(start + 1, end):
        s = strip_comment(lines[i])
        if not s.strip():
            continue
        ind = indent_of(s)
        if ind == event_indent:
            if current is not None:
                triggers[current] = sub
            m = re.match(r"^\s*([^\s:#][^:]*):\s*(.*)$", s)
            current = m.group(1).strip().strip("'\"") if m else None
            sub = {}
            last_key = None
        elif ind > event_indent and current is not None:
            stripped = s.strip()
            if stripped.startswith("-") and last_key:
                sub[last_key].append(stripped[1:].strip().strip("'\""))
                continue
            m = re.match(r"^\s*([^\s:#][^:]*):\s*(.*)$", s)
            if m:
                last_key = m.group(1).strip()
                sub[last_key] = [m.group(2)] if m.group(2) else []
    if current is not None:
        triggers[current] = sub
    return triggers


def scalar_list(values):
    if not values:
        return None
    items = []
    first = values[0].strip()
    if first.startswith("[") and first.endswith("]"):
        for item in first[1:-1].split(","):
            item = item.strip().strip("'\"")
            if item:
                items.append(item)
        return items
    if first:
        items.append(first.strip("'\""))
    for extra in values[1:]:
        extra = extra.strip()
        if extra:
            items.append(extra.strip("'\""))
    return items


def triggered(triggers, event_name, ref, base_ref):
    if event_name == "workflow_dispatch":
        return "workflow_dispatch" in triggers
    if event_name == "push":
        if "push" not in triggers:
            return False
        branch = ref.split("refs/heads/", 1)[1] if ref.startswith("refs/heads/") else ""
        allow = scalar_list(triggers["push"].get("branches"))
        deny = scalar_list(triggers["push"].get("branches-ignore"))
        if deny and branch in deny:
            return False
        if allow is not None and branch not in allow:
            return False
        return True
    if event_name == "pull_request":
        if "pull_request" not in triggers:
            return False
        allow = scalar_list(triggers["pull_request"].get("branches"))
        deny = scalar_list(triggers["pull_request"].get("branches-ignore"))
        if deny and base_ref in deny:
            return False
        if allow is not None and base_ref not in allow:
            return False
        return True
    return False


def parse_jobs(lines, start, end):
    jobs = []
    current = None
    job_start = None
    job_indent = min_indent(lines, start + 1, end)
    if job_indent is None:
        return jobs
    for i in range(start + 1, end):
        s = strip_comment(lines[i])
        if not s.strip():
            continue
        if indent_of(s) == job_indent:
            m = re.match(r"^\s*([^\s:#][^:]*):\s*$", s)
            if m:
                if current is not None:
                    jobs.append((current, job_start, i))
                current = m.group(1).strip()
                job_start = i
    if current is not None:
        jobs.append((current, job_start, end))
    return jobs


def job_body(lines, start, end):
    return lines[start:end]


def job_deploys_pages(body_text):
    return re.search(r"uses:\s*actions/deploy-pages@", body_text) is not None


def page_deploy_sinks(lines):
    """Lines carrying a Pages deploy sink, independent of YAML shape.

    Used as a vacuity guard: a sink the structural walk did not attribute to a
    reviewed deploy job means the gate could not read the document's shape and
    must fail closed rather than report a clean scan.
    """
    return sum(1 for raw in lines if "actions/deploy-pages@" in strip_comment(raw))


def job_if_value(body):
    prop_indent = min_indent(body, 1, len(body))
    if prop_indent is None:
        return None
    for line in body:
        s = strip_comment(line)
        if indent_of(s) == prop_indent:
            m = re.match(r"^\s*if:\s*(.*)$", s)
            if m:
                return m.group(1).strip()
    return None


def concurrency_group(lines, block):
    start, end, inline = block
    if inline.strip():
        return inline.strip()
    group_indent = min_indent(lines, start + 1, end)
    if group_indent is None:
        return None
    for i in range(start + 1, end):
        s = strip_comment(lines[i])
        if indent_of(s) != group_indent:
            continue
        m = re.match(r"^\s*group:\s*(.*)$", s)
        if m:
            return m.group(1).strip()
    return None


def unwrap(expr):
    expr = expr.strip()
    if expr.startswith("${{") and expr.endswith("}}"):
        expr = expr[3:-2].strip()
    return expr


def tokenize(expr):
    tokens = []
    i = 0
    while i < len(expr):
        c = expr[i]
        if c.isspace():
            i += 1
            continue
        two = expr[i:i + 2]
        if two in ("==", "!=", "&&", "||"):
            tokens.append(("op", two))
            i += 2
            continue
        if c == "!":
            tokens.append(("op", "!"))
            i += 1
            continue
        if c in "()":
            tokens.append(("op", c))
            i += 1
            continue
        if c in "'\"":
            j = expr.find(c, i + 1)
            if j == -1:
                raise Unsupported("unterminated string literal")
            tokens.append(("str", expr[i + 1:j]))
            i = j + 1
            continue
        m = re.match(r"[A-Za-z_][A-Za-z0-9_.]*", expr[i:])
        if m:
            tokens.append(("ident", m.group(0)))
            i += len(m.group(0))
            continue
        raise Unsupported(f"unsupported token {c!r}")
    return tokens


def truthy(value):
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        return value != ""
    return bool(value)


class Parser:
    def __init__(self, tokens, ctx):
        self.tokens = tokens
        self.ctx = ctx
        self.i = 0

    def peek(self):
        return self.tokens[self.i] if self.i < len(self.tokens) else None

    def advance(self):
        tok = self.peek()
        self.i += 1
        return tok

    def parse(self):
        value = self.parse_or()
        if self.i != len(self.tokens):
            raise Unsupported("trailing tokens")
        return value

    def parse_or(self):
        value = self.parse_and()
        while self.peek() == ("op", "||"):
            self.advance()
            rhs = self.parse_and()
            value = value if truthy(value) else rhs
        return value

    def parse_and(self):
        value = self.parse_unary()
        while self.peek() == ("op", "&&"):
            self.advance()
            rhs = self.parse_unary()
            value = rhs if truthy(value) else value
        return value

    def parse_unary(self):
        if self.peek() == ("op", "!"):
            self.advance()
            return not truthy(self.parse_unary())
        return self.parse_cmp()

    def parse_cmp(self):
        value = self.parse_primary()
        nxt = self.peek()
        if nxt and nxt[0] == "op" and nxt[1] in ("==", "!="):
            op = self.advance()[1]
            rhs = self.parse_primary()
            return (value == rhs) if op == "==" else (value != rhs)
        return value

    def parse_primary(self):
        tok = self.advance()
        if tok is None:
            raise Unsupported("unexpected end of expression")
        kind, val = tok
        if kind == "op" and val == "(":
            value = self.parse_or()
            if self.advance() != ("op", ")"):
                raise Unsupported("missing closing parenthesis")
            return value
        if kind == "str":
            return val
        if kind == "ident":
            if self.peek() == ("op", "("):
                raise Unsupported(f"function call {val}(...) is not analyzable")
            if val not in MODELED_IDENTIFIERS:
                raise Unsupported(
                    f"context property {val!r} is not modeled by this gate, so it could "
                    "evaluate true on a staging or pull request run"
                )
            return self.ctx[val]
        raise Unsupported(f"unexpected token {kind}:{val}")


def eval_expr(expr, ctx):
    expr = unwrap(expr)
    if not expr:
        raise Unsupported("empty expression")
    return Parser(tokenize(expr), ctx).parse()


def eval_concurrency_group(expr, ctx):
    """Resolve a concurrency group the way GitHub does.

    A bare value is a literal string, not an expression; only a single `${{ }}`
    wrapper is evaluated. A group that mixes literal text with expressions is
    not reducible here, so it fails closed.
    """
    raw = expr.strip()
    if "${{" not in raw:
        return raw
    if raw.startswith("${{") and raw.endswith("}}"):
        return str(eval_expr(raw, ctx))
    raise Unsupported("concurrency group mixes literal text with expressions")


def job_environment(body):
    prop_indent = min_indent(body, 1, len(body))
    if prop_indent is None:
        return None
    for index, line in enumerate(body):
        s = strip_comment(line)
        if indent_of(s) != prop_indent:
            continue
        m = re.match(r"^\s*environment:\s*(.*)$", s)
        if not m:
            continue
        value = m.group(1).strip()
        if value and not value.startswith("{"):
            return value.strip("'\"")
        if value.startswith("{"):
            inner = re.match(r"^\{\s*name:\s*([^,}]+)", value)
            return inner.group(1).strip().strip("'\"") if inner else None
        # block form: environment:\n  name: github-pages
        for child in body[index + 1 :]:
            child_text = strip_comment(child)
            if not child_text.strip():
                continue
            if indent_of(child_text) <= prop_indent:
                break
            name = re.match(r"^\s*name:\s*(.+)$", child_text)
            if name:
                return name.group(1).strip().strip("'\"")
        return None
    return None


def job_permissions(body):
    """Permissions declared at job level (or inherited from the workflow)."""
    prop_indent = min_indent(body, 1, len(body))
    declared = {}
    if prop_indent is None:
        return declared
    inside = False
    for line in body:
        s = strip_comment(line)
        if not s.strip():
            continue
        current = indent_of(s)
        if current == prop_indent:
            inside = bool(re.match(r"^\s*permissions:\s*$", s))
            if re.match(r"^\s*permissions:\s*\{", s):
                for pair in s.split("{", 1)[1].rstrip("}").split(","):
                    key, _, value = pair.partition(":")
                    if key.strip():
                        declared[key.strip()] = value.strip()
            continue
        if inside and current > prop_indent:
            m = re.match(r"^\s*([A-Za-z-]+):\s*(.+)$", s)
            if m:
                declared[m.group(1)] = m.group(2).strip()
    return declared


def ref_binding_present(condition):
    return bool(condition) and ("github.ref" in condition or "github.ref_type" in condition)


def check_workflows(root: Path, declaration):
    problems = []
    deploy_jobs = 0
    files = sorted(list(root.rglob("*.yml")) + list(root.rglob("*.yaml")))
    if not files:
        problems.append(f"{root}: no workflow files found")
        return problems, deploy_jobs

    authorized = authorized_contexts(declaration)
    required = required_contexts(declaration)
    environment = declaration.get("environment") or REQUIRED_ENVIRONMENT
    permissions = declaration.get("requiredJobPermissions") or REQUIRED_PERMISSIONS
    declared_dispatch_lane = any(
        lane["event"] == "workflow_dispatch" for lane in declaration["lanes"]
    )
    enforce_identity = bool(declaration.get("declared"))

    for path in files:
        lines = path.read_text(encoding="utf-8").splitlines()
        top = parse_top_level(lines)
        triggers = {}
        if "on" in top:
            start, end, inline = top["on"]
            triggers = parse_on(lines, start, end, inline)

        file_deploy_jobs = 0
        if "jobs" in top:
            job_start, job_end, _ = top["jobs"]
            group_expr = concurrency_group(lines, top["concurrency"]) if "concurrency" in top else None

            for job_id, jstart, jend in parse_jobs(lines, job_start, job_end):
                body = job_body(lines, jstart, jend)
                if not job_deploys_pages("\n".join(body)):
                    continue
                file_deploy_jobs += 1
                deploy_jobs += 1
                condition = job_if_value(body)

                reachable = [
                    name
                    for name, ctx in CONTEXTS
                    if triggered(triggers, ctx["github.event_name"], ctx["github.ref"], ctx["github.base_ref"])
                ]
                if not reachable:
                    problems.append(
                        f"{path}: deploy job {job_id!r} is not reachable from any modeled trigger context, "
                        "so this gate cannot confirm it can never publish from staging or a pull request"
                    )
                    continue

                eligible = {}
                for name, ctx in CONTEXTS:
                    if name not in reachable:
                        continue
                    try:
                        eligible[name] = True if condition is None else truthy(eval_expr(condition, ctx))
                    except Unsupported as exc:
                        problems.append(
                            f"{path}: deploy job {job_id!r} has a condition this gate cannot analyze "
                            f"({exc}); publication authority must be expressible over event, ref, "
                            "ref_type and branch"
                        )

                publishing = sorted(name for name, value in eligible.items() if value)
                for name in publishing:
                    lane = authorized.get(name)
                    if name in UNSAFE_CONTEXTS:
                        problems.append(
                            f"{path}: deploy job {job_id!r} can publish Pages for the {name!r} context "
                            f"(condition: {condition!r})"
                        )
                    elif lane is None:
                        problems.append(
                            f"{path}: deploy job {job_id!r} publishes for the {name!r} context, which no "
                            f"publication lane declares (condition: {condition!r})"
                        )
                for name in required:
                    if name in eligible and not eligible[name]:
                        problems.append(
                            f"{path}: deploy job {job_id!r} no longer publishes for the required "
                            f"{name!r} lane (condition: {condition!r})"
                        )

                # A dispatch ref is chosen by the caller, so authority for a
                # dispatch must come from a declared dispatch lane - a ref shape -
                # and not from the event alone. This is the tagless-dispatch
                # publication path: the deploy job is reachable for dispatches,
                # but no declared dispatch ref can justify publishing.
                dispatch_eligible = [name for name in publishing if name.startswith("dispatch")]
                dispatch_authorized = [name for name in dispatch_eligible if name in authorized]
                if declared_dispatch_lane and dispatch_eligible and not dispatch_authorized:
                    problems.append(
                        f"{path}: deploy job {job_id!r} publishes on a workflow_dispatch without reaching "
                        f"a declared dispatch ref, so a caller-chosen branch could publish "
                        f"(condition: {condition!r})"
                    )
                if declared_dispatch_lane and dispatch_eligible and not ref_binding_present(condition):
                    problems.append(
                        f"{path}: deploy job {job_id!r} can publish on a workflow_dispatch without "
                        f"inspecting github.ref/github.ref_type (condition: {condition!r})"
                    )

                if not publishing:
                    problems.append(
                        f"{path}: deploy job {job_id!r} publishes for no modeled context, so no "
                        f"publication lane is reachable (condition: {condition!r})"
                    )

                # Publication identity: the environment that carries the hosted
                # protection, and the permissions the deploy action needs, must
                # both be declared by the deploying job itself. Enforced where a
                # declaration names them, which is the repository run; a fixture
                # without a declaration isolates the authority logic instead.
                if not enforce_identity:
                    job_env = environment
                else:
                    job_env = job_environment(body)
                if enforce_identity and job_env != environment:
                    problems.append(
                        f"{path}: deploy job {job_id!r} does not declare environment: {environment} "
                        f"(found {job_env!r}), so no hosted protection governs the publication"
                    )
                declared_permissions = job_permissions(body) if enforce_identity else dict(permissions)
                for name, value in permissions.items():
                    if declared_permissions.get(name) != value:
                        problems.append(
                            f"{path}: deploy job {job_id!r} does not declare {name}: {value}, which the "
                            "publication lane requires"
                        )

                if group_expr is not None:
                    build_ctxs = [
                        (name, ctx) for name, ctx in CONTEXTS if name in UNSAFE_CONTEXTS and name in reachable
                    ]
                    pub_ctxs = [
                        (name, ctx) for name, ctx in CONTEXTS if name in publishing
                    ]
                    if build_ctxs and pub_ctxs:
                        try:
                            groups = {
                                (name, str(eval_concurrency_group(group_expr, ctx)))
                                for name, ctx in build_ctxs + pub_ctxs
                            }
                        except Unsupported as exc:
                            problems.append(
                                f"{path}: concurrency group this gate cannot analyze ({exc}); "
                                "build-only runs must use a group distinct from publication"
                            )
                        else:
                            build_groups = {g for name, g in groups if name in UNSAFE_CONTEXTS}
                            pub_groups = {g for name, g in groups if name in publishing}
                            shared = build_groups & pub_groups
                            if shared:
                                problems.append(
                                    f"{path}: build-only runs share concurrency group "
                                    f"{', '.join(sorted(shared)) or '<empty>'} with publication runs; a "
                                    "build-only update could replace a pending publication"
                                )

        sinks = page_deploy_sinks(lines)
        if sinks > file_deploy_jobs:
            problems.append(
                f"{path}: contains {sinks} Pages deploy sink(s) but this gate attributed only "
                f"{file_deploy_jobs} to a reviewed job; unsupported YAML shape or indentation"
            )

    return problems, deploy_jobs


def main():
    root = Path(sys.argv[1])
    requested = sys.argv[2] if len(sys.argv) > 2 else ""
    # "-" means "fixture scope": a declaration beside the fixture's workflows
    # applies if it has one, otherwise the built-in strict default does. Either
    # way a fixture never inherits the repository's own lanes.
    if requested == "-":
        declaration_path = root / "publication-lanes.json"
    else:
        declaration_path = Path(requested)
    declaration = load_declaration(declaration_path)
    problems, deploy_jobs = check_workflows(root, declaration)
    if problems:
        for problem in problems:
            print(f"pages-publication-policy: FAIL ({problem})")
        raise SystemExit(1)
    identity = ", ".join(sorted({lane["identity"] for lane in declaration["lanes"]}))
    declared = "declared" if declaration.get("declared") else "default strict"
    print(
        f"pages-publication-policy: clean ({deploy_jobs} deploy job(s) reviewed in {root}; "
        f"{declared} lanes, identities: {identity})"
    )


if __name__ == "__main__":
    main()
PY
}

expect_accept() {
  local dir="$1"
  local context="$2"
  local output
  if ! output="$(run_checker "${dir}" "-" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "pages-publication-policy: ${context}: expected the checker to pass"
    exit 1
  fi
}

expect_reject() {
  local dir="$1"
  local needle="$2"
  local context="$3"
  local output
  if output="$(run_checker "${dir}" "-" 2>&1)"; then
    printf '%s\n' "${output}"
    echo "pages-publication-policy: ${context}: expected the checker to fail"
    exit 1
  fi
  if ! grep -Fq -- "${needle}" <<<"${output}"; then
    printf '%s\n' "${output}"
    echo "pages-publication-policy: ${context}: expected failure to mention: ${needle}"
    exit 1
  fi
}

# 1. The real workflows must pass: no Pages deploy is reachable from staging or
#    pull_request, the main/tag publication journey is retained, and build-only
#    runs use a concurrency group distinct from publication. The scan must also
#    be non-vacuous: it has to have reviewed at least one deploy job, or a
#    rename/reformat could reduce this gate to a no-op that still prints clean.
repo_output=""
if ! repo_output="$(run_checker "${repo_root}/.github/workflows" 2>&1)"; then
  printf '%s\n' "${repo_output}"
  echo "pages-publication-policy: repository workflows: expected the checker to pass"
  exit 1
fi
if ! grep -Eq 'clean \(([1-9][0-9]*) deploy job\(s\) reviewed' <<<"${repo_output}"; then
  printf '%s\n' "${repo_output}"
  echo "pages-publication-policy: repository workflows: the scan reviewed no Pages deploy job, so the gate would pass vacuously"
  exit 1
fi

# 2. Pull request trigger + an unguarded deploy job.
pr_fixture="$(mktemp -d)"
tmpdirs+=("${pr_fixture}")
cat >"${pr_fixture}/pr-deploy.yml" <<'YAML'
name: pr-pages
on:
  pull_request:
    branches: [staging]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/upload-pages-artifact@0000000000000000000000000000000000000000
  deploy:
    needs: build
    runs-on: ubuntu-latest
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${pr_fixture}" "can publish Pages" "pull_request deploy job"

# 3. Composite condition that admits a pull_request deploy alongside the
#    trusted publication paths.
composite_fixture="$(mktemp -d)"
tmpdirs+=("${composite_fixture}")
cat >"${composite_fixture}/composite.yml" <<'YAML'
name: composite-pages
on:
  pull_request:
    branches: [staging]
  workflow_dispatch:
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: (github.event_name == 'pull_request' && (github.base_ref == 'staging' || github.base_ref == 'main')) || github.event_name == 'workflow_dispatch'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${composite_fixture}" "'pull_request to staging'" "composite pull_request deploy condition"

# 4. Negated guard that still admits a pull_request deploy.
negated_fixture="$(mktemp -d)"
tmpdirs+=("${negated_fixture}")
cat >"${negated_fixture}/negated.yml" <<'YAML'
name: negated-pages
on:
  pull_request:
    branches: [staging]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: github.event_name != 'push'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${negated_fixture}" "'pull_request to staging'" "negated pull_request deploy condition"

# 5. A deploy condition that cannot be reduced to the supported guard shape
#    fails closed instead of silently passing.
opaque_fixture="$(mktemp -d)"
tmpdirs+=("${opaque_fixture}")
cat >"${opaque_fixture}/opaque.yml" <<'YAML'
name: opaque-pages
on:
  push:
    branches: [main]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: contains(github.ref, 'main')
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${opaque_fixture}" "cannot analyze" "opaque deploy condition"

# 6. Publication runs sharing a concurrency group with build-only runs.
shared_group_fixture="$(mktemp -d)"
tmpdirs+=("${shared_group_fixture}")
cat >"${shared_group_fixture}/shared-group.yml" <<'YAML'
name: shared-group-pages
on:
  push:
    branches: [main]
  pull_request:
    branches: [staging]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  deploy:
    needs: build
    runs-on: ubuntu-latest
    if: (github.event_name == 'push' && github.ref == 'refs/heads/main') || github.event_name == 'workflow_dispatch'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${shared_group_fixture}" "share concurrency group" "shared publication concurrency group"

# 7. A guard that never publishes is rejected: a deploy job that publishes for no
#    modeled context means the publication lane is unreachable.
dead_fixture="$(mktemp -d)"
tmpdirs+=("${dead_fixture}")
cat >"${dead_fixture}/dead.yml" <<'YAML'
name: dead-pages
on:
  push:
    branches: [main]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: github.ref == 'refs/heads/premain'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${dead_fixture}" "publishes for no modeled context" "over-restrictive deploy condition"

# 8. The declared integration lane is accepted (ordinary success control): a
#    staging push publishes, and that is an explicit, reviewed decision recorded
#    in .github/publication-lanes.json rather than an inference from reachability.
main_only_fixture="$(mktemp -d)"
tmpdirs+=("${main_only_fixture}")
cat >"${main_only_fixture}/main-only.yml" <<'YAML'
name: integration-pages
on:
  push:
    branches: [staging]
concurrency:
  group: ${{ github.event_name == 'pull_request' && github.ref || 'pages' }}
  cancel-in-progress: false
jobs:
  build:
    runs-on: ubuntu-latest
    if: (github.event_name == 'push' && github.ref == 'refs/heads/main') || github.event_name == 'workflow_dispatch' || github.event_name == 'pull_request'
    steps:
      - run: echo build
  deploy:
    needs: build
    runs-on: ubuntu-latest
    environment: github-pages
    permissions:
      contents: read
      pages: write
      id-token: write
    if: github.event_name == 'push' && github.ref == 'refs/heads/staging'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
cat >"${main_only_fixture}/publication-lanes.json" <<'JSON'
{
  "environment": "github-pages",
  "requiredJobPermissions": {"pages": "write", "id-token": "write"},
  "lanes": [
    {"id": "integration-staging-push", "identity": "integration", "event": "push", "ref": "refs/heads/staging", "required": true}
  ]
}
JSON
expect_accept "${main_only_fixture}" "integration staging-push publication fixture"

# 8a. The same fixture without the environment: declared identity is enforced.
identity_fixture="$(mktemp -d)"
tmpdirs+=("${identity_fixture}")
cp "${main_only_fixture}/publication-lanes.json" "${identity_fixture}/publication-lanes.json"
cat >"${identity_fixture}/no-environment.yml" <<'YAML'
name: no-environment-pages
on:
  push:
    branches: [staging]
jobs:
  deploy:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pages: write
      id-token: write
    if: github.event_name == 'push' && github.ref == 'refs/heads/staging'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${identity_fixture}" "does not declare environment: github-pages" "deploy job without the publication environment"

# 8b. Declared identity also requires the permissions the deploy action needs.
permission_fixture="$(mktemp -d)"
tmpdirs+=("${permission_fixture}")
cp "${main_only_fixture}/publication-lanes.json" "${permission_fixture}/publication-lanes.json"
cat >"${permission_fixture}/no-permissions.yml" <<'YAML'
name: no-permissions-pages
on:
  push:
    branches: [staging]
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: github-pages
    permissions:
      contents: read
    if: github.event_name == 'push' && github.ref == 'refs/heads/staging'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${permission_fixture}" "does not declare pages: write" "deploy job without the publication permissions"

# 8c. THE ROW: the pre-fix deploy guard published on any workflow_dispatch, so a
#     caller could dispatch a branch and publish it. Under the declared lanes the
#     same guard is refused twice over: the dispatched branch is not a declared
#     ref, and the guard never inspects the ref it is authorizing.
any_dispatch_fixture="$(mktemp -d)"
tmpdirs+=("${any_dispatch_fixture}")
cp "${repo_root}/.github/publication-lanes.json" "${any_dispatch_fixture}/publication-lanes.json"
cat >"${any_dispatch_fixture}/any-dispatch.yml" <<'YAML'
name: any-dispatch-pages
on:
  push:
    branches: [staging]
  workflow_dispatch:
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: github-pages
    permissions:
      contents: read
      pages: write
      id-token: write
    if: (github.event_name == 'push' && github.ref == 'refs/heads/staging') || github.event_name == 'workflow_dispatch'
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${any_dispatch_fixture}" "'dispatch on staging' context, which no publication lane declares" "tagless branch dispatch publication"

# 8d. The ref-bound dispatch guard is accepted: a stable tag dispatch is a
#     declared lane, and the guard re-checks the ref itself.
tag_dispatch_fixture="$(mktemp -d)"
tmpdirs+=("${tag_dispatch_fixture}")
cp "${repo_root}/.github/publication-lanes.json" "${tag_dispatch_fixture}/publication-lanes.json"
cat >"${tag_dispatch_fixture}/tag-dispatch.yml" <<'YAML'
name: tag-dispatch-pages
on:
  push:
    branches: [staging]
  workflow_dispatch:
jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: github-pages
    permissions:
      contents: read
      pages: write
      id-token: write
    if: (github.event_name == 'push' && github.ref == 'refs/heads/staging') || (github.event_name == 'workflow_dispatch' && github.ref_type == 'tag')
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_accept "${tag_dispatch_fixture}" "ref-bound release-tag dispatch publication fixture"

# 9. An unknown context property in a deploy guard. GitHub could evaluate
#    `github.repository_owner != ''` as true on a staging push; a gate that
#    resolves every unmodeled identifier to the empty string would call that
#    condition false and report a clean scan, so it must fail closed instead.
unknown_ident_fixture="$(mktemp -d)"
tmpdirs+=("${unknown_ident_fixture}")
cat >"${unknown_ident_fixture}/unknown-ident.yml" <<'YAML'
name: unknown-ident-pages
on:
  push:
    branches: [staging]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: github.repository_owner != ''
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${unknown_ident_fixture}" "cannot analyze" "unmodeled context property deploy condition"

# 10. A Pages deploy sink in a shape the structural walk cannot read (flow-style
#     jobs) must fail closed rather than pass as an unreviewed clean file.
flow_jobs_fixture="$(mktemp -d)"
tmpdirs+=("${flow_jobs_fixture}")
cat >"${flow_jobs_fixture}/flow-jobs.yml" <<'YAML'
name: flow-jobs-pages
on:
  push:
    branches: [staging]
jobs: {"deploy": {"runs-on": "ubuntu-latest", "steps": [{"uses": "actions/deploy-pages@0000000000000000000000000000000000000000"}]}}
YAML
expect_reject "${flow_jobs_fixture}" "unsupported YAML shape or indentation" "flow-style deploy job"

# 11. A deploy job no modeled event can reach is an unread trigger shape, not
#     evidence of main-only publication, so the gate fails closed.
unreachable_fixture="$(mktemp -d)"
tmpdirs+=("${unreachable_fixture}")
cat >"${unreachable_fixture}/schedule-only.yml" <<'YAML'
name: schedule-pages
on:
  schedule:
    - cron: "0 0 * * *"
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${unreachable_fixture}" "not reachable from any modeled trigger context" "unreachable deploy trigger"

# 12. The recognized shape at a wider, still-valid indent width must parse
#     correctly (positive indentation control) instead of degrading to a
#     vacuous clean scan.
wide_indent_fixture="$(mktemp -d)"
tmpdirs+=("${wide_indent_fixture}")
cat >"${wide_indent_fixture}/wide-indent.yml" <<'YAML'
name: wide-indent-pages
on:
    push:
        branches: [staging]
concurrency:
    group: ${{ github.event_name == 'pull_request' && github.ref || 'pages' }}
    cancel-in-progress: false
jobs:
    build:
        runs-on: ubuntu-latest
        if: (github.event_name == 'push' && github.ref == 'refs/heads/main') || github.event_name == 'workflow_dispatch' || github.event_name == 'pull_request'
        steps:
            - run: echo build
    deploy:
        needs: build
        runs-on: ubuntu-latest
        environment: github-pages
        permissions:
            contents: read
            pages: write
            id-token: write
        if: github.event_name == 'push' && github.ref == 'refs/heads/staging'
        steps:
            - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
cp "${main_only_fixture}/publication-lanes.json" "${wide_indent_fixture}/publication-lanes.json"
expect_accept "${wide_indent_fixture}" "wide-indentation integration fixture"

# 13. The same wide indentation must not blind the gate in the dangerous
#     direction: an unguarded deploy reachable from a pull request, hidden at a
#     different indent width, is still a finding (the pre-fix checker reviewed
#     zero jobs and reported clean).
wide_indent_pr_fixture="$(mktemp -d)"
tmpdirs+=("${wide_indent_pr_fixture}")
cat >"${wide_indent_pr_fixture}/wide-indent-pr.yml" <<'YAML'
name: wide-indent-pr-pages
on:
    pull_request:
        branches: [staging]
concurrency:
    group: pages
    cancel-in-progress: false
jobs:
    deploy:
        runs-on: ubuntu-latest
        steps:
            - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${wide_indent_pr_fixture}" "can publish Pages" "wide-indentation pull_request deploy"

# 14. An unmodeled context property fails closed on the trusted path too: a
#     main-only trigger does not make an unanalyzable deploy condition acceptable.
unknown_ident_main_fixture="$(mktemp -d)"
tmpdirs+=("${unknown_ident_main_fixture}")
cat >"${unknown_ident_main_fixture}/unknown-ident-main.yml" <<'YAML'
name: unknown-ident-main-pages
on:
  push:
    branches: [main]
concurrency:
  group: pages
  cancel-in-progress: false
jobs:
  deploy:
    runs-on: ubuntu-latest
    if: github.repository_owner != ''
    steps:
      - uses: actions/deploy-pages@0000000000000000000000000000000000000000
YAML
expect_reject "${unknown_ident_main_fixture}" "cannot analyze" "unmodeled context property on the publication path"

echo "pages-publication-policy: PASS"
