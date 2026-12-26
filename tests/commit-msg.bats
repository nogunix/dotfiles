#!/usr/bin/env bats

# tests/commit-msg.sh enforces the commit message format in AGENTS.md. CI runs
# it over the commits a push or pull request adds, and it doubles as a local
# commit-msg hook, so both entry points are covered here.

setup() {
  CHECK="$(cd "$BATS_TEST_DIRNAME" && pwd -P)/commit-msg.sh"
  TEST_TMP="$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/commit-msg.XXXXXX")" && pwd -P)"
  MSG="$TEST_TMP/msg"
}

teardown() {
  cd "$BATS_TEST_DIRNAME"
  [ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

# A string of N copies of character C.
repeat() {
  local s=""
  while [ "${#s}" -lt "$2" ]; do s="$s$1"; done
  printf '%s' "$s"
}

@test "accepts a subject-only message" {
  printf 'fix(tmux): keep the socket path short\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "accepts a wrapped body, bullets and trailers" {
  cat >"$MSG" <<EOF
feat(zsh): add a thing

A paragraph that is wrapped at seventy-two characters, so that every
line stays inside the limit.

- first bullet, long enough that it has to continue on the next line
  with a two-space hanging indent
- second bullet

    quoted output may run past the limit $(repeat x 80)
See https://example.com/$(repeat a 80)

Co-Authored-By: Someone With A Very Long Name Indeed <someone.with.a.long.address@example.com>
EOF
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "rejects an empty subject" {
  printf '\nbody\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":1: empty subject"* ]]
}

@test "rejects a subject over 72 characters, accepts exactly 72" {
  repeat s 72 >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]

  repeat s 73 >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":1: subject is 73 characters (max 72)"* ]]
}

@test "lets a revert or fixup subject run long" {
  printf 'Revert "%s"\n' "$(repeat s 72)" >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]

  printf 'fixup! %s\n' "$(repeat s 72)" >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
}

@test "requires a blank line after the subject" {
  printf 'subject\nbody straight after\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":2: separate the subject from the body"* ]]
}

@test "rejects an unwrapped body line" {
  printf 'subject\n\n%s\n' "$(repeat b 73)" >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":3: line is 73 characters (max 72)"* ]]
}

@test "counts characters, not bytes" {
  # 70 ASCII characters plus two em dashes: 72 characters, 76 bytes.
  printf 'subject\n\n%s\xe2\x80\x94\xe2\x80\x94\n' "$(repeat b 70)" >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
}

@test "rejects a run of blank lines" {
  printf 'subject\n\none\n\n\ntwo\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":5: more than one blank line in a row"* ]]
}

@test "rejects blank lines between bullets of one list" {
  printf 'subject\n\n- one\n\n- two\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":4: blank line between bullets of one list"* ]]
}

@test "rejects an unindented bullet continuation" {
  printf 'subject\n\n- one that wraps\nonto a flush-left line\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":4: indent a bullet's continuation by two spaces"* ]]
}

@test "rejects a three-space continuation, allows quoted output in a bullet" {
  printf 'subject\n\n- one that wraps\n   three spaces in\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 1 ]
  [[ "$output" == *":4: indent a bullet's continuation by two spaces"* ]]

  printf 'subject\n\n- one with output:\n    $ quoted %s\n' "$(repeat q 80)" >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
}

@test "allows a paragraph after a list" {
  printf 'subject\n\n- one\n- two\n\nA closing paragraph.\n' >"$MSG"
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
}

@test "a hook message drops what git strips: comments, scissors, blanks" {
  cat >"$MSG" <<EOF
subject

body
# $(repeat c 80)

# ------------------------ >8 ------------------------
$(repeat d 80)
EOF
  run "$CHECK" "$MSG"
  [ "$status" -eq 0 ]
}

@test "--range checks every non-merge commit and names the bad one" {
  command -v git >/dev/null || skip "git is not installed"
  local repo="$TEST_TMP/repo"
  git init -q "$repo"
  g() {
    git -C "$repo" -c user.name=t -c user.email=t@example.com \
      -c commit.gpgsign=false "$@"
  }

  g commit -q --allow-empty -m 'chore: root'
  g commit -q --allow-empty -m 'fix: good one'
  g commit -q --allow-empty -m "fix: bad one" -m "$(repeat b 80)"
  local bad
  bad="$(git -C "$repo" rev-parse --short HEAD)"

  cd "$repo"
  run "$CHECK" --range HEAD~1..HEAD
  [ "$status" -eq 1 ]
  [[ "$output" == "$bad:3: line is 80 characters (max 72)" ]]

  run "$CHECK" --range HEAD~2..HEAD~1
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 commit(s) in HEAD~2..HEAD~1 ok"* ]]
}

@test "prints usage without arguments" {
  run "$CHECK"
  [ "$status" -eq 2 ]
  [[ "$output" == *"--range A..B"* ]]
}

# Shared by the --range tests: a throwaway repo with signing forced off, so a
# developer's commit.gpgsign cannot break the fixture commits.
make_repo() {
  REPO="$TEST_TMP/repo"
  git init -q "$REPO"
  cd "$REPO"
  git config user.name t
  git config user.email t@example.com
  git config commit.gpgsign false
  git commit -q --allow-empty -m 'chore: root'
}

@test "--range checks the recorded message without stripping # lines" {
  command -v git >/dev/null || skip "git is not installed"
  make_repo
  # `git commit -m` keeps a #-line, so it is part of the recorded body.
  git commit -q --allow-empty -m 'fix: hidden' -m "# $(repeat h 80)"

  run "$CHECK" --range HEAD~1..HEAD
  [ "$status" -eq 1 ]
  [[ "$output" == *":3: line is 82 characters (max 72)" ]]
}

@test "--range fails on a range git cannot resolve" {
  command -v git >/dev/null || skip "git is not installed"
  make_repo

  run "$CHECK" --range does-not-exist..HEAD
  [ "$status" -eq 2 ]
  [[ "$output" == *"cannot resolve range does-not-exist..HEAD"* ]]
}

@test "--range accepts an empty range" {
  command -v git >/dev/null || skip "git is not installed"
  make_repo

  run "$CHECK" --range HEAD..HEAD
  [ "$status" -eq 0 ]
  [[ "$output" == *"0 commit(s) in HEAD..HEAD ok"* ]]
}
