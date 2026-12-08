#!/usr/bin/env bash
# Ownership proof before a recursive delete (shell twin of
# scripts/lib/cleanup_safety.py; keep the rules identical).
#
# Every delete in this repository runs on a machine that also holds the
# operator's home directory, the registered product checkouts and surviving
# uncommitted work. A delete is therefore only allowed after the target has been
# proved to be a strict descendant of an explicitly owned root, with symlinks
# resolved and every broad or ambiguous target refused before anything is
# removed.
#
# Usage:
#   source "${repo_root}/scripts/lib/cleanup_safety.sh"
#   cleanup_safety_rm_rf "${scratch}" "${owned_root}" "label"   # recursive
#   cleanup_safety_rm_f  "${file}"    "${owned_root}" "label"   # single file
#   resolved="$(cleanup_safety_require_owned "${target}" "${owned_root}" "label")"
#
# An unsafe target prints an actionable error to stderr and returns 1 *before*
# anything is deleted, so a trap or cleanup function can never hide it: call
# sites use `|| exit` rather than `|| true`.

# shellcheck disable=SC2034  # read by the scripts that source this file
CLEANUP_SAFETY_REPO_ROOT="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)"

cleanup_safety_error() {
  printf 'cleanup-safety: %s\n' "$*" >&2
}

_cleanup_safety_realpath_dir() {
  local dir="${1-}"
  [[ -n "${dir}" && -d "${dir}" ]] || return 1
  ( cd -P -- "${dir}" 2>/dev/null && pwd -P )
}

