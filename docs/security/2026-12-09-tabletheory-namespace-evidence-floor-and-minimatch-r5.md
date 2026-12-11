# TableTheory namespace guidance, evidence scope and floor portability receipt R5 — THE-3825 / THE-3778 / THE-3804

- Milestone: P-THE-127, R2-TT. Assignment `asgn_20261209_tabletheory_consolidated_r5`; branch
  `tabletheory/consolidated-r5-20261209`; base `staging@67225e46db79f01f40ea7158c54121375a486b42` (merged
  #923). Consolidates THE-3852, THE-3853, THE-3864 and THE-3861.
- Maturity: **lab-bound source and CI candidate**. Every statement below comes from local source
  inspection, a real dependency measurement, or a local suite run against digest-pinned DynamoDB Local
  on this host. The one thing this receipt deliberately does **not** claim is a served namespace state:
  publication needs its own authorized step and its verification belongs to M4 (§1.4).
- Scope: the namespace agent's forward Factory trailer guidance (source only), the integration gate's
  declared evidence scope, `scripts/evidence/floor-run.sh` shell portability, and one dependency
  advisory control. No product ISR behaviour, no unrelated dependency change, no alert dismissal, no
  exception extension, no release/signing/merge rule and no history rewrite.

## 1. THE-3825 — forward Factory trailer guidance, at its source

### 1.1 Why the guidance cannot live in `AGENTS.md`

`AGENTS.md` is not a repository file. It is a materialized artifact of the published `tabletheory`
namespace agent: the `codex` install-layout profile declares `AGENTS.md` as a required `text/markdown`
template, and the file on this checkout hashes to exactly the checksum that layout publishes.

```
local  AGENTS.md   sha256 96466b8534c0e273bd2056689fb38f40329d9f385ff98e1dad939052eddb6a5e
published codex layout AGENTS.md                sha256:96466b8534c0e273bd2056689fb38f40329d9f385ff98e1dad939052eddb6a5e
```

It is also git-ignored (`.gitignore:162`) and untracked, which is why R4-F4 recorded that steward
guidance has to be published through the namespace agent rather than edited here. This change does not
touch it.

### 1.2 What was prepared, and through what

The namespace agent had no host-facing instructions draft at all — `agent_instructions_get` returned
`namespace_account_not_found` for `agent_id=tabletheory` (the agent carries 5 sectioned soul bodies, 9
skills, 0 prompts and 0 templates). The forward trailer guidance was written through the authorized MCP
path, as a **draft**:

| step | call | result |
| --- | --- | --- |
| write the source | `agent_instructions_upsert` (`agent_id=tabletheory`) | `version=1`, `lifecycle_state=draft`, body 2609 chars |
| read it back | `agent_instructions_get` | same body, `version=1`, `draft` |
| draft aggregate | `agent_interface_draft_diff` | `counts.added=19` (5 soul bodies + 9 skills + 5 install layouts), digest recorded for a publish step |

The draft states the requirement in the terms the verifier enforces: the trailer is
`Refs Factory docs/058 <assignment_id>.` on its own line; it binds to a pull request whose YAML front
matter declares `assignment_id:`; it is opt-in and forward-only, so no accepted commit is re-judged;
merges and the release commit release-please generates are exempt and an author name is never evidence;
accepted history is never rewritten to comply; and materialized files are not editable.

### 1.3 What is explicitly not claimed

Local preparation is not served proof. The draft is not published, does not appear in the draft
aggregate's listed families (the instructions overlay is, by its own contract, "never served on agent
routes in this milestone"), and nothing here demonstrates that a host materialization carries it.

### 1.4 The blocked step, named exactly

`agent_interface_publish` is a distinct step that requires
`direct_user_authorization=true`, a fresh `request_id`, and the `expected_draft_digest` from
`agent_interface_draft_diff`. That authorization is per publish action and is not implied by preparing
the source, so it is not taken here. M4 owns the sequence: deploy TheoryMCP with the change, publish,
re-materialize, then verify served/materialized agreement. The draft digest recorded in §1.2 is the
input that publish step needs.

## 2. THE-3778 part A — the integration evidence scope stopped at the Makefile

### 2.1 The gap

`make integration` runs the example lane, and #923 added the lane machinery with it: the lane script,
its module list, its exemptions, the guard that decides what belongs in that list, and the guard's
policy suite and fixtures. The integration gate declared none of them.

The failure mode is the quiet one. `scripts/` is a declared non-product path, so an undeclared file
there is not even an *unknown input*: the collector does not fall back to broad execution, nothing is
reported, and the integration record keeps verifying a tree whose lane has changed underneath it.

### 2.2 The declared inputs now

`scripts/evidence/validation-gates.json` → `gates.integration.paths` gains
`scripts/verify-example-integration.sh`, `scripts/example-integration-lanes.txt`,
`scripts/example-integration-exemptions.txt`, `scripts/example_integration_lanes.py`,
`scripts/test-example-integration-lane-policy.sh`, `scripts/fixtures/example-integration-lanes/` and
`examples/`. The standard multi-tenant lane and its ownership controls are unchanged: the lane list
still names `examples/multi-tenant`, `-p 1` still holds, and `internal/testdb` still owns and deletes
only the tables it created.

### 2.3 Controls (old fails / new passes)

| control | old | new |
| --- | --- | --- |
| `check-policy.py` on the integration scope | **FAIL**, naming all seven undeclared inputs | **PASS** |
| `test-validation-evidence.sh` scope-binding case | **7 of 7** lane inputs leave the digest unchanged | **7 of 7** change it |
| negative control (`docs/development/validation-evidence.md`, which the gate does not claim) | — | digest unchanged, so the check is not matching everything |

The mutation case reads the real registry and the real snapshot and lets the collector's own
`scope_digest` decide; nothing is stubbed. The policy check derives the module list from the tracked
lane file, so a newly listed module cannot arrive uncovered.

## 3. THE-3778 part B — `floor-run.sh` under Bash 3.2

### 3.1 Reproduction

```
/bin/bash --version        → 3.2.57(1)-release (arm64-apple-darwin26)   # and PATH `bash` resolves here
/opt/homebrew/bin/bash     → 5.3.20(1)-release
```

`--help` exits before the construct, so it does not reproduce. Any real invocation does:

```
$ /bin/bash scripts/evidence/floor-run.sh --profile floor-py3.12 --gate py
scripts/evidence/floor-run.sh: line 15: go_pin: unbound variable      exit 1
$ /opt/homebrew/bin/bash ...                                          exit 0
```

The first defect: `python_floor_setup="$(cat <<'FLOOR_SETUP' … )"`. Bash 3.2 does not honour a
here-document delimiter inside a command substitution; it scans the body for a balancing paren, ends
the substitution early, and runs the remainder as host code — which is how `go_pin`, a name that only
exists inside the body, became an unbound variable.

The second defect sat behind the first: `"${network_args[@]}"` and friends are unbound under `set -u`
on an empty array before 4.4, so the assembled `docker run` aborted for any run without
`--host-network`, a Go module cache, or a submodule gitdir.

### 3.2 Repair

- The setup is a function whose here-document is a plain redirection, which parses the same on 3.2 and
  5.x.
- Optional docker argument groups use `${group[@]+"${group[@]}"}`, the idiom the collector argv already
  used. `docker_env` is always populated and stays `"${docker_env[@]}"`.

Neither change touches an encoded toolchain pin: the Go pin is still read from `go.mod` at run time
(`go_pin="$(awk '/^toolchain /{print $2}' go.mod)"`), and no version literal was introduced.

### 3.3 Controls and proof

| control | old | new |
| --- | --- | --- |
| setup text produced by Bash 3.2 | exit 1, `go_pin: unbound variable` (58 bytes of error) | exit 0, 419 bytes |
| setup text produced by Bash 5.3 | 419 bytes, `sha256 7de26971…` | **identical** bytes and hash |
| docker argv, Bash 3.2 vs 5.3, with and without `--host-network` | aborted before assembly | byte-identical |
| `scripts/test-floor-clean-state-policy.sh` | SKIP under Bash 4, so the defect was uncovered | PASS under both shells, no skip, exercised under 3.x |
| that same test against the pre-fix helper | — | **FAIL**, replaying `line 129: go_pin: unbound variable` |
| ordinary error paths (`--help`, no `--profile`, unknown arg, unknown profile, no docker) | — | identical exit codes and messages on both shells (0 / 2 / 2 / 2 / 1) |
| real collection: `--profile floor-py3.12` **executed with `/bin/bash`** | died before any container started | **PASS**, 5 commands, record `py/floor-py3.12.json` |

The clean-state test is no longer a skip: it picks the oldest bash on the host, runs the helper's real
paths under it, and asserts the here-document-in-substitution construct cannot return (comment lines
stripped, so prose may name it and code may not use it).

## 4. THE-3804 — the bundled minimatch, and the fix that would have been false

### 4.1 The alert

Alert #115 is `GHSA-3924-r96c-gp9w` / `CVE-2026-141514`, "Proto Key Bypasses Cache-Key Weighting in
minimatch's Shared Matcher Cache" (CWE-1321): an own `__proto__` key in the options object re-parents
the cached matcher instead of landing as an own property, and `optionsKey()` scores it as no options at
all, so a later independent caller with no options retrieves the poisoned matcher. Vulnerable
`11.0.6 – 11.0.9`, first patched `11.0.10`, on `minimatch@11.0.9` in
`examples/cdk-multilang/package-lock.json`.

### 4.2 The upgrade is not available, and this was measured

The patched minimatch exists; the *copy that matters* cannot be reached.

- `aws-cdk-lib` `latest` is still `2.278.0` (no `2.279.x` is published).
- Its tarball ships the bundle: `package/node_modules/minimatch/package.json` → `11.0.9`.
- npm cannot replace a bundled dependency. Measured on npm 11.19.0: a leaf-keyed override, a
  parent-keyed override, deleting the nested lock entry, and a hand-patched entry at `11.0.12` with the
  registry integrity and `inBundle` dropped **all** leave `11.0.9` on disk after `npm ci`; `npm install`
  rewrites the entry back to `11.0.9` `inBundle:true`.
- npm's own suggested remedy is a downgrade to `2.277.0`, which fails the repo's `CDK_LIB_FLOOR`
  `2.278.0` guard and re-opens `GHSA-g3hv-75wg-m249`.

### 4.3 The rejected fix, and why it was rejected

With the lockfile entry patched to `11.0.12`, `npm audit` reported **zero** vulnerabilities while
`npm ls` and `node_modules` still held `11.0.9` — audit reads the lockfile, not the tree. Shipping that
would have turned SEC-2 green over a vulnerable install and closed #115 without fixing anything. It was
not shipped. Alert #115 is **not** dismissed and the exception is **not** extended: `expires_on` stays
`2026-12-14` and the policy file is unchanged.

### 4.4 The control that lands instead

`scripts/verify-cdk-bundled-minimatch.mjs` reads the **installed** copy, reproduces the advisory's own
proof against it, and asserts ordinary matching at the same time:

- ordinary: a case-sensitive match does not match a differently cased name; an explicit `nocase` match
  does.
- advisory: an own-`__proto__` options object followed by an independent no-options call with the same
  pattern. Poisoned on `11.0.9` (`true`), clean on `11.0.12` (`false`) — both measured.

Then it requires the reviewed policy to agree with what it observed: a reproduced defect needs exactly
the reviewed, unexpired, **visible** pair; an absent defect needs no entries at all. A lockfile that
disagrees with the tree therefore fails in whichever direction it disagrees. `--self-test` proves each
outcome fires (8 cases). `scripts/verify-cdk-synth.sh` runs it in the builds gate after `npm ci`, and
`scripts/test-npm-audit-policy.sh` fails if that wiring is removed.

## 5. Findings registered for P-THE-127

| id | finding | disposition |
| --- | --- | --- |
| R5-F1 | THE-3804 remains upstream-blocked at the copy: `aws-cdk-lib` must publish a bundle at `minimatch >= 11.0.10` | open, owner: upstream/operator. Alert #115 stays open and undismissed; the exception expires 2026-12-14 and must be re-reviewed, not renewed silently |
| R5-F2 | `npm audit` is lockfile-driven, so any lockfile-only dependency bump can green SEC-2 over an unfixed tree | controlled for this advisory by §4.4; the general shape is a tool limitation, not fixed here |
| R5-F3 | the namespace instructions overlay is "never served on agent routes in this milestone", so the prepared guidance has no served effect until M4 deploys TheoryMCP | deferred to M4 by design (§1.4) |

## 6. Validation

Local, on this host, at the committed tree:

- `make fmt` clean; `make lint` **0 issues**; `go build ./...` and `go vet ./...` clean;
  `examples/multi-tenant` build and vet clean.
- `python3 scripts/evidence/check-policy.py`: **PASS** (11 gates, 15 verified gate/profile pairs,
  6 composed, 11 execution legs).
- `scripts/test-validation-evidence.sh`: **PASS (12 checks)**, including the new scope-binding case.
- `scripts/test-floor-clean-state-policy.sh`: **PASS** under Bash 3.2 and Bash 5.3, no skip.
- `scripts/test-npm-audit-policy.sh`: **PASS**, including the bundled-minimatch control's self-test and
  its invocation from the synth gate.
- `scripts/test-example-integration-lane-policy.sh`, `scripts/test-factory-provenance-policy.sh`,
  `scripts/test-evidence-record-coverage-policy.sh`: **PASS**.
- Evidence: **10 default gate records executed and PASS** (`builds`, `coverage`, `examples-local`,
  `format`, `integration`, `lint`, `py`, `rubric`, `ts`, `unit`; the rubric composed 6), and **5 floor
  records executed and PASS** (`py/floor-py3.12` under `/bin/bash`, `py/floor-py3.15`,
  `ts/floor-node22`, `ts/floor-node26`, `go-integration/linux-arm64`), all against digest-pinned
  DynamoDB Local. Every one of the 15 pairs is stale-free, re-executed rather than reused, at
  checkout-identical modes.

## 7. Residual risks

- **The advisory is not fixed, only held.** The bundled `11.0.9` is still in
  `examples/cdk-multilang/node_modules` after `npm ci`. §4.4 makes that state impossible to hide, not
  impossible to have.
- **The guidance is not served.** §1.4. Between now and M4, a session that reads the materialized
  `AGENTS.md` will not see the trailer text; `CONTRIBUTING.md` does carry it, and
  `scripts/verify-factory-provenance.sh` enforces it regardless.
- **`examples/` is declared wholesale for the integration gate.** A change to an example the lane does
  not run will now re-execute the integration record. That is deliberate: over-executing costs time,
  under-declaring costs proof.
- **Floor collection still needs the arm64 daemon.** The floor images are digest-pinned for
  `linux/arm64`, so the producing host must scope `DOCKER_HOST` to an arm64 VM and pass
  `--dynamodb-endpoint`; this change does not make an emulated record honest, and does not claim to.
