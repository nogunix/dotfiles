#!/usr/bin/env bats

# Argument handling and backend routing in the xclip/xsel compatibility
# wrappers. clipboard-backend.bats only covers which backend gets *chosen*;
# this covers what each wrapper then does with it, which is where the
# copy-style compatibility promised in AGENTS.md actually lives.

setup() {
  BIN_DIR="$(cd "$BATS_TEST_DIRNAME/../zsh/.local/bin" && pwd -P)"
  TEST_TMP="$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/clipwrap.XXXXXX")" && pwd -P)"
  COPY_LOG="$TEST_TMP/copy.log"

  # An isolated bin dir so the backend choice is ours and not the host's: a
  # real xclip in /usr/bin would otherwise decide these tests for us. Only the
  # wrappers run with this PATH — the test body keeps the normal one.
  ISO="$TEST_TMP/bin"
  mkdir -p "$ISO"
  # bash too: the wrappers start with #!/usr/bin/env bash, which searches PATH.
  # mktemp and rm: xclip -f keeps a copy of its input to replay.
  for cmd in bash cat base64 tr dirname mktemp rm; do
    ln -s "$(command -v "$cmd")" "$ISO/$cmd"
  done

  # Never reach a clip-listen running on this machine: SSH/tmux cases here
  # must pick osc52, and a test payload must not land in the real clipboard.
  export CLIP_REMOTE_DISABLE=1
}

teardown() {
  [ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

# Run a wrapper seeing only the repo's bin dir and our stubs. Note `env -u`
# rather than `env -i`: a cleared environment would also drop the variables
# kcov uses to trace bash, so coverage runs would see none of this. stdin is
# closed too:
# a backend that reads it would otherwise block on the terminal whenever a test
# passes its payload as a file argument instead of on a pipe.
iso() {
  run env -u WAYLAND_DISPLAY -u DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$BIN_DIR:$ISO" COPY_LOG="$COPY_LOG" \
    ${WAYLAND_DISPLAY:+WAYLAND_DISPLAY="$WAYLAND_DISPLAY"} \
    ${DISPLAY:+DISPLAY="$DISPLAY"} \
    ${SSH_TTY:+SSH_TTY="$SSH_TTY"} \
    ${TMUX:+TMUX="$TMUX"} \
    "$@" </dev/null
}

# Same, but for a pipeline: the command string is evaluated by bash with the
# restricted PATH in force.
iso_sh() {
  iso /bin/bash -c "$1"
}

# A backend that records how it was invoked and what it was fed.
stub_backend() {
  cat >"$ISO/$1" <<'STUB'
#!/bin/bash
printf 'argv: %s\n' "$*" >>"$COPY_LOG"
printf 'stdin: ' >>"$COPY_LOG"
cat >>"$COPY_LOG"
printf '\n' >>"$COPY_LOG"
STUB
  chmod +x "$ISO/$1"
}

log() { cat "$COPY_LOG" 2>/dev/null; }

# --- refusing to read the clipboard ------------------------------------------

@test "xclip -o refuses on a copy-only backend instead of pretending" {
  SSH_TTY=/dev/pts/0 iso xclip -o -selection clipboard

  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the clipboard through the osc52 backend"* ]]
}

@test "xsel -o refuses on a copy-only backend instead of pretending" {
  SSH_TTY=/dev/pts/0 iso xsel --output --clipboard

  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot read the clipboard through the osc52 backend"* ]]
}

@test "xclip -o reads through a real local xclip" {
  stub_backend xclip
  DISPLAY=:0 iso xclip -o -selection primary

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection primary -o"* ]]
}

@test "a bare -o reads CLIPBOARD whichever tool is installed" {
  # Real xclip and xsel both default to PRIMARY; the wrappers copy to
  # CLIPBOARD, so reading must not silently switch selections.
  for wrapper in "xclip -o" "xsel -o"; do
    for tool in xclip xsel; do
      rm -f "$ISO/xclip" "$ISO/xsel"
      : >"$COPY_LOG"
      stub_backend "$tool"
      DISPLAY=:0 iso $wrapper
      [ "$status" -eq 0 ]
      case "$tool" in
        xclip) [[ "$(log)" == *"argv: -selection clipboard -o"* ]] ;;
        xsel)  [[ "$(log)" == *"argv: --output --clipboard"* ]] ;;
      esac || { echo "$wrapper via $tool: $(log)"; false; }
    done
  done
}

