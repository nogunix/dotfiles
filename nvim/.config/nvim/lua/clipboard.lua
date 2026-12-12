local M = {}

-- Look for an executable on PATH outside the directory containing our
-- clipboard wrappers (identified by the sibling clipboard-backend script).
local function has_real_cmd(name)
  for _, dir in ipairs(vim.split(vim.env.PATH or '', ':', { plain = true })) do
    if dir ~= '' then
      local path = dir .. '/' .. name
      if vim.fn.executable(path) == 1 and not vim.uv.fs_stat(dir .. '/clipboard-backend') then
        return true
      end
    end
  end
  return false
end

function M.should_use_osc52()
  local is_ssh = (vim.env.SSH_TTY or '') ~= '' or (vim.env.SSH_CONNECTION or '') ~= ''
  local has_wayland = (vim.env.WAYLAND_DISPLAY or '') ~= ''
    and vim.fn.executable('wl-copy') == 1
    and vim.fn.executable('wl-paste') == 1
  local has_x11 = (vim.env.DISPLAY or '') ~= ''
    and (has_real_cmd('xclip') or has_real_cmd('xsel'))
  local has_tmux = (vim.env.TMUX or '') ~= '' and vim.fn.executable('tmux') == 1
  local has_local_mac = vim.fn.has('mac') == 1 and not is_ssh

  return not (has_wayland or has_x11 or has_tmux or has_local_mac)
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
