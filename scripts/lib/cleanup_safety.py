#!/usr/bin/env python3
"""Ownership proof before any recursive delete in this repository's tooling.

Every delete in this repository runs on a machine that also holds the operator's
home directory, the registered product checkouts and surviving uncommitted
work. A delete is therefore only allowed after the target has been *proved* to
be a strict descendant of an explicitly owned root, with symlinks resolved and
every broad or ambiguous target refused before anything is removed.

The rules are deliberately the same in this module and its shell twin
``cleanup_safety.sh``; the two are kept in step by hand. There is no Node twin
to keep in step: the Node tooling in ``scripts/`` removes only a scratch tree it
created itself with ``mkdtemp``, which is the ownership proof recorded for it.

* the owned root and the target must both be absolute, so an empty or relative
  override can never fall back to the process working directory;
* the owned root must be either inside this checkout or a directory this run
  created under the system temporary directory. Refusing every other root is
  what keeps a mis-rooted scratch path away from a sibling checkout;
* the target must be lexically inside the owned root (this refuses ``..``
  escapes and absolute reassignment) *and* inside it after symlinks are
  resolved (this refuses a redirect through a symlinked ancestor);
* a symlinked target is refused rather than followed;
* ``/``, the user's home, the process working directory and this checkout are
  refused as targets, as is anything that contains one of them;
* an unsafe target raises :class:`UnsafeCleanup` *before* the delete, so cleanup
  error handling can never hide it. Nothing here swallows an error.
"""

from __future__ import annotations

import os
import shutil
import tempfile
from pathlib import Path

# The checkout this module belongs to. Refusing to delete it, or anything that
# contains it, is what stops a mis-rooted scratch path from erasing the work
# tree the caller is standing in.
REPO_ROOT = Path(__file__).resolve().parents[2]


class UnsafeCleanup(ValueError):
    """A delete target could not be proved owned, so nothing was deleted."""


def _absolute(value: str | os.PathLike[str], label: str) -> Path:
    """Return ``value`` as an absolute path, refusing empty and relative input."""
    raw = str(value).strip()
    if not raw:
        raise UnsafeCleanup(f"{label} is empty; a delete target must name an owned path")
    if raw.startswith("~"):
        raise UnsafeCleanup(
            f"{label} is home-relative ({raw!r}); an owned path must be absolute and explicit"
        )
    path = Path(raw)
    if not path.is_absolute():
        raise UnsafeCleanup(
            f"{label} is relative ({raw!r}); an owned path must be absolute, never the working directory"
        )
    return path


def _protected_paths() -> dict[str, Path]:
    """Paths a delete may never touch, keyed by the label used in the error."""
    return {
        "the filesystem root": Path(os.sep),
        "the user's home directory": Path(os.path.expanduser("~")).resolve(),
        "the process working directory": Path.cwd().resolve(),
        "this checkout": REPO_ROOT,
    }


def _allowed_temp_roots() -> tuple[Path, ...]:
    """Directories a run may create an owned scratch tree in.

    ``tempfile.gettempdir()`` honors ``TMPDIR``, and the documented shared
    defaults (``/tmp/theorycloud-tabletheory-source``) live in the platform
    temporary directory, so both are accepted. The shared directory itself is
    still refused as an owned root.
    """
    candidates = [tempfile.gettempdir(), os.sep + "tmp", os.sep + "var" + os.sep + "tmp"]
    roots: list[Path] = []
    for candidate in candidates:
        resolved = Path(os.path.realpath(candidate))
        if resolved not in roots:
            roots.append(resolved)
    return tuple(roots)


def _check_owned_root(root: str | os.PathLike[str]) -> Path:
    """Return the symlink-resolved owned root, refusing any root too broad to own."""
    root_real = Path(os.path.realpath(os.path.normpath(_absolute(root, "owned root"))))
    if root_real.parent == root_real:
        raise UnsafeCleanup(f"owned root {root_real} is the filesystem root")
    home = Path(os.path.expanduser("~")).resolve()
    if root_real == home or root_real in home.parents:
        raise UnsafeCleanup(f"owned root {root_real} is, or contains, the user's home directory")
    if root_real in REPO_ROOT.parents:
        raise UnsafeCleanup(
            f"owned root {root_real} contains this checkout; a delete must be owned by something narrower"
        )
    temp_roots = _allowed_temp_roots()
    for temp_root in temp_roots:
        if root_real == temp_root:
            raise UnsafeCleanup(
                f"owned root {root_real} is a shared temporary directory; use a directory this run created"
            )
    inside_checkout = root_real == REPO_ROOT or REPO_ROOT in root_real.parents
    if inside_checkout:
        return root_real
    for temp_root in temp_roots:
        if temp_root in root_real.parents:
            return root_real
    raise UnsafeCleanup(
        f"owned root {root_real} is neither inside {REPO_ROOT} nor a directory this run created "
        "under the temporary directory"
    )