_cleanup_safety_absolute() {
  local value="${1-}" label="${2-}"
  if [[ -z "${value}" ]]; then
    cleanup_safety_error "${label} is empty; a delete target must name an owned path"
    return 1
  fi
  if [[ "${value}" == "~"* ]]; then
    cleanup_safety_error "${label} is home-relative (${value}); an owned path must be absolute and explicit"
    return 1
  fi
  if [[ "${value}" != /* ]]; then
    cleanup_safety_error "${label} is relative (${value}); an owned path must be absolute, never the working directory"
    return 1
  fi
}

_cleanup_safety_temp_roots() {
  # Directories a run may create an owned scratch tree in. TMPDIR is honored,
  # and the documented shared defaults live in the platform temporary
  # directory. The shared directory itself is still refused as an owned root.
  local candidate resolved
  for candidate in "${TMPDIR:-/tmp}" /tmp /var/tmp; do
    resolved="$(_cleanup_safety_realpath_dir "${candidate}")" || continue
    printf '%s\n' "${resolved}"
  done
}

# Refuse an owned root that is too broad to own anything.
_cleanup_safety_check_root() {
  local root_real="${1-}"
  local home_real pwd_real temp_root

  home_real="$(_cleanup_safety_realpath_dir "${HOME:-}")" || {
    cleanup_safety_error "HOME (${HOME:-<unset>}) is not a resolvable directory, so ownership cannot be proved"
    return 1
  }
  pwd_real="$(pwd -P)"

  if [[ "${root_real}" == "/" ]]; then
    cleanup_safety_error "owned root ${root_real} is the filesystem root"
    return 1
  fi
  if [[ "${root_real}" == "${home_real}" || "${home_real}" == "${root_real}"/* ]]; then
    cleanup_safety_error "owned root ${root_real} is, or contains, the user's home directory ${home_real}"
    return 1
  fi
  if [[ "${CLEANUP_SAFETY_REPO_ROOT}" == "${root_real}"/* ]]; then
    cleanup_safety_error "owned root ${root_real} contains this checkout ${CLEANUP_SAFETY_REPO_ROOT}"
    return 1
  fi
  while IFS= read -r temp_root; do
    [[ -n "${temp_root}" ]] || continue
    if [[ "${root_real}" == "${temp_root}" ]]; then
      cleanup_safety_error "owned root ${root_real} is a shared temporary directory; use a directory this run created"
      return 1
    fi
  done < <(_cleanup_safety_temp_roots)

  if [[ "${root_real}" == "${CLEANUP_SAFETY_REPO_ROOT}" || "${root_real}" == "${CLEANUP_SAFETY_REPO_ROOT}"/* ]]; then
    return 0
  fi
  while IFS= read -r temp_root; do
    [[ -n "${temp_root}" ]] || continue
    if [[ "${root_real}" == "${temp_root}"/* ]]; then
      return 0
    fi
  done < <(_cleanup_safety_temp_roots)

  cleanup_safety_error "owned root ${root_real} is neither inside ${CLEANUP_SAFETY_REPO_ROOT} nor a directory this run created under the temporary directory"
  return 1
}

# Print the resolved target after proving the owned root owns it.
cleanup_safety_require_owned() {
  local target="${1-}" root="${2-}" label="${3:-cleanup target}"
  local root_real target_parent target_base target_real home_real pwd_real protected

  _cleanup_safety_absolute "${root}" "owned root" || return 1
  _cleanup_safety_absolute "${target}" "${label}" || return 1

  root_real="$(_cleanup_safety_realpath_dir "${root}")" || {
    cleanup_safety_error "owned root ${root} is not a resolvable directory"
    return 1
  }
  _cleanup_safety_check_root "${root_real}" || return 1

  target_base="$(basename -- "${target}")"
  case "${target_base}" in
    '' | '.' | '..')
      cleanup_safety_error "${label} ${target} has an ambiguous final component (${target_base:-<empty>})"
      return 1
      ;;
  esac
  target_parent="$(_cleanup_safety_realpath_dir "$(dirname -- "${target}")")" || {
    cleanup_safety_error "${label} ${target} has no resolvable parent directory"
    return 1
  }
  target_real="${target_parent}/${target_base}"

  if [[ -L "${target}" ]]; then
    cleanup_safety_error "${label} ${target} is a symlink; refusing to follow it"
    return 1
  fi
  if [[ "${target_real}" != "${root_real}"/* || "${target_real}" == "${root_real}/" ]]; then
    cleanup_safety_error "${label} ${target_real} is not a strict descendant of the owned root ${root_real}"
    return 1
  fi

  home_real="$(_cleanup_safety_realpath_dir "${HOME:-}")" || home_real=""
  pwd_real="$(pwd -P)"
  for protected in "/" "${home_real}" "${pwd_real}" "${CLEANUP_SAFETY_REPO_ROOT}"; do
    [[ -n "${protected}" ]] || continue
    if [[ "${target_real}" == "${protected}" ]]; then
      cleanup_safety_error "${label} ${target_real} is a protected path"
      return 1
    fi
    if [[ "${protected}" == "${target_real}"/* ]]; then
      cleanup_safety_error "${label} ${target_real} contains the protected path ${protected}"
      return 1
    fi
  done

  printf '%s\n' "${target_real}"
}

# Print the resolved directory after proving this run owns it. Removing a
# scratch tree means removing the tree itself, so this is the owned-root proof
# rather than the strict-descendant proof.
cleanup_safety_require_run_root() {
  local root="${1-}" label="${2:-run root}" root_real protected home_real pwd_real

  _cleanup_safety_absolute "${root}" "${label}" || return 1
  root_real="$(_cleanup_safety_realpath_dir "${root}")" || {
    cleanup_safety_error "${label} ${root} is not a resolvable directory"
    return 1
  }
  _cleanup_safety_check_root "${root_real}" || return 1

  if [[ -L "${root}" ]]; then
    cleanup_safety_error "${label} ${root} is a symlink; refusing to follow it"
    return 1
  fi
  if [[ "${root_real}" == "${CLEANUP_SAFETY_REPO_ROOT}" ]]; then
    cleanup_safety_error "${label} ${root_real} is this checkout"
    return 1
  fi

  home_real="$(_cleanup_safety_realpath_dir "${HOME:-}")" || home_real=""
  pwd_real="$(pwd -P)"
  for protected in "/" "${home_real}" "${pwd_real}"; do
    [[ -n "${protected}" ]] || continue
    if [[ "${root_real}" == "${protected}" ]]; then
      cleanup_safety_error "${label} ${root_real} is a protected path"
      return 1
    fi
    if [[ "${protected}" == "${root_real}"/* ]]; then
      cleanup_safety_error "${label} ${root_real} contains the protected path ${protected}"
      return 1
    fi
  done

  printf '%s\n' "${root_real}"
}

# Delete a directory tree this run owns, after proving it is owned.
cleanup_safety_rm_tree() {
  local root="${1-}" label="${2:-run root}" resolved
  resolved="$(cleanup_safety_require_run_root "${root}" "${label}")" || return 1
  rm -rf -- "${resolved}"
}

# Delete a directory tree only after proving the owned root owns it.
cleanup_safety_rm_rf() {
  local target="${1-}" root="${2-}" label="${3:-cleanup target}" resolved
  resolved="$(cleanup_safety_require_owned "${target}" "${root}" "${label}")" || return 1
  if [[ -L "${resolved}" ]]; then
    cleanup_safety_error "${label} ${resolved} is a symlink; refusing to follow it"
    return 1
  fi
  if [[ -e "${resolved}" && ! -d "${resolved}" ]]; then
    cleanup_safety_error "${label} ${resolved} is not a directory"
    return 1
  fi
  rm -rf -- "${resolved}"
}

# Delete one file only after proving the owned root owns it.
cleanup_safety_rm_f() {
  local target="${1-}" root="${2-}" label="${3:-cleanup target}" resolved
  resolved="$(cleanup_safety_require_owned "${target}" "${root}" "${label}")" || return 1
  if [[ -d "${resolved}" && ! -L "${resolved}" ]]; then
    cleanup_safety_error "${label} ${resolved} is a directory, not a file"
    return 1
  fi
  rm -f -- "${resolved}"
}
