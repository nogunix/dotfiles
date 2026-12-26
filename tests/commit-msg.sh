#!/usr/bin/env bash
# Check commit messages against the format in AGENTS.md ("Commit Messages").
#
# Usage:
#   tests/commit-msg.sh FILE          check one message (works as a commit-msg hook)
#   tests/commit-msg.sh --range A..B  check every non-merge commit in a range
#
# Rules:
#   - the subject is non-empty and at most 72 characters
#   - a body is separated from the subject by one blank line
#   - body lines are at most 72 characters, except lines indented by four or
#     more spaces or a tab (quoted output), lines holding a URL, and trailers
#     (Co-Authored-By: ...) in the final paragraph
#   - no runs of blank lines
#   - a bullet's continuation lines are indented two spaces (four or more is
#     quoted output), and bullets in one list are not separated by blanks
#   - Revert "...", fixup!, squash! and amend! subjects may run long
#
# Conventional Commits syntax and the no-trailing-period rule are left to
# review; this script checks layout only.
#
# A FILE given directly is treated as a commit-msg hook argument: comment
# lines and everything from the scissors line on are dropped first, as
# git's default editor cleanup would. --range checks the recorded message
# exactly, since `git commit -m` / `-F` keep such lines.
#
# Width is counted in characters, not bytes: every message is measured under
# LC_ALL=C with UTF-8 continuation bytes removed, so an em dash counts as one
# whether or not the machine (or CI container) has a UTF-8 locale.

set -euo pipefail

export LC_ALL=C
readonly MAX=72

# Print one problem per line as "<label>:<line>: <message>"; return 1 if any.
# check_message LABEL FILE STRIP: STRIP=1 drops comments and the scissors part.
check_message() {
  local label="$1" file="$2" strip="$3"
  local -a lines=() widths=()
  local line n i rc=0

  # Drop what git strips before committing (comment lines, and everything
  # from the scissors line on) so the hook sees what will be recorded.
  while IFS= read -r line || [ -n "$line" ]; do
    (( strip )) && case "$line" in
      '# ------------------------ >8 ------------------------'*) break ;;
      '#'*) continue ;;
    esac
    lines+=("$line")
  done <"$file"
  # Trailing blank lines are stripped by git too.
  n=${#lines[@]}
  while (( n > 0 )) && [ -z "${lines[n-1]}" ]; do
    unset 'lines[n-1]'
    n=$(( n - 1 ))
  done

  if (( n == 0 )) || [ -z "${lines[0]}" ]; then
    printf '%s:1: empty subject\n' "$label"
    return 1
  fi

  for (( i = 0; i < n; i++ )); do
    line="$(printf '%s' "${lines[i]}" | tr -d '\200-\277')"
    widths+=("${#line}")
  done

  case "${lines[0]}" in
    'Revert "'*|'fixup! '*|'squash! '*|'amend! '*) ;;
    *)
      if (( widths[0] > MAX )); then
        printf '%s:1: subject is %s characters (max %s)\n' \
          "$label" "${widths[0]}" "$MAX"
        rc=1
      fi
      ;;
  esac

  (( n == 1 )) && return "$rc"

  if [ -n "${lines[1]}" ]; then
    printf '%s:2: separate the subject from the body with a blank line\n' "$label"
    rc=1
  fi

  # Start of the final paragraph, where trailers live.
  local last_para=$(( n - 1 ))
  while (( last_para > 1 )) && [ -n "${lines[last_para-1]}" ]; do
    last_para=$(( last_para - 1 ))
  done
  local trailers_from=$n
  for (( i = last_para; i < n; i++ )); do
    [[ "${lines[i]}" =~ ^[A-Za-z][A-Za-z0-9-]*:\  ]] || break
  done
  (( i == n )) && trailers_from=$last_para

  local in_bullet=0 next
  for (( i = 2; i < n; i++ )); do
    line="${lines[i]}"

    if [ -z "$line" ]; then
      if [ -z "${lines[i-1]}" ]; then
        printf '%s:%s: more than one blank line in a row\n' "$label" $(( i + 1 ))
        rc=1
      fi
      next="${lines[i+1]:-}"
      if (( in_bullet )) && [[ "$next" == '- '* ]]; then
        printf '%s:%s: blank line between bullets of one list\n' "$label" $(( i + 1 ))
        rc=1
      fi
      in_bullet=0
      continue
    fi

    if [[ "$line" == '- '* ]]; then
      in_bullet=1
    elif (( in_bullet )) && (( i < trailers_from )) &&
         [[ "$line" != '  '* || ( "$line" == '   '* && "$line" != '    '* ) ]]; then
      printf '%s:%s: indent a bullet'\''s continuation by two spaces\n' \
        "$label" $(( i + 1 ))
      rc=1
    fi

    (( i >= trailers_from )) && continue
    case "$line" in
      '    '*|$'\t'*|*://*) continue ;;
    esac
    if (( widths[i] > MAX )); then
      printf '%s:%s: line is %s characters (max %s)\n' \
        "$label" $(( i + 1 )) "${widths[i]}" "$MAX"
      rc=1
    fi
  done

  return "$rc"
}

case "${1:-}" in
  --range)
    range="${2:?usage: tests/commit-msg.sh --range A..B}"
    tmp="$(mktemp "${TMPDIR:-/tmp}/commit-msg.XXXXXX")"
    trap 'rm -f "$tmp"' EXIT
    # Resolve the list first: a failure inside a process substitution would
    # be lost, and an unknown range would then pass as "0 commit(s) ok".
    commits="$(git rev-list --no-merges --reverse "$range")" || {
      printf 'commit-msg: cannot resolve range %s\n' "$range" >&2
      exit 2
    }
    rc=0 count=0
    while IFS= read -r sha; do
      [ -n "$sha" ] || continue
      count=$(( count + 1 ))
      git log -1 --format=%B "$sha" >"$tmp"
      check_message "$(git rev-parse --short "$sha")" "$tmp" 0 || rc=1
    done <<<"$commits"
    if (( rc == 0 )); then
      printf 'commit-msg: %s commit(s) in %s ok\n' "$count" "$range"
    fi
    exit "$rc"
    ;;
  ''|-h|--help)
    sed -n '2,7s/^# \{0,1\}//p' "$0" >&2
    exit 2
    ;;
  *)
    check_message "$1" "$1" 1
    ;;
esac