def resolve_run_root(root: str | os.PathLike[str], *, label: str = "run root") -> Path:
    """Return the resolved ``root`` after proving it is a directory this run owns.

    Removing a scratch tree means removing the tree itself, so the owned-root
    proof (rather than the strict-descendant proof) is the one that applies. The
    accepted roots are the same as for :func:`resolve_owned_target`: a directory
    inside this checkout, or one this run created under the temporary directory.
    """
    root_real = _check_owned_root(root)
    if not root_real.is_dir():
        raise UnsafeCleanup(f"{label} {root_real} is not an existing directory")
    if root_real.is_symlink():
        raise UnsafeCleanup(f"{label} {root_real} is a symlink; refusing to follow it")
    if root_real == REPO_ROOT:
        raise UnsafeCleanup(f"{label} {root_real} is this checkout")
    for name, path in _protected_paths().items():
        if root_real == path:
            raise UnsafeCleanup(f"{label} {root_real} is {name}")
        if root_real in path.parents:
            raise UnsafeCleanup(f"{label} {root_real} contains {name}: {path}")
    return root_real


def resolve_owned_target(
    target: str | os.PathLike[str],
    root: str | os.PathLike[str],
    *,
    label: str = "cleanup target",
) -> Path:
    """Return the resolved ``target`` after proving ``root`` owns it."""
    root_input = _absolute(root, "owned root")
    target_input = _absolute(target, label)
    root_real = _check_owned_root(root_input)

    # Lexical containment. ``normpath`` collapses ``..`` without following
    # symlinks, so a target that only *looks* like a descendant is refused.
    root_lexical = Path(os.path.normpath(root_input))
    target_lexical = Path(os.path.normpath(target_input))
    if target_lexical == root_lexical or root_lexical not in target_lexical.parents:
        raise UnsafeCleanup(
            f"{label} {target_lexical} is not a strict descendant of the owned root {root_lexical}"
        )

    if target_lexical.is_symlink():
        raise UnsafeCleanup(f"{label} {target_lexical} is a symlink; refusing to follow it")

    # Symlink-resolved containment. A symlinked ancestor inside the owned root
    # would otherwise redirect the delete outside it.
    target_real = Path(os.path.realpath(target_lexical))
    if target_real == root_real or root_real not in target_real.parents:
        raise UnsafeCleanup(
            f"{label} {target_real} resolves outside the owned root {root_real}"
        )

    protected = _protected_paths()
    for name, path in protected.items():
        if target_real == path:
            raise UnsafeCleanup(f"{label} {target_real} is {name}")
        if target_real in path.parents:
            raise UnsafeCleanup(f"{label} {target_real} contains {name}: {path}")

    if target_real.exists():
        if not root_real.is_dir():
            raise UnsafeCleanup(f"owned root {root_real} is not an existing directory")
        if target_real.is_symlink():
            raise UnsafeCleanup(f"{label} {target_real} is a symlink; refusing to follow it")
    return target_real


def safe_rmtree(
    target: str | os.PathLike[str],
    root: str | os.PathLike[str],
    *,
    label: str = "cleanup target",
) -> Path:
    """Remove ``target`` recursively only after proving ``root`` owns it."""
    resolved = resolve_owned_target(target, root, label=label)
    if resolved.exists():
        if not resolved.is_dir():
            raise UnsafeCleanup(f"{label} {resolved} is not a directory")
        shutil.rmtree(resolved)
    return resolved


def safe_rmtree_run_root(
    root: str | os.PathLike[str],
    *,
    label: str = "run root",
) -> Path:
    """Remove a scratch tree this run owns, after proving it is owned."""
    resolved = resolve_run_root(root, label=label)
    shutil.rmtree(resolved)
    return resolved


def safe_unlink(
    target: str | os.PathLike[str],
    root: str | os.PathLike[str],
    *,
    label: str = "cleanup target",
) -> Path:
    """Remove one file only after proving ``root`` owns it."""
    resolved = resolve_owned_target(target, root, label=label)
    if resolved.exists():
        if resolved.is_dir():
            raise UnsafeCleanup(f"{label} {resolved} is a directory, not a file")
        resolved.unlink()
    return resolved
