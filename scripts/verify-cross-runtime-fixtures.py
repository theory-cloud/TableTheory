#!/usr/bin/env python3
"""Pin the shared, language-neutral cross-runtime contract fixtures.

The nil/empty serialization table and the transaction-cancellation fixture are
consumed by the Go, TypeScript and Python suites. Each runtime asserts its own
column, so a divergence in a runtime already fails that runtime's own test. What
nothing asserted until now is the fixture wiring itself: a fixture row or case
could be dropped, renamed, or a runtime could quietly stop consuming its
fixture, and no single gate would notice.

This validator is that gate. It fails when:

* a fixture file is missing or changes shape (declared runtimes/writer paths,
  representation vocabulary, per-row/per-case required keys);
* a row or case disappears or is renamed (both sets are pinned by name);
* a runtime's consumer file is deleted or stops referencing its fixture.

It intentionally does not re-run the runtime assertions: it pins the shared
surface they depend on. `scripts/verify-cross-runtime-contracts.sh` runs both.
"""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any

import yaml

REPO_ROOT = Path(__file__).resolve().parents[1]

TABLE_PATH = REPO_ROOT / "contract-tests" / "serialization" / "nil-empty-collections.yml"
CANCELLATION_PATH = (
    REPO_ROOT
    / "contract-tests"
    / "scenarios"
    / "cancellation"
    / "01-transaction-cancellation.yml"
)
LIFECYCLE_PATH = REPO_ROOT / "contract-tests" / "serialization" / "lifecycle-clocks.yml"
LIFECYCLE_TIMESTAMPS_PATH = (
    REPO_ROOT / "contract-tests" / "serialization" / "lifecycle-timestamps.yml"
)
ATOMIC_PRIMITIVES_PATH = (
    REPO_ROOT / "contract-tests" / "serialization" / "atomic-primitives.yml"
)
ISR_CREATION_PATH = REPO_ROOT / "contract-tests" / "isr-creation" / "accounting.yml"

# The vocabulary and shape both fixtures must keep. These are the contract the
# three runtimes are written against; widening them is a deliberate change that
# must update every runtime and this pin together.
EXPECTED_RUNTIMES = ["go", "ts", "py"]
EXPECTED_WRITER_PATHS = ["put", "transact_write"]
EXPECTED_REPRESENTATIONS = {"NULL", "L", "M", "BOOL", "N", "S", "ABSENT"}
EXPECTED_ROW_FIELDS = [
    "nil_list",
    "empty_list",
    "nil_map",
    "empty_map",
    "nil_list_omit",
    "empty_list_omit",
    "nil_map_omit",
    "empty_map_omit",
    "false_bool",
    "zero_number",
    "empty_set",
    "nested_nil_list",
    "nested_empty_list",
    "nested_nil_map",
    "nested_empty_map",
]
EXPECTED_ROW_KEYS = {"field", "container", "omitempty", "expect"}
EXPECTED_CASE_NAMES = [
    "none_then_conditional_check_failed",
    "none_then_conflict_then_conditional",
    "all_none",
    "empty_reason_list",
    "throttling_error",
    "provisioned_throughput_exceeded",
    "unknown_code_is_generic",
    "missing_code_keeps_position",
    "transport_error_not_reclassified",
]
EXPECTED_CASE_KEYS = {"name", "kind", "expect"}
EXPECTED_CASE_KINDS = {"cancellation", "transport"}

# The lifecycle-clock table pins stamping per writer path. Widening any of these
# lists is a deliberate contract change that must update every runtime and this
# pin together.
EXPECTED_LIFECYCLE_NAME = "lifecycle-clocks"
EXPECTED_LIFECYCLE_MODES = ["fixed", "advancing", "missing"]
EXPECTED_LIFECYCLE_STAMPS = ["advancing_first", "advancing_second", "fixed"]
EXPECTED_LIFECYCLE_EXPECTATIONS = {
    "stamp_fixed",
    "stamp_first",
    "stamp_second",
    "wall_clock",
}
EXPECTED_LIFECYCLE_ROW_KEYS = {
    "mode",
    "expect",
    "exact_equality_supported",
    # A managed timestamp is stored as the UTC text of its instant, so the value
    # of an instant does not depend on the zone of the host that wrote it. Every
    # row states it, because every row's runtime suite asserts it.
    "wall_clock_utc",
}
OPTIONAL_LIFECYCLE_ROW_KEYS = {"put_equals_transact_write"}

