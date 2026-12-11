local base = require('opencode.context.base_context')
local Promise = require('opencode.promise')
local state = require('opencode.state')

local M = {}

function M.setup(opencode)
  opencode.register_context_provider({
    name = 'cursor_data',
    collect = function(ctx, opts)
      if not ctx.buf or not ctx.win then
        return {}
      end
      return {
        {
          source = 'Cursor in ' .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t'),
          text = base.cursor_text(ctx.buf, ctx.win, opts.context_lines),
        },
      }
    end,
  })

  opencode.register_context_provider({
    name = 'diagnostics',
    collect = function(ctx, opts)
      if not ctx.buf then
        return {}
      end
      local diagnostics = base.diagnostic_text(ctx.buf, ctx.win, ctx.range, opts)
      if not diagnostics then
        return {}
      end
      local file = vim.api.nvim_buf_get_name(ctx.buf)
      return { { source = 'Diagnostics for ' .. vim.fn.fnamemodify(file, ':t'), text = file .. '\n' .. diagnostics } }
    end,
  })

  ---@type table<string,{text?:string}>
  local diffs = {}
  opencode.register_context_provider({
    name = 'git_diff',
    collect = function(ctx)
      local diff = diffs[ctx.cwd]
      if diff and diff.text then
        return { { text = diff.text } }
      end
      return {}
    end,
  })

  local function update_diff(cwd)
    local query = {}
    local previous = diffs[cwd]
    diffs[cwd] = query
    if previous and previous.text then
      opencode.refresh_context()
    end
    Promise.spawn(function()
      local text = base.staged_diff(cwd)
      if diffs[cwd] == query and text then
        query.text = text
        opencode.refresh_context()
      end
    end)
  end

  local function sync_diffs(refresh)
    local current = state.session.submission_target().location.directory
    local new = state.session.submission_target(true).location.directory
    for cwd in pairs(diffs) do
      if cwd ~= current and cwd ~= new then
        diffs[cwd] = nil
      end
    end
    if refresh or not diffs[current] then
      update_diff(current)
    end
    if current ~= new and (refresh or not diffs[new]) then
      update_diff(new)
    end
  end

  local function select_directories()
    sync_diffs(false)
  end
  local group = vim.api.nvim_create_augroup('OpencodeDerivedContext', { clear = true })
  state.store.subscribe('active_session', select_directories)
  state.store.subscribe('active_session_tab', select_directories)
  state.store.subscribe('current_cwd', select_directories)
  state.store.subscribe('opencode_server', select_directories)
  vim.api.nvim_create_autocmd('DirChanged', { group = group, callback = select_directories })
  vim.api.nvim_create_autocmd({ 'FocusGained', 'ShellCmdPost', 'TermLeave' }, {
    group = group,
    callback = function()
      sync_diffs(true)
    end,
  })
  vim.api.nvim_create_autocmd({ 'CursorMoved', 'CursorMovedI', 'DiagnosticChanged' }, {
    group = group,
    callback = function(args)
      if args.buf == (state.current_code_buf or vim.api.nvim_get_current_buf()) then
        opencode.refresh_context()
      end
    end,
  })
  select_directories()
end

return M
