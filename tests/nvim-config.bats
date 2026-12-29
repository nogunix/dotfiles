#!/usr/bin/env bats

# Behaviour of the Neovim config once its plugins are installed. Each test
# runs the real config headlessly with throwaway cache/state dirs, and writes
# what it observed to a file, because headless Neovim's own output is noisy.

setup() {
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  NVIM_TMP="$(mktemp -d "${TMPDIR:-/tmp}/nvim-config.XXXXXX")"
  export TMPDIR="$NVIM_TMP"
  export XDG_CONFIG_HOME="$REPO_ROOT/nvim/.config"
  export XDG_CACHE_HOME="$NVIM_TMP/cache"
  export XDG_STATE_HOME="$NVIM_TMP/state"
  export XDG_RUNTIME_DIR="$NVIM_TMP/runtime"
  mkdir -p "$XDG_CACHE_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR"
  unset CLIP_REMOTE_SOCKET CLIP_REMOTE_PORT CLIP_REMOTE_HOST \
    CLIP_REMOTE_DISABLE CLIP_REMOTE_PROBE
  LAZY_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nvim/lazy"
}

teardown() {
  rm -rf "$NVIM_TMP"
}

need_plugins() {
  command -v nvim >/dev/null || skip "nvim not installed"
  local p
  for p in "$@"; do
    [ -d "$LAZY_DIR/$p" ] || skip "$p not installed; run :Lazy install"
  done
}

# Open $1 in the config, run the Lua in $2, and leave what it wrote in $OUT.
probe() {
  local file="$1" lua="$2"
  OUT="$NVIM_TMP/out"
  # pcall, so that a failing probe still quits instead of leaving headless
  # Neovim waiting forever (macOS has no `timeout` to fall back on).
  printf '%s\n' "local out = {}" "local ok, err = pcall(function()" "$lua" "end)" \
    "if not ok then out = { 'probe error: ' .. tostring(err) } end" \
    "vim.fn.writefile(out, '$OUT')" "vim.cmd('qa!')" >"$NVIM_TMP/probe.lua"
  nvim --headless "$file" "+luafile $NVIM_TMP/probe.lua" >/dev/null 2>&1 || true
  [ -f "$OUT" ]
}

@test "opening a file enables the LSP servers without loading mason" {
  need_plugins nvim-lspconfig mason.nvim
  # mason costs ~20 ms to load and is only needed to install servers.
  probe "$REPO_ROOT/nvim/.config/nvim/init.lua" "
    local plugins = require('lazy.core.config').plugins
    out[1] = plugins['mason.nvim']._.loaded and 'mason loaded' or 'mason idle'
    out[2] = plugins['nvim-lspconfig']._.loaded and 'lspconfig loaded' or 'lspconfig idle'
    out[3] = vim.lsp.is_enabled('lua_ls') and 'lua_ls enabled' or 'lua_ls disabled'
  "
  run cat "$OUT"
  [[ "$output" == *"mason idle"* ]]
  [[ "$output" == *"lspconfig loaded"* ]]
  [[ "$output" == *"lua_ls enabled"* ]]
}

@test "lua_ls indexes Neovim's runtime, not every plugin on the rtp" {
  need_plugins nvim-lspconfig
  probe "$REPO_ROOT/nvim/.config/nvim/init.lua" "
    local lib = vim.lsp.config.lua_ls.settings.Lua.workspace.library
    out[1] = #lib .. ' ' .. tostring(lib[1] == vim.env.VIMRUNTIME)
  "
  run cat "$OUT"
  [ "$output" = "1 true" ]
}

@test "mason's bin dir is on PATH before mason itself loads" {
  need_plugins mason.nvim
  probe "" "
    out[1] = vim.tbl_contains(vim.split(vim.env.PATH, ':', { plain = true }),
      vim.fn.stdpath('data') .. '/mason/bin') and 'on PATH' or 'missing'
  "
  run cat "$OUT"
  [ "$output" = "on PATH" ]
}

@test "a file changed on disk is reloaded while Neovim sits idle" {
  # An agent or another editor working in the same tree changes files under an
  # open, focused Neovim; nothing but the poll in init.lua notices that.
  need_plugins lazy.nvim
  local file="$NVIM_TMP/edited.txt"
  printf 'before\n' >"$file"
  probe "$file" "
    vim.fn.writefile({ 'after' }, '$file')
    vim.wait(2500, function() return false end, 50)
    out[1] = vim.api.nvim_buf_get_lines(0, 0, -1, false)[1]
  "
  run cat "$OUT"
  [ "$output" = "after" ]
}

@test "the reload poll leaves a buffer with local edits alone" {
  need_plugins lazy.nvim
  local file="$NVIM_TMP/edited.txt"
  printf 'before\n' >"$file"
  probe "$file" "
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'local edit' })
    vim.fn.writefile({ 'after' }, '$file')
    vim.wait(2500, function() return false end, 50)
    out[1] = vim.api.nvim_buf_get_lines(0, 0, -1, false)[1]
  "
  run cat "$OUT"
  [ "$output" = "local edit" ]
}