# Every runtime's consumer of each fixture, and the fixture name it must
# reference. A runtime that stops reading its fixture drops out of the contract
# silently; this pin makes that a hard failure.
# The managed-timestamp table pins opt-in stamping: created_at is written once,
# updated_at advances, and a column that was not opted in is never touched.
# Renaming or dropping a fact is a contract change that must update every runtime
# and this pin together.
EXPECTED_LIFECYCLE_TIMESTAMPS_NAME = "lifecycle-timestamps"
EXPECTED_LIFECYCLE_TIMESTAMPS_STAMPS = [
    "advancing_first",
    "advancing_second",
    "advancing_third",
    "caller_supplied",
]
EXPECTED_LIFECYCLE_TIMESTAMPS_EXPECTATIONS = {
    "stamp_first",
    "stamp_second",
    "caller_supplied",
    "moved_on",
}
EXPECTED_LIFECYCLE_TIMESTAMPS_FACTS = [
    "created_at_after_first_put",
    "created_at_after_same_value_second_put",
    "created_at_after_same_value_update",
    "created_at_after_second_put",
    "created_at_after_uncreated_copy_batch_write",
    "created_at_after_uncreated_copy_put",
    "created_at_after_uncreated_copy_transactional_put",
    "created_at_after_update",
    "not_opted_in_created_at_after_put",
    "updated_at_after_first_put",
    "updated_at_after_same_value_second_put",
    "updated_at_after_second_put",
    "updated_at_after_update",
]

# The atomic-primitives table pins the two single-item primitives every runtime
# must implement identically.
EXPECTED_ATOMIC_NAME = "atomic-primitives"
EXPECTED_ATOMIC_PRIMITIVES = ["advance", "increment"]
EXPECTED_ATOMIC_EXPECTATIONS = {"true", "false"}
EXPECTED_ATOMIC_FACTS = [
    "advance_backwards_keeps_the_higher_value",
    "advance_backwards_reports_not_advanced",
    "advance_equal_reports_not_advanced",
    "advance_forward_reports_advanced",
    "advance_from_absent_reports_advanced",
    "increment_accepts_a_negative_operand",
    "increment_accumulates",
    "increment_fresh_item_reports_operand",
    "increment_reports_the_written_value",
]

# The ISR creation-accounting fixture pins the fleet-wide creation cap every
# runtime must implement identically: key derivation that scopes a budget to a
# tenant + route pattern + policy version (not to a process), the refusal
# vocabulary consumers branch on, the admission decision for a strongly
# consistent snapshot, and the expiry rule that keeps reaping away from fresh
# content. Widening any list below is a deliberate contract change that must
# update all three runtimes and this pin together.
EXPECTED_ISR_SCHEMA = "isr_creation_accounting.v1"
EXPECTED_ISR_RUNTIME_KEYS = ["go", "python", "typescript"]
EXPECTED_ISR_KEY_VECTORS = [
    "scope canonical string",
    "scope digest",
    "budget key",
    "entry key for a param variant",
    "entry key for another query variant",
    "tenant scopes the budget",
    "route scopes the budget",
    "policy version scopes the budget",
]
EXPECTED_ISR_KEY_OPS = {"scope_canonical", "scope_digest", "budget_key", "entry_key"}
EXPECTED_ISR_REFUSAL_CODES = [
    "isr_creation_capacity_exceeded",
    "isr_creation_already_fresh",
    "isr_creation_lease_held",
    "isr_creation_lease_expired",
    "isr_creation_not_owner",
    "isr_creation_capacity_config_mismatch",
    "isr_creation_schema_unsupported",
    "isr_creation_contended",
    "isr_creation_invalid_request",
]
EXPECTED_ISR_RETRY_CLASSES = ["condition_failed", "transaction_conflict"]
EXPECTED_ISR_PROPAGATE_CLASSES = [
    "throttled",
    "transaction_failed",
    "item_not_found",
    "unknown_error",
]
EXPECTED_ISR_READ_CONSISTENCY = [
    "the entry read is strongly consistent",
    "the budget read is strongly consistent",
    "the expired-row query is strongly consistent",
]
EXPECTED_ISR_READ_OPS = {"get_item", "query"}
EXPECTED_ISR_DECISION_CASES = [
    "no scope yet admits and asks for the budget row",
    "below the cap admits a counted entry",
    "at the cap with no entry is the capacity refusal",
    "a fresh entry is served and never rewritten",
    "a stale entry is renewed in place even at the cap",
    "a live lease held by another owner is not stolen",
    "a live lease held by the same owner is renewed with its own token",
    "an expired lease is taken over without a second slot",
    "a foreign capacity configuration fails closed",
    "an unsupported budget schema fails closed",
    "an absent schema version is read as v1",
]
EXPECTED_ISR_DECISION_KINDS = {"admit_new", "admit_takeover", "renew", "refuse", "error"}
EXPECTED_ISR_REAP_CASES = [
    "a fresh entry inside its window is not reclaimable",
    "a fresh entry at its boundary is reclaimable",
    "a fresh entry past its window is reclaimable",
    "a fresh row without a boundary is not reclaimable",
    "a live lease is not reclaimable",
    "an expired lease is reclaimable",
    "an unknown state is not reclaimable",
]