@test "xclip -o turns -selection=VALUE into separate arguments" {
  stub_backend xclip
  DISPLAY=:0 iso xclip -o -sel=primary

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection primary -o"* ]]
}

@test "xclip -o keeps a requested target" {
  stub_backend xclip
  DISPLAY=:0 iso xclip -o -selection clipboard -t TARGETS

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard -o -t TARGETS"* ]]
}

@test "xclip -o maps onto xsel --output when only xsel is installed" {
  stub_backend xsel
  DISPLAY=:0 iso xclip -selection primary -o

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --output --primary"* ]]
}

@test "xsel -o reads through a real local xsel" {
  stub_backend xsel
  DISPLAY=:0 iso xsel --output --primary

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --output --primary"* ]]
}

@test "xsel -o maps onto xclip -o when only xclip is installed" {
  stub_backend xclip
  DISPLAY=:0 iso xsel -p -o

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection primary -o"* ]]
}

# --- selection parsing -------------------------------------------------------

@test "xclip rejects a selection it cannot honour" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'x' | xclip -selection secondary"

  [ "$status" -eq 1 ]
  [[ "$output" == *'unsupported selection "secondary"'* ]]
}

@test "xclip accepts every spelling of the selection flag" {
  # Real xclip takes -sel as an abbreviation of -selection, with the value
  # either as the next argument or after an =.
  for spelling in "-sel primary" "-selection primary" \
                  "-sel=primary" "-selection=primary"; do
    : >"$COPY_LOG"
    stub_backend xclip
    DISPLAY=:0 iso_sh "printf 'to-primary' | xclip $spelling"

    [ "$status" -eq 0 ] || {
      echo "failed for '$spelling': $output"
      false
    }
    [[ "$(log)" == *"argv: -selection primary"* ]] || {
      echo "wrong argv for '$spelling': $(log)"
      false
    }
    [[ "$(log)" == *"stdin: to-primary"* ]]
  done
}

@test "xclip skips over an option that takes an argument" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'targeted' | xclip -t UTF8_STRING -selection clipboard"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"* ]]
  [[ "$(log)" == *"stdin: targeted"* ]]
}

# --- file arguments ----------------------------------------------------------

@test "xclip passes a file argument to the backend" {
  stub_backend xclip
  printf 'from-file' >"$TEST_TMP/a.txt"
  DISPLAY=:0 iso xclip "$TEST_TMP/a.txt"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"a.txt"* ]]
}

@test "xclip treats everything after -- as a file" {
  stub_backend xclip
  printf 'one' >"$TEST_TMP/one.txt"
  printf 'two' >"$TEST_TMP/two.txt"
  DISPLAY=:0 iso xclip -- "$TEST_TMP/one.txt" "$TEST_TMP/two.txt"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"one.txt"* ]]
  [[ "$(log)" == *"two.txt"* ]]
}

@test "xclip -f echoes the file back after copying" {
  # xsel is a non-exec branch, so the filter tail is actually reached.
  stub_backend xsel
  printf 'filtered' >"$TEST_TMP/f.txt"
  DISPLAY=:0 iso xclip -f "$TEST_TMP/f.txt"

  [ "$status" -eq 0 ]
  [[ "$output" == *"filtered"* ]]
}

# --- backend routing ---------------------------------------------------------

@test "xclip falls back to xsel when only xsel is installed" {
  stub_backend xsel
  DISPLAY=:0 iso_sh "printf 'via-xsel' | xclip -selection clipboard"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --clipboard --input"* ]]
  [[ "$(log)" == *"stdin: via-xsel"* ]]
}

@test "xclip routes to OSC 52 when there is no display server" {
  SSH_TTY=/dev/pts/0 iso_sh "printf 'hello-osc52' | xclip -selection clipboard"

  [ "$status" -eq 0 ]
  [[ "$output" == *$'\e]52;c;aGVsbG8tb3NjNTI='* ]]
}

@test "xsel routes to xclip when only xclip is installed" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'via-xclip' | xsel --clipboard --input"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"* ]]
  [[ "$(log)" == *"stdin: via-xclip"* ]]
}

