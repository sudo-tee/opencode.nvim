local assert = require('luassert')
local stub = require('luassert.stub')
local recipe = require('opencode.context.derived_recipe')
local Promise = require('opencode.promise')
local state = require('opencode.state')

describe('Derived context recipe', function()
  local collect = {}
  local queries, system, cwd, buf, win, other, previous_buf, previous_target
  recipe.setup({
    register_context_provider = function(p)
      collect[p.name] = p.collect
    end,
  })

  before_each(function()
    queries = {}
    previous_target = state.current_cwd
    cwd = vim.fn.getcwd()
    win = vim.api.nvim_get_current_win()
    previous_buf = vim.api.nvim_win_get_buf(win)
    buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. '/nested/feature-bar.lua')
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'first', 'second', 'third', 'fourth' })
    vim.api.nvim_win_set_buf(win, buf)
    vim.api.nvim_win_set_cursor(win, { 2, 1 })
    vim.cmd('split')
    other = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_cursor(other, { 4, 0 })
    system = stub(Promise, 'system', function(_, opts)
      local pending = Promise.new()
      queries[#queries + 1] = { cwd = opts.cwd, pending = pending }
      return pending
    end)
  end)

  after_each(function()
    state.store.set_raw('current_cwd', previous_target)
    vim.fn.chdir(cwd)
    system:revert()
    vim.api.nvim_win_close(other, true)
    vim.api.nvim_win_set_buf(win, previous_buf)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)

  it('reads cursor coordinates and neighboring lines from the supplied window', function()
    local name = vim.api.nvim_buf_get_name(buf)
    local items = collect.cursor_data({ buf = buf, win = win }, { context_lines = 1 })
    local text = ('[CURSOR POSITION]: File %s ,Line 2, Column 2\n'):format(name)
      .. '[BEFORE CURSOR]:\n```lua\nfirst\n```\n[CURRENT LINE]:\n```lua\nsecond\n```\n[AFTER CURSOR]:\n```lua\nthird\n```'
    assert.same({ { source = 'Cursor in feature-bar.lua', text = text } }, items)
    assert.same({}, collect.cursor_data({ buf = buf }, { context_lines = 1 }))
  end)

  it('restricts diagnostics by the live range or supplied cursor, ignoring a pending chat selection', function()
    local ns = vim.api.nvim_create_namespace('opencode-derived-diagnostics')
    local diagnostics = {}
    for row = 1, 4 do
      diagnostics[row] =
        { lnum = row - 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = 'error ' .. row }
    end
    vim.diagnostic.set(ns, buf, diagnostics)
    local opts = { only_closest = true, error = true, warning = false, info = false }
    local file = vim.api.nvim_buf_get_name(buf)
    local chat = require('opencode.context.chat_context')
    local selection = { file = { path = file }, content = 'first', lines = '1-1' }
    chat.add_selection(selection)
    local closest = collect.diagnostics({ buf = buf, win = win }, opts)
    chat.remove_selection(selection)
    local prefix = file .. '\n[DIAGNOSTICS]:\n'
    assert.same(
      { { source = 'Diagnostics for feature-bar.lua', text = prefix .. '  Line 2, Col 1 [ERROR]: error 2' } },
      closest
    )
    assert.same({}, collect.diagnostics({ buf = buf }, opts))
    assert.same({}, collect.diagnostics({}, opts))
    opts.only_closest = false
    assert.equals(
      prefix .. '  Line 3, Col 1 [ERROR]: error 3',
      collect.diagnostics({ buf = buf, range = { start = 3, stop = 3 } }, opts)[1].text
    )
    local full = collect.diagnostics({ buf = buf }, opts)[1].text
    for row = 1, 4 do
      assert.matches('error ' .. row, full, 1, true)
    end
    opts.error = false
    assert.same({}, collect.diagnostics({ buf = buf, win = win }, opts))
  end)

  it('keeps quick chat inline and applies the tab diagnostic switch to its own filter', function()
    vim.diagnostic.set(vim.api.nvim_create_namespace('quick-inline'), buf, {
      { lnum = 3, col = 0, message = 'inline info', severity = vim.diagnostic.severity.INFO },
    })
    local quick = require('opencode.context.quick_chat_context')
    local opts = {
      context_config = {
        diagnostics = { enabled = true, info = true },
        cursor_data = { enabled = true },
        git_diff = { enabled = false },
      },
    }
    local previous = state.current_context_config
    state.context.set_current_context_config({
      providers = { diagnostics = { enabled = false }, cursor_data = { enabled = false } },
    })
    local hidden = quick.format_message('question', opts):wait().text
    state.context.set_current_context_config({ providers = { diagnostics = { enabled = true } } })
    local visible = quick.format_message('question', opts):wait()
    state.context.set_current_context_config(previous)
    assert.is_nil(hidden:find('[DIAGNOSTICS]', 1, true))
    assert.matches('[CURRENT LINE]', hidden, 1, true)
    assert.matches('[DIAGNOSTICS]:\n  Line 4, Col 1 [INFO]: inline info', visible.text, 1, true)
    assert.matches('[CURRENT LINE]:\n```lua\nfourth\n```', visible.text, 1, true)
    assert.matches('[USER PROMPT]: question', visible.text, 1, true)
    assert.same({ { type = 'text', text = visible.text } }, visible.parts)
    assert.equals(0, #queries)
  end)

  it('reads the requested directory only when collecting and does not reuse the previous index', function()
    local dir = vim.fn.fnamemodify(cwd, ':h')
    state.context.set_current_cwd(nil)
    vim.fn.chdir(dir)
    vim.api.nvim_exec_autocmds('FocusGained', {})
    vim.api.nvim_exec_autocmds('ShellCmdPost', {})
    assert.equals(0, #queries)
    local first, second = collect.git_diff({ cwd = cwd }), collect.git_diff({ cwd = cwd })
    assert.same(
      { cwd, cwd },
      vim.tbl_map(function(query)
        return query.cwd
      end, queries)
    )
    queries[2].pending:resolve({ stdout = 'new index' })
    queries[1].pending:resolve({ stdout = '' })
    assert.same({ { text = 'new index' } }, second:wait())
    assert.same({}, first:wait())
  end)
end)