CONSUMERS = [
    ("go", TABLE_PATH.name, "pkg/marshal/preflight_conformance_test.go"),
    ("ts", TABLE_PATH.name, "ts/test/unit/preflight-conformance.test.ts"),
    ("py", TABLE_PATH.name, "py/tests/unit/test_preflight_conformance.py"),
    (
        "go",
        CANCELLATION_PATH.name,
        "contract-tests/runners/go/transaction_cancellation_contract_test.go",
    ),
    (
        "ts",
        CANCELLATION_PATH.name,
        "contract-tests/runners/ts/test/contract.cancellation.test.ts",
    ),
    (
        "py",
        CANCELLATION_PATH.name,
        "contract-tests/runners/py/test_contract_cancellation.py",
    ),
    (
        "go",
        LIFECYCLE_PATH.name,
        "pkg/marshal/preflight_lifecycle_conformance_test.go",
    ),
    (
        "ts",
        LIFECYCLE_PATH.name,
        "ts/test/unit/lifecycle-clock-conformance.test.ts",
    ),
    (
        "py",
        LIFECYCLE_PATH.name,
        "py/tests/unit/test_lifecycle_clock_conformance.py",
    ),
    (
        "go",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "pkg/query/lifecycle_timestamps_conformance_test.go",
    ),
    (
        "go",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "pkg/query/created_at_set_once_test.go",
    ),
    (
        "ts",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "ts/test/unit/lifecycle-timestamps-conformance.test.ts",
    ),
    (
        "py",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "py/tests/unit/test_lifecycle_timestamps_conformance.py",
    ),
    (
        "ts",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "ts/test/unit/created-at-set-once.test.ts",
    ),
    (
        "py",
        LIFECYCLE_TIMESTAMPS_PATH.name,
        "py/tests/unit/test_created_at_set_once.py",
    ),
    (
        "go",
        ATOMIC_PRIMITIVES_PATH.name,
        "internal/theorydb/atomic_conformance_test.go",
    ),
    (
        "ts",
        ATOMIC_PRIMITIVES_PATH.name,
        "ts/test/unit/atomic-primitives-conformance.test.ts",
    ),
    (
        "py",
        ATOMIC_PRIMITIVES_PATH.name,
        "py/tests/unit/test_atomic_primitives_conformance.py",
    ),
    (
        "go",
        ISR_CREATION_PATH.name,
        "pkg/isrcreation/fixture_test.go",
    ),
    (
        "ts",
        ISR_CREATION_PATH.name,
        "ts/test/unit/isr-creation-conformance.test.ts",
    ),
    (
        "py",
        ISR_CREATION_PATH.name,
        "py/tests/unit/test_isr_creation_conformance.py",
    ),
]


def load_yaml(path: Path) -> Any:
    if not path.is_file():
        raise SystemExit(f"cross-runtime-fixtures: FAIL (missing fixture {path})")
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def check_serialization_table(problems: list[str]) -> None:
    table = load_yaml(TABLE_PATH)
    if not isinstance(table, dict):
        problems.append(f"{TABLE_PATH.name}: not a mapping")
        return

    if table.get("version") != 1:
        problems.append(f"{TABLE_PATH.name}: version must be 1")
    if table.get("runtimes") != EXPECTED_RUNTIMES:
        problems.append(
            f"{TABLE_PATH.name}: runtimes must be {EXPECTED_RUNTIMES}, "
            f"got {table.get('runtimes')!r}"
        )
    if table.get("writer_paths") != EXPECTED_WRITER_PATHS:
        problems.append(
            f"{TABLE_PATH.name}: writer_paths must be {EXPECTED_WRITER_PATHS}, "
            f"got {table.get('writer_paths')!r}"
        )
    declared_reps = table.get("representations")
    if not isinstance(declared_reps, list) or set(declared_reps) != EXPECTED_REPRESENTATIONS:
        problems.append(
            f"{TABLE_PATH.name}: representations must be "
            f"{sorted(EXPECTED_REPRESENTATIONS)}, got {declared_reps!r}"
        )

    rows = table.get("rows")
    if not isinstance(rows, list):
        problems.append(f"{TABLE_PATH.name}: rows must be a list")
        return

    row_fields = [row.get("field") for row in rows if isinstance(row, dict)]
    if row_fields != EXPECTED_ROW_FIELDS:
        problems.append(
            f"{TABLE_PATH.name}: rows changed; expected {EXPECTED_ROW_FIELDS}, "
            f"got {row_fields}"
        )

    for row in rows:
        if not isinstance(row, dict):
            problems.append(f"{TABLE_PATH.name}: row is not a mapping")
            continue
        field = row.get("field", "<unnamed>")
        if set(row) != EXPECTED_ROW_KEYS:
            problems.append(f"{TABLE_PATH.name}/{field}: keys must be {sorted(EXPECTED_ROW_KEYS)}")
        expect = row.get("expect")
        if not isinstance(expect, dict):
            problems.append(f"{TABLE_PATH.name}/{field}: expect must be a mapping")
            continue
        if set(expect) != set(EXPECTED_WRITER_PATHS):
            problems.append(
                f"{TABLE_PATH.name}/{field}: expect must cover {EXPECTED_WRITER_PATHS}"
            )
            continue
        for writer_path in EXPECTED_WRITER_PATHS:
            column = expect[writer_path]
            if not isinstance(column, dict) or list(column) != EXPECTED_RUNTIMES:
                problems.append(
                    f"{TABLE_PATH.name}/{field}/{writer_path}: must have exactly "
                    f"{EXPECTED_RUNTIMES}"
                )
                continue
            for runtime in EXPECTED_RUNTIMES:
                value = column[runtime]
                if value not in EXPECTED_REPRESENTATIONS:
                    problems.append(
                        f"{TABLE_PATH.name}/{field}/{writer_path}/{runtime}: "
                        f"{value!r} is not a representation"
                    )

    cells_per_runtime = len(row_fields) * len(EXPECTED_WRITER_PATHS)
    print(
        f"cross-runtime-fixtures: table rows={len(row_fields)} "
        f"cells/runtime={cells_per_runtime} "
        f"({len(EXPECTED_WRITER_PATHS)} writer paths x {len(EXPECTED_RUNTIMES)} runtimes)"
    )


