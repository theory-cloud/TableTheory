#!/usr/bin/env bash
set -euo pipefail

# Read-only release-intent guard for human promotion PRs.
# It rejects premain/main promotion PRs that cannot drive the required
# release-please RC/stable path.

# Refuse to run on an interpreter too old to execute this driver. Stock macOS
# /bin/bash is 3.2, where the empty `"${commit_messages[@]}"` expansion at the
# first python3 call is a fatal unbound-variable error under `set -u` and the
# EXIT trap's successful `rm -f` then supplies exit status 0, so an input that
# must fail reports a false pass. Bash 5 is the minimum this driver is tested
# on. PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR exists so a control can prove this
# refusal from a modern shell; it may only raise the floor, never lower it.
min_bash_major=5
requested_min_bash_major="${PROMOTION_RELEASE_DRIVER_MIN_BASH_MAJOR:-}"
if [[ "${requested_min_bash_major}" =~ ^[0-9]+$ ]] &&
  ((requested_min_bash_major > min_bash_major)); then
  min_bash_major="${requested_min_bash_major}"
fi
if ((BASH_VERSINFO[0] < min_bash_major)); then
  echo "promotion-release-driver: FAIL (requires bash >= ${min_bash_major}; found bash ${BASH_VERSION}, which is too old to run this driver -- refusing instead of reporting a false pass)" >&2
  exit 1
fi

usage() {
  cat <<'USAGE'
Usage: bash scripts/verify-promotion-release-driver.sh [options]

Options:
  --repo OWNER/REPO      GitHub repository. Defaults to $GITHUB_REPOSITORY or theory-cloud/TableTheory.
  --base BRANCH         PR base branch. Defaults to $GITHUB_BASE_REF.
  --head BRANCH         PR head branch. Defaults to $GITHUB_HEAD_REF.
  --pr NUMBER           Pull request number for read-only GitHub metadata lookup.
  --title TITLE         PR title fallback when --pr/gh is unavailable.
  --body BODY           PR body fallback when --pr/gh is unavailable.
  --commit-message MSG  Local/test fallback commit message; repeatable.
  --published-baseline V
                        Highest published release (X.Y.Z or vX.Y.Z). When set,
                        every next-version candidate this driver derives must be
                        strictly greater than it. A premain -> main promotion
                        requires the baseline; an empty value means no release
                        has been published yet.
  --dry-run             Print that local read-only mode is being used.
  -h, --help            Show this help.

This command reads PR metadata and checked-out version files only. It never
creates, updates, merges, tags, publishes, uploads, deletes, resets, or pushes.
USAGE
}

