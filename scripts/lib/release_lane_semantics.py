#!/usr/bin/env python3
"""Decide whether a workflow job actually executes a required gate.

`verify-release-pr-check-lane.sh` used to decide this by searching the workflow
text for the gate's path. That passes a workflow whose job is a single `echo`
containing the words, and it passes a workflow whose every gate invocation has
been commented out behind `true # ...` (THE-3780 row 11).

This module answers the question the guard actually needs: *does this job run
this command, on a step that is reachable and enabled?* It models the workflow
with a strict, dependency-free parser over the subset of YAML that GitHub
workflows use here, and it fails closed on anything it cannot classify - a shape
it cannot analyze is never treated as compliant.

Usage (one question at a time, so a caller can report each failure precisely):

  release_lane_semantics.py executes  --workflow F --job J --script S [--arg A]
  release_lane_semantics.py references --workflow F --job J --needle TEXT
  release_lane_semantics.py admits-events --workflow F --job J --event E [--event E]
  release_lane_semantics.py trigger --workflow F --event E [--branch B]
  release_lane_semantics.py dispatch-input --workflow F --input I
  release_lane_semantics.py job-exists --workflow F --job J
  release_lane_semantics.py job-name --workflow F --job J

Exit 0 when the property holds, 1 when it does not, 2 when the workflow cannot
be analyzed at all. A refusal prints why on stderr.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

INDENT = "  "


class Unanalyzable(Exception):
    """The shape is outside what this analyzer models, so nothing is assumed."""


def strip_comment(line: str) -> str:
    """Remove a trailing comment, respecting quotes."""
    out: List[str] = []
    quote: Optional[str] = None
    for index, character in enumerate(line):
        if quote:
            out.append(character)
            if character == quote:
                quote = None
            continue
        if character in ("'", '"'):
            quote = character
            out.append(character)
            continue
        if character == "#" and (index == 0 or line[index - 1] in " \t"):
            break
        out.append(character)
    return "".join(out).rstrip()


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def split_key(line: str) -> Tuple[str, str]:
    """Split `key: value` outside quotes. Raises when there is no mapping colon."""
    quote: Optional[str] = None
    for index, character in enumerate(line):
        if quote:
            if character == quote:
                quote = None
            continue
        if character in ("'", '"'):
            quote = character
            continue
        if character == ":" and (index + 1 == len(line) or line[index + 1] in " \t"):
            return line[:index].strip(), line[index + 1 :].strip()
    raise Unanalyzable("not a mapping entry: %r" % line)


def unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def parse_inline_list(value: str) -> List[str]:
    value = value.strip()
    if not value.startswith("["):
        raise Unanalyzable("not an inline list: %r" % value)
    if not value.endswith("]"):
        raise Unanalyzable("unterminated inline list: %r" % value)
    inner = value[1:-1].strip()
    if not inner:
        return []
    return [unquote(item) for item in inner.split(",")]


def parse_inline_map(value: str) -> Dict[str, str]:
    value = value.strip()
    if not value.startswith("{") or not value.endswith("}"):
        raise Unanalyzable("not an inline mapping: %r" % value)
    inner = value[1:-1].strip()
    result: Dict[str, str] = {}
    if not inner:
        return result
    for item in inner.split(","):
        key, _, raw = item.partition(":")
        result[key.strip()] = unquote(raw.strip())
    return result


class Node:
    """A parsed block: either a mapping of key to value, or a list of items."""

    def __init__(self, mapping: bool) -> None:
        self.is_mapping = mapping
        self.map: Dict[str, Any] = {}
        self.list: List[Any] = []


def read_block_scalar(lines: List[Tuple[int, str]], start: int, parent_indent: int) -> Tuple[str, int]:
    """Collect the indented body of a `key: |` block scalar."""
    collected: List[str] = []
    index = start
    while index < len(lines):
        line_indent, raw = lines[index]
        if raw and line_indent <= parent_indent:
            break
        collected.append(raw)
        index += 1
    return "\n".join(collected), index


BLOCK_SCALARS = ("|", "|-", ">", ">-", "|+", ">+")


def parse_value(value: str, lines: List[Tuple[int, str]], index: int, child_indent: int) -> Tuple[Any, int]:
    """Parse a mapping value that starts on `index`'s line and return the next index."""
    if value in BLOCK_SCALARS:
        text, following = read_block_scalar(lines, index + 1, child_indent - 1)
        return text, following
    if value.startswith("["):
        return parse_inline_list(value), index + 1
    if value.startswith("{"):
        return parse_inline_map(value), index + 1
    if value:
        return unquote(value), index + 1
    if index + 1 < len(lines) and lines[index + 1][0] >= child_indent:
        child, following = parse_block(lines, index + 1, lines[index + 1][0])
        return child, following
    return "", index + 1