# Run Lua against the repo's nvim runtimepath without loading lazy.nvim, so
# standalone modules (like lua/clipboard.lua) are tested even without plugins.
# Defer execution with vim.schedule so Neovim finishes startup (starting == 0),
# which is when 'clipboard=unnamedplus' starts dispatching to the provider.
probe_bare() {
  local lua="$1"
  shift
  OUT="$NVIM_TMP/out"
  printf '%s\n' \
    "vim.opt.rtp:prepend('$REPO_ROOT/nvim/.config/nvim')" \
    "vim.schedule(function()" \
    "  local out = {}" \
    "  local ok, err = pcall(function()" "$lua" "  end)" \
    "  if not ok then out = { 'probe error: ' .. tostring(err) } end" \
    "  vim.fn.writefile(out, '$OUT')" \
    "  vim.cmd('qa!')" \
    "end)" >"$NVIM_TMP/probe_bare.lua"
  "$@" nvim --headless -u NONE "+luafile $NVIM_TMP/probe_bare.lua" >/dev/null 2>&1 || true
  [ -f "$OUT" ]
}

@test "clipboard uses copy-only OSC 52 outside tmux over SSH and keeps yy/p working" {
  command -v nvim >/dev/null || skip "nvim not installed"

  probe_bare "
    local sent = {}
    -- Neovim 0.11+ sends OSC 52 via nvim_ui_send; 0.10 uses nvim_chan_send(stderr).
    vim.api.nvim_ui_send = function(seq) table.insert(sent, seq) end
    vim.api.nvim_chan_send = function(_, seq) table.insert(sent, seq) end
    require('clipboard').setup()
    vim.opt.clipboard = 'unnamedplus'
    out[1] = vim.g.clipboard and vim.g.clipboard.name or 'nil'
    out[2] = vim.fn['provider#clipboard#Executable']()
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello osc52' })
    vim.cmd('normal! yy')
    vim.cmd('normal! p')
    local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
    out[3] = table.concat(lines, '|')
    out[4] = sent[1] or ''
  " env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX SSH_TTY=/dev/pts/0

  run cat "$OUT"
  [ "${lines[0]}" = "OSC 52 (copy-only)" ]
  [ "${lines[1]}" = "OSC 52 (copy-only)" ]
  [ "${lines[2]}" = "hello osc52|hello osc52" ]
  local expected_b64
  expected_b64="$(printf 'hello osc52\n' | base64 | tr -d '\r\n')"
  [[ "${lines[3]}" == *"]52;c;${expected_b64}"* ]]
}

# serve_clip ANSWER: a stand-in for clip-listen on $XDG_RUNTIME_DIR/clip.sock
# that saves each payload to $NVIM_TMP/clip.out and replies ANSWER (empty:
# close silently, as sshd does when clip-listen is not running).
serve_clip() {
  python3 -c '
import socket, sys
path, out, answer = sys.argv[1:4]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(path)
s.listen(4)
open(path + ".ready", "w").close()
s.settimeout(20)
while True:
    try:
        conn, _ = s.accept()
    except socket.timeout:
        break
    if answer:
        data = b""
        while True:
            chunk = conn.recv(65536)
            if not chunk:
                break
            data += chunk
        if data:
            open(out, "wb").write(data)
        conn.sendall(answer.encode())
    conn.close()
' "$XDG_RUNTIME_DIR/clip.sock" "$NVIM_TMP/clip.out" "$1" 3>&- &
  SRV_PID=$!
  local i=0
  while [[ ! -e "$XDG_RUNTIME_DIR/clip.sock.ready" && $i -lt 60 ]]; do
    sleep 0.05
    i=$((i + 1))
  done
}

remote_yank_probe() {
  probe_bare "
    local sent = {}
    vim.api.nvim_ui_send = function(seq) table.insert(sent, seq) end
    vim.api.nvim_chan_send = function(_, seq) table.insert(sent, seq) end
    require('clipboard').setup()
    vim.opt.clipboard = 'unnamedplus'
    out[1] = vim.g.clipboard and vim.g.clipboard.name or 'unset'
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { 'hello remote' })
    vim.cmd('normal! yy')
    vim.cmd('normal! p')
    out[2] = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), '|')
    out[3] = sent[1] or ''
  " env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX SSH_TTY=/dev/pts/0 \
    PATH="$REPO_ROOT/zsh/.local/bin:$PATH"
}

@test "clipboard sends yanks to a RemoteForward listener when it answers" {
  command -v nvim >/dev/null || skip "nvim not installed"
  command -v python3 >/dev/null || skip "python3 is not installed"
  serve_clip $'ok\n'

  remote_yank_probe
  kill "$SRV_PID" 2>/dev/null || true

  run cat "$OUT"
  [ "${lines[0]}" = "remote-copy (OSC 52 fallback)" ]
  [ "${lines[1]}" = "hello remote|hello remote" ]
  [ "${lines[2]}" = "" ]
  [ "$(cat "$NVIM_TMP/clip.out")" = "hello remote" ]
}