def check_cancellation_fixture(problems: list[str]) -> None:
    fixture = load_yaml(CANCELLATION_PATH)
    if not isinstance(fixture, dict):
        problems.append(f"{CANCELLATION_PATH.name}: not a mapping")
        return
    if not fixture.get("name"):
        problems.append(f"{CANCELLATION_PATH.name}: missing name")

    cases = fixture.get("cases")
    if not isinstance(cases, list) or not cases:
        problems.append(f"{CANCELLATION_PATH.name}: cases must be a non-empty list")
        return

    case_names = [case.get("name") for case in cases if isinstance(case, dict)]
    if case_names != EXPECTED_CASE_NAMES:
        problems.append(
            f"{CANCELLATION_PATH.name}: cases changed; expected {EXPECTED_CASE_NAMES}, "
            f"got {case_names}"
        )

    for case in cases:
        if not isinstance(case, dict):
            problems.append(f"{CANCELLATION_PATH.name}: case is not a mapping")
            continue
        name = case.get("name", "<unnamed>")
        if not EXPECTED_CASE_KEYS.issubset(case):
            problems.append(
                f"{CANCELLATION_PATH.name}/{name}: must declare {sorted(EXPECTED_CASE_KEYS)}"
            )
        if case.get("kind") not in EXPECTED_CASE_KINDS:
            problems.append(
                f"{CANCELLATION_PATH.name}/{name}: kind must be one of "
                f"{sorted(EXPECTED_CASE_KINDS)}"
            )
        expect = case.get("expect")
        if not isinstance(expect, dict) or "code" not in expect or "cause_recoverable" not in expect:
            problems.append(
                f"{CANCELLATION_PATH.name}/{name}: expect must declare code and cause_recoverable"
            )

    print(f"cross-runtime-fixtures: cancellation cases={len(case_names)}")