def parse_block(lines: List[Tuple[int, str]], start: int, indent: int) -> Tuple[Node, int]:
    """Parse the block at `indent` starting at `start`."""
    node: Optional[Node] = None
    index = start
    while index < len(lines):
        line_indent, raw = lines[index]
        if line_indent < indent:
            break
        if line_indent > indent:
            raise Unanalyzable("unexpected indentation at %r" % raw)
        if raw.startswith("- "):
            if node is not None and node.is_mapping:
                raise Unanalyzable("mixed list and mapping at %r" % raw)
            node = node or Node(False)
            body = raw[2:].strip()
            following = index + 1
            if not body:
                child, index = parse_block(lines, following, indent + 2)
                node.list.append(child)
                continue
            if ":" not in body or body.startswith(("[", "{")):
                value, _ = parse_value(body, [], following - 1, indent + 2)
                node.list.append(value)
                index = following
                continue
            item: Dict[str, Any] = {}
            key, value = split_key(body)
            item[key], index = parse_value(value, lines, following - 1, indent + 4)
            while index < len(lines) and lines[index][0] == indent + 2 and not lines[index][1].startswith("- "):
                key, value = split_key(lines[index][1])
                item[key], index = parse_value(value, lines, index, indent + 4)
            node.list.append(item)
            continue
        if node is not None and not node.is_mapping:
            raise Unanalyzable("mixed mapping and list at %r" % raw)
        node = node or Node(True)
        key, value = split_key(raw)
        node.map[key], index = parse_value(value, lines, index, indent + 2)
    return node or Node(True), index


def as_map(node: Any) -> Dict[str, Any]:
    if isinstance(node, Node):
        if not node.is_mapping:
            return {}
        return node.map
    return {}


def as_list(node: Any) -> List[Any]:
    if isinstance(node, Node):
        if node.is_mapping:
            return []
        return node.list
    return []


def load_workflow(path: Path) -> Dict[str, Any]:
    raw_lines = path.read_text(encoding="utf-8").splitlines()
    lines: List[Tuple[int, str]] = []
    for raw in raw_lines:
        if not raw.strip() or raw.lstrip().startswith("#"):
            continue
        if raw.strip() in ("---", "..."):
            continue
        if "\t" in raw[: len(raw) - len(raw.lstrip())]:
            raise Unanalyzable("tab indentation in %s" % path)
        lines.append((indent_of(raw), strip_comment(raw).lstrip()))
    if not lines:
        raise Unanalyzable("empty workflow %s" % path)
    document, _ = parse_block(lines, 0, 0)
    return as_map(document)


def job_node(workflow: Dict[str, Any], job: str) -> Dict[str, Any]:
    jobs = as_map(workflow.get("jobs"))
    if job not in jobs:
        raise KeyError(job)
    return as_map(jobs[job])


def steps_of(job: Dict[str, Any]) -> List[Dict[str, Any]]:
    return [item for item in as_list(job.get("steps")) if isinstance(item, dict)]


def join_continuations(body: str) -> List[str]:
    lines: List[str] = []
    pending = ""
    for raw in body.splitlines():
        stripped = raw.strip()
        if pending:
            stripped = pending + " " + stripped
            pending = ""
        if stripped.endswith("\\"):
            pending = stripped[:-1].rstrip()
            continue
        lines.append(stripped)
    if pending:
        lines.append(pending)
    return lines


SHELL_PREFIXES = {"bash", "sh", "zsh", "dash", "exec", "sudo", "time", "env"}
SHORT_CIRCUITS = ("|| true", "|| :", "|| exit 0", "; true", "&& true")


def executes_script(body: str, script: str) -> bool:
    return bool(executing_lines(body, script))


def step_enabled(step: Dict[str, Any]) -> bool:
    if str(step.get("continue-on-error", "")).strip().lower() == "true":
        return False
    condition = str(step.get("if", "")).strip()
    if condition in ("false", "${{ false }}"):
        return False
    return True


def executing_lines(body: str, script: str) -> List[str]:
    """Every line in a run body that invokes `script` as a command."""
    matched: List[str] = []
    for line in join_continuations(body):
        if not line or line.startswith("#"):
            continue
        if any(token in line for token in SHORT_CIRCUITS):
            continue
        tokens = re.split(r"\s+", line)
        while tokens and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", tokens[0]):
            tokens = tokens[1:]
        if not tokens:
            continue
        if tokens[0] in ("echo", "printf", "cat", "true", ":", "false"):
            continue
        index = 0
        if Path(tokens[0]).name in SHELL_PREFIXES:
            index = 1
            while index < len(tokens) and tokens[index].startswith("-"):
                index += 1
            if index < len(tokens) and tokens[index] == "-c":
                continue
        if index >= len(tokens):
            continue
        candidate = tokens[index].strip("'\"")
        if Path(candidate).name == Path(script).name or (
            candidate.endswith(script) and "/" in candidate
        ):
            matched.append(line)
    return matched


def job_executes(job: Dict[str, Any], script: str, required_args: List[str]) -> bool:
    for step in steps_of(job):
        if not step_enabled(step):
            continue
        body = step.get("run")
        if not isinstance(body, str):
            continue
        for line in executing_lines(body, script):
            if all(argument in line for argument in required_args):
                return True
    return False