@test "clipboard falls back to OSC 52 when the RemoteForward socket does not answer" {
  command -v nvim >/dev/null || skip "nvim not installed"
  command -v python3 >/dev/null || skip "python3 is not installed"
  serve_clip ""

  remote_yank_probe
  kill "$SRV_PID" 2>/dev/null || true

  run cat "$OUT"
  [ "${lines[0]}" = "remote-copy (OSC 52 fallback)" ]
  [ "${lines[1]}" = "hello remote|hello remote" ]
  local expected_b64
  expected_b64="$(printf 'hello remote\n' | base64 | tr -d '\r\n')"
  [[ "${lines[2]}" == *"]52;c;${expected_b64}"* ]]
}

@test "clipboard leaves tmux provider alone when inside tmux" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local stub_bin="$NVIM_TMP/bin-tmux"
  mkdir -p "$stub_bin"
  printf '#!/bin/sh\necho "tmux 3.4"\n' >"$stub_bin/tmux"
  chmod +x "$stub_bin/tmux"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard == nil and 'unset' or vim.g.clipboard.name
  " env -u WAYLAND_DISPLAY -u DISPLAY SSH_TTY=/dev/pts/0 TMUX=/tmp/tmux-test,1,0 PATH="$stub_bin:$PATH"

  run cat "$OUT"
  [ "$output" = "unset" ]
}

@test "clipboard leaves Wayland provider alone when WAYLAND_DISPLAY and wl-clipboard exist" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local stub_bin="$NVIM_TMP/bin-wayland"
  mkdir -p "$stub_bin"
  printf '#!/bin/sh\nexit 0\n' >"$stub_bin/wl-copy"
  printf '#!/bin/sh\nexit 0\n' >"$stub_bin/wl-paste"
  chmod +x "$stub_bin/wl-copy" "$stub_bin/wl-paste"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard == nil and 'unset' or vim.g.clipboard.name
  " env -u DISPLAY -u TMUX SSH_TTY=/dev/pts/0 WAYLAND_DISPLAY=wayland-0 PATH="$stub_bin:$PATH"

  run cat "$OUT"
  [ "$output" = "unset" ]
}

@test "clipboard falls back to OSC 52 when wl-copy exists without wl-paste" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local minimal_bin="$NVIM_TMP/bin-wl-copy-only"
  mkdir -p "$minimal_bin"
  printf '#!/bin/sh\nexit 0\n' >"$minimal_bin/wl-copy"
  chmod +x "$minimal_bin/wl-copy"
  ln -s "$(command -v nvim)" "$minimal_bin/nvim"
  ln -s "$(command -v env)" "$minimal_bin/env"
  ln -s "$(command -v bash)" "$minimal_bin/bash"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard and vim.g.clipboard.name or 'unset'
  " env -u DISPLAY -u TMUX SSH_TTY=/dev/pts/0 WAYLAND_DISPLAY=wayland-0 \
    PATH="$REPO_ROOT/zsh/.local/bin:$minimal_bin"

  run cat "$OUT"
  [ "$output" = "OSC 52 (copy-only)" ]
}

@test "clipboard falls back to OSC 52 when DISPLAY is set but only xclip/xsel wrappers exist" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local minimal_bin="$NVIM_TMP/bin-minimal"
  mkdir -p "$minimal_bin"
  ln -s "$(command -v nvim)" "$minimal_bin/nvim"
  ln -s "$(command -v env)" "$minimal_bin/env"
  ln -s "$(command -v bash)" "$minimal_bin/bash"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard and vim.g.clipboard.name or 'unset'
  " env -u WAYLAND_DISPLAY -u TMUX SSH_TTY=/dev/pts/0 DISPLAY=:99 \
    PATH="$REPO_ROOT/zsh/.local/bin:$minimal_bin"

  run cat "$OUT"
  [ "$output" = "OSC 52 (copy-only)" ]
}

@test "clipboard leaves X11 provider alone when DISPLAY and a real xclip exist" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local real_bin="$NVIM_TMP/bin-x11"
  mkdir -p "$real_bin"
  printf '#!/bin/sh\nexit 0\n' >"$real_bin/xclip"
  chmod +x "$real_bin/xclip"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard == nil and 'unset' or vim.g.clipboard.name
  " env -u WAYLAND_DISPLAY -u TMUX SSH_TTY=/dev/pts/0 DISPLAY=:99 \
    PATH="$REPO_ROOT/zsh/.local/bin:$real_bin:$PATH"

  run cat "$OUT"
  [ "$output" = "unset" ]
}

@test "clipboard still falls back to OSC 52 when clipboard-backend is not on PATH" {
  command -v nvim >/dev/null || skip "nvim not installed"
  local minimal_bin="$NVIM_TMP/bin-no-helper"
  mkdir -p "$minimal_bin"
  ln -s "$(command -v nvim)" "$minimal_bin/nvim"

  probe_bare "
    require('clipboard').setup()
    out[1] = vim.g.clipboard and vim.g.clipboard.name or 'unset'
  " env -u WAYLAND_DISPLAY -u DISPLAY -u TMUX SSH_TTY=/dev/pts/0 PATH="$minimal_bin"

  run cat "$OUT"
  [ "$output" = "OSC 52 (copy-only)" ]
}
