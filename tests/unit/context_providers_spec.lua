local opencode = require('opencode')
local context = require('opencode.context')
local config = require('opencode.config')
local state = require('opencode.state')
local messaging = require('opencode.services.messaging')
local Promise = require('opencode.promise')
local picker = require('opencode.ui.completion.context').get_source()
local support = require('tests.unit.services_spec_support')
local stub = require('luassert.stub')
local send = messaging.send_message

local function preview(name)
  for _, entry in ipairs(picker.complete({ trigger_char = '#', input = '' }):wait()) do
    if entry.data.type == 'provider' and entry.data.additional_data == name then
      return entry
    end
  end
  error('No # toggle for ' .. name)
end

local function message(opts, prompt)
  prompt = prompt or 'hello'
  local editor = messaging
    .with_submission(opts, function(turn)
      return turn.capture(state.active_session and state.active_session.id, prompt)
    end)
    :wait()
  return context.ChatContext.assemble_message(prompt, editor), editor
end

describe('recipe context providers', function()
  local items, other, calls, received
  local file = vim.fn.getcwd() .. '/Makefile'
  local tabs = state.session_tabs

  opencode.setup({
    ui = { icons = { preset = 'text' } },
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
              return type(items) == 'function' and items() or items
            end,
          })
          plugin.register_context_provider({
            name = 'later source',
            empty_message = 'No updates.',
            collect = function(_, opts)
              return type(other) == 'function' and other(opts) or other
            end,
          })
        end,
      },
    },
  })
  before_each(function()
    calls, items, other = 0, {}, {}
    state.session.set_active(nil)
    state.context.set_current_context_config(nil)
    state.ui.set_current_code_buf(nil)
    context.restore(nil)
  end)

  it('registers built-ins and user recipes through setup and rejects duplicate names', function()
    assert.is_false(preview('cursor_data').data.available)
    assert.equals('Cursor Data', preview('cursor_data').label)
    assert.equals('Diagnostics', preview('diagnostics').label)
    assert.equals('Git Diff', preview('git_diff').label)
    assert.is_true(preview('audit').data.available)
    assert.has_error(function()
      opencode.register_context_provider({ name = 'audit', collect = function() end })
    end, 'Context provider already registered: audit')
  end)

  it('uses host paths and leaves foreign path spellings and relative labels opaque', function()
    local windows = vim.fn.has('win32') == 1
    for _, label in ipairs({ [[C:\project\file]], [[\\server\share\file]], 'C:/project/file' }) do
      items = { { source = label, comment = 'a file comment' } }
      local _, editor = message()
      if windows then
        assert.same(label, editor.files[1].path)
      else
        assert.same({}, editor.files)
      end
    end
    for _, label in ipairs({ 'C:relative', 'man:a:b', './file', '~/file' }) do
      items = { { source = label, text = 'labelled snapshot' } }
      local request, editor = message()
      assert.same({}, editor.files)
      assert.equals(label, request.context[1].source.file_name)
    end
  end)

  describe('picker and context bar', function()
    local win, previous_windows, columns
    before_each(function()
      previous_windows, columns = state.windows, vim.o.columns
      vim.o.columns = 120
      vim.cmd('vnew')
      win = vim.api.nvim_get_current_win()
      state.ui.set_windows({ input_win = win })
    end)
    after_each(function()
      state.ui.set_windows(previous_windows)
      vim.api.nvim_win_close(win, true)
      vim.o.columns = columns
    end)

    local function expect_bar(text, visible)
      assert.is_true(
        vim.wait(500, function()
          return (vim.wo[win].winbar:find(text, 1, true) ~= nil) == visible
        end),
        text
      )
    end

    it('shows the code cursor and filtered diagnostic counts without claiming a Git diff', function()
      vim.cmd('noswapfile edit ' .. vim.fn.fnameescape(file))
      local buf = vim.api.nvim_get_current_buf()
      local ns = vim.api.nvim_create_namespace('provider-display-test')
      state.ui.set_current_code_buf(buf)
      vim.api.nvim_win_set_cursor(win, { 1, 2 })
      vim.diagnostic.set(ns, buf, {
        { lnum = 0, col = 0, severity = 2, message = 'on cursor row' },
        { lnum = 1, col = 0, severity = 1, message = 'off cursor row' },
      })
      state.context.set_current_context_config({
        providers = { cursor_data = { enabled = true }, git_diff = { enabled = true } },
      })
      local cursor, diag, git = preview('cursor_data'), preview('diagnostics'), preview('git_diff')
      assert.matches('Line: 1\nColumn: 3', cursor.documentation, 1, true)
      assert.matches(vim.api.nvim_get_current_line(), cursor.documentation, 1, true)
      assert.equals('1 Warning', diag.documentation)
      assert.is_true(git.data.available)
      require('opencode.ui.context_bar').render()
      expect_bar('[W](1/*)', true)
      assert.matches('[|] L:1', vim.wo[win].winbar, 1, true)
      assert.is_nil(vim.wo[win].winbar:find('[diff]', 1, true))
      context.get_context().selections = { { file = { path = file, name = 'Makefile' }, lines = '2' } }
      assert.equals('1 Error', preview('diagnostics').documentation)
      state.context.update_current_context_config({ selection = { enabled = false } })
      assert.equals('1 Warning', preview('diagnostics').documentation)
      vim.diagnostic.reset(ns, buf)
      expect_bar('[W]', false)
      assert.equals('No diagnostics available.', preview('diagnostics').documentation)
      assert.equals(0, calls)
    end)

    it('opens the picker and redraws the bar without collecting', function()
      items = { { source = 'first%name', text = 'first' } }
      require('opencode.ui.context_bar').render()
      expect_bar('audit', true)
      local bar = vim.wo[win].winbar
      assert.is_nil(bar:find('[diag]', 1, true))
      assert.is_nil(bar:find('[diff]', 1, true))
      assert.is_nil(bar:find('[|]', 1, true))
      assert.is_true(preview('audit').data.available)
      assert.equals(0, calls)
      local a = tabs.ensure_current()
      picker.on_complete(preview('audit'))
      expect_bar('audit', false)
      local b = tabs.create({ id = 'other-toggle-tab' })
      tabs.activate(b)
      state.ui.set_windows({ input_win = win })
      picker.on_complete(preview('audit'))
      expect_bar('audit', true)
      tabs.activate(a)
      assert.is_false(preview('audit').data.available)
      assert.same({}, message().context)
      assert.equals(0, calls)
      picker.on_complete(preview('audit'))
      tabs.remove(b)
      items[1].text = 'at send'
      assert.matches('at send', message().context[1].text)
      assert.is_nil(received.ctx.session_id)
      assert.is_nil(received.ctx.buf)
      assert.same({}, received.ctx.ranges)
      assert.equals(1, calls)
    end)

    it('keeps a denied provider file visible ahead of provider names in a narrow draft', function()
      tabs.ensure_current()
      vim.api.nvim_win_set_width(win, 25)
      state.context.set_current_context_config({ current_file = { enabled = true } })
      context.restore({ current_file = { name = 'Makefile', path = file }, mentioned_files = { file } })
      local alias = vim.fn.tempname() .. '.link'
      local target = vim.fn.getcwd() .. '/README.md'
      assert(vim.uv.fs_symlink(target, alias))
      items = { { source = alias, text = 'inspect' }, { source = target }, { source = alias } }
      local checked, guard = nil, config.values.prompt_guard
      config.values.prompt_guard = function(paths)
        checked = paths
        return not vim.tbl_contains(paths, alias)
      end
      local result = send('inspect'):wait()
      config.values.prompt_guard = guard
      vim.fn.delete(alias)
      assert.is_false(result)
      assert.same({ file, alias, target }, checked)
      assert.is_nil(state.active_session)
      require('opencode.ui.context_bar').render()
      expect_bar('OpencodeGuardDenied', true)
      assert.matches('Makefile', vim.wo[win].winbar)
      assert.matches('%(1%)', vim.wo[win].winbar)
      assert.is_nil(vim.wo[win].winbar:find('later source', 1, true))
      assert.is_true(preview('later source').data.available)
      tabs.reset()
    end)
  end)

  for _, change in ipairs({ 'cwd', 'path_map' }) do
    it('uses the original mount while collecting, creating and sending again after a change to ' .. change, function()
      local cwd = vim.fn.getcwd()
      local old_server = state.opencode_server
      local connection = support.mock_connection()
      connection.protocol = 'v2'
      connection.operations.create_session = require('opencode.protocols.v2.operations').create_session
      connection.operations.get_config = function()
        return Promise.new():resolve({ model = 'test/model' })
      end
      local created_at, requests, observe = nil, nil, connection.observe
      connection.observe = function(self, ref)
        local observation = observe(self, ref)
        connection.observe = observe
        requests = support.record_submissions(observation)
        return observation
      end
      local request = stub(require('opencode.transport'), 'request', function(_, req)
        created_at = vim.json.decode(req.body).location
        return Promise.new():resolve({
          status = 200,
          body = vim.json.encode({ data = { id = 'mount', location = created_at } }),
        })
      end)
      local old_map, guard, checks = config.server.path_map, config.values.prompt_guard, {}
      local alias = vim.fn.tempname() .. '.link'
      assert(vim.uv.fs_symlink(file, alias))
      config.values.prompt_guard = function(paths)
        checks[#checks + 1] = paths
        return true
      end
      config.server.path_map = '/app'
      tabs.ensure_current()
      items = Promise.new()
      local sending = send('create')
      local first_cwd = received.ctx.cwd
      if change == 'cwd' then
        vim.fn.chdir(cwd .. '/lua')
      else
        config.server.path_map = '/next'
      end
      items:resolve({ { source = alias }, { source = file }, { source = cwd .. '/README.md' } })
      assert.equals('reply', sending:wait().kind)
      items = {}
      context.ChatContext.add_file(file)
      assert.equals('reply', send('bound'):wait().kind)
      local second_cwd = received.ctx.cwd
      local server_dir = state.session.active_observation():read().session.location.directory
      request:revert()
      config.server.path_map, config.values.prompt_guard = old_map, guard
      vim.fn.delete(alias)
      vim.fn.chdir(cwd)
      tabs.reset()
      state.session.clear_active()
      state.jobs.set_server(old_server)
      assert.equals('/app', server_dir)
      assert.same({ directory = '/app' }, created_at)
      assert.same({ { alias, file, cwd .. '/README.md' }, { file } }, checks)
      assert.equals(2, #requests)
      for _, req in ipairs(requests) do
        assert.equals('file:///app/Makefile', req.files[1].server_uri)
      end
      assert.same({ vim.fn.getcwd(), vim.fn.getcwd() }, { first_cwd, second_cwd })
    end)
  end

  describe('with a file open in the editor', function()
    local path, buf, previous_buf, windows, server

    local function bind_session(id)
      local connection = support.mock_connection()
      state.session.set_active({ id = id })
      return connection:observe(state.active_session)
    end

    before_each(function()
      server, windows, previous_buf = state.opencode_server, state.windows, vim.api.nvim_get_current_buf()
      path = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'one', 'two', 'three', 'four' }, path)
      buf = vim.fn.bufadd(path)
      vim.api.nvim_set_current_buf(buf)
    end)

    after_each(function()
      state.jobs.set_server(server)
      state.ui.set_windows(windows)
      state.ui.set_current_code_buf(nil)
      vim.api.nvim_set_current_buf(previous_buf)
      vim.api.nvim_buf_delete(buf, { force = true })
      vim.fn.delete(path)
    end)

    it('captures editor contents, choices and provider settings before any recipe runs', function()
      local previous, system = state.current_model, config.values.default_system_prompt
      local requests = support.record_submissions(bind_session('capture'))
      local policy =
        { buffer = { enabled = true }, providers = { audit = { enabled = false, policy = { level = 'tab' } } } }
      state.context.set_current_context_config(vim.deepcopy(policy))
      state.model.set_model('before/model')
      config.values.default_system_prompt = 'before'
      config.context.providers['later source'] = { policy = { level = 'before' } }
      items = function()
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'changed' })
        state.model.set_model('after/model')
        config.values.default_system_prompt = 'after'
        config.context.providers['later source'].policy.level = 'after'
        return {}
      end
      other = function(opts)
        return { { text = opts.policy.level } }
      end
      send('capture', { context = { providers = { audit = { enabled = true, policy = { extra = 'invocation' } } } } }):wait()
      config.context.providers['later source'] = nil
      config.values.default_system_prompt = system
      state.model.set_model(previous)
      local request = requests[1]
      assert.equals('one\ntwo\nthree\nfour', request.context[1].text)
      assert.matches('before', request.context[2].text)
      assert.same({ providerID = 'before', modelID = 'model' }, request.model)
      assert.equals('before', request.system)
      assert.equals('capture', received.ctx.session_id)
      assert.same({ policy = { level = 'tab', path = 'configured', extra = 'invocation' } }, received.opts)
      assert.equals('configured', config.context.providers.audit.policy.path)
      assert.same(policy, state.current_context_config)
      other = {}
      send('ordinary'):wait()
      assert.equals(1, calls)
    end)

    it('prefers the live visual range and deduplicates only identical draft contents', function()
      state.ui.set_current_code_buf(buf)
      state.session.set_active({ id = 'visual-range' })
      vim.cmd('normal! ggV2j')
      context.load()
      preview('audit')
      assert.equals(0, calls)
      local request = message()
      context.get_context().selections[1].content = 'earlier contents from the same range'
      local distinct = message()
      assert.same({ { start = 1, stop = 3 } }, received.ctx.ranges)
      assert.equals('V', vim.fn.mode())
      vim.cmd('normal! ' .. string.char(27))
      assert.equals(1, #request.context)
      assert.equals('selection', request.context[1].source.kind)
      assert.equals(2, #distinct.context)
      assert.same(vim.json.decode(request.context[1].text), vim.json.decode(distinct.context[1].text))
      assert.matches('earlier contents', distinct.context[2].text)
    end)

    it('exposes disjoint attached ranges only for the captured file', function()
      local selections = {}
      for _, lines in ipairs({ '1-1', '3, 4', '4' }) do
        selections[#selections + 1] =
          { file = { path = vim.api.nvim_buf_get_name(buf), name = 'test.lua' }, lines = lines, content = 'saved' }
      end
      selections[#selections + 1] = { file = { path = file, name = 'Makefile' }, lines = '2', content = 'foreign' }
      context.restore({ selections = selections })
      message()
      assert.same({ { start = 1, stop = 1 }, { start = 3, stop = 4 }, { start = 4, stop = 4 } }, received.ctx.ranges)
      vim.cmd('normal! 2ggV')
      message()
      vim.cmd('normal! ' .. string.char(27))
      assert.same({ { start = 2, stop = 2 } }, received.ctx.ranges)
      message({ context = { selection = { enabled = false } } })
      assert.same({}, received.ctx.ranges)
    end)

    it('distinguishes explicit removal from consumption by an earlier submission', function()
      local selection = { file = { path = path, name = 'test.lua' }, lines = '1', content = 'one' }
      context.restore({ selections = { selection } })
      local admission = Promise.new()
      local requests = support.record_submissions(bind_session('revoked-selection'), admission)
      local gate, restored = Promise.new(), 0
      local opts = { context = { current_file = { enabled = true } } }
      items = gate
      local pending = send('review', opts, function()
        restored = restored + 1
      end)
      context.remove_selection(context.get_context().selections[1])
      gate:resolve({ { text = 'derived from the removed selection' } })
      assert.is_false(pending:wait())
      assert.same({}, requests)
      assert.equals(1, restored)

      vim.cmd('normal! ggV')
      assert(context.add_visual_selection())
      items = Promise.new()
      local first, second = send('first', opts), send('second', opts)
      items:resolve({})
      assert(vim.wait(500, function()
        return #requests == 1
      end))
      assert(context.add_visual_selection())
      vim.cmd('normal! ' .. string.char(27))
      admission:resolve(support.successful_submission():wait())
      first:wait()
      second:wait()
      assert.same({}, requests[2].files)
      assert.equals('selection', requests[2].context[1].source.kind)
      send('third', opts):wait()
      assert.same({}, requests[3].files)
      assert.equals('selection', requests[3].context[1].source.kind)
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
      local requests = support.record_submissions(bind_session('covered-files'))
      state.context.set_current_context_config({ current_file = { enabled = true } })
      context.load()
      context.ChatContext.add_file(path)
      context.ChatContext.add_file(alias)
      context.add_file(file)
      items = { { source = alias, text = 'excerpt' }, { source = path, text = 'excerpt' } }
      messaging.send_message('first'):wait()
      context.add_file(file)
      items = { { source = path, text = 'excerpt' }, { source = file, text = 'second excerpt' } }
      messaging.send_message('one new snapshot'):wait()
      context.ChatContext.add_file(path)
      items[1].source = alias
      messaging.send_message('reattached'):wait()
      local snapshots, waiting = items, Promise.new()
      items = waiting
      context.ChatContext.add_file(path)
      local revoke = messaging.send_message('revoked during collection')
      context.remove_file(path)
      waiting:resolve(snapshots)
      revoke:wait()
      assert.same({}, requests[4].context)
      context.add_file(file)
      items = {}
      messaging.send_message('uncovered'):wait()
      vim.fn.delete(alias)
      assert.equals(1, #requests[1].files)
      assert.equals(vim.uri_from_fname(file), requests[1].files[1].server_uri)
      assert.equals(1, #requests[1].context)
      assert.equals(alias, requests[1].context[1].source.file_name)
      assert.equals(1, #requests[2].context)
      assert.equals(file, requests[2].context[1].source.file_name)
      assert.same({}, requests[2].files)
      assert.same({}, requests[3].files)
      assert.equals(1, #requests[3].context)
      assert.equals(alias, requests[3].context[1].source.file_name)
      assert.equals(2, #requests[5].files)
      assert.equals(vim.uri_from_fname(vim.fn.resolve(path)), requests[5].files[2].server_uri)
    end)

    it('retries a rejected current file and uses the accepted version for overlapping sends', function()
      local observation = bind_session('current-file')
      local connection = state.opencode_server
      state.context.set_current_context_config({ current_file = { enabled = true } })
      local admission = Promise.new()
      local submit = observation.submit
      local original = support.record_submissions(observation, admission)
      local pending_response = messaging.send_message('undone before admission')
      assert(vim.wait(1000, function()
        return #original == 1
      end))
      state.context.set_accepted(connection, 'current-file', nil)
      admission:resolve(support.successful_submission():wait())
      pending_response:wait()
      assert.equals(1, #original[1].files)
      observation.submit = submit
      local requests = support.record_submissions(observation, Promise.new():reject('not accepted'))
      messaging.send_message('lost admission'):wait()
      local gate = Promise.new()
      items = gate
      local first = messaging.send_message('retry')
      items = {}
      local second = messaging.send_message('overlap')
      gate:resolve({})
      first:wait()
      second:wait()
      items = { { source = path } }
      messaging.send_message('unchanged provider file'):wait()
      local pending = Promise.new()
      items = pending
      local after_undo = messaging.send_message('undo while collecting')
      state.context.set_accepted(connection, 'current-file', nil)
      items = { { source = path } }
      pending:resolve(items)
      after_undo:wait()
      context.ChatContext.add_file(path)
      messaging.send_message('explicitly reattached'):wait()
      assert(vim.uv.fs_utime(path, 123450, 123450))
      messaging.send_message('changed on disk'):wait()
      assert.same(
        { 1, 1, 0, 0, 1, 1, 1 },
        vim.tbl_map(function(request)
          return #request.files
        end, requests)
      )
    end)
  end)

  describe('bound submissions', function()
    local observation, server, windows

    before_each(function()
      server, windows = state.opencode_server, state.windows
      local connection = support.mock_connection()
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

    it('guards missing and unchanged provider files while accepting comments independently', function()
      local requests, path = support.record_submissions(observation), vim.fn.tempname()
      local guard, checks = config.values.prompt_guard, {}
      config.values.prompt_guard = function(paths)
        checks[#checks + 1] = paths
        return true
      end
      items = { { source = path, comment = 'read this' }, { source = path } }
      send('unreadable'):wait()
      vim.fn.writefile({ 'now readable' }, path)
      send('recovered'):wait()
      items[1].comment = 'new comment'
      send('changed comment'):wait()
      config.values.prompt_guard = guard
      local canonical = vim.fn.resolve(path)
      vim.fn.delete(path)
      local guarded = vim.fn.uniq({ path, canonical })
      assert.same({ guarded, guarded, guarded }, checks)
      assert.same({}, requests[1].files)
      assert.equals('read this', requests[1].context[1].text)
      assert.equals(1, #requests[2].files)
      assert.equals(vim.uri_from_fname(canonical), requests[2].files[1].server_uri)
      assert.same({}, requests[2].context)
      assert.same({}, requests[3].files)
      assert.equals('new comment', requests[3].context[1].text)
    end)

    it('announces a sampled empty source only after accepted content, and retries a rejected notice', function()
      local requests = support.record_submissions(observation)
      local function update(sample, opts)
        other = sample
        send('update', opts):wait()
        return requests[#requests].context
      end
      assert.same({}, update({ { source = file .. '.absent' } }))
      assert.same({}, update({}))
      assert.matches('running', update({ { text = 'running' } })[1].text)
      assert.same({}, update(nil))
      assert.same({}, update(Promise.new():reject('offline')))
      assert.same({}, update({}, { context = { providers = { ['later source'] = { enabled = false } } } }))
      local retry = support.record_submissions(observation, Promise.new():reject('not admitted'))
      send('clear'):wait()
      assert.equals('No updates.', retry[1].context[1].text)
      assert.equals('No updates.', update({})[1].text)
      assert.same({}, update({}))
      assert.same({}, update({ { source = file } }))
      assert.equals(1, #requests[#requests].files)
      assert.equals('No updates.', update({})[1].text)
    end)

    it('keeps completed sources in order and detaches only this round on timeout', function()
      local late, first, shared = Promise.new(), Promise.new(), Promise.new()
      local weak = setmetatable({}, { __mode = 'v' })
      local reader = Promise.spawn(function()
        return shared:await()
      end)
      local function register(name, collect)
        opencode.register_context_provider({ name = name, collect = collect })
      end
      register('shared lookup', function(_, opts)
        weak[1] = opts
        return shared
      end)
      register('yielding source', function(ctx)
        weak[2] = ctx
        late:await()
        return { { text = ctx.cwd } }
      end)
      register('independent', function()
        return { { text = 'sync' } }
      end)
      items, other = first, Promise.new():reject({ stderr = { 'offline' } })
      local notices, requests = {}, support.record_submissions(observation)
      local notify = stub(require('opencode.log'), 'notify', function(msg)
        notices[#notices + 1] = msg
      end)
      local sending = messaging.send_message('deadline')
      first:resolve({ { text = 'first' } })
      sending:wait(3000)
      collectgarbage('collect')
      collectgarbage('collect')
      local retained = next(weak)
      shared:resolve('still available')
      late:resolve(true)
      notify:revert()
      for _, registered in ipairs({ 'yielding source', 'independent', 'shared lookup' }) do
        config.context.providers[registered] = { enabled = false }
      end
      assert.is_nil(retained)
      assert.equals('still available', reader:wait())
      assert.equals(1, #requests)
      assert.same(
        { 'audit', 'independent' },
        vim.tbl_map(function(part)
          return part.source.file_name
        end, requests[1].context)
      )
      local warnings = table.concat(notices, '\n')
      assert.matches('yielding source omitted: .*await%(%) can only be called from within a coroutine', warnings)
      assert.matches('shared lookup omitted: timed out', warnings)
      assert.matches('later source omitted: .*offline', warnings)
    end)

    it('collects a later send immediately but waits to submit until the first admission', function()
      local gate, admission, completion = Promise.new(), Promise.new(), Promise.new()
      local offered = { { source = 'man:a:b', text = 'a```b', comment = 'why?' }, { text = 'plain' } }
      other = { vim.deepcopy(offered[1]) }
      local readded = vim.fn.getcwd() .. '/README.md'
      context.restore({
        mentioned_files = { file, readded },
        mentioned_subagents = { 'editor' },
        selections = { { file = { path = file, name = 'Makefile' }, content = 'excerpt', lines = '1-1' } },
        review_comments = { support.review_comment(file, 'provider-session', 'line') },
      })
      local requests = support.record_submissions(observation, admission)
      local opts, second = { context = { selection = { enabled = true }, review_comments = { enabled = false } } }, nil
      items = function()
        items = offered
        second = messaging.send_message('fast @review-comment-17', opts)
        return gate
      end
      local first = messaging.send_message(
        'slow',
        { context = { selection = { enabled = false }, review_comments = { enabled = false } } }
      )
      context.remove_file(readded)
      context.add_file(readded)
      opts.new_session = true
      assert.equals(2, calls)
      assert.same({}, requests)
      gate:resolve(vim.list_extend(vim.deepcopy(items), { vim.deepcopy(items[1]) }))
      assert.is_true(vim.wait(500, function()
        return #requests == 1
      end))
      assert.equals('slow', requests[1].text)
      assert.equals(1, #requests[1].files)
      local parts = requests[1].context
      assert.equals(2, #parts)
      assert.same({ kind = 'provider', file_name = 'man:a:b' }, parts[1].source)
      assert.equals('````\na```b\n````\n\nComment:\nwhy?', parts[1].text)
      assert.equals('audit', parts[2].source.file_name)
      assert.equals(vim.uri_from_fname(file), requests[1].files[1].server_uri)
      assert.equals('editor', requests[1].agents[1].name)
      context.ChatContext.add_file(file)
      admission:resolve({ kind = 'accepted', completion = completion })
      second:wait()
      assert.equals(2, #requests)
      assert.equals('fast @review-comment-17', requests[2].text)
      assert.equals(2, #requests[2].context)
      assert.equals('review_comment', requests[2].context[1].source.kind)
      assert.equals('selection', requests[2].context[2].source.kind)
      assert.same({}, requests[2].files)
      assert.same({}, requests[2].agents)
      assert.same({ readded, file }, context.get_context().mentioned_files)
      messaging.send_message('reattached'):wait()
      assert.equals(vim.uri_from_fname(readded), requests[3].files[1].server_uri)
      assert.equals(vim.uri_from_fname(file), requests[3].files[2].server_uri)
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
  end)

  it('maps repeated file references once and preserves the mentioned spelling', function()
    local alias = vim.fn.tempname() .. '.link'
    assert(vim.uv.fs_symlink(file, alias))
    local original, mappings = config.server.path_map, 0
    config.server.path_map = function(path)
      if path == file then
        mappings = mappings + 1
        return '/mapped/' .. mappings
      end
      return path
    end
    context.ChatContext.add_file(file)
    context.ChatContext.add_file(alias)
    items = { { source = file }, { source = file }, { source = alias } }
    local spelling = vim.fn.fnamemodify(alias, ':~')
    local request = message(nil, 'inspect @' .. spelling)
    config.server.path_map = original
    vim.fn.delete(alias)
    assert.equals(1, mappings)
    assert.equals(1, #request.files)
    assert.equals('file:///mapped/1', request.files[1].server_uri)
    assert.equals(spelling, request.files[1].name)
    assert.same({ start_byte = 8, end_byte = 9 + #spelling }, request.files[1].mention)
  end)

  it('isolates a bad provider result from the remaining attachments', function()
    local notify = stub(require('opencode.log'), 'notify')
    other = { { source = 'other', text = 'still here' } }
    local function expect_omitted(reason)
      local before = #notify.calls
      local result = message()
      assert.equals(before + 1, #notify.calls)
      assert.matches('audit omitted: ' .. reason, notify.calls[#notify.calls].vals[1])
      assert.equals(1, #result.context)
      assert.equals('other', result.context[1].source.file_name)
    end
    for _, bad in ipairs({
      {},
      { text = '' },
      { comment = 'orphan' },
      { source = 'label only' },
      { source = 'manual', comment = 'orphan' },
      { source = file .. '\0test' },
      { text = 5 },
    }) do
      items = { { text = 'discard this too' }, bad }
      expect_omitted('.*item 2')
    end
    items = function()
      error('recipe failed')
    end
    expect_omitted('.*recipe failed')
    items = { { text = 'valid result' } }
    config.context.providers.audit.invalid = coroutine.create(function() end)
    expect_omitted('')
    config.context.providers.audit.invalid = nil
    local saved, before = config.context.providers.audit, calls
    for _, invalid in ipairs({ false, { enabled = 0 }, { enabled = 'false' } }) do
      config.context.providers.audit = invalid
      assert.is_false(preview('audit').data.available)
      expect_omitted('.*expected')
      assert.equals(before, calls)
    end
    config.context.providers.audit = saved
    notify:revert()
  end)
end)