def check_lifecycle_table(problems: list[str]) -> None:
    fixture = load_yaml(LIFECYCLE_PATH)
    if not isinstance(fixture, dict):
        problems.append(f"{LIFECYCLE_PATH.name}: not a mapping")
        return

    if fixture.get("version") != 1:
        problems.append(f"{LIFECYCLE_PATH.name}: version must be 1")
    if fixture.get("name") != EXPECTED_LIFECYCLE_NAME:
        problems.append(f"{LIFECYCLE_PATH.name}: name must be {EXPECTED_LIFECYCLE_NAME}")
    if fixture.get("runtimes") != EXPECTED_RUNTIMES:
        problems.append(f"{LIFECYCLE_PATH.name}: runtimes must be {EXPECTED_RUNTIMES}")
    if fixture.get("writer_paths") != EXPECTED_WRITER_PATHS:
        problems.append(f"{LIFECYCLE_PATH.name}: writer_paths must be {EXPECTED_WRITER_PATHS}")
    if fixture.get("clock_modes") != EXPECTED_LIFECYCLE_MODES:
        problems.append(
            f"{LIFECYCLE_PATH.name}: clock_modes must be {EXPECTED_LIFECYCLE_MODES}, "
            f"got {fixture.get('clock_modes')!r}"
        )

    stamps = fixture.get("stamps")
    if not isinstance(stamps, dict) or sorted(stamps) != EXPECTED_LIFECYCLE_STAMPS:
        problems.append(
            f"{LIFECYCLE_PATH.name}: stamps must be {EXPECTED_LIFECYCLE_STAMPS}, got {stamps!r}"
        )

    expectations = fixture.get("expectations")
    if not isinstance(expectations, list) or set(expectations) != EXPECTED_LIFECYCLE_EXPECTATIONS:
        problems.append(
            f"{LIFECYCLE_PATH.name}: expectations must be "
            f"{sorted(EXPECTED_LIFECYCLE_EXPECTATIONS)}, got {expectations!r}"
        )

    rows = fixture.get("rows")
    if not isinstance(rows, list):
        problems.append(f"{LIFECYCLE_PATH.name}: rows must be a list")
        return
    modes = [row.get("mode") for row in rows if isinstance(row, dict)]
    if modes != EXPECTED_LIFECYCLE_MODES:
        problems.append(
            f"{LIFECYCLE_PATH.name}: rows changed; expected one per "
            f"{EXPECTED_LIFECYCLE_MODES}, got {modes}"
        )

    for row in rows:
        if not isinstance(row, dict):
            problems.append(f"{LIFECYCLE_PATH.name}: row is not a mapping")
            continue
        mode = row.get("mode", "<unnamed>")
        keys = set(row)
        if not EXPECTED_LIFECYCLE_ROW_KEYS.issubset(keys) or keys - (
            EXPECTED_LIFECYCLE_ROW_KEYS | OPTIONAL_LIFECYCLE_ROW_KEYS
        ):
            problems.append(
                f"{LIFECYCLE_PATH.name}/{mode}: keys must be "
                f"{sorted(EXPECTED_LIFECYCLE_ROW_KEYS)} plus optional "
                f"{sorted(OPTIONAL_LIFECYCLE_ROW_KEYS)}"
            )
        expect = row.get("expect")
        if not isinstance(expect, dict) or set(expect) != set(EXPECTED_WRITER_PATHS):
            problems.append(f"{LIFECYCLE_PATH.name}/{mode}: expect must cover {EXPECTED_WRITER_PATHS}")
            continue
        for writer_path in EXPECTED_WRITER_PATHS:
            column = expect[writer_path]
            if not isinstance(column, dict) or list(column) != EXPECTED_RUNTIMES:
                problems.append(
                    f"{LIFECYCLE_PATH.name}/{mode}/{writer_path}: must have exactly "
                    f"{EXPECTED_RUNTIMES}"
                )
                continue
            for runtime in EXPECTED_RUNTIMES:
                value = column[runtime]
                if value not in EXPECTED_LIFECYCLE_EXPECTATIONS:
                    problems.append(
                        f"{LIFECYCLE_PATH.name}/{mode}/{writer_path}/{runtime}: "
                        f"{value!r} is not an expectation"
                    )
        for key in EXPECTED_LIFECYCLE_ROW_KEYS | OPTIONAL_LIFECYCLE_ROW_KEYS:
            if key == "mode" or key == "expect" or key not in row:
                continue
            column = row[key]
            if not isinstance(column, dict) or sorted(column) != sorted(EXPECTED_RUNTIMES):
                problems.append(
                    f"{LIFECYCLE_PATH.name}/{mode}/{key}: must have exactly {EXPECTED_RUNTIMES}"
                )
                continue
            if not all(isinstance(column[runtime], bool) for runtime in EXPECTED_RUNTIMES):
                problems.append(f"{LIFECYCLE_PATH.name}/{mode}/{key}: values must be booleans")

    print(f"cross-runtime-fixtures: lifecycle modes={len(modes)}")


def check_lifecycle_timestamps_table(problems: list[str]) -> None:
    fixture = load_yaml(LIFECYCLE_TIMESTAMPS_PATH)
    if not isinstance(fixture, dict):
        problems.append(f"{LIFECYCLE_TIMESTAMPS_PATH.name}: not a mapping")
        return

    if fixture.get("version") != 1:
        problems.append(f"{LIFECYCLE_TIMESTAMPS_PATH.name}: version must be 1")
    if fixture.get("name") != EXPECTED_LIFECYCLE_TIMESTAMPS_NAME:
        problems.append(
            f"{LIFECYCLE_TIMESTAMPS_PATH.name}: name must be "
            f"{EXPECTED_LIFECYCLE_TIMESTAMPS_NAME}"
        )
    if fixture.get("runtimes") != EXPECTED_RUNTIMES:
        problems.append(f"{LIFECYCLE_TIMESTAMPS_PATH.name}: runtimes must be {EXPECTED_RUNTIMES}")

    stamps = fixture.get("stamps")
    if not isinstance(stamps, dict) or sorted(stamps) != EXPECTED_LIFECYCLE_TIMESTAMPS_STAMPS:
        problems.append(
            f"{LIFECYCLE_TIMESTAMPS_PATH.name}: stamps must be "
            f"{EXPECTED_LIFECYCLE_TIMESTAMPS_STAMPS}, got {stamps!r}"
        )

    expectations = fixture.get("expectations")
    if (
        not isinstance(expectations, list)
        or set(expectations) != EXPECTED_LIFECYCLE_TIMESTAMPS_EXPECTATIONS
    ):
        problems.append(
            f"{LIFECYCLE_TIMESTAMPS_PATH.name}: expectations must be "
            f"{sorted(EXPECTED_LIFECYCLE_TIMESTAMPS_EXPECTATIONS)}, got {expectations!r}"
        )

    problems.extend(
        _check_fact_columns(
            LIFECYCLE_TIMESTAMPS_PATH.name,
            fixture.get("facts"),
            EXPECTED_LIFECYCLE_TIMESTAMPS_FACTS,
            EXPECTED_LIFECYCLE_TIMESTAMPS_EXPECTATIONS,
        )
    )
    print(
        f"cross-runtime-fixtures: lifecycle-timestamps facts="
        f"{len(EXPECTED_LIFECYCLE_TIMESTAMPS_FACTS)}"
    )


