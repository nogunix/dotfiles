#!/usr/bin/env bats

# End-to-end tests for remote-copy, clip-listen --handle, and wrapper routing
# when a RemoteForward clipboard socket is active.

setup() {
  BIN_DIR="$(cd "$BATS_TEST_DIRNAME/../zsh/.local/bin" && pwd -P)"
  TEST_TMP="$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/remoteclip.XXXXXX")" && pwd -P)"
  OUT_FILE="$TEST_TMP/clipboard.out"
  SOCK_PATH="$TEST_TMP/clip.sock"
  SRV_PID=""

  # Keep the host's own clip-listen (if any) out of every test.
  export XDG_RUNTIME_DIR="$TEST_TMP"
  unset CLIP_REMOTE_SOCKET CLIP_REMOTE_PORT CLIP_REMOTE_HOST CLIP_REMOTE_DISABLE CLIP_REMOTE_PROBE

  SAVE_HELPER="$TEST_TMP/save-copy"
  printf '#!/usr/bin/env bash\ncat >"%s"\n' "$OUT_FILE" >"$SAVE_HELPER"
  chmod +x "$SAVE_HELPER"
}

teardown() {
  if [[ -n "${SRV_PID:-}" ]]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
  fi
  [ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

wait_for() {
  local i=0
  while [[ ! -e "$1" && $i -lt 60 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [[ -e "$1" ]]
}

# A stand-in for socat's UNIX-LISTEN,fork + EXEC: each connection is piped
# through `clip-listen --handle`, whose stdout goes back to the client.
start_unix_listener() {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  python3 -c '
import os, socket, subprocess, sys
sock_path, listen_bin, helper = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sock_path)
s.listen(8)
open(sock_path + ".ready", "w").close()
env = os.environ.copy()
env["CLIP_LISTEN_CMD"] = helper
while True:
    conn, _ = s.accept()
    data = b""
    while True:
        chunk = conn.recv(65536)
        if not chunk:
            break
        data += chunk
    res = subprocess.run([listen_bin, "--handle"], input=data, env=env,
                         stdout=subprocess.PIPE)
    conn.sendall(res.stdout)
    conn.close()
' "$SOCK_PATH" "$BIN_DIR/clip-listen" "$SAVE_HELPER" 3>&- &
  SRV_PID=$!
  wait_for "$SOCK_PATH.ready"
}

# What sshd does on a RemoteForward socket when clip-listen is not running on
# the local machine: accept, then close without a word.
start_silent_listener() {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(8)
open(sys.argv[1] + ".ready", "w").close()
while True:
    conn, _ = s.accept()
    conn.close()
' "$SOCK_PATH" 3>&- &
  SRV_PID=$!
  wait_for "$SOCK_PATH.ready"
}

remote_env() {
  env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX \
    SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22" \
    CLIP_REMOTE_SOCKET="$SOCK_PATH" "$@"
}

@test "clip delivers payload through remote-copy to clip-listen over unix socket" {
  start_unix_listener

  run remote_env bash -c "printf 'hello\nworld\n' | '$BIN_DIR/clip'"

  [ "$status" -eq 0 ]
  [ -f "$OUT_FILE" ]
  [ "$(cat "$OUT_FILE" && printf x)" = $'hello\nworld\nx' ]
}

@test "xclip and xsel wrappers route through remote-copy when socket is live" {
  start_unix_listener

  run remote_env bash -c "printf 'via-xclip' | '$BIN_DIR/xclip' -selection clipboard"
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT_FILE")" = "via-xclip" ]

  rm -f "$OUT_FILE"
  run remote_env bash -c "printf 'via-xsel' | '$BIN_DIR/xsel' --clipboard --input"
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT_FILE")" = "via-xsel" ]
}

@test "remote-copy falls back to osc52 when the socket accepts but no listener answers" {
  start_silent_listener

  # The probe passed earlier (or the listener died since): the copy must still
  # reach the terminal rather than fail.
  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" "lost"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no clip-listen answered"* ]]
  [[ "$output" == *$'\e]52;c;bG9zdA==\a'* ]]

  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --probe
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

@test "remote-copy --no-fallback fails quietly when no listener answers" {
  start_silent_listener

  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --no-fallback "lost"
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\e]52'* ]]
}

@test "remote-copy --no-fallback still delivers to a live listener" {
  start_unix_listener

  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --no-fallback "kept"
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT_FILE")" = "kept" ]
}

@test "clip falls back to osc52 when the socket accepts but no listener answers" {
  start_silent_listener

  run remote_env bash -c "printf 'hello-osc52' | '$BIN_DIR/clip'"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\e]52;c;aGVsbG8tb3NjNTI=\a'* ]]
}

