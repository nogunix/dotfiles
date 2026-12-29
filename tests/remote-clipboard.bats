#!/usr/bin/env bats

# End-to-end tests for remote-copy, clip-listen --handle, and wrapper routing
# when a RemoteForward clipboard socket is active.

setup() {
  BIN_DIR="$(cd "$BATS_TEST_DIRNAME/../zsh/.local/bin" && pwd -P)"
  TEST_TMP="$(cd -- "$(mktemp -d "${TMPDIR:-/tmp}/remoteclip.XXXXXX")" && pwd -P)"
  OUT_FILE="$TEST_TMP/clipboard.out"
  SOCK_PATH="$TEST_TMP/clip.sock"
  SRV_PID=""
}

teardown() {
  if [[ -n "${SRV_PID:-}" ]]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
  fi
  [ -n "${TEST_TMP:-}" ] && rm -rf "$TEST_TMP"
}

start_unix_listener() {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  local helper="$TEST_TMP/save-copy"
  cat >"$helper" <<EOF
#!/usr/bin/env bash
cat >"$OUT_FILE"
EOF
  chmod +x "$helper"

  python3 -c '
import os, socket, subprocess, sys
sock_path, listen_bin, helper = sys.argv[1:4]
if os.path.exists(sock_path):
    os.unlink(sock_path)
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
    conn.close()
    subprocess.run([listen_bin, "--handle"], input=data, env=env, check=True)
' "$SOCK_PATH" "$BIN_DIR/clip-listen" "$helper" 3>&- &
  SRV_PID=$!

  local i=0
  while [[ ! -e "$SOCK_PATH.ready" && $i -lt 40 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [[ -S "$SOCK_PATH" ]]
}

@test "clip delivers payload through remote-copy to clip-listen over unix socket" {
  start_unix_listener

  run env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX \
    SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22" \
    CLIP_REMOTE_SOCKET="$SOCK_PATH" \
    bash -c "printf 'hello\nworld\n' | '$BIN_DIR/clip'"

  [ "$status" -eq 0 ]
  local i=0
  while [[ ! -f "$OUT_FILE" && $i -lt 40 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$OUT_FILE" ]
  [ "$(cat "$OUT_FILE" && printf x)" = $'hello\nworld\nx' ]
}

@test "xclip and xsel wrappers route through remote-copy when socket is live" {
  start_unix_listener

  run env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX \
    SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22" \
    CLIP_REMOTE_SOCKET="$SOCK_PATH" \
    bash -c "printf 'via-xclip' | '$BIN_DIR/xclip' -selection clipboard"

  [ "$status" -eq 0 ]
  local i=0
  while [[ ! -f "$OUT_FILE" && $i -lt 40 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(cat "$OUT_FILE")" = "via-xclip" ]

  rm -f "$OUT_FILE"
  run env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX \
    SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22" \
    CLIP_REMOTE_SOCKET="$SOCK_PATH" \
    bash -c "printf 'via-xsel' | '$BIN_DIR/xsel' --clipboard --input"

  [ "$status" -eq 0 ]
  i=0
  while [[ ! -f "$OUT_FILE" && $i -lt 40 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(cat "$OUT_FILE")" = "via-xsel" ]
}

@test "clip-listen --handle ignores empty probes without touching clipboard" {
  local marker="$TEST_TMP/called"
  local helper="$TEST_TMP/check-called"
  cat >"$helper" <<EOF
#!/usr/bin/env bash
touch "$marker"
EOF
  chmod +x "$helper"

  run env CLIP_LISTEN_CMD="$helper" bash -c "printf '' | '$BIN_DIR/clip-listen' --handle"
  [ "$status" -eq 0 ]
  [ ! -e "$marker" ]
}

@test "remote-copy refuses oversized payloads" {
  run env CLIP_REMOTE_MAX_BYTES=5 "$BIN_DIR/remote-copy" "123456"
  [ "$status" -eq 1 ]
  [[ "$output" == *"refusing to copy 6 bytes (limit: 5)"* ]]
}