def check_atomic_primitives_table(problems: list[str]) -> None:
    fixture = load_yaml(ATOMIC_PRIMITIVES_PATH)
    if not isinstance(fixture, dict):
        problems.append(f"{ATOMIC_PRIMITIVES_PATH.name}: not a mapping")
        return

    if fixture.get("version") != 1:
        problems.append(f"{ATOMIC_PRIMITIVES_PATH.name}: version must be 1")
    if fixture.get("name") != EXPECTED_ATOMIC_NAME:
        problems.append(f"{ATOMIC_PRIMITIVES_PATH.name}: name must be {EXPECTED_ATOMIC_NAME}")
    if fixture.get("runtimes") != EXPECTED_RUNTIMES:
        problems.append(f"{ATOMIC_PRIMITIVES_PATH.name}: runtimes must be {EXPECTED_RUNTIMES}")

    primitives = fixture.get("primitives")
    if not isinstance(primitives, list) or sorted(primitives) != EXPECTED_ATOMIC_PRIMITIVES:
        problems.append(
            f"{ATOMIC_PRIMITIVES_PATH.name}: primitives must be "
            f"{EXPECTED_ATOMIC_PRIMITIVES}, got {primitives!r}"
        )

    problems.extend(
        _check_fact_columns(
            ATOMIC_PRIMITIVES_PATH.name,
            fixture.get("facts"),
            EXPECTED_ATOMIC_FACTS,
            EXPECTED_ATOMIC_EXPECTATIONS,
        )
    )
    print(f"cross-runtime-fixtures: atomic-primitives facts={len(EXPECTED_ATOMIC_FACTS)}")


