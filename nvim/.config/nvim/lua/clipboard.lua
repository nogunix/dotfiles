local M = {}

-- Delegate backend selection to zsh/.local/bin/clipboard-backend so the
-- priority order stays in a single place. Returns nil when the helper is not
-- on PATH or fails, allowing a minimal fallback below.
local function backend_from_helper()
  if vim.fn.executable('clipboard-backend') ~= 1 then
    return nil
  end
  local out = vim.fn.system({ 'clipboard-backend' })
  if vim.v.shell_error ~= 0 then
    return nil
  end
  return (out:match('^([^:\r\n]+):'))
end

function M.should_use_osc52()
  -- Inside tmux, leave g:clipboard unset so Neovim picks a native display
  -- provider when present or its built-in tmux provider (load-buffer -w /
  -- save-buffer) otherwise, preserving tmux paste-buffer integration.
  if (vim.env.TMUX or '') ~= '' and vim.fn.executable('tmux') == 1 then
    return false
  end

  local backend = backend_from_helper()
  if backend ~= nil then
    -- Neovim's built-in Wayland provider requires both wl-copy and wl-paste.
    if backend == 'wl-copy' then
      return vim.fn.executable('wl-paste') ~= 1
    end
    return backend == 'osc52'
  end

  -- Fallback when clipboard-backend is not on PATH (e.g. nvim stowed alone).
  local is_ssh = (vim.env.SSH_TTY or '') ~= '' or (vim.env.SSH_CONNECTION or '') ~= ''
  local has_wayland = (vim.env.WAYLAND_DISPLAY or '') ~= ''
    and vim.fn.executable('wl-copy') == 1
    and vim.fn.executable('wl-paste') == 1
  local has_x11 = (vim.env.DISPLAY or '') ~= ''
    and (vim.fn.executable('xclip') == 1 or vim.fn.executable('xsel') == 1)
  local has_local_mac = vim.fn.has('mac') == 1 and not is_ssh

  return not (has_wayland or has_x11 or has_local_mac)
end

-- Use Neovim's built-in OSC 52 provider (copy-only) when no native clipboard
-- tool or tmux is available. Neovim disables OSC 52 auto-detection whenever
-- 'clipboard' is non-empty (unnamedplus), so without this yanks outside tmux
-- over SSH do not reach the local terminal clipboard.
function M.setup()
  if vim.g.clipboard ~= nil or not M.should_use_osc52() then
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
      send(lines)
    end
  end

  local function paste(reg)
    return function()
      return cache[reg]
    end
  end

  vim.g.clipboard = {
    name = 'OSC 52 (copy-only)',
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
