local opencode = require('opencode')
local context = require('opencode.context')
local config = require('opencode.config')
local state = require('opencode.state')
local messaging = require('opencode.services.messaging')
local Promise = require('opencode.promise')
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
  input.previous = state.last_sent_context
  input.editor = Promise.spawn(function()
    return input.capture(input.previous)
  end):wait()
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

  it('uses host paths and leaves foreign path spellings and relative labels opaque', function()
    local windows = vim.fn.has('win32') == 1
    for _, label in ipairs({ [[C:\project\file]], [[\\server\share\file]], 'C:/project/file' }) do
      items = { { source = label, comment = 'a file comment' } }
      local _, input = message()
      if windows then
        assert.same(label, input.editor.files[1].path)
      else
        assert.same({}, input.editor.files)
      end
    end
    for _, label in ipairs({ 'C:relative', 'man:a:b', './file', '~/file' }) do
      items = { { source = label, text = 'labelled snapshot' } }
      local request, input = message()
      assert.same({}, input.editor.files)
      assert.equals(label, request.context[1].source.file_name)
    end
  end)

  it('picks up a newly registered source on the next send and omits it after a # toggle', function()
    assert.same({}, message().context)
    assert.is_nil(received.ctx.session_id)
    assert.is_nil(received.ctx.buf)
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

  it('opens the picker and redraws the bar without collecting', function()
    local win = vim.api.nvim_get_current_win()
    local previous_windows = state.windows
    state.ui.set_windows({ input_win = win })
    items = { { source = 'first%name', text = 'first' } }
    require('opencode.ui.context_bar').render()
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar:find('audit', 1, true) ~= nil
    end))
    assert.is_nil(vim.wo[win].winhighlight:match('^,'))
    assert.is_true(preview('audit').data.available)
    assert.equals(0, calls)
    local a = state.session_tabs.current() or state.session_tabs.ensure_current()
    local enabled = vim.wo[win].winbar
    picker.on_complete(preview('audit'))
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar ~= enabled
    end))
    local b = state.session_tabs.create({ id = 'other-toggle-tab' })
    state.session_tabs.activate(b)
    state.ui.set_windows({ input_win = win })
    picker.on_complete(preview('audit'))
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar == enabled
    end))
    state.session_tabs.activate(a)
    assert.is_false(preview('audit').data.available)
    picker.on_complete(preview('audit'))
    state.session_tabs.remove(b)
    items[1].text = 'at send'
    assert.matches('at send', message().context[1].text)
    state.ui.set_windows(previous_windows)
    assert.equals(1, calls)
  end)

  for _, change in ipairs({ 'cwd', 'path_map' }) do
    it('uses the original mount while collecting, creating and sending again after a change to ' .. change, function()
      local cwd = vim.fn.getcwd()
      local tabs, old_server = state.session_tabs, state.opencode_server
      local connection = require('tests.unit.services_spec_support').mock_connection()
      connection.protocol = 'v2'
      connection.operations.create_session = require('opencode.protocols.v2.operations').create_session
      connection.operations.get_config = function()
        return Promise.new():resolve({ model = 'test/model' })
      end
      local created_at, files, observe = nil, {}, connection.observe
      connection.observe = function(self, ref)
        local obs = observe(self, ref)
        obs.submit = function(_, req)
          files[#files + 1] = req.files[1].server_uri
          return Promise.new():resolve({ kind = 'reply', completion = Promise.new():resolve({ kind = 'reply' }) })
        end
        return obs
      end
      local request = require('luassert.stub')(require('opencode.transport'), 'request', function(_, req)
        created_at = vim.json.decode(req.body).location
        return Promise.new():resolve({
          status = 200,
          body = vim.json.encode({ data = { id = 'mount', location = vim.json.decode(req.body).location } }),
        })
      end)
      local old_map = config.server.path_map
      config.server.path_map = '/app'
      tabs.ensure_current()
      items = Promise.new()
      context.ChatContext.add_file(file)
      local sending = messaging.send_message('create')
      local first_cwd = received.ctx.cwd
      if change == 'cwd' then
        vim.fn.chdir(cwd .. '/lua')
      else
        config.server.path_map = '/next'
      end
      items:resolve({})
      local first = sending:wait()
      context.ChatContext.add_file(file)
      local second = messaging.send_message('bound'):wait()
      local second_cwd = received.ctx.cwd
      local server_dir = state.session.active_observation():read().session.location.directory
      request:revert()
      config.server.path_map = old_map
      vim.fn.chdir(cwd)
      tabs.reset()
      state.session.clear_active()
      state.jobs.set_server(old_server)
      assert.equals('reply', first.kind)
      assert.equals('reply', second.kind)
      assert.equals('/app', server_dir)
      assert.same({ directory = '/app' }, created_at)
      assert.same({ 'file:///app/Makefile', 'file:///app/Makefile' }, files)
      assert.same({ vim.fn.getcwd(), vim.fn.getcwd() }, { first_cwd, second_cwd })
    end)
  end

  it('keeps the denial and attachments visible when provider names do not fit', function()
    local tab = state.session_tabs.ensure_current()
    local previous_windows = state.windows
    vim.cmd('vsplit')
    local win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_width(win, 25)
    state.ui.set_windows({ input_win = win })
    state.context.set_current_context_config({ current_file = { enabled = true } })
    context.restore({ current_file = { name = 'Makefile', path = file }, mentioned_files = { file } })
    tab.prompt_denied = true
    require('opencode.ui.context_bar').render()
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar:find('OpencodeGuardDenied', 1, true) ~= nil
    end))
    local text = vim.wo[win].winbar
    local listed = preview('later source')
    tab.prompt_denied = nil
    state.ui.set_windows(previous_windows)
    vim.api.nvim_win_close(win, true)
    assert.matches('Makefile', text)
    assert.matches('%(1%)', text)
    assert.is_nil(text:find('later source', 1, true))
    assert.is_true(listed.data.available)
  end)

  describe('with a file open in the editor', function()
    local path, buf, previous_buf, windows

    before_each(function()
      windows, previous_buf = state.windows, vim.api.nvim_get_current_buf()
      path = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'one', 'two', 'three', 'four' }, path)
      buf = vim.fn.bufadd(path)
      vim.api.nvim_set_current_buf(buf)
    end)

    after_each(function()
      state.ui.set_windows(windows)
      state.ui.set_current_code_buf(nil)
      vim.api.nvim_set_current_buf(previous_buf)
      vim.api.nvim_buf_delete(buf, { force = true })
      vim.fn.delete(path)
    end)

    it('reads the live visual range only on submission, and none in the input buffer', function()
      state.ui.set_current_code_buf(buf)
      vim.cmd('normal! ggV2j')
      preview('audit')
      assert.equals(0, calls)
      message()
      local from_send, mode = received.ctx.range, vim.fn.mode()
      vim.cmd('normal! ' .. string.char(27))
      local input = vim.api.nvim_create_buf(false, true)
      vim.api.nvim_set_current_buf(input)
      message()
      vim.api.nvim_buf_delete(input, { force = true })
      assert.same({ start = 1, stop = 3 }, from_send)
      assert.equals('V', mode)
      assert.is_nil(received.ctx.range)
    end)

    it('honors the legacy #info command override before a tab config is installed', function()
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
      assert.same({}, baseline.context)
      assert.equals(1, #request.context)
      assert.matches('info probe', request.context[1].text)
      assert.is_nil(state.current_context_config)
    end)

    it('shows only whole-file attachments not replaced by a provider snapshot', function()
      local win = vim.api.nvim_get_current_win()
      local alias = path .. '.link'
      assert(vim.uv.fs_symlink(path, alias))
      state.ui.set_windows({ input_win = win })
      state.ui.set_current_code_buf(buf)
      state.session.set_active({ id = 'covered-files' })
      state.context.set_current_context_config({ current_file = { enabled = true } })
      context.load()
      context.ChatContext.add_file(path)
      context.ChatContext.add_file(alias)
      context.add_file(file)
      items = { { source = alias, text = 'excerpt' } }
      local first = message()
      assert.equals(1, #first.files)
      assert.equals(vim.uri_from_fname(file), first.files[1].server_uri)
      items[2] = { source = file, text = 'second excerpt' }
      local second, input = message()
      assert.same({}, second.files)
      assert.equals(2, #second.context)
      state.session.set_last_sent_context(input.context)
      assert.same({}, message().files)
      items = {}
      local third = message()
      vim.fn.delete(alias)
      assert.equals(2, #third.files)
      assert.equals(vim.uri_from_fname(vim.fn.resolve(path)), third.files[1].server_uri)
    end)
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

  describe('bound submissions', function()
    local observation, server, windows

    before_each(function()
      server, windows = state.opencode_server, state.windows
      local connection = require('tests.unit.services_spec_support').mock_connection()
      connection.protocol = 'v2'
      local tab = state.session_tabs.create({ id = 'provider-session' })
      state.session_tabs.activate(tab)
      observation = connection:observe(tab.active_session)
    end)

    after_each(function()
      state.session_tabs.reset()
      state.jobs.set_server(server)
      state.ui.set_windows(windows)
    end)

    it('merges provider settings for one send without mutating the tab or global policy', function()
      local policy = { providers = { audit = { enabled = false, policy = { level = 'tab' } } } }
      state.context.set_current_context_config(vim.deepcopy(policy))
      messaging
        .send_message('explicit', {
          context = { providers = { audit = { enabled = true, policy = { extra = 'invocation' } } } },
        })
        :wait()
      assert.equals('provider-session', received.ctx.session_id)
      assert.same({ policy = { level = 'tab', path = 'configured', extra = 'invocation' } }, received.opts)
      assert.equals('configured', config.context.providers.audit.policy.path)
      assert.same(policy, state.current_context_config)
      local before = calls
      messaging.send_message('ordinary'):wait()
      assert.equals(before, calls)
    end)

    it(
      'keeps completed sources in registration order through one deadline, including an asynchronous file guard',
      function()
        local late, file_query, shared = Promise.new(), Promise.new(), Promise.new()
        local weak = setmetatable({}, { __mode = 'v' })
        local reader = Promise.spawn(function()
          return shared:await()
        end)
        opencode.register_context_provider({
          name = 'shared lookup',
          collect = function(ctx)
            weak[1] = ctx
            return shared
          end,
        })
        local name = 'yielding source'
        opencode.register_context_provider({
          name = name,
          collect = function()
            late:await()
            return { { text = 'late' } }
          end,
        })
        opencode.register_context_provider({
          name = 'denied lookup',
          collect = function()
            return Promise.new():reject({ stderr = { 'offline' } })
          end,
        })
        opencode.register_context_provider({
          name = 'independent',
          collect = function()
            return { { text = 'sync' } }
          end,
        })
        items, other = file_query, { { text = 'second' } }
        local notices, checks, requests = {}, {}, {}
        local notify = require('luassert.stub')(require('opencode.log'), 'notify', function(msg)
          notices[#notices + 1] = msg
        end)
        config.values.prompt_guard = function(paths)
          checks[#checks + 1] = paths
          return true
        end
        local submit = observation.submit
        observation.submit = function(self, req)
          requests[#requests + 1] = req
          return submit(self, req)
        end
        local sending = messaging.send_message('deadline')
        file_query:resolve({ { source = file }, { text = 'first' } })
        sending:wait(3000)
        collectgarbage('collect')
        collectgarbage('collect')
        assert.is_nil(weak[1])
        assert.equals(1, #shared._coroutines)
        shared:resolve('still available')
        assert.equals('still available', reader:wait())
        late:resolve(true)
        Promise.delay(1):wait()
        config.values.prompt_guard = nil
        notify:revert()
        for _, registered in ipairs({ name, 'denied lookup', 'independent', 'shared lookup' }) do
          config.context.providers[registered] = { enabled = false }
        end
        assert.same({ { file } }, checks)
        assert.equals(1, #requests)
        assert.equals(vim.uri_from_fname(file), requests[1].files[1].server_uri)
        assert.same(
          { 'audit', 'later source', 'independent' },
          vim.tbl_map(function(part)
            return part.source.file_name
          end, requests[1].context)
        )
        assert.matches('yielding source omitted: timed out', table.concat(notices, '\n'))
        assert.matches('denied lookup omitted: .*offline', table.concat(notices, '\n'))
      end
    )

    it('collects a later send immediately but waits to submit until the first admission', function()
      local gate, admission, completion = Promise.new(), Promise.new(), Promise.new()
      local offered = { { source = 'man:a:b', text = 'a```b', comment = 'why?' }, { text = 'plain' } }
      other = { vim.deepcopy(offered[1]) }
      items = gate
      context.restore({
        mentioned_files = { file },
        mentioned_subagents = { 'editor' },
        selections = { { file = { path = file, name = 'Makefile' }, content = 'excerpt', lines = '1-1' } },
        review_comments = {
          {
            id = 1,
            file = file,
            session_id = 'provider-session',
            comment = 'note',
            code = 'line',
            side = 'after',
            start_line = 1,
            end_line = 1,
            anchor_side_line = 1,
            context_before = {},
            context_after = {},
          },
        },
      })
      local requests = {}
      local submit = observation.submit
      observation.submit = function(self, request)
        requests[#requests + 1] = request
        return request.text == 'slow' and admission or submit(self, request)
      end
      local first = messaging.send_message('slow')
      items = offered
      local second = messaging.send_message('fast')
      assert.equals(2, calls)
      assert.same({}, requests)
      gate:resolve(vim.list_extend(vim.deepcopy(items), { vim.deepcopy(items[1]) }))
      assert.is_true(vim.wait(500, function()
        return #requests == 1
      end))
      assert.equals('slow', requests[1].text)
      local parts = requests[1].context
      assert.equals(4, #parts)
      assert.equals('review_comment', parts[1].source.kind)
      assert.equals('selection', parts[2].source.kind)
      assert.same({ kind = 'provider', file_name = 'man:a:b' }, parts[3].source)
      assert.equals('````\na```b\n````\n\nComment:\nwhy?', parts[3].text)
      assert.equals('audit', parts[4].source.file_name)
      assert.equals(vim.uri_from_fname(file), requests[1].files[1].server_uri)
      assert.equals('editor', requests[1].agents[1].name)
      context.ChatContext.add_file(file)
      admission:resolve({ kind = 'accepted', completion = completion })
      second:wait()
      assert.equals(2, #requests)
      assert.equals('fast', requests[2].text)
      assert.same({}, requests[2].context)
      assert.same({}, requests[2].files)
      assert.same({}, requests[2].agents)
      assert.same({ file }, context.get_context().mentioned_files)
      messaging.send_message('reattached'):wait()
      assert.equals(vim.uri_from_fname(file), requests[3].files[1].server_uri)
      assert.is_false(first:is_resolved())
      completion:resolve({ kind = 'session_idle' })
      first:wait()
      items[1].comment = 'new'
      assert.equals(1, #message().context)
    end)

    it(
      'does not hold another session behind a pending admission and releases its own next send on rejection',
      function()
        local gate, b_gate, order = Promise.new(), Promise.new(), {}
        observation.submit = function(_, request)
          order[#order + 1] = request.text
          return request.text == 'A1' and gate
            or request.text == 'B' and b_gate
            or Promise.new():resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        end
        local first = messaging.send_message('A1')
        local next_a = messaging.send_message('A2')
        local b = state.session_tabs.create({ id = 'independent-session' })
        state.session_tabs.activate(b)
        state.opencode_server:observe(b.active_session).submit = observation.submit
        local sending_b = messaging.send_message('B')
        assert.is_true(vim.wait(500, function()
          return #order == 2
        end))
        state.session.set_active({ id = 'rebound-in-same-tab' })
        state.session.active_observation().submit = observation.submit
        messaging.send_message('C'):wait(500)
        assert.same({ 'A1', 'B', 'C' }, order)
        b_gate:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        sending_b:wait()
        gate:reject('connection lost before admission was confirmed')
        next_a:wait()
        first:wait()
        assert.same({ 'A1', 'B', 'C', 'A2' }, order)
      end
    )

    it('guards a late alias and its resolved host path while retaining the entry mapping', function()
      local alias = vim.fn.tempname() .. '.link'
      assert(vim.uv.fs_symlink(file, alias))
      local cwd, map = vim.fn.getcwd(), config.server.path_map
      config.server.path_map = '/entry'
      local gate = Promise.new()
      items = gate
      local guard, uri
      config.values.prompt_guard = function(paths)
        guard = paths
        return true
      end
      local submit = observation.submit
      observation.submit = function(self, req)
        uri = req.files[1].server_uri
        return submit(self, req)
      end
      local sending = messaging.send_message('mapped')
      vim.fn.chdir(cwd .. '/lua')
      config.server.path_map = '/changed'
      gate:resolve({ { source = alias }, { source = file }, { source = cwd .. '/README.md' } })
      sending:wait()
      config.server.path_map = map
      config.values.prompt_guard = nil
      vim.fn.chdir(cwd)
      vim.fn.delete(alias)
      assert.same({ alias, file, cwd .. '/README.md' }, guard)
      assert.equals(vim.uri_from_fname('/entry/Makefile'), uri)
    end)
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

  it('isolates a bad provider result from the remaining attachments', function()
    local notify = require('luassert.stub')(require('opencode.log'), 'notify')
    other = { { source = 'other', text = 'still here' } }
    for _, bad in ipairs({
      {},
      { text = '' },
      { comment = 'orphan' },
      { source = 'label only' },
      { source = 'manual', comment = 'orphan' },
      { text = 5 },
    }) do
      items = { { text = 'discard this too' }, bad }
      local result = message()
      assert.matches('audit omitted: .*item 2', notify.calls[#notify.calls].vals[1])
      assert.equals(1, #result.context)
      assert.equals('other', result.context[1].source.file_name)
    end
    broken = true
    assert.equals(1, #message().context)
    assert.matches('audit omitted: .*recipe failed', notify.calls[#notify.calls].vals[1])
    broken, items = false, { { source = file .. '.missing' } }
    assert.same({}, message().files)
    notify:revert()
  end)
end)
