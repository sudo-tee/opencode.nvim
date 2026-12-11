local opencode = require('opencode')
local context = require('opencode.context')
local config = require('opencode.config')
local state = require('opencode.state')
local messaging = require('opencode.services.messaging')
local picker = require('opencode.ui.completion.context').get_source()

local function preview(name)
  for _, entry in ipairs(picker.complete({ trigger_char = '#', input = '' }):wait()) do
    if entry.data.type == 'providers:' .. name then
      return entry
    end
  end
  error('No # toggle for ' .. name)
end

local function message(opts)
  local input = messaging.capture_submission(opts)
  return context.ChatContext.assemble_message('hello', input.editor, input.previous, input.context), input
end

describe('recipe context providers', function()
  local items, other, calls, received, broken
  local file = vim.fn.getcwd() .. '/Makefile'

  before_each(function()
    opencode.setup({
      context = {
        current_file = { enabled = false },
        providers = { audit = { policy = { level = 'global', path = 'configured' } } },
      },
      recipes = {
        {
          setup = function(plugin)
            plugin.register_context_provider({
              name = 'audit',
              collect = function(ctx, opts)
                calls = calls + 1
                received = { ctx = ctx, opts = vim.deepcopy(opts) }
                opts.policy.path = 'changed by recipe'
                if broken then
                  error('recipe failed')
                end
                return items
              end,
            })
            plugin.register_context_provider({
              name = 'later source',
              collect = function()
                return other
              end,
            })
          end,
        },
      },
    })
    calls, items, other, broken = 0, {}, {}, false
    state.session.set_active(nil)
    state.session.set_last_sent_context(nil)
    state.context.set_current_context_config(nil)
    state.ui.set_current_code_buf(nil)
    context.restore(nil)
  end)

  it('registers built-ins and user recipes through setup and rejects duplicate names', function()
    assert.is_false(preview('cursor_data').data.available)
    assert.is_true(preview('audit').data.available)
    assert.has_error(function()
      opencode.register_context_provider({ name = 'audit' })
    end, 'Context provider already registered: audit')
  end)

  it('reads the same live visual range for preview and submission, and none in the input buffer', function()
    local previous = vim.api.nvim_get_current_buf()
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'one', 'two', 'three', 'four' }, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_set_current_buf(buf)
    state.ui.set_current_code_buf(buf)
    vim.cmd('normal! ggV2j')
    preview('audit')
    local from_preview = received.ctx.range
    messaging.capture_submission()
    local from_send, mode = received.ctx.range, vim.fn.mode()
    vim.cmd('normal! ' .. string.char(27))
    local input = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_set_current_buf(input)
    preview('audit')
    local from_input = received.ctx.range
    vim.api.nvim_set_current_buf(previous)
    state.ui.set_current_code_buf(nil)
    vim.api.nvim_buf_delete(input, { force = true })
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(path)
    assert.same({ start = 1, stop = 3 }, from_preview)
    assert.same(from_preview, from_send)
    assert.equals('V', mode)
    assert.is_nil(from_input)
  end)

  it('uses host paths and leaves foreign path spellings and relative labels opaque', function()
    local windows = vim.fn.has('win32') == 1
    for _, label in ipairs({ [[C:\project\file]], [[\\server\share\file]], 'C:/project/file' }) do
      items = { { source = label, comment = 'a file comment' } }
      local input = messaging.capture_submission()
      if windows then
        assert.same(label, input.editor.files[1].path)
      else
        assert.same({}, input.editor.files)
        assert.matches('comment needs a file or text', preview('audit').documentation)
      end
    end
    for _, label in ipairs({ 'C:relative', 'man:a:b', './file', '~/file' }) do
      items = { { source = label, text = 'labelled snapshot' } }
      local request, input = message()
      assert.same({}, input.editor.files)
      assert.equals(label, request.context[1].source.file_name)
    end
  end)

  it('passes only the enabled provider its own merged, isolated settings', function()
    state.context.set_current_context_config({ providers = { audit = { enabled = false, policy = { level = 'tab' } } } })
    message()
    assert.equals(0, calls)
    message({ context = { providers = { audit = { enabled = true, policy = { extra = 'invocation' } } } } })
    assert.same({ policy = { level = 'tab', path = 'configured', extra = 'invocation' } }, received.opts)
    assert.equals('configured', config.context.providers.audit.policy.path)
    assert.is_nil(received.ctx.session_id)
    assert.is_nil(received.ctx.buf)
  end)

  it('picks up a newly registered source on the next send and omits it after a # toggle', function()
    local earlier = message()
    assert.same({}, earlier.context)
    local invoked = 0
    opencode.register_context_provider({
      name = 'new source',
      collect = function()
        invoked = invoked + 1
        return { { text = 'new attachment' } }
      end,
    })
    assert.equals('new source', message().context[1].source.file_name)
    picker.on_complete(preview('new source'))
    local before = invoked
    assert.same({}, message().context)
    assert.equals(before, invoked)
    config.context.providers['new source'] = { enabled = false }
  end)

  it('collects again at each preview and send, but only once per visible redraw', function()
    local win = vim.api.nvim_get_current_win()
    local previous_windows = state.windows
    state.ui.set_windows({ input_win = win })
    items = { { source = 'first%name', text = 'first' } }
    opencode.refresh_context()
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar:find('first%%name', 1, true) ~= nil
    end))
    assert.is_nil(vim.wo[win].winhighlight:match('^,'))
    local before = calls
    items = { { source = 'second', text = 'fresh' } }
    opencode.refresh_context()
    opencode.refresh_context()
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar:find('second', 1, true) ~= nil
    end))
    assert.equals(before + 1, calls)
    assert.matches('fresh', preview('audit').documentation)
    items[1].text = 'at send'
    assert.matches('at send', message().context[1].text)
    state.ui.set_windows(previous_windows)
    local after = calls
    opencode.refresh_context()
    local drained = false
    vim.schedule(function()
      drained = true
    end)
    assert.is_true(vim.wait(500, function()
      return drained
    end))
    assert.equals(after, calls)
  end)

  it('honors the legacy #info command override before a tab config is installed', function()
    local original = vim.api.nvim_get_current_buf()
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'return true' }, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_set_current_buf(buf)
    local ns = vim.api.nvim_create_namespace('opencode-test-info-override')
    vim.diagnostic.set(
      ns,
      buf,
      { { lnum = 0, col = 0, severity = vim.diagnostic.severity.INFO, message = 'info probe' } }
    )
    local baseline = message()
    local options = require('opencode.util').parse_run_args({ 'inspect', '#info' })
    local request = message(options)
    vim.diagnostic.reset(ns, buf)
    vim.api.nvim_set_current_buf(original)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(path)
    assert.same({}, baseline.context)
    assert.equals(1, #request.context)
    assert.matches('info probe', request.context[1].text)
    assert.is_nil(state.current_context_config)
  end)

  it('shows only whole-file attachments not replaced by a provider snapshot', function()
    local original = vim.api.nvim_get_current_buf()
    local win, windows = vim.api.nvim_get_current_win(), state.windows
    local path = vim.fn.tempname() .. '.lua'
    local alias = path .. '.link'
    vim.fn.writefile({ 'source' }, path)
    assert(vim.uv.fs_symlink(path, alias))
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_set_current_buf(buf)
    state.ui.set_windows({ input_win = win })
    state.ui.set_current_code_buf(buf)
    state.session.set_active({ id = 'covered-files' })
    state.context.set_current_context_config({ current_file = { enabled = true } })
    context.load()
    context.ChatContext.add_file(path)
    context.ChatContext.add_file(alias)
    context.add_file(file)
    local function displayed(count, current)
      local text = vim.wo[win].winbar
      local n = tonumber(text:match('%%#OpencodeContextFile#[^%%]*%((%d+)%)')) or 0
      return n == count and (text:find('%#OpencodeContextCurrentFile#', 1, true) ~= nil) == current
    end
    items = { { source = alias, text = 'excerpt' } }
    opencode.refresh_context()
    local mixed = vim.wait(500, function()
      return displayed(1, false)
    end)
    local first = message()
    items[2] = { source = file, text = 'second excerpt' }
    opencode.refresh_context()
    local covered = vim.wait(500, function()
      return displayed(0, false)
    end)
    local second = message()
    items = {}
    opencode.refresh_context()
    local uncovered = vim.wait(500, function()
      return displayed(2, true)
    end)
    local third = message()
    state.ui.set_windows(windows)
    state.ui.set_current_code_buf(nil)
    vim.api.nvim_set_current_buf(original)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(alias)
    vim.fn.delete(path)
    assert.is_true(mixed)
    assert.equals(1, #first.files)
    assert.equals(vim.uri_from_fname(file), first.files[1].server_uri)
    assert.is_true(covered)
    assert.same({}, second.files)
    assert.is_true(uncovered)
    assert.equals(2, #third.files)
    assert.equals(vim.uri_from_fname(path), third.files[1].server_uri)
  end)

  it('does not submit a draft containing a denied provider file', function()
    state.session_tabs.ensure_current()
    items = { { source = file, comment = 'inspect' } }
    local guards = {}
    config.values.prompt_guard = function(paths)
      guards[#guards + 1] = paths
      return false
    end
    local sent = messaging.send_message('hello'):wait()
    config.values.prompt_guard = nil
    assert.is_false(sent)
    assert.same({ { vim.fn.resolve(file) } }, guards)
    assert.is_nil(state.active_session)
    state.session_tabs.reset()
  end)

  it('uses the same item values for # preview, frozen request and last-submission deduplication', function()
    state.session.set_active({ id = 'value-history' })
    items = { { source = 'man:a:b', text = 'a```b', comment = 'why?' }, { text = 'plain' } }
    other = { vim.deepcopy(items[1]) }
    local first_view = preview('audit').documentation
    local request, input = message()
    assert.same({ kind = 'provider', file_name = 'man:a:b' }, request.context[1].source)
    assert.equals('````\na```b\n````\n\nComment:\nwhy?', request.context[1].text)
    assert.truthy(first_view:find(request.context[1].text, 1, true))
    assert.equals('audit', request.context[2].source.file_name)
    assert.equals(2, #request.context)
    assert.matches('duplicate: audit', preview('later source').documentation)
    state.session.set_last_sent_context(input.context)
    assert.matches('unchanged', preview('audit').documentation)
    assert.same({}, message().context)
    items[1].comment = 'new'
    assert.equals(1, #message().context)
  end)

  it('checks external files with the guard even when unchanged; comments change independently', function()
    state.session.set_active({ id = 'file-history' })
    items = { { source = file, comment = 'read this' }, { source = file } }
    config.values.prompt_guard = function(paths)
      return not vim.tbl_contains(paths, file)
    end
    local request, input = message()
    assert.is_false(context.check_prompt_guard(input.editor.files))
    assert.equals(1, #request.files)
    assert.equals(vim.uri_from_fname(file), request.files[1].server_uri)
    assert.equals('read this', request.context[1].text)
    state.session.set_last_sent_context(input.context)
    items[1].comment = 'new comment'
    local next_request, next_input = message()
    assert.same({}, next_request.files)
    assert.equals('new comment', next_request.context[1].text)
    assert.is_false(context.check_prompt_guard(next_input.editor.files))
    config.values.prompt_guard = nil
  end)

  it('keeps a provider snapshot in place of a whole-file reference even when the snapshot is unchanged', function()
    state.session.set_active({ id = 'covered-history' })
    context.add_file(file)
    items = { { source = file, text = 'excerpt' } }
    local request, input = message()
    assert.same({}, request.files)
    assert.equals(1, #request.context)
    state.session.set_last_sent_context(input.context)
    assert.same({}, message().files)
    items = {}
    assert.equals(1, #message().files)
  end)

  it('isolates a bad provider result from the remaining attachments', function()
    other = { { source = 'other', text = 'still here' } }
    for _, bad in ipairs({ {}, { comment = 'orphan' }, { source = 'manual', comment = 'orphan' }, { text = 5 } }) do
      items = { { text = 'discard this too' }, bad }
      assert.matches('item 2', preview('audit').documentation)
      local result = message()
      assert.equals(1, #result.context)
      assert.equals('other', result.context[1].source.file_name)
    end
    broken = true
    assert.matches('recipe failed', preview('audit').documentation)
    assert.equals(1, #message().context)
    broken, items = false, { { source = file .. '.missing' } }
    assert.matches('unavailable', preview('audit').documentation)
    assert.same({}, message().files)
  end)
end)