@test "xsel copies a file argument through the OSC 52 fallback" {
  printf 'xsel-file' >"$TEST_TMP/x.txt"
  SSH_TTY=/dev/pts/0 iso xsel "$TEST_TMP/x.txt"

  [ "$status" -eq 0 ]
  [[ "$output" == *$'\e]52;c;'* ]]
}

@test "clipboard-copy hands off to wl-copy under Wayland" {
  stub_backend wl-copy
  WAYLAND_DISPLAY=wayland-0 iso_sh "printf 'wayland-payload' | clipboard-copy"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: wayland-payload"* ]]
}

@test "clipboard-copy hands off to xsel when that is the backend" {
  stub_backend xsel
  DISPLAY=:0 iso_sh "printf 'xsel-payload' | clipboard-copy"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --clipboard --input"* ]]
  [[ "$(log)" == *"stdin: xsel-payload"* ]]
}

@test "clip delegates to clipboard-copy" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'via-clip' | clip"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"* ]]
  [[ "$(log)" == *"stdin: via-clip"* ]]
}

@test "xsel treats everything after -- as a file" {
  stub_backend xsel
  printf 'sep-one' >"$TEST_TMP/s1.txt"
  printf 'sep-two' >"$TEST_TMP/s2.txt"
  DISPLAY=:0 iso xsel -- "$TEST_TMP/s1.txt" "$TEST_TMP/s2.txt"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"s1.txt"* ]]
  [[ "$(log)" == *"s2.txt"* ]]
}

@test "xsel passes files straight to a real xsel backend" {
  stub_backend xsel
  printf 'native' >"$TEST_TMP/n.txt"
  DISPLAY=:0 iso xsel "$TEST_TMP/n.txt"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --clipboard --input"*"n.txt"* ]]
}

@test "xsel on a pipe execs a real xsel backend directly" {
  stub_backend xsel
  DISPLAY=:0 iso_sh "printf 'piped-native' | xsel --clipboard --input"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --clipboard --input"* ]]
  [[ "$(log)" == *"stdin: piped-native"* ]]
}

@test "xsel streams a file into an xclip backend" {
  stub_backend xclip
  printf 'streamed' >"$TEST_TMP/s.txt"
  DISPLAY=:0 iso xsel "$TEST_TMP/s.txt"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"* ]]
  [[ "$(log)" == *"stdin: streamed"* ]]
}

@test "xsel with no file falls through to OSC 52" {
  SSH_TTY=/dev/pts/0 iso_sh "printf 'xsel-stdin' | xsel --clipboard --input"

  [ "$status" -eq 0 ]
  [[ "$output" == *$'\e]52;c;'* ]]
}

@test "xclip -i is accepted as the explicit input mode" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'explicit-in' | xclip -i -selection clipboard"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: explicit-in"* ]]
}

@test "xclip streams a file into the OSC 52 fallback" {
  printf 'file-to-osc52' >"$TEST_TMP/o.txt"
  SSH_TTY=/dev/pts/0 iso xclip "$TEST_TMP/o.txt"

  [ "$status" -eq 0 ]
  [[ "$output" == *$'\e]52;c;'* ]]
}

# --- defensive branches ------------------------------------------------------