def check_isr_creation_table(problems: list[str]) -> None:
    fixture = load_yaml(ISR_CREATION_PATH)
    if not isinstance(fixture, dict):
        problems.append(f"{ISR_CREATION_PATH.name}: not a mapping")
        return

    if fixture.get("schema") != EXPECTED_ISR_SCHEMA:
        problems.append(
            f"{ISR_CREATION_PATH.name}: schema must be {EXPECTED_ISR_SCHEMA}, "
            f"got {fixture.get('schema')!r}"
        )

    # The fixture names the document it is the executable form of. A fixture
    # whose source document vanished is a contract with no statement behind it.
    source = fixture.get("source")
    if not isinstance(source, str) or not (REPO_ROOT / source).is_file():
        problems.append(f"{ISR_CREATION_PATH.name}: source {source!r} is not a file in this repo")

    runtimes = fixture.get("runtimes")
    if not isinstance(runtimes, dict) or sorted(runtimes) != EXPECTED_ISR_RUNTIME_KEYS:
        problems.append(
            f"{ISR_CREATION_PATH.name}: runtimes must be {EXPECTED_ISR_RUNTIME_KEYS}, "
            f"got {sorted(runtimes) if isinstance(runtimes, dict) else runtimes!r}"
        )
    else:
        for runtime, consumer in runtimes.items():
            if not (REPO_ROOT / consumer).is_file():
                problems.append(
                    f"{ISR_CREATION_PATH.name}: {runtime} consumer {consumer} is missing"
                )

    def rows(key: str) -> list[dict[str, Any]]:
        value = fixture.get(key)
        if not isinstance(value, list) or not value:
            problems.append(f"{ISR_CREATION_PATH.name}: {key} must be a non-empty list")
            return []
        if not all(isinstance(row, dict) for row in value):
            problems.append(f"{ISR_CREATION_PATH.name}: {key} rows must be mappings")
            return []
        return value

    key_vectors = rows("key_vectors")
    names = [row.get("name") for row in key_vectors]
    if names != EXPECTED_ISR_KEY_VECTORS:
        problems.append(
            f"{ISR_CREATION_PATH.name}: key_vectors changed; expected "
            f"{EXPECTED_ISR_KEY_VECTORS}, got {names}"
        )
    for row in key_vectors:
        name = row.get("name", "<unnamed>")
        op = row.get("op")
        if op not in EXPECTED_ISR_KEY_OPS:
            problems.append(
                f"{ISR_CREATION_PATH.name}/key_vectors/{name}: op {op!r} is not one of "
                f"{sorted(EXPECTED_ISR_KEY_OPS)}"
            )
            continue
        # Every vector must pin an observable: a value, a key, or the fact that a
        # scope input moves the budget partition.
        if op in {"scope_canonical", "scope_digest"} and not row.get("expect"):
            problems.append(f"{ISR_CREATION_PATH.name}/key_vectors/{name}: missing expect")
        if op == "budget_key" and not (row.get("expect_partition") or row.get("expect_partition_not")):
            problems.append(
                f"{ISR_CREATION_PATH.name}/key_vectors/{name}: budget_key must pin "
                "expect_partition or expect_partition_not"
            )
        if op == "entry_key" and not (row.get("cache_key") and row.get("expect_sort")):
            problems.append(
                f"{ISR_CREATION_PATH.name}/key_vectors/{name}: entry_key must pin "
                "cache_key and expect_sort"
            )

    refusal_codes = fixture.get("refusal_codes")
    if refusal_codes != EXPECTED_ISR_REFUSAL_CODES:
        problems.append(
            f"{ISR_CREATION_PATH.name}: refusal_codes changed; expected "
            f"{EXPECTED_ISR_REFUSAL_CODES}, got {refusal_codes}"
        )

    decision_cases = rows("decision_cases")
    names = [row.get("name") for row in decision_cases]
    if names != EXPECTED_ISR_DECISION_CASES:
        problems.append(
            f"{ISR_CREATION_PATH.name}: decision_cases changed; expected "
            f"{EXPECTED_ISR_DECISION_CASES}, got {names}"
        )
    for row in decision_cases:
        name = row.get("name", "<unnamed>")
        if not isinstance(row.get("now"), int) or not isinstance(row.get("capacity_limit"), int):
            problems.append(f"{ISR_CREATION_PATH.name}/decision_cases/{name}: now and capacity_limit must be ints")
        expect = row.get("expect")
        if not isinstance(expect, dict):
            problems.append(f"{ISR_CREATION_PATH.name}/decision_cases/{name}: expect must be a mapping")
            continue
        kind = expect.get("kind")
        if kind not in EXPECTED_ISR_DECISION_KINDS:
            problems.append(
                f"{ISR_CREATION_PATH.name}/decision_cases/{name}: kind {kind!r} is not one of "
                f"{sorted(EXPECTED_ISR_DECISION_KINDS)}"
            )
            continue
        # A refusal or an error must name a code the vocabulary declares; an
        # admission must not.
        code = expect.get("code")
        if kind in {"refuse", "error"} and code not in EXPECTED_ISR_REFUSAL_CODES:
            problems.append(
                f"{ISR_CREATION_PATH.name}/decision_cases/{name}: code {code!r} is not a "
                "declared refusal code"
            )
        if kind in {"admit_new", "admit_takeover", "renew"} and code is not None:
            problems.append(
                f"{ISR_CREATION_PATH.name}/decision_cases/{name}: admission must not carry a code"
            )

    classification = fixture.get("conflict_classification")
    if not isinstance(classification, dict):
        problems.append(f"{ISR_CREATION_PATH.name}: conflict_classification must be a mapping")
    else:
        retry_classes = classification.get("retry_classes")
        if retry_classes != EXPECTED_ISR_RETRY_CLASSES:
            problems.append(
                f"{ISR_CREATION_PATH.name}: retry_classes changed; expected "
                f"{EXPECTED_ISR_RETRY_CLASSES}, got {retry_classes}"
            )
        propagate_classes = classification.get("propagate_classes")
        if propagate_classes != EXPECTED_ISR_PROPAGATE_CLASSES:
            problems.append(
                f"{ISR_CREATION_PATH.name}: propagate_classes changed; expected "
                f"{EXPECTED_ISR_PROPAGATE_CLASSES}, got {propagate_classes}"
            )
        if isinstance(retry_classes, list) and isinstance(propagate_classes, list):
            overlap = set(retry_classes) & set(propagate_classes)
            if overlap:
                problems.append(
                    f"{ISR_CREATION_PATH.name}: {sorted(overlap)} cannot be both retried "
                    "and propagated"
                )
        exhaustion = classification.get("exhaustion")
        if not isinstance(exhaustion, dict):
            problems.append(
                f"{ISR_CREATION_PATH.name}: conflict_classification.exhaustion must be a mapping"
            )
        else:
            if not isinstance(exhaustion.get("attempts"), int) or exhaustion.get("attempts", 0) <= 0:
                problems.append(
                    f"{ISR_CREATION_PATH.name}: exhaustion.attempts must be a positive int"
                )
            if exhaustion.get("expect_code") != "isr_creation_contended":
                problems.append(
                    f"{ISR_CREATION_PATH.name}: exhaustion.expect_code must be "
                    "isr_creation_contended"
                )

    read_consistency = rows("read_consistency")
    names = [row.get("name") for row in read_consistency]
    if names != EXPECTED_ISR_READ_CONSISTENCY:
        problems.append(
            f"{ISR_CREATION_PATH.name}: read_consistency changed; expected "
            f"{EXPECTED_ISR_READ_CONSISTENCY}, got {names}"
        )
    declared_ops: set[str] = set()
    for row in read_consistency:
        name = row.get("name", "<unnamed>")
        op = row.get("op")
        if op not in EXPECTED_ISR_READ_OPS:
            problems.append(
                f"{ISR_CREATION_PATH.name}/read_consistency/{name}: op {op!r} is not one of "
                f"{sorted(EXPECTED_ISR_READ_OPS)}"
            )
            continue
        # The whole section exists to forbid an eventually consistent read; a row
        # that declares consistent_read: false would pin the regression.
        if row.get("consistent_read") is not True:
            problems.append(
                f"{ISR_CREATION_PATH.name}/read_consistency/{name}: consistent_read must be true"
            )
        declared_ops.add(op)
    missing_ops = EXPECTED_ISR_READ_OPS - declared_ops
    if missing_ops:
        problems.append(
            f"{ISR_CREATION_PATH.name}: read_consistency must declare {sorted(missing_ops)}"
        )

    reap_cases = rows("reap_cases")
    names = [row.get("name") for row in reap_cases]
    if names != EXPECTED_ISR_REAP_CASES:
        problems.append(
            f"{ISR_CREATION_PATH.name}: reap_cases changed; expected "
            f"{EXPECTED_ISR_REAP_CASES}, got {names}"
        )
    for row in reap_cases:
        name = row.get("name", "<unnamed>")
        if not isinstance(row.get("now"), int):
            problems.append(f"{ISR_CREATION_PATH.name}/reap_cases/{name}: now must be an int")
        if not isinstance(row.get("row"), dict):
            problems.append(f"{ISR_CREATION_PATH.name}/reap_cases/{name}: row must be a mapping")
        if not isinstance(row.get("expect_reapable"), bool):
            problems.append(
                f"{ISR_CREATION_PATH.name}/reap_cases/{name}: expect_reapable must be a boolean"
            )

    print(
        f"cross-runtime-fixtures: isr-creation key_vectors={len(key_vectors)} "
        f"decision_cases={len(decision_cases)} reap_cases={len(reap_cases)} "
        f"read_consistency={len(read_consistency)} "
        f"retry_classes={len(EXPECTED_ISR_RETRY_CLASSES)} "
        f"propagate_classes={len(EXPECTED_ISR_PROPAGATE_CLASSES)} "
        f"refusal_codes={len(EXPECTED_ISR_REFUSAL_CODES)}"
    )