@test "remote-copy --probe succeeds against a live listener without copying" {
  start_unix_listener

  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --probe
  [ "$status" -eq 0 ]
  [ ! -e "$OUT_FILE" ]
}

@test "clip-listen --handle answers empty probes without touching clipboard" {
  local marker="$TEST_TMP/called"
  local helper="$TEST_TMP/check-called"
  printf '#!/usr/bin/env bash\ntouch "%s"\n' "$marker" >"$helper"
  chmod +x "$helper"

  run env CLIP_LISTEN_CMD="$helper" bash -c "printf '' | '$BIN_DIR/clip-listen' --handle"
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  [ ! -e "$marker" ]
}

@test "clip-listen --handle copies locally and never recurses into remote-copy" {
  local helper="$TEST_TMP/env-dump"
  cat >"$helper" <<'HELPER'
#!/usr/bin/env bash
cat >/dev/null
printf 'TMUX=%s SSH_TTY=%s SSH_CONNECTION=%s DISABLE=%s\n' \
  "${TMUX-unset}" "${SSH_TTY-unset}" "${SSH_CONNECTION-unset}" \
  "${CLIP_REMOTE_DISABLE-unset}" >"$OUT_FILE"
echo "backend chatter"
HELPER
  chmod +x "$helper"

  run env OUT_FILE="$OUT_FILE" TMUX=/tmp/tmux-1000/default,1,0 \
    SSH_TTY=/dev/pts/0 SSH_CONNECTION="1 2 3 4" CLIP_LISTEN_CMD="$helper" \
    bash -c "printf 'payload' | '$BIN_DIR/clip-listen' --handle 2>/dev/null"
  [ "$status" -eq 0 ]
  # The backend's own output must not corrupt the answer on the connection.
  [ "$output" = "ok" ]
  [ "$(cat "$OUT_FILE")" = "TMUX=unset SSH_TTY=unset SSH_CONNECTION=unset DISABLE=1" ]
}

# Run clip-listen --handle with the real clipboard-copy, seeing only the repo's
# bin dir and the ISO dir: no host xclip/pbcopy/wl-copy decides the outcome.
iso_handle() {
  local iso="$TEST_TMP/iso"
  mkdir -p "$iso"
  local cmd
  for cmd in bash cat dirname base64 tr head mktemp wc rm; do
    ln -sf "$(command -v "$cmd")" "$iso/$cmd"
  done
  run env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX -u SSH_TTY -u SSH_CONNECTION \
    -u CLIP_LISTEN_CMD PATH="$BIN_DIR:$iso" OSTYPE=linux-gnu "$@" \
    bash -c "printf '%s' \"\$PAYLOAD\" | '$BIN_DIR/clip-listen' --handle"
}

@test "clip-listen --handle stays silent when only osc52 is left locally" {
  # A user unit started without DISPLAY/WAYLAND_DISPLAY: answering "ok" would
  # send the copy into the journal as an escape sequence.
  iso_handle PAYLOAD=""
  [ "$status" -ne 0 ]
  [[ "$output" != *ok* ]]
  [[ "$output" == *"no local clipboard"* ]]

  iso_handle PAYLOAD="payload"
  [ "$status" -ne 0 ]
  [[ "$output" != *ok* ]]
  [[ "$output" != *$'\e]52'* ]]
}

@test "clip-listen --handle answers and copies through a real local backend" {
  local iso="$TEST_TMP/iso"
  mkdir -p "$iso"
  printf '#!/bin/bash\ncat >"%s"\n' "$OUT_FILE" >"$iso/wl-copy"
  chmod +x "$iso/wl-copy"

  iso_handle WAYLAND_DISPLAY=wayland-0 PAYLOAD=""
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  [ ! -e "$OUT_FILE" ]

  iso_handle WAYLAND_DISPLAY=wayland-0 PAYLOAD="payload"
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  [ "$(cat "$OUT_FILE")" = "payload" ]
}

@test "clip-listen --handle does not answer when the copy fails" {
  local helper="$TEST_TMP/fail"
  printf '#!/usr/bin/env bash\ncat >/dev/null\nexit 1\n' >"$helper"
  chmod +x "$helper"

  run env CLIP_LISTEN_CMD="$helper" bash -c "printf 'payload' | '$BIN_DIR/clip-listen' --handle"
  [ "$status" -ne 0 ]
  [ "$output" != "ok" ]
}

@test "remote-copy refuses oversized payloads" {
  run env CLIP_REMOTE_MAX_BYTES=5 "$BIN_DIR/remote-copy" "123456"
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing to copy 6 bytes (limit: 5)"* ]]
}