repo="${GITHUB_REPOSITORY:-theory-cloud/TableTheory}"
base="${GITHUB_BASE_REF:-}"
head="${GITHUB_HEAD_REF:-}"
pr_number="${PR_NUMBER:-}"
title="${PR_TITLE:-}"
body="${PR_BODY:-}"
dry_run=0
commit_messages=()
published_baseline="${PUBLISHED_RELEASE_BASELINE:-}"
published_baseline_provided=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--repo requires a value)" >&2
        exit 2
      fi
      repo="$2"
      shift 2
      ;;
    --base)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--base requires a value)" >&2
        exit 2
      fi
      base="$2"
      shift 2
      ;;
    --head)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--head requires a value)" >&2
        exit 2
      fi
      head="$2"
      shift 2
      ;;
    --pr)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--pr requires a value)" >&2
        exit 2
      fi
      pr_number="$2"
      shift 2
      ;;
    --title)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--title requires a value)" >&2
        exit 2
      fi
      title="$2"
      shift 2
      ;;
    --body)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--body requires a value)" >&2
        exit 2
      fi
      body="$2"
      shift 2
      ;;
    --commit-message)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--commit-message requires a value)" >&2
        exit 2
      fi
      commit_messages+=("$2")
      shift 2
      ;;
    --published-baseline)
      if [[ $# -lt 2 ]]; then
        echo "promotion-release-driver: FAIL (--published-baseline requires a value)" >&2
        exit 2
      fi
      published_baseline="$2"
      published_baseline_provided=1
      shift 2
      ;;
    --dry-run)
      dry_run=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "promotion-release-driver: FAIL (unknown argument: $1)" >&2
      usage >&2
      exit 2
      ;;
  esac
done

fail() {
  echo "promotion-release-driver: FAIL ($1)" >&2
  echo "promotion-release-driver: remediation: fix staging/premain content or the promotion PR squash title/body/footer through normal PR flow; do not use tags, resets, manual manifests, package-version edits, or GitHub release mutations." >&2
  exit 1
}

if [[ -z "${base}" || -z "${head}" ]]; then
  fail "missing PR base/head branch"
fi

if [[ "${dry_run}" -eq 1 ]]; then
  echo "promotion-release-driver: dry-run/read-only mode"
fi

metadata_file=""
if [[ -n "${pr_number}" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    if [[ "${dry_run}" -ne 1 ]]; then
      fail "gh is required when --pr is provided"
    fi
  elif ! gh auth status >/dev/null 2>&1; then
    if [[ "${dry_run}" -ne 1 ]]; then
      fail "gh authentication is required when --pr is provided"
    fi
  else
    metadata_file="$(mktemp)"
    if ! gh pr view "${pr_number}" \
      --repo "${repo}" \
      --json title,body,commits >"${metadata_file}"; then
      rm -f "${metadata_file}"
      metadata_file=""
      if [[ "${dry_run}" -ne 1 ]]; then
        fail "could not read PR #${pr_number} metadata"
      fi
    fi
  fi
fi

fallback_file="$(mktemp)"
cleanup() {
  [[ -z "${metadata_file}" ]] || rm -f "${metadata_file}"
  rm -f "${fallback_file}"
}
trap cleanup EXIT

python3 - "${fallback_file}" "${title}" "${body}" "${commit_messages[@]}" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

path, title, body, *commits = sys.argv[1:]
if not commits and not title.strip() and not body.strip():
    try:
        out = subprocess.check_output(
            ["git", "log", "--format=%s%n%b%x1e", "--max-count=50"],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        commits = [chunk.strip() for chunk in out.split("\x1e") if chunk.strip()]
    except Exception:
        commits = []

Path(path).write_text(
    json.dumps({"title": title, "body": body, "commits": commits}),
    encoding="utf-8",
)
PY

metadata_arg="${metadata_file:-${fallback_file}}"

BASE_REF="${base}" HEAD_REF="${head}" PUBLISHED_BASELINE="${published_baseline}" PUBLISHED_BASELINE_PROVIDED="${published_baseline_provided}" python3 - "${metadata_arg}" <<'PY'
import json
import os
import re
import sys
import unicodedata
from pathlib import Path
from typing import NamedTuple

metadata_path = Path(sys.argv[1])
base = os.environ["BASE_REF"]
head = os.environ["HEAD_REF"]
published_baseline = os.environ.get("PUBLISHED_BASELINE", "").strip()
published_baseline_provided = os.environ.get("PUBLISHED_BASELINE_PROVIDED", "0") == "1"

rc_version_re = re.compile(r"^v?\d+\.\d+\.\d+-rc(?:\.\d+)?$")
stable_version_re = re.compile(r"^v?\d+\.\d+\.\d+$")
rc_title_re = re.compile(r"^chore\(premain\): release \d+\.\d+\.\d+-rc(?:\.\d+)?$")
stable_title_re = re.compile(r"^chore\(main\): release \d+\.\d+\.\d+$")
any_rc_re = re.compile(r"\d+\.\d+\.\d+-rc(?:[.\-\w]*)?")
# The promotion title names the stable release, so an RC-shaped token in it is
# refused whatever its casing, as AppTheory's promotion guard does. The narrow
# lowercase matcher above still governs the generated-PR titles, which are
# machine-written and must stay byte-for-byte stable-shaped.
any_rc_title_re = re.compile(r"\d+\.\d+\.\d+-rc(?:[.\-\w]*)?", re.IGNORECASE)
# Any footer that keys Release-As, in release-please's own token grammar. A
# footer is a *token* -- the type, then an optional `(scope)`, then an optional
# `!` -- followed by a separator and a value. The token's scope and bang do not
# make the line something other than a Release-As footer: release-please reads
# the type node, sees `release-as`, and forces the version from the value either
# way, so `Release-As(promote): X.Y.Z-rc.N` releases on the candidate exactly
# like a plain footer does. The matcher therefore accepts the scope and the bang
# so the line is *judged* instead of being read as body prose, and the driver
# refuses them outright (enforce_plain_release_as_footers below).
#
# The separator is ':' or '#' (with or without whitespace after the hash), in
# any casing, with optional whitespace on either side. This is deliberately
# looser than the grammar, which requires the scope and the bang to follow the
# type with no space and requires exactly one space before the hash: a line that
# keys Release-As states release intent even when the strict matcher refuses to
# parse it, so the looser match fails closed rather than reading the line as
# prose. Indentation is not part of the matcher: split_indent() below strips it
# first, so a keyed line is judged wherever it stands.
#
# "Looser" is not the same as "readable", and the difference decides which lane
# fails closed. On premain -> main a matched line is checked for a stable
# version, so a loose match can only add a refusal. On staging -> premain a
# matched line is *adopted* as the promotion's effective release intent, so a
# loose match on a line release-please never reads certifies a version
# release-please never uses -- and shields the older commit footer, or the later
# footer of the same message, that it does use from every check below. The
# grammar matcher below therefore decides which looser matches are really
# footers, and the staging -> premain lane refuses the rest (see
# refuse_malformed_footer).
release_as_footer_re = re.compile(
    r"release-as[ \t]*(?P<scope>\([^)]*\))?[ \t]*(?P<bang>!)?[ \t]*"
    r"(?::|#)[ \t]*(?P<value>.*)$",
    re.IGNORECASE,
)
# The same footer as release-please 17.12.0's own grammar parses it, once the
# loose matcher above has keyed the line. The token is unindented, and the
# separator is ':' with no whitespace before it or ' #' with exactly one ASCII
# space before the hash; whitespace *after* the separator is free. Verified
# against release-please 17.12.0's parser (@conventional-commits/parser 0.4.1,
# read through build/src/commit.js): 'Release-As:', 'Release-As:X',
# 'Release-As:  X', 'Release-As #X', 'Release-As #  X', a lowercase key and a
# TAB after the separator are all read as footers, while an indented line, a
# space or TAB before the colon, two spaces before the hash, 'Release-As#X' and
# an NBSP or VT before the hash are read as no footer at all.
release_as_footer_grammar_re = re.compile(
    r"release-as(?P<scope>\([^)]*\))?(?P<bang>!)?(?::| #)(?P<value>.*)$",
    re.IGNORECASE,
)
# Release-please ends a line at LF, CRLF or a lone CR.
line_break_re = re.compile(r"\r\n|\r|\n")
# The indentation release-please 17.12.0 folds a footer line on, taken from
# @conventional-commits/parser's <whitespace> rule as release-please 17.12.0
# calls it (src/commit.js): TAB, VT, FF, SPACE, NBSP and ZWNBSP, and nothing
# else -- a line indented by U+1680, U+2000-U+200A, U+200B, U+2028, U+2029,
# U+202F, U+205F, U+3000, U+0085, U+180E, U+2060 or U+001C is not folded.
RELEASE_PLEASE_17_12_0_FOLDED_INDENT = frozenset("\t\v\f \u00a0\ufeff")

# Where a footer may stand, not just what it says. @conventional-commits/parser
# parses a message as <summary>, <newline>+, <body>, (<newline>+, <footer>)+, and
# its body() hands off to the footer block only when preFooter() succeeds -- and
# preFooter() walks the *whole rest of the message*, requiring every unindented
# non-blank line there to be a grammar-valid footer (parser.js:198-199,
# 230-239). One line that is not a footer anywhere after the footer block opens
# makes preFooter() abort, and the parse then records **no notes at all**, so a
# Release-As footer that is otherwise perfectly written is not read: release-
# please falls through to an older commit's footer, or to none.
#
# Two predicates follow from that walk, both read from parser.js:244-315.
#
# A footer line is <token> <separator> <whitespace>* <value>, where <token> is
# 'BREAKING CHANGE', 'BREAKING-CHANGE', '!', or <type>, an optional '(' <scope>
# ')', and an optional '!'. <type> is 1+ characters excluding the parser's
# whitespace set above, '(', ')', '!', ':' and a newline; <scope> is 1+
# characters excluding '(', ')' and a newline, so an empty scope is *not* a
# scope ('fix(): x' fails in the parser); and <separator> is ':' with no
# whitespace before it or ' #' with exactly one ASCII space before the hash.
# Anything may follow the separator, including nothing at all -- <text> accepts
# an empty value -- so the separator is the only requirement on the right.
#
# Verified against release-please 17.12.0, every line written after a plain
# 'Release-As: 1.10.2-rc.1': 'Signed-off-by: a', 'Co-Authored-By: Mistral Vibe
# <vibe@mistral.ai>', 'BREAKING CHANGE: y', 'BREAKING-CHANGE: y', '!: y',
# 'Token:', 'Token(a)!: y' and 'Foo#1: y' are read as footers and keep the
# Release-As note (['1.10.2-rc.1']), while 'Refs Factory docs/058 asgn_x.',
# 'Generated by Mistral Vibe.', 'more prose' and 'Foo bar: y' are not and yield
# no notes at all. An *indented* line after the footer is a continuation of the
# footer's value, not a footer line, and is left to the continuation rule below.
RELEASE_PLEASE_17_12_0_FOOTER_TYPE = "[^\t\v\f \u00a0\ufeff()!:\r\n]"
RELEASE_PLEASE_17_12_0_FOOTER_LINE_RE = re.compile(
    r"^(?:BREAKING CHANGE|BREAKING-CHANGE|!"
    r"|" + RELEASE_PLEASE_17_12_0_FOOTER_TYPE + r"+(?:\([^()\r\n]+\))?!?)"
    r"(?::| #)"
)

# A commit message must open with a conventional summary for its footer block to
# be read at all: parser.js's message() parses summary() first and *throws* when
# it cannot, and parseConventionalCommits() drops the whole commit -- zero notes
# -- rather than reading its footers. <summary> is <type> [scope] [!] <separator>
# <whitespace>* <text>, so it shares the token rule above; note that summary()
# goes through the same separator(), which accepts ' #' as well as ':' -- and
# release-please 17.12.0 does read the footer under a 'fix #123' summary
# (['1.10.2-rc.1']), so the hash form is accepted here too rather than refused as
# a false refusal. 'Update readme' and an empty scope 'fix(): x' both fail in the
# parser and are refused (verified: zero notes each).
RELEASE_PLEASE_17_12_0_SUMMARY_RE = re.compile(
    r"^" + RELEASE_PLEASE_17_12_0_FOOTER_TYPE + r"+(?:\([^()\r\n]+\))?!?(?::| #)"
)


class ReleaseAsFooter(NamedTuple):
    """One Release-As-keyed footer as release-please's grammar reads it.

    ``decorated`` is the token's scope and bang exactly as written, or the empty
    string for the plain form; ``continuation`` holds the folded lines that
    follow it, blank lines already skipped.

    ``indent`` is the leading indentation the loose matcher stripped, and
    ``malformed`` is True when that indentation is non-empty or the separator is
    spaced unlike the grammar -- exactly the keyed lines release-please does not
    read as a footer. Both are recorded here, at the one place the raw line is
    in hand, so a caller never has to reconstruct the line to judge it.

    ``line_index`` is the footer's position among the message's own lines and
    ``trailing`` holds every line after it, because a footer's grammar is not
    only what the line says: the parser reads the footer block positionally, so
    where the footer stands -- after a summary, and with only footers after it
    -- decides whether it is read at all.
    """

    line: str
    value: str
    decorated: str
    continuation: list[str]
    indent: str
    malformed: bool
    line_index: int
    trailing: list[str]


def is_indent_character(character: str) -> bool:
    """True for any character that indents a line in release-please's grammar.

    The one definition of indentation whitespace: the keyed-footer matcher and
    the continuation rule both split through split_indent(), so they cannot
    drift apart. The named set above is the grammar as release-please 17.12.0
    implements it; str.isspace() covers every one of those except the
    byte-order mark, and category Cf covers the byte-order mark and any later
    format character the grammar might start folding. This class is therefore
    only ever wider than the grammar's, so a grammar change closes the gap
    instead of reopening it.
    """
    return (
        character in RELEASE_PLEASE_17_12_0_FOLDED_INDENT
        or character.isspace()
        or unicodedata.category(character) == "Cf"
    )


def split_indent(line: str) -> tuple[str, str]:
    """Split a line into its leading indentation and the text that follows."""
    index = 0
    while index < len(line) and is_indent_character(line[index]):
        index += 1
    return line[:index], line[index:]


def fail(message: str) -> None:
    print(f"promotion-release-driver: FAIL ({message})", file=sys.stderr)
    print(
        "promotion-release-driver: remediation: fix staging/premain content "
        "or the promotion PR squash title/body/footer through normal PR flow; "
        "do not use tags, resets, manual manifests, package-version edits, "
        "or GitHub release mutations.",
        file=sys.stderr,
    )
    raise SystemExit(1)


def read_metadata() -> tuple[str, str, list[str]]:
    data = json.loads(metadata_path.read_text(encoding="utf-8"))
    title = data.get("title") or ""
    body = data.get("body") or ""
    commits = []
    for entry in data.get("commits") or []:
        if isinstance(entry, str):
            commits.append(entry)
            continue
        if isinstance(entry, dict):
            commits.append(
                "\n".join(
                    part
                    for part in [
                        entry.get("messageHeadline") or entry.get("headline") or "",
                        entry.get("messageBody") or entry.get("body") or "",
                    ]
                    if part
                )
            )
    return title, body, commits


def release_as_footers(text: str) -> list[ReleaseAsFooter]:
    """Every Release-As-keyed footer as release-please's grammar reads it.

    The value is a text node followed by continuations: release-please folds
    every following line that is blank or whitespace-only *and* every following
    line that begins with an indentation character of its footer grammar, and
    keeps the last text node of the folded value. A blank line therefore does not
    end the value -- only a non-blank line that is not indented does -- so
    ``Release-As: 7.1.0`` followed by a blank line and an indented ``7.1.0-rc.2``
    releases on the candidate. Both the keyed matching and the continuation test
    go through split_indent(), so a footer or continuation indented by a vertical
    tab, a form feed, a no-break space or a byte-order mark is judged exactly
    like a space- or tab-indented one. Splitting explicitly on LF, CRLF and CR
    -- rather than scanning with ``(?m)^...$``, where a lone CR is not a line
    boundary -- is what makes a CR-delimited footer visible at all.
    """
    lines = line_break_re.split(text)
    footers = []
    for index, line in enumerate(lines):
        indent, rest = split_indent(line)
        match = release_as_footer_re.match(rest)
        if not match:
            continue
        continuation = []
        for following in lines[index + 1 :]:
            following_indent, following_rest = split_indent(following)
            if not following_rest.strip():
                # Blank or whitespace-only: the value keeps folding past it.
                continue
            if not following_indent:
                # A non-blank, unindented line ends the value, as the parser
                # ends it: prose after a footer is prose, not continuation.
                break
            continuation.append(following)
        footers.append(
            ReleaseAsFooter(
                line=rest.strip(),
                value=match.group("value").strip(),
                decorated=(match.group("scope") or "") + (match.group("bang") or ""),
                continuation=continuation,
                indent=indent,
                # Indented, or spaced unlike the grammar: release-please reads
                # no footer on this line at all. The loose matcher keyed it, so
                # the caller can still judge -- and, on the staging -> premain
                # lane, refuse -- what the grammar left unread.
                malformed=bool(indent)
                or release_as_footer_grammar_re.match(rest) is None,
                line_index=index,
                trailing=lines[index + 1 :],
            )
        )
    return footers


def refuse_decorated_footer(footer: ReleaseAsFooter) -> None:
    """Refuse one Release-As footer that carries a scope or a bang.

    Release-please's token grammar reads the type, then an optional scope, then
    an optional bang, and forces the version from the token's value whatever the
    token carried. The decorated forms are therefore not a different kind of
    footer, they are the same release intent with extra syntax, and a decode of
    *why* the syntax is there is not something this driver can do: a scope is
    indistinguishable from a typo, and `!` also publishes the value as a breaking
    change. Both are refused outright rather than read, and no version is
    derived from them.

    One refusal, two callers: the pull-request text refuses every keyed footer it
    carries, and the staging -> premain lane refuses the effective footer of the
    newest commit that carries one. A single message is what lets an operator
    recognise the same refusal wherever release-please would have read the line.
    """
    fail(
        "a Release-As footer is written plainly, as 'Release-As: X.Y.Z' "
        "or 'Release-As #X.Y.Z', with no scope after the key and no '!' "
        "before the separator; release-please derives the footer's "
        "version from the decorated form too, so it is refused rather "
        f"than read, got {footer.line!r}"
    )


def malformed_footer_reason(footer: ReleaseAsFooter) -> str:
    """Name the one way a keyed footer departs from release-please's grammar."""
    if footer.indent:
        return f"indented by {footer.indent!r}"
    return "the separator is spaced unlike the footer grammar"


def refuse_malformed_footer(footer: ReleaseAsFooter) -> None:
    """Refuse one keyed Release-As footer that release-please does not read.

    The footer grammar requires the key unindented and the separator written as
    ':' with no whitespace before it, or ' #' with exactly one ASCII space before
    the hash. Verified against release-please 17.12.0
    (@conventional-commits/parser 0.4.1 through build/src/commit.js): an
    indented line, a space or TAB before the colon, a second space before the
    hash, 'Release-As#' with no space at all, and an NBSP or VT before the hash
    are all read as *no footer*, and the line is then body text.

    Unread is not harmless here, and the lane asymmetry is the whole reason this
    refusal exists. On premain -> main every matched line is checked for a stable
    version, so a loose match can only add a refusal. On staging -> premain a
    matched line is *adopted* as the promotion's effective release intent, so
    adopting a line release-please ignores certifies a version release-please
    never uses -- and, because the lane stops at the newest commit that carries a
    keyed footer, it also shields the older commit footer or the later footer of
    the same message that release-please does use from the RC-shape, decoration,
    continuation, value and published-baseline checks. Observed against
    17.12.0: with an older plain 'Release-As: 1.10.1' and a newer
    'Release-As : 1.10.2-rc.1', the only note is 1.10.1 -- an already published
    version -- while this lane certified 1.10.2-rc.1.

    It is therefore refused rather than adopted, by name, so an operator sees
    which line the grammar rejected and why.
    """
    fail(
        "staging -> premain Release-As footers must be written as "
        "release-please's footer grammar reads them -- unindented, with ':' "
        "and no whitespace before it, or ' #' with exactly one ASCII space "
        "before the hash -- because release-please reads no footer on such a "
        "line and takes an older commit's footer or another footer of the same "
        "message instead; refused rather than adopted, got "
        f"{footer.indent + footer.line!r} "
        f"({malformed_footer_reason(footer)})"
    )


def refuse_continued_premain_footer(footer: ReleaseAsFooter) -> None:
    """Refuse one staging -> premain footer that a folded line would decide.

    Release-please keeps the *last* text node of a folded footer value, so a
    footer that reads ``Release-As: 1.10.2-rc.1`` and continues -- directly, or
    after any number of blank or whitespace-only lines -- with an indented line
    releases on that continuation instead, and the RC this lane certified is not
    the version release-please would use. The continuation is therefore refused
    rather than folded: an indented RC continuation and an indented stable one
    are equally indistinguishable from a mistake, and neither is a version this
    lane can certify.
    """
    fail(
        "staging -> premain Release-As footers must be RC-shaped "
        "X.Y.Z-rc or X.Y.Z-rc.N and written on one line with no "
        "continuation line (release-please folds a following indented "
        "line, blank lines included, into the footer and keeps the last "
        f"of it), got {footer.line!r} continued by "
        f"{split_indent(footer.continuation[0])[1].strip()!r}"
    )


def refuse_indented_later_footer(footer: ReleaseAsFooter) -> None:
    """Refuse a later keyed footer of the selected message that is indented.

    ``build/src/commit.js`` does not stop at the message's own footers: for every
    footer it parses it re-parses the footer's text as a nested commit and
    pushes the commits it finds there *before* ``headerCommit``. A ``Release-As``
    footer nested under another trailer is therefore visited first, and
    ``build/src/strategies/base.js`` takes the first ``RELEASE AS`` note -- so on
    a message whose first footer is a perfectly valid plain RC footer, an
    indented decorated footer nested under ``Signed-off-by:`` decides the
    version. Verified against release-please 17.12.0:
    ``Release-As: 1.10.2-rc.1`` then ``Signed-off-by: a`` then an indented
    ``Release-As(x): 1.10.1`` yields the notes ``['1.10.1', '1.10.2-rc.1']`` and
    selects ``1.10.1``.

    Certifying the message's first footer because it reads correctly is exactly
    the drift this refusal closes, so the indented later footer is refused
    instead. Only indentation is judged: an unindented later footer is not
    hoisted by that walk, and a decorated or value-less one stays auditable
    without making the lane invalid -- the boundary the first-footer controls
    pin.
    """
    fail(
        "a later Release-As-keyed footer in the same message is indented, and "
        "release-please re-parses a footer's text as a nested commit and pushes "
        "it ahead of the message's own footer, so the nested version is the one "
        "it selects; refused rather than certifying the message's first footer, "
        f"got {footer.indent + footer.line!r} "
        f"({malformed_footer_reason(footer)})"
    )


def refuse_indented_later_footers(footers: list[ReleaseAsFooter]) -> None:
    """Refuse any indented keyed footer among the ones after the effective one."""
    for footer in footers:
        if footer.indent:
            refuse_indented_later_footer(footer)


def refuse_value_less_footer(footer: ReleaseAsFooter) -> None:
    """Refuse one Release-As footer that states no version at all.

    Release-please records a ``RELEASE AS`` note for *every* keyed footer, so a
    footer with neither an inline value nor a continuation produces a note whose
    text is empty. ``build/src/strategies/base.js`` still selects that commit --
    ``conventionalCommits.find(conventionalCommit =>
    conventionalCommit.notes.find(note => note.title === 'RELEASE AS'))`` -- and
    then calls ``Version.parse(note.text)`` on the empty text, which throws. It
    does **not** fall through to an older commit's footer, to a later footer in
    the same message, or to the bump.

    The lane therefore cannot treat such a footer as stating nothing and keep
    looking: that is exactly the assumption that certified an older version
    release-please would never use. It is refused as the non-RC-shaped footer it
    is, on the pull-request text and on the effective commit footer alike, so one
    message names the same defect wherever release-please would have read it.
    """
    fail(
        "staging -> premain Release-As footers must be RC-shaped "
        "X.Y.Z-rc or X.Y.Z-rc.N, got the value-less footer "
        f"{footer.line!r} with no inline version and no continuation line; "
        "release-please records an empty RELEASE AS note for a keyed footer "
        "like this and fails on the empty version, so it does not fall "
        "through to an older footer, to a later footer in the same message, "
        "or to the release-eligible driver"
    )


def first_trailing_non_footer_line(trailing: list[str]) -> str | None:
    """The first line after a footer that release-please cannot read as a footer.

    Blank and whitespace-only lines are skipped by preFooter()'s newline() and an
    indented line is folded into the footer above it as a continuation, so
    neither can poison the block. An unindented non-blank line that is not a
    grammar-valid footer ends the walk with an abort. Verified against
    release-please 17.12.0: the first such line makes the commit record no notes
    at all, whatever the Release-As footer above it says.
    """
    for line in trailing:
        indent, rest = split_indent(line)
        if not rest.strip() or indent:
            continue
        if RELEASE_PLEASE_17_12_0_FOOTER_LINE_RE.match(rest):
            continue
        return line
    return None


def refuse_poisoned_footer_block(footer: ReleaseAsFooter, poisoning: str) -> None:
    """Refuse a Release-As footer that a later line keeps release-please from reading.

    The footer block is positional. ``body()`` hands off to it only when
    ``preFooter()`` succeeds, and ``preFooter()`` walks every remaining line of
    the message requiring each unindented non-blank one to be a grammar-valid
    footer. A footer followed by prose, by a ``Refs Factory ...`` trailer, by a
    ``Generated by ...`` line, or by a later malformed keyed line is therefore
    followed by a block that aborts: the parse records **no** ``RELEASE AS`` note
    for the commit, and ``build/src/strategies/base.js`` falls through to an older
    commit's footer -- typically an already published version, which is immutable
    version reuse -- while a lane that adopted this line certified a version
    release-please never read. Verified against release-please 17.12.0 with an
    older plain ``Release-As: 1.10.1``: each shape below selects 1.10.1.

    The fix is local to the message, which is why the message says where the
    footer has to move rather than only that the line is wrong.
    """
    fail(
        "staging -> premain Release-As footers must sit in release-please's "
        "trailing footer block: after any prose, 'Refs Factory ...' or "
        "'Generated by ...' line, and followed only by blank lines and "
        "grammar-valid '<token>:' / '<token> #' trailers; release-please "
        "parses the footer block from the Release-As footer to the end of "
        "the message and records no footer at all when a line there is not "
        "one, so it would take an older commit's Release-As instead; refused "
        f"rather than adopted, got {footer.line!r} followed by {poisoning!r}"
    )


def refuse_footer_on_summary_line(footer: ReleaseAsFooter) -> None:
    """Refuse a staging -> premain footer written on the commit's summary line.

    ``parser.js`` parses ``summary()`` before anything else and consumes the
    first non-blank line as the summary, so a ``Release-As`` footer written
    *there* is the commit's subject: no footer is recorded, the commit carries no
    ``RELEASE AS`` note, and release-please falls through to an older commit's
    footer (verified against 17.12.0: ``Release-As: 1.10.2-rc.1`` as the whole
    message yields no notes over an older ``1.10.1``). The footer belongs on its
    own line after the summary.
    """
    fail(
        "staging -> premain Release-As footers must sit in the footer block "
        "after the summary line, not on the summary line itself: "
        "release-please parses the first non-blank line as the commit "
        "summary, so a Release-As footer written there is read as the "
        "subject and no footer is recorded at all; refused rather than "
        f"adopted, got {footer.line!r} as the whole message"
    )


def refuse_non_conventional_summary(footer: ReleaseAsFooter, first_line: str) -> None:
    """Refuse a footer whose commit does not open with a conventional summary.

    ``message()`` parses ``summary()`` first and *throws* when the line is not
    ``<type>[(<scope>)][!]: <subject>`` -- and ``parseConventionalCommits()``
    drops a commit it cannot parse rather than reading its footers, so the
    Release-As footer in such a commit is never read and an older commit's footer
    decides the version. Verified against release-please 17.12.0: 'Update
    readme' over an older ``Release-As: 1.10.1`` records no notes, and so does an
    empty scope, 'fix(): x'. A promotion whose release intent rides on such a
    commit therefore cannot be certified by this lane. The summary is the
    author's to fix, and it is the summary line, not the footer, that has to
    change.
    """
    fail(
        "a staging -> premain commit that carries a Release-As footer must "
        "have a conventional summary line, because release-please parses the "
        "first non-blank line as '<type>[(<scope>)][!]: <subject>' and reads "
        "no footer at all in a commit it cannot parse, falling back to an "
        f"older commit's Release-As; got the first line {first_line!r} above "
        f"the footer {footer.line!r}"
    )


def enforce_premain_commit_footer_position(
    message: str, footer: ReleaseAsFooter
) -> None:
    """Judge where a commit's adopted footer stands, as release-please reads it.

    Two positional rules, both of which decide whether the footer is read at all
    rather than what it says, and both therefore refusals on this lane and
    nowhere else -- the premain -> main lane only *checks* a footer it comes
    across, so a footer release-please ignores can only add a refusal there, but
    here it is *adopted* and would certify a version release-please never uses:

    - the commit must open with a conventional summary line, and the footer must
      not be that line (refuse_footer_on_summary_line /
      refuse_non_conventional_summary);
    - everything after the footer, to the end of the message, must be blank or a
      grammar-valid footer, or preFooter() aborts and the commit records no
      footer at all (refuse_poisoned_footer_block).
    """
    lines = line_break_re.split(message)
    first_line_index = next(
        (index for index, line in enumerate(lines) if line.strip()), None
    )
    if first_line_index is None:
        return
    if footer.line_index == first_line_index:
        refuse_footer_on_summary_line(footer)
    first_line = split_indent(lines[first_line_index])[1]
    if not RELEASE_PLEASE_17_12_0_SUMMARY_RE.match(first_line):
        refuse_non_conventional_summary(footer, lines[first_line_index])
    poisoning = first_trailing_non_footer_line(footer.trailing)
    if poisoning is not None:
        refuse_poisoned_footer_block(footer, poisoning)


def enforce_plain_release_as_footers(text: str) -> None:
    """A Release-As footer is written plainly: no scope, no bang.

    Applied to the pull-request text, which states the promotion's own intent and
    is the text its author can still edit, so every keyed footer in it is judged.
    A decorated footer in a *commit* message is judged by the lane as well, but
    only where release-please would read it: the effective footer, not a
    superseded one (see effective_premain_release_as).
    """
    for footer in release_as_footers(text):
        if footer.decorated:
            refuse_decorated_footer(footer)


def keyed_release_as_versions(text: str) -> list[str]:
    """Versions named by every plain Release-As-keyed footer.

    A decorated footer states no version here: it is refused rather than read,
    and nothing is derived from it. The staging -> premain lane refuses it by
    finding it as that lane's *effective* footer first (see
    effective_premain_release_as), which is the footer release-please takes; a
    decorated footer release-please does not reach -- one superseded by a newer
    footer, or by an earlier keyed footer in the same message -- stays
    auditable here and states no version.

    This is the one reader of a Release-As footer, on both promotion lanes. The
    separator (``:`` or `` #``), the line boundary (LF, CRLF or a lone CR), the
    casing and the continuation rule all come from release_as_footers, so the
    staging -> premain lane and the premain -> main lane cannot read the same
    footer two different ways.
    """
    versions = []
    for footer in release_as_footers(text):
        if footer.decorated:
            continue
        version = footer.value[1:] if footer.value.startswith("v") else footer.value
        if version:
            versions.append(version)
    return versions


def enforce_rc_release_as(text: str) -> None:
    """Every Release-As footer the staging -> premain lane reads is one line.

    Read through release_as_footers, so the two refusals that follow -- RC
    shape and the published baseline -- inspect exactly the footers this one
    does, and every spelling the premain -> main lane reads is read here too.

    The continuation rule itself lives in refuse_continued_premain_footer, which
    the pull-request judgment calls in release-please's own order; this function
    is the same rule applied to a whole text.
    """
    for footer in release_as_footers(text):
        if footer.continuation:
            refuse_continued_premain_footer(footer)


def enforce_premain_pr_text(text: str) -> None:
    """Judge every keyed footer of the promotion's own text, in grammar order.

    The pull-request text is where the promotion states its own release intent
    and the only place its author can still edit, so every keyed footer in it is
    judged, in the order release-please's own reading makes them undecidable:

    - decorated: release-please derives the version from the scoped or banged
      form too, so it is refused rather than read;
    - malformed: release-please reads no footer on an indented or mis-spaced
      line, so here -- the lane that *adopts* a footer -- it would certify a
      version release-please never uses, and is refused rather than adopted;
    - continued: the folded last text node decides the version, so one line or
      nothing;
    - value-less: every keyed footer becomes a note, and an empty note throws
      instead of falling through;
    - poisonously placed: the footer block runs from the footer to the end of
      the text, and one line there that is not a footer makes release-please
      read no footer at all (refuse_poisoned_footer_block). The *summary* rule
      does not apply here: a promotion PR title is deliberately not a
      conventional commit ('Promote staging to premain'), and release-please
      reads the pull-request text as a body, not as a commit message.

    All five are refusals on the same footer, so the order only decides which
    message an operator sees when one line is several of them at once; judging
    one footer at a time is what keeps that message about the line the operator
    has to fix.
    """
    for footer in release_as_footers(text):
        if footer.decorated:
            refuse_decorated_footer(footer)
        if footer.malformed:
            refuse_malformed_footer(footer)
        if footer.continuation:
            refuse_continued_premain_footer(footer)
        if not footer.value:
            refuse_value_less_footer(footer)
        poisoning = first_trailing_non_footer_line(footer.trailing)
        if poisoning is not None:
            refuse_poisoned_footer_block(footer, poisoning)


def enforce_stable_release_as(text: str) -> None:
    """Every Release-As-keyed footer must be a plain stable version.

    A premain -> main promotion promotes a release candidate to stable, so its
    body is free to name the candidate. What it may not do is *release* on one:
    a Release-As footer is release intent, and on this lane that intent must be
    plain stable. Only the strict matcher above is used to derive that intent,
    so a footer it cannot parse (``Release-As :``, ``Release-As:`` with no
    space, the ``#`` separator, a lower-case key, a non-numeric prerelease
    suffix) would otherwise slip through as prose. Every keyed footer is
    therefore checked here, and anything that is not a plain stable X.Y.Z fails
    closed.

    A continuation line fails closed too, even a stable one: release-please
    keeps the *last* text node of the folded value, so a footer that reads
    ``Release-As: 7.1.0`` and continues -- directly, or after any number of blank
    or whitespace-only lines -- with ``7.1.0-rc.2`` releases on the candidate,
    and a stable continuation is indistinguishable from a mistake.
    """
    for footer in release_as_footers(text):
        if footer.continuation:
            fail(
                "premain -> main Release-As footers must be stable X.Y.Z; "
                "every Release-As-keyed line must be a plain stable version "
                "with no continuation line (release-please folds a following "
                "indented line, blank lines included, into the footer), got "
                f"{footer.line!r} continued by "
                f"{split_indent(footer.continuation[0])[1].strip()!r}"
            )
        if stable_version_re.match(footer.value):
            continue
        fail(
            "premain -> main Release-As footers must be stable X.Y.Z; "
            "every Release-As-keyed line must be a plain stable version "
            "(the title and body may still name the release candidate), got "
            f"{footer.line!r}"
        )


def effective_premain_release_as(
    title: str, body: str, commits: list[str]
) -> tuple[list[str], list[str]]:
    """Match release-please's newest Release-As footer wins behavior.

    GitHub returns pull-request commits oldest to newest. A footer on the
    promotion PR itself is the final squash-message override; otherwise the
    newest commit that carries a footer is authoritative. Older footer-bearing
    commits remain auditable but are superseded rather than lane-invalidating.

    The footers are read by release_as_footers, which is the reader the premain
    -> main lane uses, so every spelling release-please accepts as a Release-As
    footer is read here too: the ``:`` and `` #`` separators, any casing, LF,
    CRLF and a lone CR as line boundaries. A footer this lane adopts must also be
    a single line -- enforce_rc_release_as refuses a continuation rather than
    letting the folded value decide the version -- and only the adopted text is
    checked, because a superseded older footer is auditable but does not state
    this lane's intent.

    The *decorated* forms are found by the same search, and that is the point of
    it. Release-please does not care that a footer carries a scope or a bang: it
    records a ``RELEASE AS`` note for either and forces that version, so a
    decorated footer the search skipped would be a footer release-please reads
    and this lane never judged -- it would fall through to an older plain footer
    (certifying a version release-please would not use) or to the
    release-eligible driver (certifying nothing at all). The search therefore
    sees every keyed footer, and the footer it lands on is refused when it is
    decorated, before any version is derived from it.

    Which one it lands on inside a *single* message is release-please's own
    choice, not this driver's: ``build/src/strategies/base.js`` takes
    ``releaseAsCommit.notes.find(note => note.title === 'RELEASE AS')``, and
    ``build/src/commit.js`` pushes those notes in document order as it visits
    each footer, so the **first** keyed footer of a message is the one taken and
    a later keyed footer in the same message is superseded exactly as an older
    commit's footer is -- release-please does not consume it.

    A *keyed* footer is selected whether or not it states a version. A footer
    with no inline value and no continuation still yields a ``RELEASE AS`` note,
    whose text is empty, and release-please takes that note and fails on
    ``Version.parse('')`` instead of falling through. The selected footer is
    therefore judged directly and in order -- decoration, then the grammar, then
    continuation, then an empty value, then the version itself -- and the search
    never moves past it to an older commit or to a later footer of the same
    message to find a version release-please would not use. A footer with an
    empty value is refused by name rather than skipped, on the pull-request text
    too, because the pull-request text is where the promotion's own release
    intent is stated and a value-less footer there states release intent that
    release-please cannot parse.

    "Judged" includes "the grammar reads this line at all", because this is the
    lane that *adopts* a footer rather than only checking one. An indented footer
    and one whose separator is spaced unlike the grammar are lines release-please
    reads as body text, so adopting one certifies a version release-please never
    uses and, because the search stops here, shields the older commit's footer or
    the later footer of this message from every check below. Those are refused by
    name instead (refuse_malformed_footer). The same walk makes a *later* indented
    footer decisive even when footers[0] is perfectly valid -- ``commit.js``
    hoists a footer nested under another trailer ahead of the message's own
    footer -- so the later keyed footers of the selected message are checked for
    indentation too (refuse_indented_later_footers).

    "Judged" finally includes *where* the footer stands, because release-please
    reads it positionally: only in a commit whose first line is a conventional
    summary, and only when every unindented line after it to the end of the
    message is itself a footer. A footer in a commit it cannot parse, on the
    summary line, or followed by prose, a 'Refs Factory ...' trailer or a
    malformed later keyed line is not read at all, so an older commit's footer
    decides -- and this lane would have certified this one
    (enforce_premain_commit_footer_position).
    """
    pr_text = "\n\n".join([title, body])
    enforce_premain_pr_text(pr_text)
    pr_versions = keyed_release_as_versions(pr_text)
    commit_footers = [release_as_footers(commit) for commit in commits]
    commit_versions = [keyed_release_as_versions(commit) for commit in commits]

    if pr_versions:
        superseded = [
            version
            for versions in commit_versions
            for version in versions
        ]
        return pr_versions, superseded

    for index in range(len(commit_footers) - 1, -1, -1):
        footers = commit_footers[index]
        if not footers:
            continue
        # This is the commit release-please selects, and footers[0] is the note
        # it takes from it -- when that footer is one it can read at all. Judge
        # that one footer, and judge it before deriving a version from anything:
        # a decorated footer is refused for carrying extra syntax, a malformed
        # one for standing on a line the grammar does not read, a continued one
        # for letting a folded line decide the version, and a value-less one for
        # stating no version at all -- each of which release-please reads as this
        # lane's release intent, or else ignores in favour of a footer this lane
        # would then never judge. None of the four falls through to an older
        # commit's footer or to a later footer of the same message, because
        # release-please does not.
        effective_footer = footers[0]
        if effective_footer.decorated:
            refuse_decorated_footer(effective_footer)
        if effective_footer.malformed:
            refuse_malformed_footer(effective_footer)
        enforce_rc_release_as(commits[index])
        if not effective_footer.value:
            refuse_value_less_footer(effective_footer)
        # Judging footers[0] is not enough on its own: the commit walk hoists a
        # footer nested under another trailer ahead of the message's own footer,
        # so an indented later footer can be the note release-please takes.
        refuse_indented_later_footers(footers[1:])
        # Nor is judging the footer's *text* enough: release-please reads the
        # footer block positionally, so a footer after a non-conventional
        # summary, on the summary line, or followed by a line that is not a
        # footer records no note at all and an older commit's footer decides.
        enforce_premain_commit_footer_position(commits[index], effective_footer)
        superseded = [
            version
            for older_versions in commit_versions[:index]
            for version in older_versions
        ]
        return commit_versions[index], superseded

    return [], []


def release_eligible_driver(text: str) -> str | None:
    release_types = {"feat", "fix", "perf"}
    for line in text.splitlines():
        stripped = line.strip()
        match = re.match(r"^([a-z][a-z0-9-]*)(?:\([^)]+\))?(!)?:\s+\S", stripped)
        if not match:
            continue
        commit_type, bang = match.group(1), match.group(2)
        if commit_type in release_types or bang:
            return stripped
    breaking = re.search(r"(?im)^[ \t]*BREAKING[ -]CHANGE:[ \t]*\S", text)
    if breaking:
        return "BREAKING CHANGE footer"
    return None


def parse_base(version: str) -> tuple[int, int, int]:
    version = version.strip()
    if version.startswith("v"):
        version = version[1:]
    version = version.split("+", 1)[0].split("-", 1)[0]
    parts = version.split(".")
    if len(parts) != 3:
        fail(f"invalid semver base {version!r}")
    return tuple(int(part) for part in parts)


def enforce_published_baseline(candidate: str, origin: str, *, required: bool) -> None:
    """Reject any next-version candidate that is not strictly newer.

    The highest published release is the monotonicity floor: an equal or lower
    candidate would attempt immutable version reuse. `required` is set for the
    premain -> main promotion, where the workflow always supplies the baseline.
    """
    if not published_baseline:
        if required and not published_baseline_provided:
            fail(
                "premain -> main promotion requires the highest published release "
                "baseline; pass --published-baseline (empty means nothing is published yet)"
            )
        return
    if parse_base(candidate) <= parse_base(published_baseline):
        fail(
            f"{origin} candidate {candidate} must be strictly greater than the highest published release "
            f"{published_baseline}; an equal or lower candidate would attempt to reuse "
            "an already published version"
        )


def read_json(path: str) -> object:
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except FileNotFoundError:
        fail(f"missing {path}")


def pending_stable_promotion_version() -> str:
    manifest = read_json(".release-please-manifest.json").get(".", "")

    if not isinstance(manifest, str) or not rc_version_re.match(manifest):
        fail(
            "premain -> main promotion must carry a single-manifest RC "
            f"with X.Y.Z-rc or X.Y.Z-rc.N syntax; .release-please-manifest.json is {manifest!r}"
        )
    return manifest


title, body, commits = read_metadata()
aggregate = "\n\n".join([title, body, *commits])
pr_text = "\n\n".join([title, body])

if base == "premain" and head == "release-please--branches--premain":
    if not rc_title_re.fullmatch(title):
        fail(f"generated premain release-please PR must be RC-shaped, got {title!r}")
    print(f"promotion-release-driver: PASS (generated premain RC PR {title!r})")
    raise SystemExit(0)

if base == "main" and head == "release-please--branches--main":
    if not stable_title_re.fullmatch(title) or any_rc_re.search(title):
        fail(f"generated main release-please PR must be stable-shaped, got {title!r}")
    print(f"promotion-release-driver: PASS (generated main stable PR {title!r})")
    raise SystemExit(0)

if base == "premain":
    if head != "staging":
        fail(f"premain promotion PR head must be staging, got {head!r}")
    # The footer's token is judged before any version is derived from it, on
    # this lane and the next: a scoped or banged footer states the same release
    # intent as a plain one, so it is refused rather than skipped.
    enforce_plain_release_as_footers(pr_text)
    versions, superseded_versions = effective_premain_release_as(
        title, body, commits
    )
    invalid = [version for version in versions if not rc_version_re.match(version)]
    if invalid:
        fail(
            "staging -> premain Release-As footers must be RC-shaped "
            f"X.Y.Z-rc or X.Y.Z-rc.N, got {', '.join(invalid)}"
        )
    if versions:
        for version in versions:
            enforce_published_baseline(
                version, "staging -> premain Release-As footer", required=False
            )
        superseded = ""
        if superseded_versions:
            superseded = (
                "; superseded older Release-As "
                + ", ".join(superseded_versions)
            )
        print(
            "promotion-release-driver: PASS "
            f"(staging -> premain effective RC Release-As {', '.join(versions)}"
            f"{superseded})"
        )
        raise SystemExit(0)
    driver = release_eligible_driver(aggregate)
    if driver:
        print(
            "promotion-release-driver: PASS "
            f"(staging -> premain release-eligible driver {driver!r})"
        )
        raise SystemExit(0)
    fail(
        "staging -> premain promotion lacks a release-eligible conventional "
        "commit or RC-shaped Release-As footer; release-please would be "
        "allowed to report 'No user facing commits'"
    )

if base == "main":
    if head != "premain":
        fail(f"main promotion PR head must be premain, got {head!r}")
    if any_rc_title_re.search(title):
        fail(
            "premain -> main PR title must not be RC-shaped, got "
            f"{title!r}; the title must name the stable release (for example "
            "'fix(release): promote TableTheory 7.1.0 to main for the stable "
            "release'), and the body may cite the release candidate"
        )
    # Body prose may name the candidate; a Release-As footer may not release on
    # one. This replaces the whole-text refusal that failed promotions #914 and
    # #933, and closes the same gap for footers the strict matcher cannot parse:
    # the hash separator, a lower-case key, a continuation line -- blank lines
    # included -- a CR-delimited footer, and the same lines inside a
    # BEGIN_COMMIT_OVERRIDE block or a code fence, which are body text and so
    # covered by the whole-text scan. A scoped or banged footer is refused
    # before any of that, because release-please derives its version too.
    enforce_plain_release_as_footers(pr_text)
    enforce_stable_release_as(pr_text)
    versions = keyed_release_as_versions(pr_text)
    invalid = [
        version
        for version in versions
        if not stable_version_re.match(version) and not rc_version_re.match(version)
    ]
    if invalid:
        fail(f"invalid Release-As footer(s): {', '.join(invalid)}")
    pending_rc = pending_stable_promotion_version()
    pending_stable = pending_rc.split("-", 1)[0]
    if versions:
        mismatched = [version for version in versions if version != pending_stable]
        if mismatched:
            fail(
                "premain -> main stable Release-As footer must match the pending "
                f"RC base {pending_stable}, got {', '.join(mismatched)}"
            )
    # The next-version candidate must be strictly greater than the highest
    # published release, whatever its origin: the single manifest carries the
    # premain RC, and an optional stable Release-As footer names the same base.
    enforce_published_baseline(
        pending_rc, "premain -> main manifest", required=True
    )
    for version in versions:
        enforce_published_baseline(
            version, "premain -> main stable Release-As footer", required=True
        )
    if versions:
        print(
            "promotion-release-driver: PASS "
            f"(premain -> main pending stable promotion {pending_rc} -> {pending_stable}; explicit stable Release-As)"
        )
        raise SystemExit(0)
    print(
        "promotion-release-driver: PASS "
        f"(premain -> main pending stable promotion {pending_rc} -> {pending_stable}; manifest-derived stable Release-As)"
    )
    raise SystemExit(0)

fail(f"unsupported promotion base branch {base!r}")
PY