def _check_fact_columns(
    fixture_name: str,
    facts: Any,
    expected_facts: list[str],
    expected_values: Any,
) -> list[str]:
    """Pin one fact per runtime column, with no missing and no extra fact."""
    problems: list[str] = []
    if not isinstance(facts, dict):
        problems.append(f"{fixture_name}: facts must be a mapping")
        return problems

    if sorted(facts) != expected_facts:
        problems.append(
            f"{fixture_name}: facts changed; expected {expected_facts}, got {sorted(facts)}"
        )

    for fact, column in facts.items():
        if not isinstance(column, dict) or sorted(column) != sorted(EXPECTED_RUNTIMES):
            problems.append(f"{fixture_name}/{fact}: must have exactly {EXPECTED_RUNTIMES}")
            continue
        for runtime in EXPECTED_RUNTIMES:
            value = column[runtime]
            if not isinstance(value, str) or value not in expected_values:
                problems.append(
                    f"{fixture_name}/{fact}/{runtime}: {value!r} is not one of "
                    f"{sorted(expected_values)}"
                )
    return problems


def check_consumers(problems: list[str]) -> None:
    for runtime, fixture_name, rel_path in CONSUMERS:
        path = REPO_ROOT / rel_path
        if not path.is_file():
            problems.append(f"{runtime} consumer missing: {rel_path}")
            continue
        if fixture_name not in path.read_text(encoding="utf-8"):
            problems.append(
                f"{runtime} consumer {rel_path} no longer references {fixture_name}"
            )
    print(f"cross-runtime-fixtures: runtime consumers pinned={len(CONSUMERS)}")


def main() -> int:
    problems: list[str] = []
    check_serialization_table(problems)
    check_cancellation_fixture(problems)
    check_lifecycle_table(problems)
    check_lifecycle_timestamps_table(problems)
    check_atomic_primitives_table(problems)
    check_isr_creation_table(problems)
    check_consumers(problems)

    if problems:
        print("cross-runtime-fixtures: FAIL", file=sys.stderr)
        for problem in problems:
            print(f"  - {problem}", file=sys.stderr)
        return 1

    print("cross-runtime-fixtures: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