# The real listener: socat UNIX-LISTEN + EXEC, as clip-listen.service runs it.
@test "clip-listen over socat answers and copies end to end" {
  command -v socat >/dev/null 2>&1 || skip "socat is not installed"

  CLIP_LISTEN_CMD="$SAVE_HELPER" "$BIN_DIR/clip-listen" --socket "$SOCK_PATH" 3>&- &
  SRV_PID=$!
  wait_for "$SOCK_PATH"

  run env CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --probe
  [ "$status" -eq 0 ]
  [ ! -e "$OUT_FILE" ]

  run remote_env bash -c "printf 'via-socat\n' | '$BIN_DIR/clip'"
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT_FILE" && printf x)" = $'via-socat\nx' ]
}

@test "clip-listen --handle stops reading at the size limit" {
  # A client that never stops sending must not make the handler buffer
  # without bound: it reads one byte past the limit, then rejects.
  local helper="$TEST_TMP/never"
  printf '#!/usr/bin/env bash\ntouch "%s"\n' "$TEST_TMP/copied" >"$helper"
  chmod +x "$helper"

  ( rc=0
    yes | CLIP_REMOTE_MAX_BYTES=5 CLIP_LISTEN_CMD="$helper" \
      "$BIN_DIR/clip-listen" --handle >"$TEST_TMP/answer" 2>"$TEST_TMP/err" \
      || rc=$?
    echo "$rc" >"$TEST_TMP/rc" ) 3>&- &
  local pid=$! i=0
  while kill -0 "$pid" 2>/dev/null && ((i < 100)); do
    sleep 0.1
    i=$((i + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    echo "handler still reading after 10 s"
    false
  fi
  [ "$(cat "$TEST_TMP/rc")" -ne 0 ]
  [[ "$(cat "$TEST_TMP/err")" == *"ignoring oversized payload"* ]]
  [ ! -s "$TEST_TMP/answer" ]
  [ ! -e "$TEST_TMP/copied" ]
}

@test "clip-listen refuses to take over a socket with a live listener" {
  command -v socat >/dev/null 2>&1 || skip "socat is not installed"

  CLIP_LISTEN_CMD="$SAVE_HELPER" "$BIN_DIR/clip-listen" --socket "$SOCK_PATH" 3>&- &
  SRV_PID=$!
  wait_for "$SOCK_PATH"

  run env CLIP_LISTEN_CMD="$SAVE_HELPER" "$BIN_DIR/clip-listen" --socket "$SOCK_PATH"
  [ "$status" -eq 1 ]
  [[ "$output" == *"already has a listener"* ]]

  # The first listener still owns the socket and still copies.
  run remote_env bash -c "printf 'still-mine' | '$BIN_DIR/clip'"
  [ "$status" -eq 0 ]
  [ "$(cat "$OUT_FILE")" = "still-mine" ]
}

@test "clip-listen replaces a stale socket nobody listens on" {
  command -v socat >/dev/null 2>&1 || skip "socat is not installed"
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  # A socket file left behind by a listener that died.
  python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$SOCK_PATH"
  [ -S "$SOCK_PATH" ]

  CLIP_LISTEN_CMD="$SAVE_HELPER" "$BIN_DIR/clip-listen" --socket "$SOCK_PATH" 3>&- &
  SRV_PID=$!
  # The stale socket file already exists, so wait for an answer, not a file.
  local i=0
  until CLIP_REMOTE_SOCKET="$SOCK_PATH" "$BIN_DIR/remote-copy" --probe; do
    ((i < 50)) || { echo "listener never answered"; false; }
    sleep 0.1
    i=$((i + 1))
  done
}

@test "clip-listen --handle counts NUL bytes against the limit" {
  # bash drops NUL from variables; counting a variable let NUL + 5 bytes pass
  # a 5-byte limit and arrive cut to 5.
  run env CLIP_REMOTE_MAX_BYTES=5 CLIP_LISTEN_CMD="$SAVE_HELPER" \
    bash -c "printf '\\0abcdeF' | '$BIN_DIR/clip-listen' --handle"
  [ "$status" -ne 0 ]
  [[ "$output" != *ok* ]]
  [ ! -e "$OUT_FILE" ]

  # Exactly at the limit, trailing newline included, still copies.
  run env CLIP_REMOTE_MAX_BYTES=5 CLIP_LISTEN_CMD="$SAVE_HELPER" \
    bash -c "printf 'abcd\\n' | '$BIN_DIR/clip-listen' --handle"
  [ "$status" -eq 0 ]
  [ "$output" = "ok" ]
  [ "$(cat "$OUT_FILE" && printf x)" = $'abcd\nx' ]
}