@test "each wrapper reports a backend it does not understand" {
  # A copy of the bin dir whose clipboard-backend names something none of the
  # wrappers know, so the "unsupported backend" arms are reachable at all.
  local dir="$TEST_TMP/bogus"
  mkdir -p "$dir"
  cp "$BIN_DIR"/* "$dir/"
  cat >"$dir/clipboard-backend" <<'STUB'
#!/bin/bash
printf 'telepathy:/nonexistent\n'
STUB
  chmod +x "$dir/clipboard-backend"

  run env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$ISO" /bin/bash -c "printf 'x' | '$dir/clipboard-copy'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"clipboard-copy: unsupported backend telepathy"* ]]

  run env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$ISO" /bin/bash -c "printf 'x' | '$dir/xclip' -selection clipboard"
  [ "$status" -eq 1 ]
  [[ "$output" == *"xclip wrapper: unsupported backend telepathy"* ]]

  run env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$ISO" /bin/bash -c "printf 'x' | '$dir/xsel' --clipboard --input"
  [ "$status" -eq 1 ]
  [[ "$output" == *"xsel wrapper: unsupported backend telepathy"* ]]
}

@test "clipboard-backend falls back to OSC 52 when no native tool exists" {
  # A display is advertised but nothing on PATH can talk to it.
  DISPLAY=:0 iso clipboard-backend

  [ "$status" -eq 0 ]
  [ "$output" = "osc52:$BIN_DIR/osc52-copy" ]
}

@test "clipboard-copy hands off to pbcopy on macOS" {
  unset WAYLAND_DISPLAY DISPLAY SSH_TTY SSH_CONNECTION TMUX
  stub_backend pbcopy
  iso_sh "export OSTYPE=darwin21; printf 'mac-payload' | clipboard-copy"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: mac-payload"* ]]
}

@test "xclip ignores unknown flags without arguments" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'no-nl' | xclip -rmlastnl -selection clipboard"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"* ]]
  [[ "$(log)" == *"stdin: no-nl"* ]]
}

@test "xclip -f on stdin copies and passes the input on" {
  stub_backend xsel
  DISPLAY=:0 iso_sh "printf 'filter-stdin' | xclip -f"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: filter-stdin"* ]]
  [ "$output" = "filter-stdin" ]
}

@test "xclip -f leaves the echo to a real xclip" {
  stub_backend xclip
  DISPLAY=:0 iso_sh "printf 'filter-real' | xclip -f"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard -f"* ]]
  [[ "$(log)" == *"stdin: filter-real"* ]]
}

@test "xsel ignores unknown flags without arguments" {
  stub_backend xsel
  DISPLAY=:0 iso_sh "printf 'kept' | xsel --nodetach --clipboard --input"

  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: --clipboard --input"* ]]
  [[ "$(log)" == *"stdin: kept"* ]]
}

@test "xclip and xsel delegate to clipboard-copy on pbcopy backend" {
  local dir="$TEST_TMP/pb"
  mkdir -p "$dir"
  cp "$BIN_DIR"/* "$dir/"
  stub_backend pbcopy
  cat >"$dir/clipboard-backend" <<STUB
#!/bin/bash
printf 'pbcopy:%s/pbcopy\n' "$ISO"
STUB
  chmod +x "$dir/clipboard-backend"

  run env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$ISO" COPY_LOG="$COPY_LOG" /bin/bash -c "printf 'from-xclip' | '$dir/xclip' -selection clipboard"
  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: from-xclip"* ]]

  : >"$COPY_LOG"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX \
    PATH="$ISO" COPY_LOG="$COPY_LOG" /bin/bash -c "printf 'from-xsel' | '$dir/xsel' --clipboard --input"
  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: from-xsel"* ]]
}

@test "clip TEXT copies TEXT through every backend, never as a file name" {
  # xclip reads arguments as file names; xsel and pbcopy ignore them and wait
  # on stdin. clipboard-copy turns TEXT into stdin for all of them.
  stub_backend xclip
  DISPLAY=:0 iso clipboard-copy hello world
  [ "$status" -eq 0 ]
  [[ "$(log)" == *"argv: -selection clipboard"$'\n'* ]]
  [[ "$(log)" == *"stdin: hello world"* ]]

  rm -f "$ISO/xclip"
  : >"$COPY_LOG"
  unset WAYLAND_DISPLAY DISPLAY SSH_TTY SSH_CONNECTION TMUX
  stub_backend pbcopy
  iso_sh "export OSTYPE=darwin21; clipboard-copy from-args"
  [ "$status" -eq 0 ]
  [[ "$(log)" == *"stdin: from-args"* ]]
}

@test "the wrapper dir on PATH under a second name is not taken for a real xclip" {
  # Fedora Atomic: /home -> /var/home puts the same ~/.local/bin on PATH
  # twice. Picking the alias as the "real" xclip made the wrappers exec each
  # other forever.
  ln -s "$BIN_DIR" "$TEST_TMP/alias-bin"

  run env -u WAYLAND_DISPLAY -u SSH_TTY -u SSH_CONNECTION -u TMUX DISPLAY=:0 \
    PATH="$BIN_DIR:$TEST_TMP/alias-bin:$ISO" "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [ "$output" = "osc52:$BIN_DIR/osc52-copy" ]
}
