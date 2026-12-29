local M = {}

-- Delegate backend selection to zsh/.local/bin/clipboard-backend so the
-- priority order stays in a single place. Returns nil when the helper is not
-- on PATH or fails, allowing a minimal fallback below.
local function backend_from_helper()
  if vim.fn.executable('clipboard-backend') ~= 1 then
    return nil
  end
  -- CLIP_REMOTE_PROBE=0: no round trip to clip-listen at startup. The
  -- remote provider below checks every copy itself and falls back to OSC 52.
  local out = vim.fn.system({ 'env', 'CLIP_REMOTE_PROBE=0', 'clipboard-backend' })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return (out:match('^([^:\r\n]+):'))
end

-- Which provider this config should install: 'remote' (remote-copy to
-- clip-listen, OSC 52 when it does not answer), 'osc52', or nil to leave
-- g:clipboard to Neovim's own detection.
function M.provider()
  -- Inside tmux, leave g:clipboard unset so Neovim picks a native display
  -- provider when present or its built-in tmux provider (load-buffer -w /
  -- save-buffer) otherwise, preserving tmux paste-buffer integration.
  if (vim.env.TMUX or '') ~= '' and vim.fn.executable('tmux') == 1 then
    return nil
  end

  local backend = backend_from_helper()
  if backend ~= nil then
    -- Neovim's built-in Wayland provider requires both wl-copy and wl-paste.
    if backend == 'wl-copy' then
      return vim.fn.executable('wl-paste') ~= 1 and 'osc52' or nil
    end
    -- Neovim has no provider of its own for a RemoteForward listener.
    if backend == 'remote' then
      return vim.fn.executable('remote-copy') == 1 and 'remote' or 'osc52'
    end
    return backend == 'osc52' and 'osc52' or nil
  end

  -- Fallback when clipboard-backend is not on PATH (e.g. nvim stowed alone).
  local is_ssh = (vim.env.SSH_TTY or '') ~= '' or (vim.env.SSH_CONNECTION or '') ~= ''
  local has_wayland = (vim.env.WAYLAND_DISPLAY or '') ~= ''
    and vim.fn.executable('wl-copy') == 1
    and vim.fn.executable('wl-paste') == 1
  local has_x11 = (vim.env.DISPLAY or '') ~= ''
    and (vim.fn.executable('xclip') == 1 or vim.fn.executable('xsel') == 1)
  local has_local_mac = vim.fn.has('mac') == 1 and not is_ssh

  if has_wayland or has_x11 or has_local_mac then
    return nil
  end
  return 'osc52'
end

-- Use Neovim's built-in OSC 52 provider (copy-only) when no native clipboard
-- tool or tmux is available. Neovim disables OSC 52 auto-detection whenever
-- 'clipboard' is non-empty (unnamedplus), so without this yanks outside tmux
-- over SSH do not reach the local terminal clipboard.
--
-- 'remote' sends each copy through `remote-copy --no-fallback` and only
-- falls back to OSC 52 here: remote-copy's own fallback would write the
-- escape sequence to a pipe Neovim reads, never to the terminal.
function M.setup()
  if vim.g.clipboard ~= nil then
    return
  end
  local kind = M.provider()
  if kind == nil then
    return
  end

  local ok, osc52 = pcall(require, 'vim.ui.clipboard.osc52')
  if not ok then
    return
  end

  -- OSC 52 is copy-only here: querying the terminal with '?' hangs for up to
  -- 10 s on terminals that block clipboard reads. Serve pastes from the last
  -- yanked register contents instead so in-editor yy/p keeps working.
  local cache = {
    ['+'] = { { '' }, 'v' },
    ['*'] = { { '' }, 'v' },
  }

  local function copy(reg)
    local send = osc52.copy(reg)
    return function(lines, regtype)
      cache[reg] = { vim.deepcopy(lines), regtype }
      if kind == 'remote' then
        vim.fn.system({ 'remote-copy', '--no-fallback' }, table.concat(lines, '\n'))
        if vim.v.shell_error == 0 then
          return
        end
      end
      send(lines)
    end
  end

  local function paste(reg)
    return function()
      return cache[reg]
    end
  end

  vim.g.clipboard = {
    name = kind == 'remote' and 'remote-copy (OSC 52 fallback)' or 'OSC 52 (copy-only)',
    copy = {
      ['+'] = copy('+'),
      ['*'] = copy('*'),
    },
    paste = {
      ['+'] = paste('+'),
      ['*'] = paste('*'),
    },
  }
end

return M
