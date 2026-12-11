local assert = require('luassert')
local stub = require('luassert.stub')
local recipe = require('opencode.context.derived_recipe')
local Promise = require('opencode.promise')
local state = require('opencode.state')

describe('Derived context recipe', function()
  local collect, redraws = {}, 0
  local queries, system, cwd, buf, win, other, previous_buf, previous_target
  local group = 'OpencodeDerivedContext'
  recipe.setup({
    register_context_provider = function(p)
      collect[p.name] = p.collect
    end,
    refresh_context = function()
      redraws = redraws + 1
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
    vim.api.nvim_exec_autocmds('FocusGained', { group = group })
    redraws = 0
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

  it('restricts diagnostics to the explicit range, otherwise to the supplied cursor or the whole buffer', function()
    local ns = vim.api.nvim_create_namespace('opencode-derived-diagnostics')
    local diagnostics = {}
    for row = 1, 4 do
      diagnostics[row] =
        { lnum = row - 1, col = 0, severity = vim.diagnostic.severity.ERROR, message = 'error ' .. row }
    end
    vim.diagnostic.set(ns, buf, diagnostics)
    local opts = { only_closest = true, error = true, warning = false, info = false }
    local file = vim.api.nvim_buf_get_name(buf)
    local prefix = file .. '\n[DIAGNOSTICS]:\n'
    assert.same(
      { { source = 'Diagnostics for feature-bar.lua', text = prefix .. '  Line 2, Col 1 [ERROR]: error 2' } },
      collect.diagnostics({ buf = buf, win = win }, opts)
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

  it('takes the severity filter from this call', function()
    vim.diagnostic.set(vim.api.nvim_create_namespace('derived-info'), buf, {
      { lnum = 1, col = 0, message = 'per-call info', severity = vim.diagnostic.severity.INFO },
    })
    local ctx = { buf = buf, win = win }
    local opts = { only_closest = true, error = true, warning = true, info = false }
    assert.same({}, collect.diagnostics(ctx, opts))
    opts.info = true
    assert.matches('[INFO]: per-call info', collect.diagnostics(ctx, opts)[1].text, 1, true)
  end)

  it('refreshes only for diagnostics on the editor target', function()
    local background_buf = vim.api.nvim_create_buf(false, true)
    local ns = vim.api.nvim_create_namespace('derived-redraw-target')
    local diagnostic = { lnum = 0, col = 0, message = 'check redraw target' }
    local previous_code_buf = state.current_code_buf
    state.ui.set_current_code_buf(nil)
    vim.diagnostic.set(ns, buf, { diagnostic })
    local unbound_redraws = redraws
    state.ui.set_current_code_buf(buf)
    vim.diagnostic.set(ns, background_buf, { diagnostic })
    local background_redraws = redraws
    vim.diagnostic.reset(ns, buf)
    local target_redraws = redraws
    state.ui.set_current_code_buf(previous_code_buf)
    vim.api.nvim_buf_delete(background_buf, { force = true })
    assert.equals(0, unbound_redraws)
    assert.equals(0, background_redraws)
    assert.equals(1, target_redraws)
  end)

  it('does not restrict diagnostics to selections waiting in the chat', function()
    vim.diagnostic.set(vim.api.nvim_create_namespace('derived-pending'), buf, {
      { lnum = 0, col = 0, message = 'pending selection', severity = vim.diagnostic.severity.ERROR },
      { lnum = 1, col = 0, message = 'cursor line', severity = vim.diagnostic.severity.ERROR },
    })
    local ctx, opts = { buf = buf, win = win }, { only_closest = true, error = true, warning = false, info = false }
    local chat = require('opencode.context.chat_context')
    local selection = { file = { path = vim.api.nvim_buf_get_name(buf) }, content = 'first', lines = '1-1' }
    local before = collect.diagnostics(ctx, opts)
    chat.add_selection(selection)
    local after = collect.diagnostics(ctx, opts)
    chat.remove_selection(selection)
    assert.matches('cursor line', before[1].text, 1, true)
    assert.is_nil(before[1].text:find('pending selection', 1, true))
    assert.same(before, after)
  end)

  it('keeps quick chat inline with its own diagnostic filter and Git switch', function()
    vim.diagnostic.set(vim.api.nvim_create_namespace('quick-inline'), buf, {
      { lnum = 3, col = 0, message = 'inline info', severity = vim.diagnostic.severity.INFO },
    })
    local message = require('opencode.context.quick_chat_context')
      .format_message('question', {
        context_config = {
          diagnostics = { enabled = true, info = true },
          cursor_data = { enabled = true },
          git_diff = { enabled = false },
        },
      })
      :wait()
    assert.matches('[DIAGNOSTICS]:\n  Line 4, Col 1 [INFO]: inline info', message.text, 1, true)
    assert.matches('[CURRENT LINE]:\n```lua\nfourth\n```', message.text, 1, true)
    assert.matches('[USER PROMPT]: question', message.text, 1, true)
    assert.same({ { type = 'text', text = message.text } }, message.parts)
    assert.equals(1, #queries)
  end)

  it('honors the tab diagnostic switch even when normal quick chat explicitly enables diagnostics', function()
    vim.diagnostic.set(vim.api.nvim_create_namespace('quick-tab-toggle'), buf, {
      { lnum = 3, col = 0, message = 'tab diagnostic', severity = vim.diagnostic.severity.ERROR },
    })
    local quick = require('opencode.context.quick_chat_context')
    local opts = {
      context_config = {
        diagnostics = { enabled = true, error = true, warning = true, info = false, only_closest = true },
        cursor_data = { enabled = true, context_lines = 10 },
        git_diff = { enabled = false },
      },
    }
    local previous = state.current_context_config
    state.context.set_current_context_config({
      providers = { diagnostics = { enabled = false }, cursor_data = { enabled = false } },
    })
    local hidden = quick.format_message('question', opts):wait().text
    state.context.set_current_context_config({ providers = { diagnostics = { enabled = true } } })
    local visible = quick.format_message('question', opts):wait().text
    state.context.set_current_context_config(previous)
    assert.is_nil(hidden:find('[DIAGNOSTICS]', 1, true))
    assert.matches('[CURRENT LINE]', hidden, 1, true)
    assert.matches('[ERROR]: tab diagnostic', visible, 1, true)
  end)

  it('publishes only the latest staged diff for the requested directory; collection starts no work', function()
    local dir = vim.fn.fnamemodify(cwd, ':h')
    state.context.set_current_cwd(nil)
    assert.same({}, collect.git_diff({ cwd = cwd }))
    vim.fn.chdir(dir)
    vim.api.nvim_exec_autocmds('FocusGained', { group = group })
    assert.same(
      { cwd, dir, dir },
      vim.tbl_map(function(q)
        return q.cwd
      end, queries)
    )
    queries[3].pending:resolve({ stdout = 'latest' })
    queries[2].pending:resolve({ stdout = 'superseded' })
    queries[1].pending:resolve({ stdout = 'other directory' })
    -- Run the scheduled completions, including both obsolete queries, before inspecting the visible result.
    local drained = false
    vim.schedule(function()
      drained = true
    end)
    assert.is_true(vim.wait(1000, function()
      return drained
    end))
    assert.equals(1, redraws)
    assert.same({}, collect.git_diff({ cwd = cwd }))
    for _ = 1, 2 do
      assert.same({ { text = 'latest' } }, collect.git_diff({ cwd = dir }))
    end
    assert.equals(3, #queries)
    vim.api.nvim_exec_autocmds('ShellCmdPost', { group = group })
    assert.same({}, collect.git_diff({ cwd = dir }))
    assert.equals(2, redraws)
  end)

  it('follows a pinned chat target and switches targets without changing editor cwd', function()
    local tabs = state.session_tabs
    local session_runtime = require('opencode.services.session_runtime')
    local editor = vim.fn.fnamemodify(cwd, ':h')
    local target_a, target_c = cwd, cwd .. '/tests'
    local a = tabs.create({ id = 'recipe-pinned-a', location = { directory = target_a } })
    a.bound_directory, a.current_cwd, a.session_locked = target_a, target_a, true
    tabs.activate(a)
    vim.fn.chdir(editor)
    session_runtime.check_cwd()
    assert.equals(target_a, state.current_cwd)
    vim.api.nvim_exec_autocmds('ShellCmdPost', { group = group })
    for _, q in ipairs(queries) do
      if q.cwd == target_a then
        q.pending:resolve({ stdout = 'A staged' })
      end
      if q.cwd == editor then
        q.pending:resolve({ stdout = 'editor staged' })
      end
    end
    assert.is_true(vim.wait(1000, function()
      return #collect.git_diff({ cwd = target_a }) > 0 and #collect.git_diff({ cwd = editor }) > 0
    end))
    assert.same({ { text = 'A staged' } }, collect.git_diff({ cwd = target_a }))
    assert.same({ { text = 'editor staged' } }, collect.git_diff({ cwd = editor }))

    local c = tabs.create({ id = 'recipe-pinned-c', location = { directory = target_c } })
    -- Do not wake the recipe via current_cwd: the new session's location wins over the tab cwd.
    c.current_cwd = target_a
    tabs.activate(c)
    assert.equals(editor, vim.fn.getcwd())
    assert.equals(target_a, state.current_cwd)
    assert.same({}, collect.git_diff({ cwd = target_c }))
    assert.is_true(vim.wait(1000, function()
      return queries[#queries].cwd == target_c
    end))
    queries[#queries].pending:resolve({ stdout = 'C staged' })
    assert.is_true(vim.wait(1000, function()
      return #collect.git_diff({ cwd = target_c }) > 0
    end))
    assert.same({ { text = 'C staged' } }, collect.git_diff({ cwd = target_c }))
    assert.same({}, collect.git_diff({ cwd = target_a }))
    assert.same({ { text = 'editor staged' } }, collect.git_diff({ cwd = editor }))
    tabs.remove(c)
    tabs.remove(a)
  end)
end)
