#!/usr/bin/env bats

setup() {
  export BIN_DIR="$BATS_TEST_DIRNAME/../zsh/.local/bin"
  export PATH="$BIN_DIR:$PATH"
  
  # Stub find_real_command's dependencies
  export STUB_BIN_DIR="$(mktemp -d)"
  export PATH="$STUB_BIN_DIR:$PATH"
  
  touch "$STUB_BIN_DIR/wl-copy"
  chmod +x "$STUB_BIN_DIR/wl-copy"
  
  touch "$STUB_BIN_DIR/xclip"
  chmod +x "$STUB_BIN_DIR/xclip"
  
  touch "$STUB_BIN_DIR/pbcopy"
  chmod +x "$STUB_BIN_DIR/pbcopy"

  # A clip-listen running on this machine (the systemd unit) would otherwise
  # answer the remote probe and turn every SSH/tmux case here into "remote".
  export XDG_RUNTIME_DIR="$STUB_BIN_DIR"
  unset CLIP_REMOTE_SOCKET CLIP_REMOTE_PORT CLIP_REMOTE_HOST CLIP_REMOTE_DISABLE CLIP_REMOTE_PROBE
}

# serve_unix PATH ANSWER: accept connections on PATH, read each payload to EOF
# and reply with ANSWER (empty: close without a word, which is what sshd does
# on a RemoteForward socket when clip-listen is not running).
serve_unix() {
  python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.listen(4)
open(sys.argv[1] + ".ready", "w").close()
s.settimeout(5)
while True:
    try:
        conn, _ = s.accept()
    except socket.timeout:
        break
    if sys.argv[2]:
        while conn.recv(65536):
            pass
        conn.sendall(sys.argv[2].encode())
    conn.close()
' "$1" "$2" 3>&- &
  SRV_PID=$!
  local i=0
  while [[ ! -e "$1.ready" && $i -lt 40 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
}

teardown() {
  if [[ -n "${SRV_PID:-}" ]]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
  fi
  rm -rf "$STUB_BIN_DIR"
}

@test "prioritizes wl-copy over SSH/TMUX if WAYLAND_DISPLAY is set" {
  export WAYLAND_DISPLAY=wayland-0
  export SSH_TTY=/dev/pts/0
  
  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "wl-copy:"* ]]
}

@test "falls back to osc52 if WAYLAND_DISPLAY is not set and DISPLAY is not set but SSH_TTY is set" {
  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_TTY=/dev/pts/0
  
  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "uses wl-copy in local session (no SSH/TMUX)" {
  export WAYLAND_DISPLAY=wayland-0
  unset SSH_TTY
  unset TMUX
  unset SSH_CONNECTION
  
  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "wl-copy:"* ]]
}

@test "prioritizes X11 over SSH/TMUX session" {
  unset WAYLAND_DISPLAY
  export DISPLAY=:0
  export SSH_TTY=/dev/pts/0
  
  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "xclip:"* ]]
}

@test "uses pbcopy on macOS" {
  export OSTYPE=darwin21
  unset WAYLAND_DISPLAY
  unset DISPLAY
  unset SSH_TTY
  unset TMUX
  unset SSH_CONNECTION
  
  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "pbcopy:"* ]]
}

@test "falls back to osc52 in tmux or SSH_CONNECTION without display" {
  unset WAYLAND_DISPLAY
  unset DISPLAY
  unset SSH_TTY
  # Not macOS, where a local tmux now uses pbcopy (tested below).
  export OSTYPE=linux-gnu

  TMUX=/tmp/tmux-1000/default,1,0 run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]

  unset TMUX
  SSH_CONNECTION="1.2.3.4 1234 5.6.7.8 22" run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "falls back past WAYLAND_DISPLAY when wl-copy is missing" {
  rm "$STUB_BIN_DIR/wl-copy"
  export WAYLAND_DISPLAY=wayland-0
  export DISPLAY=:0

  PATH="$STUB_BIN_DIR" run /bin/bash "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "xclip:"* ]]
}

@test "falls back to osc52 on macOS when pbcopy is missing" {
  rm "$STUB_BIN_DIR/pbcopy"
  export OSTYPE=darwin21
  unset WAYLAND_DISPLAY
  unset DISPLAY
  unset SSH_TTY
  unset TMUX
  unset SSH_CONNECTION

  PATH="$STUB_BIN_DIR" run /bin/bash "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "handles empty PATH entries when searching for backends" {
  export WAYLAND_DISPLAY=wayland-0
  run /bin/bash -c "cd '$STUB_BIN_DIR' && PATH=':' /bin/bash '$BIN_DIR/clipboard-backend'"
  [ "$status" -eq 0 ]
  [ "$output" = "wl-copy:./wl-copy" ]
}

@test "prefers osc52 over xclip when DISPLAY is forwarded over SSH" {
  unset WAYLAND_DISPLAY
  export DISPLAY=localhost:10.0
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"

  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "selects remote when a listener answers on the default socket under SSH" {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"
  serve_unix "$XDG_RUNTIME_DIR/clip.sock" $'ok\n'

  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "remote:"* ]]
}

@test "falls back to osc52 when the socket accepts but nobody answers" {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"
  serve_unix "$XDG_RUNTIME_DIR/clip.sock" ""

  run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "falls back to osc52 when CLIP_REMOTE_SOCKET is not a socket" {
  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"
  local sock="$STUB_BIN_DIR/stale.sock"
  touch "$sock"

  CLIP_REMOTE_SOCKET="$sock" run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "CLIP_REMOTE_DISABLE skips an answering listener" {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"
  serve_unix "$XDG_RUNTIME_DIR/clip.sock" $'ok\n'

  CLIP_REMOTE_DISABLE=1 run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "CLIP_REMOTE_PROBE=0 picks remote from configuration without a round trip" {
  command -v python3 >/dev/null 2>&1 || skip "python3 is not installed"

  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"
  # Silent: a probe would fail, so "remote" proves none was made.
  serve_unix "$XDG_RUNTIME_DIR/clip.sock" ""

  CLIP_REMOTE_PROBE=0 run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "remote:"* ]]
}

@test "CLIP_REMOTE_PROBE=0 still needs a socket or port" {
  unset WAYLAND_DISPLAY
  unset DISPLAY
  export SSH_CONNECTION="192.168.20.102 48308 192.168.20.112 22"

  CLIP_REMOTE_PROBE=0 run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}

@test "uses pbcopy in a local tmux on macOS" {
  export OSTYPE=darwin21
  unset WAYLAND_DISPLAY DISPLAY SSH_TTY SSH_CONNECTION

  TMUX=/tmp/tmux-501/default,1,0 run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [ "$output" = "pbcopy:$STUB_BIN_DIR/pbcopy" ]
}

@test "keeps osc52 for tmux over SSH on macOS" {
  # Over SSH the local pasteboard belongs to the remote machine.
  export OSTYPE=darwin21
  unset WAYLAND_DISPLAY DISPLAY SSH_TTY

  TMUX=/tmp/tmux-501/default,1,0 SSH_CONNECTION="1.2.3.4 1234 5.6.7.8 22" \
    run "$BIN_DIR/clipboard-backend"
  [ "$status" -eq 0 ]
  [[ "$output" == "osc52:"* ]]
}
