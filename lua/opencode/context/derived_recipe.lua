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

  ---@type {cwd:string,text?:string}?
  local latest
  opencode.register_context_provider({
    name = 'git_diff',
    collect = function(ctx)
      if latest and latest.cwd == ctx.cwd and latest.text then
        return { { text = latest.text } }
      end
      return {}
    end,
  })

  local function update_diff(cwd)
    local query = { cwd = cwd }
    local previous = latest
    latest = query
    if previous and previous.text then
      opencode.refresh_context()
    end
    Promise.spawn(function()
      local text = base.staged_diff(query.cwd)
      if latest == query and text then
        query.text = text
        opencode.refresh_context()
      end
    end)
  end

  local function target_directory()
    return state.current_cwd or vim.fn.getcwd()
  end

  local function select_directory()
    local cwd = target_directory()
    if not latest or latest.cwd ~= cwd then
      update_diff(cwd)
    end
  end

  local group = vim.api.nvim_create_augroup('OpencodeDerivedContext', { clear = true })
  state.store.subscribe('current_cwd', select_directory)
  vim.api.nvim_create_autocmd('DirChanged', { group = group, callback = select_directory })
  vim.api.nvim_create_autocmd({ 'FocusGained', 'ShellCmdPost', 'TermLeave' }, {
    group = group,
    callback = function()
      update_diff(target_directory())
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
  select_directory()
end

return M