def job_references(job: Dict[str, Any], needle: str) -> bool:
    for step in steps_of(job):
        if not step_enabled(step):
            continue
        body = step.get("run")
        if isinstance(body, str) and any(
            needle in line for line in join_continuations(body) if not line.startswith("#")
        ):
            return True
    return False


def triggers(workflow: Dict[str, Any]) -> Dict[str, Any]:
    node = workflow.get("on", workflow.get(True, None))  # parse of `on:` may land under key "on"
    mapping = as_map(node)
    if mapping:
        return mapping
    listed = as_list(node)
    if listed:
        return {str(item): {} for item in listed}
    if isinstance(node, str) and node:
        return {node: {}}
    raise Unanalyzable("no modelable on: block")


def admits_events(job: Dict[str, Any], events: List[str]) -> Tuple[bool, str]:
    condition = str(job.get("if", "")).strip()
    if not condition:
        return True, "no job condition"
    if "github.event_name" not in condition:
        return True, "condition does not select on the event"
    mentioned = [event for event in events if event in condition]
    if not mentioned:
        return False, "condition selects on github.event_name but names none of %s" % (events,)
    for event in events:
        if event not in condition:
            return False, "condition excludes %s" % event
    return True, "condition admits %s" % (events,)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("check")
    parser.add_argument("--workflow", required=True)
    parser.add_argument("--job")
    parser.add_argument("--script")
    parser.add_argument("--arg", action="append", default=[])
    parser.add_argument("--needle")
    parser.add_argument("--event", action="append", default=[])
    parser.add_argument("--branch")
    parser.add_argument("--input")
    args = parser.parse_args(argv)

    try:
        workflow = load_workflow(Path(args.workflow))
    except (OSError, Unanalyzable) as error:
        print("unanalyzable: %s" % error, file=sys.stderr)
        return 2

    try:
        if args.check == "job-exists":
            job_node(workflow, args.job or "")
            return 0
        if args.check == "job-name":
            job = job_node(workflow, args.job or "")
            if str(job.get("name", "")).strip():
                print("job %s sets a name: %r" % (args.job, job.get("name")), file=sys.stderr)
                return 1
            return 0
        if args.check == "executes":
            job = job_node(workflow, args.job or "")
            if job_executes(job, args.script or "", args.arg):
                return 0
            print(
                "job %s does not execute %s as a command%s"
                % (args.job, args.script, (" with " + " ".join(args.arg)) if args.arg else ""),
                file=sys.stderr,
            )
            return 1
        if args.check == "references":
            job = job_node(workflow, args.job or "")
            if job_references(job, args.needle or ""):
                return 0
            print("job %s never references %s in an enabled step" % (args.job, args.needle), file=sys.stderr)
            return 1
        if args.check == "admits-events":
            job = job_node(workflow, args.job or "")
            ok, detail = admits_events(job, args.event)
            if ok:
                return 0
            print(detail, file=sys.stderr)
            return 1
        if args.check == "trigger":
            table = triggers(workflow)
            event = args.event[0] if args.event else ""
            if event not in table:
                print("workflow has no %s trigger" % event, file=sys.stderr)
                return 1
            if args.branch:
                block = as_map(table[event])
                branches = block.get("branches")
                listed = branches if isinstance(branches, list) else ([branches] if branches else [])
                if args.branch not in [str(item) for item in listed]:
                    print(
                        "%s trigger does not list branch %s" % (event, args.branch),
                        file=sys.stderr,
                    )
                    return 1
            return 0
        if args.check == "trigger-type":
            table = triggers(workflow)
            event = args.event[0] if args.event else ""
            block = as_map(table.get(event))
            types = block.get("types")
            listed = types if isinstance(types, list) else ([types] if types else [])
            wanted = args.arg[0] if args.arg else ""
            if wanted not in [str(item) for item in listed]:
                print("%s trigger does not select type %s" % (event, wanted), file=sys.stderr)
                return 1
            return 0
        if args.check == "trigger-excludes-branch":
            table = triggers(workflow)
            event = args.event[0] if args.event else ""
            block = as_map(table.get(event))
            branches = block.get("branches")
            listed = branches if isinstance(branches, list) else ([branches] if branches else [])
            if args.branch and args.branch in [str(item) for item in listed]:
                print("%s trigger names branch %s" % (event, args.branch), file=sys.stderr)
                return 1
            return 0
        if args.check == "dispatch-input":
            table = triggers(workflow)
            block = as_map(table.get("workflow_dispatch"))
            inputs = as_map(block.get("inputs"))
            if args.input not in inputs:
                print("workflow_dispatch has no %s input" % args.input, file=sys.stderr)
                return 1
            return 0
    except KeyError as error:
        print("job %s does not exist" % error, file=sys.stderr)
        return 1
    except Unanalyzable as error:
        print("unanalyzable: %s" % error, file=sys.stderr)
        return 2

    print("unknown check %r" % args.check, file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
