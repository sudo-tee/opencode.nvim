local loaded = rawget(_G, '__opencode_service_spec_loaded') or {}
_G.__opencode_service_spec_loaded = loaded
if loaded.services_messaging_spec then
  return
end
loaded.services_messaging_spec = true

local messaging = require('opencode.services.messaging')
local config = require('opencode.config')
local config_file = require('opencode.config_file')
local context = require('opencode.context')
local state = require('opencode.state')
local session_tabs = require('opencode.state.session_tabs')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local assert = require('luassert')
local support = require('tests.unit.services_spec_support')
local optimistic = require('opencode.state.optimistic')

local function successful_submission(message)
  local result = { kind = 'reply', input_id = 'msg-user', message = message or { id = 'msg-reply' } }
  result.completion = Promise.new():resolve(vim.tbl_extend('force', {}, result))
  return Promise.new():resolve(result)
end

local function review_comment(file, session_id, code)
  return {
    id = 17,
    file = file,
    session_id = session_id,
    side = 'after',
    start_line = 1,
    end_line = 1,
    anchor_side_line = 1,
    context_before = {},
    context_after = {},
    code = code,
    comment = 'version-one',
  }
end

describe('opencode.services.messaging', function()
  local connection

  before_each(function()
    connection = support.mock_connection()
  end)

  it('activates a V2 skill by catalog ID without sending user-authored instructions', function()
    state.session.set_active({ id = 'sess-skill' })
    connection.protocol = 'v2'
    connection.operations.list_skills = function()
      return Promise.new():resolve({ { id = '/skills/review', name = 'review', content = 'private instructions' } })
    end
    local observation = state.session.active_observation()
    local activated
    observation.activate_skill = function(_, id)
      activated = id
      return Promise.new():resolve(true)
    end
    local send = stub(messaging, 'send_message')
    assert.is_true(messaging.run_skill('review'):wait())
    assert.equals('/skills/review', activated)
    assert.stub(send).was_not_called()
    send:revert()
  end)

  describe('submission from the editor', function()
    local workflow = require('opencode.commands.handlers.workflow').actions
    local runtime = require('opencode.services.session_runtime')
    local first, other, saved, code_buf, input_buf, win, open, catalog, user_commands, skill_calls, guard_calls, submissions
    local previous_guard, previous_windows, previous_config, activations
    local submitted_context
    local skills = { { name = 'review-probe', id = 'selected-skill', content = 'private instructions' } }

    local function set_input(lines)
      vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, lines)
    end

    local function input_lines()
      return vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)
    end

    before_each(function()
      saved, code_buf = context.snapshot(), state.current_code_buf
      previous_guard, previous_windows, previous_config =
        config.values.prompt_guard, state.windows, state.current_context_config
      session_tabs.reset()
      connection.protocol = 'v2'
      first = session_tabs.create({ id = 'target-A' })
      other = session_tabs.create({ id = 'target-B' })
      session_tabs.activate(first)
      context.restore(nil)
      state.context.set_current_context_config({ current_file = { enabled = true } })
      state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/Makefile'))
      vim.fn.bufload(state.current_code_buf)
      input_buf = vim.api.nvim_create_buf(false, true)
      win = vim.api.nvim_open_win(
        input_buf,
        true,
        { relative = 'editor', row = 0, col = 0, width = 24, height = 1, style = 'minimal' }
      )
      state.ui.set_windows({ input_win = win, input_buf = input_buf })
      set_input({ '/review-probe inspect' })
      catalog, skill_calls, guard_calls, submissions, activations = Promise.new(), 0, {}, {}, {}
      connection.operations.list_skills = function()
        skill_calls = skill_calls + 1
        return catalog
      end
      config.values.prompt_guard = function(paths)
        guard_calls[#guard_calls + 1] = paths
        return true
      end
      for _, tab in ipairs({ first, other }) do
        local obs = connection:observe(tab.active_session)
        obs.submit = function(receiver, params)
          submitted_context = params.context
          submissions[#submissions + 1] =
            { receiver:read().session.id, params.text, params.files[1] and params.files[1].name }
          return successful_submission()
        end
        obs.activate_skill = function(_, id)
          activations[#activations + 1] = { obs:read().session.id, id }
          return Promise.new():resolve(true)
        end
      end
      open = stub(runtime, 'open').returns(Promise.new():resolve('ok'))
      user_commands = stub(config_file, 'get_user_commands').returns(Promise.new():resolve({}))
    end)
    after_each(function()
      open:revert()
      user_commands:revert()
      vim.api.nvim_win_close(win, true)
      vim.api.nvim_buf_delete(input_buf, { force = true })
      session_tabs.reset()
      state.session.set_active(nil)
      state.ui.set_windows(previous_windows)
      state.ui.set_current_code_buf(code_buf)
      state.context.set_current_context_config(previous_config)
      context.restore(saved)
      config.values.prompt_guard = previous_guard
    end)

    it('refreshes the active tab after a skill without changing the submitted file', function()
      local running = workflow.submit_input_prompt()
      local path = vim.fn.getcwd() .. '/README.md'
      state.ui.set_current_code_buf(vim.fn.bufadd(path))
      catalog:resolve(skills)
      running:wait()
      assert.same({ { 'target-A', 'inspect', 'Makefile' } }, submissions)
      assert.equals(path, context.get_context().current_file.path)
      assert.equals(path, first.context_data.current_file.path)
    end)

    for _, case in ipairs({
      { 'run', 'opening', 'switch' },
      { 'run_new', 'opening', 'unchanged' },
      { 'run_new', 'opening', 'switch' },
      { 'run_new', 'opening', 'reconnect' },
      { 'run_new', 'queued', 'switch' },
      { 'run_new', 'queued', 'rebind' },
      { 'run_new', 'queued', 'reconnect' },
      { 'run_new', 'queued', 'unchanged' },
      { 'run_new', 'queued', 'relocate' },
      { 'run_new', 'queued', 'chdir' },
      { 'run', 'queued', 'switch' },
      { 'run_new', 'opening', 'relocate' },
    }) do
      local command, stage, change = unpack(case)
      local name = table.concat(case, '-')
      it('freezes command editor and binds its request: ' .. name, function()
        local editor_dir, bound_dir = vim.fn.getcwd(), vim.fn.getcwd() .. '/lua'
        state.session.set_active({ id = 'target-A', location = { directory = bound_dir } })
        connection:observe(first.active_session):read().session.location = { directory = bound_dir }
        state.context.set_current_cwd(bound_dir)
        first.bound_directory, first.session_locked = bound_dir, true
        local seen = {}
        require('opencode').register_context_provider({
          name = name,
          collect = function(ctx)
            local basename = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t')
            seen[#seen + 1] = { ctx.session_id or 'draft', basename, ctx.cwd }
            return { { text = 'common content' }, { text = ctx.cwd } }
          end,
        })
        -- Seed the bound session's actual accepted history before starting the command.
        messaging.send_message('seed'):wait()
        context.add_file(vim.fn.getcwd() .. '/Makefile')
        submissions, guard_calls, seen = {}, {}, {}
        local gate = Promise.new()
        local server = stub(require('opencode.server_job'), 'ensure_server').returns(gate)
        local mounting = stub(require('opencode.ui.ui'), 'prepare_windows').returns(false)
        local mode =
          stub(require('opencode.services.agent_model'), 'ensure_current_mode').returns(Promise.new():resolve(true))
        local sync = stub(require('opencode.services.agent_model'), 'sync_from_server')
        local restore = stub(require('opencode.services.session_tab_persistence'), 'restore')
        local fresh = connection:observe({ id = 'new-target', location = { directory = editor_dir } })
        fresh.submit = connection:observe(first.active_session).submit
        local created_in
        connection.operations.create_session = function(_, location)
          created_in = location.directory
          return Promise.new():resolve({ id = 'new-target', location = location })
        end
        local queued = stage == 'queued'
        local admission = Promise.new()
        if queued then
          local observation = connection:observe(first.active_session)
          local submit = observation.submit
          observation.submit = function(self, request)
            return request.text == 'hold' and admission or submit(self, request)
          end
          messaging.send_message('hold')
          seen = {}
        end
        local running = require('opencode.commands.handlers.workflow').command_defs[command].execute({ 'inspect' })
        local at_entry = vim.deepcopy(seen)
        if change == 'switch' then
          session_tabs.activate(other)
        elseif change == 'rebind' then
          state.session.set_active({ id = 'rebound' })
        elseif change == 'reconnect' then
          support.mock_connection()
        elseif change == 'relocate' then
          connection:observe(first.active_session):read().session.location = { directory = editor_dir }
        elseif change == 'chdir' then
          vim.fn.chdir(bound_dir)
        end
        local protected = state.active_session and state.active_session.id
        if queued then
          admission:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        end
        state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        gate:resolve(connection)
        local result = running:wait()
        if change == 'chdir' then
          vim.fn.chdir(editor_dir)
        end
        restore:revert()
        sync:revert()
        mode:revert()
        mounting:revert()
        server:revert()
        config.context.providers[name] = { enabled = false }
        assert.same(
          { { command == 'run' and 'target-A' or 'draft', 'Makefile', command == 'run' and bound_dir or editor_dir } },
          at_entry
        )
        if command == 'run_new' and change ~= 'unchanged' then
          assert.is_false(result)
          assert.same({}, submissions)
          assert.equals(protected, state.active_session.id)
          assert.is_nil(created_in)
        elseif command == 'run_new' then
          assert.equals(editor_dir, created_in)
          assert.same({ { 'new-target', 'inspect', 'Makefile' } }, submissions)
          assert.same({
            { text = '```\ncommon content\n```', source = { kind = 'provider', file_name = name } },
            { text = '```\n' .. editor_dir .. '\n```', source = { kind = 'provider', file_name = name } },
          }, submitted_context)
        else
          assert.same({ queued and { 'target-A', 'inspect' } or { 'target-A', 'inspect', 'Makefile' } }, submissions)
          assert.same({}, submitted_context)
        end
      end)
    end

    it('denies V2 activation when only the current file trips the context bar guard', function()
      local path = vim.fn.resolve(vim.fn.getcwd() .. '/Makefile')
      context.restore({ current_file = { path = path } })
      config.values.prompt_guard = function(paths)
        guard_calls[#guard_calls + 1] = paths
        return not vim.tbl_contains(paths, path)
      end
      catalog:resolve(skills)
      require('opencode.ui.prompt_guard_indicator').get_formatted()
      assert.is_false(messaging.run_skill('review-probe'):wait())
      assert.same({}, activations)
      assert.same({ { path } }, guard_calls)
    end)

    it('collects, guards and submits the invoking file after hiding the panel and switching files', function()
      local path = vim.fn.getcwd() .. '/README.md'
      local buf = vim.fn.bufadd(path)
      state.ui.set_windows(nil)
      vim.api.nvim_win_set_buf(win, buf)
      local seen
      require('opencode').register_context_provider({
        name = 'caller-file',
        collect = function(ctx)
          seen = ctx.buf
          return {}
        end,
      })
      local server = stub(require('opencode.server_job'), 'ensure_server').returns(Promise.new():resolve(connection))
      local mounting = stub(require('opencode.ui.ui'), 'prepare_windows').returns(false)
      local model = require('opencode.services.agent_model')
      local mode = stub(model, 'ensure_current_mode').returns(Promise.new():resolve(true))
      local sync = stub(model, 'sync_from_server')
      workflow.run('hidden'):wait()
      config.context.providers['caller-file'] = { enabled = false }
      sync:revert()
      mode:revert()
      mounting:revert()
      server:revert()
      assert.equals(buf, seen)
      assert.same({ { path } }, guard_calls)
      assert.same({ { 'target-A', 'hidden', 'README.md' } }, submissions)
    end)

    for _, case in ipairs({ 'original', 'edited', 'materialized draft' }) do
      it('rejects a late location change without recording the prompt: ' .. case, function()
        local edit = case == 'edited'
        local observation = connection:observe(first.active_session)
        observation:read().session.location = { directory = vim.fn.getcwd() }
        local create
        if case == 'materialized draft' then
          state.session.clear_active()
          create = stub(runtime, 'create_detached_session').invokes(function(_, draft)
            observation:read().session.location = vim.deepcopy(draft.location)
            return Promise.new()
              :resolve({ session = observation:read().session, connection = connection, observation = observation })
          end)
        end
        connection.protocol = 'v1'
        state.model.clear_model()
        local gate = Promise.new()
        local defaults = stub(config_file, 'get_opencode_config').returns(gate)
        set_input({ 'original' })
        workflow.submit_input_prompt():wait()
        assert.is_true(vim.wait(500, function()
          return #defaults.calls > 0
        end))
        if edit then
          set_input({ 'new draft' })
        end
        observation:read().session.location = { directory = observation:read().session.location.directory .. '/moved' }
        local notices = {}
        local history = stub(require('opencode.history'), 'write')
        local notify = stub(require('opencode.log'), 'notify', function(msg)
          notices[#notices + 1] = msg
        end)
        gate:resolve({ model = 'test/model' })
        local restored = vim.wait(1000, function()
          return edit and #notices >= 2 or not edit and input_lines()[1] == 'original'
        end)
        notify:revert()
        defaults:revert()
        if create then
          create:revert()
        end
        assert.is_true(restored, table.concat(notices, '\n'))
        assert.stub(history).was_not_called()
        history:revert()
        assert.same({}, submissions)
        assert.same({ edit and 'new draft' or 'original' }, input_lines())
      end)
    end

    for _, entry in ipairs({ 'Return', 'workflow' }) do
      it('keeps ' .. entry .. ' on the original session after a tab switch', function()
        local opening = Promise.new()
        open.returns(opening)
        local running = entry == 'Return' and workflow.submit_input_prompt()
          or workflow.run_skill('review-probe', 'inspect')
        session_tabs.activate(other)
        state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        catalog:resolve(skills)
        opening:resolve('ok')
        running:wait()
        assert.same({ { 'target-A', 'inspect', 'Makefile' } }, submissions)
        assert.same({ { vim.fn.resolve(vim.fn.getcwd() .. '/Makefile') } }, guard_calls)
        assert.equals(1, skill_calls)
        assert.equals(other.id, session_tabs.active_id())
      end)
    end
    it('keeps a denied activation in the original draft without creating a session', function()
      state.session.set_active(nil)
      local create = stub(connection.operations, 'create_session')
      config.values.prompt_guard = function()
        return false
      end
      set_input({ '/review-probe' })
      local running = workflow.submit_input_prompt()
      catalog:resolve(skills)
      assert.is_false(running:wait())
      assert.stub(create).was_not_called()
      assert.same({ '/review-probe' }, input_lines())
    end)

    it('restores slash input when its catalog read fails before dispatch', function()
      local pending = Promise.new()
      user_commands.returns(pending)
      local running = workflow.submit_input_prompt()
      pending:reject('catalog offline')
      local ok, err = pcall(running.wait, running)
      assert.is_false(ok)
      assert.matches('catalog offline', tostring(err))
      assert.same({ '/review-probe inspect' }, input_lines())
      assert.same({}, submissions)
    end)

    it('restores ordinary input denied by the prompt guard', function()
      config.values.prompt_guard = function()
        return false
      end
      local lines = { 'check', 'the draft' }
      set_input(lines)
      workflow.submit_input_prompt():wait()
      assert.is_true(vim.wait(1000, function()
        return vim.deep_equal(input_lines(), lines)
      end))
      assert.same(lines, state.input_content)
      assert.same({}, submissions)
    end)

    it('leaves the input clear when a submitted skill loses its completion', function()
      local submitted
      connection:observe(first.active_session).submit = function(_, params)
        submitted = params.text
        return Promise.new():resolve({ kind = 'accepted', completion = Promise.new():reject('admission_unknown') })
      end
      local running = workflow.submit_input_prompt()
      catalog:resolve(skills)
      running:wait()
      assert.equals('inspect', submitted)
      assert.same({ '' }, input_lines())
    end)

    for _, change in ipairs({ 'none', 'edit', 'park' }) do
      it('keeps the original slash input on failed draft creation: ' .. change, function()
        state.session.set_active(nil)
        connection.operations.create_session = function()
          return Promise.new():reject('create failed')
        end
        local lines = { '/review-probe  inspect', 'this file  ' }
        set_input(lines)
        local running = workflow.submit_input_prompt()
        if change == 'edit' then
          set_input({ 'next prompt' })
        elseif change == 'park' then
          session_tabs.activate(other)
        end
        catalog:resolve(skills)
        assert.is_false(running:wait())
        if change == 'park' then
          assert.same(lines, first.input_content)
          assert.same({}, state.input_content)
        else
          assert.same(change == 'edit' and { 'next prompt' } or lines, input_lines())
        end
      end)
    end

    for _, change in ipairs({ 'close', 'rebind' }) do
      it('does not submit to a target invalidated by ' .. change, function()
        local notify = stub(require('opencode.log'), 'notify')
        local running = workflow.submit_input_prompt()
        if change == 'close' then
          session_tabs.remove(first)
        else
          state.session.set_active({ id = 'replacement' })
        end
        catalog:resolve(skills)
        assert.is_false(running:wait())
        local warning = notify.calls[#notify.calls]
        notify:revert()
        assert.matches('not sent', warning and warning.vals[1] or '')
        assert.same({ '' }, input_lines())
        assert.equals(1, skill_calls)
        assert.same({}, guard_calls)
        assert.same({}, submissions)
      end)
    end

    for _, choices in ipairs({ 'explicit', 'defaults' }) do
      it('creates a parked slash draft from its ' .. choices .. ' choices and directory', function()
        local dir = vim.fn.getcwd()
        state.session.set_active(nil)
        state.context.set_current_cwd(dir)
        state.model.clear()
        state.model.set_mode_model_map({})
        if choices == 'explicit' then
          state.model.set_mode('A-agent')
          state.model.set_model('models/A')
          state.model.set_variant('high')
        end
        local defaults = Promise.new()
        local directories = {}
        connection.operations.list_primary_agents = function(_, loc)
          directories[#directories + 1] = loc.directory
          return defaults
        end
        connection.operations.get_config = function(_, loc)
          directories[#directories + 1] = loc.directory
          return Promise.new():resolve({ agent = { ['A-agent'] = { model = 'models/A' } } })
        end
        local created, submitted
        connection.operations.create_session = function(_, loc, _, _, _, selected)
          created = { loc.directory, selected }
          return Promise.new():resolve({ id = 'created-for-A', location = loc })
        end
        connection:observe({ id = 'created-for-A', location = { directory = dir } }).submit = function(
          _,
          request,
          selected
        )
          submitted = { request.text, request.files[1].name, request.skills[1].id, selected }
          return successful_submission()
        end
        local running = workflow.submit_input_prompt()
        session_tabs.activate(other)
        state.context.set_current_cwd(vim.fn.fnamemodify(dir, ':h'))
        state.ui.set_current_code_buf(vim.fn.bufadd(dir .. '/README.md'))
        state.model.set_mode('B-agent')
        state.model.set_model('models/B')
        state.model.set_variant('low')
        catalog:resolve({ { name = 'review-probe', id = dir .. '/skill' } })
        defaults:resolve({ 'A-agent' })
        running:wait()
        local selection = {
          mode = 'A-agent',
          model = 'models/A',
          variant = choices == 'explicit' and 'high' or state.model.saved_variant('models/A'),
        }
        assert.same({ dir, selection }, created)
        assert.same({ 'inspect', 'Makefile', dir .. '/skill', selection }, submitted)
        assert.same(choices == 'explicit' and { dir } or { dir, dir }, directories)
        assert.equals(1, skill_calls)
        assert.equals('created-for-A', first.active_session.id)
        assert.same(
          { 'target-B', 'B-agent', 'models/B', 'low' },
          { state.active_session.id, state.current_mode, state.current_model, state.current_variant }
        )
      end)
    end

    for _, edit in ipairs({ 'add', 'remove', 'remove after switch' }) do
      it('uses the final hook arguments for slash skill: ' .. edit, function()
        local hooks = require('opencode.commands.dispatch')
        local hook = hooks.register_hook('before', function(ctx)
          ctx.args[2] = edit == 'add' and 'inspect' or nil
        end, { command = 'skill' })
        if edit == 'add' then
          set_input({ '/review-probe' })
        end
        local running = workflow.submit_input_prompt()
        if edit ~= 'remove' then
          session_tabs.activate(other)
          state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        end
        catalog:resolve({ { name = 'review-probe', id = 'A-only' } })
        local ok, result = pcall(running.wait, running)
        hooks.unregister_hook('before', hook)
        assert.is_true(ok, tostring(result))
        assert.same(edit == 'add' and { { 'target-A', 'inspect', 'Makefile' } } or {}, submissions)
        assert.same(edit == 'remove' and { { 'target-A', 'A-only' } } or {}, activations)
        assert.equals(1, skill_calls)
      end)
    end
    for _, switch in ipairs({ 'switch', 'rebind' }) do
      it('keeps the target of a same-named user command across a catalog wait: ' .. switch, function()
        local pending = Promise.new()
        local user_catalog = { ['review-probe'] = { description = 'user command' } }
        user_commands.returns(pending)
        local commands = {}
        connection.operations.send_command = function(_, id, _, params)
          commands[#commands + 1] = { id, params.command, params.arguments }
          return Promise.new():resolve(true)
        end
        local running = workflow.submit_input_prompt()
        if switch == 'switch' then
          session_tabs.activate(other)
        else
          state.session.set_active({ id = 'replacement' })
        end
        pending:resolve(user_catalog)
        running:wait()
        assert.same(switch == 'switch' and { { 'target-A', 'review-probe', 'inspect' } } or {}, commands)
        assert.same({}, submissions)
        assert.same({}, guard_calls)
        assert.equals(0, skill_calls)
      end)
    end

    it('runs local slash handlers without looking up a remote name', function()
      local registry = require('opencode.services.slash_registry')
      local received
      registry.register({
        name = 'review-probe',
        fn = function(args)
          received = args
        end,
      })
      workflow.submit_input_prompt():wait()
      registry.unregister('review-probe')
      assert.same({ 'inspect' }, received)
      assert.stub(user_commands).was_not_called()
      assert.equals(0, skill_calls)
      assert.same({}, guard_calls)
    end)

    local fixture = vim.fn.resolve(vim.fn.tempname())
    local root = fixture .. '/project'
    local nested = root .. '/nested'
    local linked = root .. '/linked'
    local function git(...)
      local result = vim.system({ 'git', ... }):wait()
      assert.equals(0, result.code, result.stderr)
    end
    git('init', '-q', root)
    git(
      '-C',
      root,
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.com',
      'commit',
      '--allow-empty',
      '-qm',
      'initial'
    )
    git('-C', root, 'worktree', 'add', '-q', '--detach', linked)
    git('init', '-q', nested)
    vim.fn.mkdir(linked .. '/sub', 'p')
    vim.fn.mkdir(fixture .. '/plain', 'p')
    for _, case in ipairs({
      { 'restore', root, root, true },
      { 'same non-repository', fixture .. '/plain', fixture .. '/plain', true },
      { 'external-rebind', root, root, false },
      { 'restore to subdirectory', linked, linked .. '/sub', true },
      { 'run from subdirectory', linked .. '/sub', linked, true },
      { 'run_new with saved session', linked .. '/sub', linked, true },
      { 'run_new during foreground restore', linked .. '/sub', linked, false },
      { 'restore to nested repository', root, nested, false },
      { 'restore to linked worktree', root, linked, false },
      { 'non-repository directories', fixture, fixture .. '/plain', false },
      { 'metadata moved', linked .. '/sub', linked, false },
      { 'missing metadata location', linked .. '/sub', linked, false },
    }) do
      local change, invocation, directory, sends = unpack(case)
      it('distinguishes ' .. change .. ' during panel startup', function()
        session_tabs.reset()
        state.session.set_active(nil)
        state.jobs.set_server(nil)
        local previous_restore = config.ui.restore_tabs_on_startup
        local previous_url = config.server.url
        config.server.url = 'http://test-' .. change:gsub(' ', '-')
        config.ui.restore_tabs_on_startup = true
        local persistence = require('opencode.services.session_tab_persistence')
        local cwd = vim.fn.getcwd()
        local new = change:match('^run_new') ~= nil
        local run = new or change == 'run from subdirectory'
        vim.fn.chdir(invocation)
        session_tabs.setup()
        state.ui.set_windows(nil)
        vim.api.nvim_win_set_buf(win, vim.fn.bufadd(cwd .. '/Makefile'))
        if change ~= 'missing metadata location' then
          connection:observe({ id = 'target-A' }):read().session.location =
            { directory = change == 'metadata moved' and invocation or directory }
        end
        connection.operations.get_session = function(_, id)
          return Promise.new():resolve({ id = id, location = { directory = directory } })
        end
        local startup = Promise.new()
        local server = stub(require('opencode.server_job'), 'ensure_server').returns(startup)
        connection.operations.get_current_project = function()
          return Promise.new():resolve({ id = 'test-open-target-' .. change })
        end
        local load = stub(persistence, 'load').returns({
          active_index = 1,
          tabs = {
            { directory = directory, session_id = 'target-A' },
          },
        })
        local ui = stub(require('opencode.ui.ui'), 'prepare_windows').returns(false)
        local model = require('opencode.services.agent_model')
        local mode = stub(model, 'ensure_current_mode').returns(Promise.new():resolve(true))
        local sync = stub(model, 'sync_from_server')
        catalog:resolve(skills)
        local name = 'cold-' .. change
        require('opencode').register_context_provider({
          name = name,
          collect = function(ctx)
            local file = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t')
            return { { text = (ctx.session_id or 'unbound') .. '/' .. file } }
          end,
        })
        local git_dir, git_tree = vim.env.GIT_DIR, vim.env.GIT_WORK_TREE
        if change == 'non-repository directories' then
          vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = root .. '/.git', root
        end
        if new then
          connection:observe({ id = 'fresh', location = { directory = invocation } }).submit =
            connection:observe({ id = 'target-A' }).submit
          connection.operations.create_session = function(_, location)
            return Promise.new():resolve({ id = 'fresh', location = location })
          end
          if change == 'run_new during foreground restore' then
            persistence.restore(false)
          end
        end
        local running = run and workflow.run('inspect', { new_session = new })
          or workflow.run_skill('review-probe', 'inspect')
        local temporary = state.active_session_tab
        if change == 'external-rebind' then
          state.session.set_active({ id = 'target-B' })
        end
        state.ui.set_current_code_buf(vim.fn.bufadd(cwd .. '/README.md'))
        state.jobs.set_server(connection)
        startup:resolve(connection)
        local ok, result = pcall(running.wait, running)
        vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = git_dir, git_tree
        vim.fn.chdir(cwd)
        sync:revert()
        mode:revert()
        ui:revert()
        load:revert()
        server:revert()
        config.ui.restore_tabs_on_startup = previous_restore
        config.server.url = previous_url
        config.context.providers[name] = { enabled = false }
        assert.is_true(ok, tostring(result))
        if sends then
          if new then
            assert.equals('fresh', session_tabs.get(temporary).active_session.id)
            assert.is_not_nil(session_tabs.owner_of('target-A'))
          else
            assert.is_nil(session_tabs.get(temporary))
          end
          assert.same({ { new and 'fresh' or 'target-A', 'inspect', cwd .. '/Makefile' } }, submissions)
          assert.same(
            { { text = '```\nunbound/Makefile\n```', source = { kind = 'provider', file_name = name } } },
            submitted_context
          )
          assert.equals(run and 0 or 1, skill_calls)
        else
          assert.is_false(result)
          if change == 'external-rebind' then
            assert.equals('target-B', session_tabs.get(temporary).active_session.id)
          else
            assert.equals('target-A', state.active_session.id)
          end
          assert.same({}, submissions)
          assert.equals(0, skill_calls)
        end
      end)
    end
    vim.fn.delete(fixture, 'rf')

    it('resolves the same locked-session skill via workflow and typed slash', function()
      local cwd = vim.fn.getcwd()
      state.session.set_active({ id = 'target-A', location = { directory = cwd } })
      local obs = state.session.active_observation()
      obs:read().session.location = { directory = cwd }
      local ids = {}
      obs.submit = function(_, params)
        ids[#ids + 1] = params.skills[1].id
        return successful_submission()
      end
      runtime.set_session_lock(true)
      runtime.handle_directory_change(vim.fn.fnamemodify(cwd, ':h')):wait()
      connection.operations.list_skills = function(_, loc)
        return Promise.new():resolve({ { name = 'review-probe', id = loc.directory .. '/review-probe' } })
      end
      workflow.run_skill('review-probe', 'inspect'):wait()
      workflow.submit_input_prompt():wait()
      assert.same({ cwd .. '/review-probe', cwd .. '/review-probe' }, ids)
    end)

    it('does not activate a previous session catalog entry after switching tabs', function()
      set_input({ '/review-probe' })
      local running = workflow.submit_input_prompt()
      session_tabs.activate(other)
      catalog:resolve({ { name = 'review-probe', id = 'A-only' } })
      assert.is_false(running:wait())
      assert.same({}, activations)
      assert.equals(1, skill_calls)
    end)

    it('retains edits to the same comment and selection while awaiting the skill catalog', function()
      local path = vim.fn.getcwd() .. '/Makefile'
      context.restore({
        review_comments = { review_comment(path, 'target-A', 'old line') },
        selections = { { file = { path = path, name = 'Makefile' }, lines = '1-1', content = 'first selection' } },
      })
      local submitted
      connection:observe(first.active_session).submit = function(_, params)
        submitted = params
        return Promise.new():reject('lost admission')
      end
      local sending = messaging.run_skill('review-probe', '@review-comment-17')
      context.update_review_comment(17, 'version-two')
      context.get_context().selections[1].content = 'updated selection'
      catalog:resolve(skills)
      sending:wait()
      assert.equals('version-one', vim.json.decode(submitted.context[1].text).comments[1].comment)
      assert.equals('version-two', context.get_review_comments()[1].comment)
      assert.equals('updated selection', context.get_context().selections[1].content)
    end)

    describe('when the editor changes during submission', function()
      local cwd, buf, lines, modified, request
      before_each(function()
        cwd, buf = vim.fn.getcwd(), state.current_code_buf
        lines, modified = vim.api.nvim_buf_get_lines(buf, 0, -1, false), vim.bo[buf].modified
        request = nil
        connection:observe(first.active_session).submit = function(_, params)
          request = params
          return successful_submission()
        end
      end)
      after_each(function()
        vim.cmd.lcd(cwd)
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { lines[1] })
        vim.bo[buf].modified = modified
      end)

      local function edit_and_leave_file()
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'changed while waiting' })
        state.ui.set_current_code_buf(vim.api.nvim_get_current_buf())
        vim.cmd.lcd(vim.fn.fnamemodify(cwd, ':h'))
      end

      it('sends the V2 skill ID, user text and editor contents captured before the catalog wait', function()
        state.context.set_current_context_config({ buffer = { enabled = true }, current_file = { enabled = true } })
        local sending = messaging.run_skill('review-probe', 'review this file')
        assert.equals(1, skill_calls)
        edit_and_leave_file()
        catalog:resolve(skills)
        sending:wait()
        assert.same({ { vim.fn.resolve(cwd .. '/Makefile') } }, guard_calls)
        assert.equals('review this file', request.text)
        assert.equals('Makefile', request.files[1].name)
        assert.equals(table.concat(lines, '\n'), request.context[1].text)
        assert.same({ { id = 'selected-skill' } }, request.skills)
      end)

      it('retains the guarded file label and reviewed text while a diff is outstanding', function()
        local path = cwd .. '/Makefile'
        local reviewed = review_comment(path, 'target-A', lines[1])
        reviewed.from = 'previous'
        context.restore({ review_comments = { reviewed } })
        local diff = Promise.new()
        local lookup = stub(connection.operations, 'diff_session').returns(diff)
        local sending = messaging.send_message('@review-comment-17')
        assert.is_true(vim.wait(1000, function()
          return #lookup.calls > 0
        end))
        edit_and_leave_file()
        diff:resolve({})
        sending:wait()
        assert.same({ { vim.fn.resolve(path) } }, guard_calls)
        assert.same({}, request.files)
        local comment = vim.json.decode(request.context[1].text)
        assert.equals('Makefile', comment.file)
        assert.equals(lines[1], comment.comments[1].code)
        assert.is_nil(comment.comments[1].current)
      end)
    end)
  end)

  describe('actions in draft sessions', function()
    local create, observation, watching, released, tab

    local function publish_metadata()
      local notify = watching:wait(1000)
      observation._state.sync.session.state = 'current'
      notify(observation)
    end

    before_each(function()
      session_tabs.reset()
      state.session.set_active(nil)
      session_tabs.setup()
      tab = session_tabs.current()
      connection.protocol = 'v2'
      observation = connection:observe({ id = 'draft-skill' })
      observation._state.sync.session.state = 'unread'
      released = false
      watching = Promise.new()
      observation.watch = function(_, _, changed)
        watching:resolve(changed)
        return function()
          released = true
        end
      end
      connection.operations.list_skills = function()
        assert.is_false(released)
        return Promise.new():resolve({ { id = 'native-review', name = 'review', content = 'skill instructions' } })
      end
      create = stub(require('opencode.services.session_runtime'), 'create_detached_session').returns(
        Promise.new():resolve({ session = { id = 'draft-skill' }, observation = observation, connection = connection })
      )
    end)

    after_each(function()
      create:revert()
      session_tabs.reset()
    end)

    for _, start in ipairs({ 'new session', 'first connection' }) do
      it('keeps later input behind collection and admission across ' .. start, function()
        local new = start == 'new session'
        if new then
          state.session.set_active({ id = 'before-new' })
        else
          state.jobs.set_server(nil)
        end
        local server = stub(require('opencode.server_job'), 'ensure_server').invokes(function()
          state.jobs.set_server(connection)
          return Promise.new():resolve(connection)
        end)
        local mount = stub(require('opencode.ui.ui'), 'prepare_windows').returns(false)
        local mode =
          stub(require('opencode.services.agent_model'), 'ensure_current_mode').returns(Promise.new():resolve(true))
        local sync = stub(require('opencode.services.agent_model'), 'sync_from_server')
        local restore = stub(require('opencode.services.session_tab_persistence'), 'restore')
        local collection, admission = Promise.new(), Promise.new()
        local calls, requests = 0, {}
        require('opencode').register_context_provider({
          name = start,
          collect = function()
            calls = calls + 1
            return calls == 1 and collection or {}
          end,
        })
        local submit = observation.submit
        observation.submit = function(self, req)
          requests[#requests + 1] = req.text
          return req.text == 'first' and admission or submit(self, req)
        end
        local first = messaging.send_message('first', { new_session = new, focus = 'output' })
        local collecting = messaging.send_message('during collect')
        collection:resolve({})
        publish_metadata()
        assert.is_true(vim.wait(500, function()
          return #requests > 0
        end))
        local admitting = messaging.send_message('during admission')
        local before = vim.list_slice(requests)
        admission:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        local results = { first:wait(), collecting:wait(), admitting:wait() }
        config.context.providers[start] = { enabled = false }
        restore:revert()
        sync:revert()
        mode:revert()
        mount:revert()
        server:revert()
        assert.same({ 'first' }, before)
        assert.same({ 'first', 'during collect', 'during admission' }, requests)
        for _, result in ipairs(results) do
          assert.is_not_false(result)
        end
        assert.stub(create).was_called(1)
      end)
    end

    it('keeps draft attachments across a concurrent startup restore, then binds queued prompts in order', function()
      local persistence = require('opencode.services.session_tab_persistence')
      local previous = config.ui.restore_tabs_on_startup
      config.ui.restore_tabs_on_startup = true
      persistence.setup()
      local saved = context.snapshot()
      local path = vim.fn.getcwd() .. '/README.md'
      context.restore({ mentioned_files = { path } })
      local server = stub(require('opencode.server_job'), 'ensure_server').returns(Promise.new():resolve(connection))
      connection.operations.get_current_project = function()
        return Promise.new():resolve({ id = 'draft-restore-race' })
      end
      local load = stub(persistence, 'load').returns({
        active_index = 1,
        tabs = { { session_id = 'unrelated', directory = vim.fn.getcwd() } },
      })
      local sent, submit = {}, observation.submit
      observation.submit = function(self, request)
        sent[#sent + 1] = request
        return submit(self, request)
      end
      local first = messaging.send_message('with attachment')
      watching:wait()
      local second = messaging.send_message('queued')
      persistence.restore(false):wait()
      assert.same(tab, session_tabs.current())
      assert.is_nil(tab.active_session)
      assert.same({ path }, context.get_context().mentioned_files)
      publish_metadata()
      first:wait()
      second:wait()
      server:revert()
      load:revert()
      config.ui.restore_tabs_on_startup = previous
      context.restore(saved)
      assert.equals('draft-skill', tab.active_session.id)
      assert.same(
        { 'with attachment', 'queued' },
        vim.tbl_map(function(request)
          return request.text
        end, sent)
      )
      assert.equals(vim.uri_from_fname(path), sent[1].files[1].server_uri)
      assert.same({}, sent[2].files)
    end)

    for _, boundary in ipairs({ 'guard', 'directory' }) do
      it('restores queued keyboard input in its materialized draft on ' .. boundary .. ' rejection', function()
        local workflow = require('opencode.commands.handlers.workflow').actions
        local original = state.windows
        local buf = vim.api.nvim_create_buf(false, true)
        local win = vim.api.nvim_open_win(buf, true, { relative = 'editor', row = 0, col = 0, width = 20, height = 2 })
        state.ui.set_windows({ input_buf = buf, input_win = win })
        local dir = vim.fn.getcwd()
        state.context.set_current_cwd(dir)
        observation:read().session.location = { directory = dir }
        local guards = 0
        local guard = config.values.prompt_guard
        config.values.prompt_guard = function()
          guards = guards + 1
          return boundary ~= 'guard' or guards == 1
        end
        local sent, submit = {}, observation.submit
        observation.submit = function(self, params)
          sent[#sent + 1] = params.text
          return submit(self, params)
        end
        local first = messaging.send_message('first')
        watching:wait()
        if boundary == 'directory' then
          state.context.set_current_cwd(dir .. '/lua')
        end
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'second' })
        workflow.submit_input_prompt():wait()
        publish_metadata()
        first:wait()
        local restored = vim.wait(500, function()
          return vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == 'second'
        end)
        config.values.prompt_guard = guard
        state.context.set_current_cwd(dir)
        state.ui.set_windows(original)
        vim.api.nvim_win_close(win, true)
        vim.api.nvim_buf_delete(buf, { force = true })
        assert.is_true(restored)
        assert.same({ 'first' }, sent)
      end)
    end

    it('waits for session metadata and retains its subscription through native activation', function()
      local activation = Promise.new()
      local activated
      observation.activate_skill = function(_, id)
        assert.is_false(released)
        activated = id
        return activation
      end
      local running = messaging.run_skill('review')
      assert.is_nil(activated)
      publish_metadata()
      assert.is_true(vim.wait(1000, function()
        return activated ~= nil
      end))
      assert.equals('draft-skill', state.active_session.id)
      assert.equals('native-review', activated)
      assert.is_false(released)
      activation:resolve(true)
      assert.is_true(running:wait())
      assert.is_true(released)
      assert.is_nil(tab._draft_release)
      assert.stub(create).was_called(1)
    end)

    for _, protocol in ipairs({ 'v1', 'v2' }) do
      it('sends ' .. protocol .. ' skill instructions after creating the draft session', function()
        connection.protocol = protocol
        local submitted
        observation.submit = function(_, params)
          assert.equals('draft-skill', state.active_session.id)
          assert.is_false(released)
          submitted = params
          return successful_submission()
        end
        local running = messaging.run_skill('review', 'Review current changes')
        publish_metadata()
        assert.equals('reply', running:wait().kind)
        if protocol == 'v2' then
          assert.equals('Review current changes', submitted.text)
          assert.same({ { id = 'native-review' } }, submitted.skills)
        else
          assert.equals('skill instructions\n\nReview current changes', submitted.text)
        end
        assert.is_true(released)
      end)
    end

    for _, failure in ipairs({ 'catalog', 'activation' }) do
      it('releases the draft subscription on ' .. failure .. ' failure', function()
        if failure == 'catalog' then
          connection.operations.list_skills = function()
            return Promise.new():reject('catalog failed')
          end
        else
          observation.activate_skill = function()
            return Promise.new():reject('activation failed')
          end
        end
        local running = messaging.run_skill('review')
        publish_metadata()
        local ok, err = pcall(running.wait, running)
        assert.is_false(ok)
        assert.matches(failure .. ' failed', tostring(err))
        assert.is_true(released)
        assert.is_nil(tab._draft_release)
      end)
    end

    it('returns false when draft creation fails', function()
      create.returns(Promise.new():reject('create failed'))
      assert.is_false(messaging.run_skill('review'):wait())
      assert.is_nil(state.active_session)
      assert.is_nil(tab._draft_release)
    end)

    it('does not activate a skill when its draft tab closes while metadata loads', function()
      local activate = stub(observation, 'activate_skill')
      local running = messaging.run_skill('review')
      watching:wait(1000)
      session_tabs.remove(tab)
      assert.is_false(running:wait())
      assert.is_true(released)
      assert.stub(activate).was_not_called()
      activate:revert()
    end)

    it('executes a user-defined command from a draft through its command handler', function()
      connection.protocol = 'v2'
      local open = stub(require('opencode.services.session_runtime'), 'open_target').returns(
        Promise.new():resolve(state.session.submission_target())
      )
      local catalog = stub(config_file, 'get_user_commands').returns(Promise.new():resolve({ review = {} }))
      local request = Promise.new()
      local sent
      connection.operations.send_command = function(_, session_id, _, input)
        assert.is_false(released)
        sent = { session_id = session_id, input = input }
        return request
      end
      local running = require('opencode.commands.handlers.workflow').actions.run_user_command('review', { 'changes' })
      publish_metadata()
      assert.is_true(vim.wait(1000, function()
        return sent ~= nil
      end))
      assert.equals('draft-skill', sent.session_id)
      assert.equals('review', sent.input.command)
      assert.equals('changes', sent.input.arguments)
      assert.is_false(released)
      assert.is_true(optimistic.is_sending(observation))
      assert.same({}, optimistic.project(observation, {}))
      request:resolve(true)
      running:wait()
      assert.is_false(optimistic.is_sending(observation))
      assert.is_true(released)
      open:revert()
      catalog:revert()
    end)

    for _, rebind in ipairs({ false, true }) do
      it(
        'hands the draft from a keyboard command to the next prompt at the command POST, rebound=' .. tostring(rebind),
        function()
          local workflow = require('opencode.commands.handlers.workflow').actions
          local previous_windows = state.windows
          local buf = vim.api.nvim_create_buf(false, true)
          local win =
            vim.api.nvim_open_win(buf, true, { relative = 'editor', row = 0, col = 0, width = 25, height = 2 })
          state.ui.set_windows({ input_win = win, input_buf = buf })
          local catalog = stub(config_file, 'get_user_commands').returns(
            Promise.new():resolve({ probe = { agent = 'build', model = 'test/model' } })
          )
          local agents, settings, response = Promise.new(), Promise.new(), Promise.new()
          local lookup = stub(config_file, 'get_opencode_agents').returns(agents)
          connection.operations.send_command = require('opencode.protocols.v2.operations').send_command
          local posted, setting_requested = {}, false
          local http = stub(require('opencode.transport'), 'request', function(_, req)
            if req.path:match('/agent$') then
              setting_requested = true
              return settings
            end
            if req.path:match('/command$') then
              posted[#posted + 1] = { req.path, vim.json.decode(req.body).text }
              return response
            end
            return Promise.new():resolve({ status = 204, body = '' })
          end)
          local submit = observation.submit
          observation.submit = function(self, req)
            posted[#posted + 1] = { self:read().session.id, req.text }
            return submit(self, req)
          end
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { '/probe first' })
          local first = workflow.submit_input_prompt()
          assert.is_true(vim.wait(500, function()
            return #lookup.calls > 0
          end))
          vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'second' })
          workflow.submit_input_prompt():wait()
          assert.stub(create).was_not_called()
          agents:resolve({ 'build' })
          publish_metadata()
          assert.is_true(vim.wait(500, function()
            return setting_requested
          end))
          assert.same({}, posted)
          if rebind then
            state.session.set_active({ id = 'different' })
          end
          settings:resolve({ status = 204, body = '' })
          if not rebind then
            assert.is_true(vim.wait(500, function()
              return #posted == 2
            end))
            assert.is_false(first:is_resolved())
          end
          response:resolve({ status = 204, body = '' })
          local result = first:wait()
          http:revert()
          lookup:revert()
          catalog:revert()
          state.ui.set_windows(previous_windows)
          vim.api.nvim_win_close(win, true)
          vim.api.nvim_buf_delete(buf, { force = true })
          assert.equals(not rebind, result)
          assert.stub(create).was_called(1)
          assert.same(
            rebind and {} or { { '/api/session/draft-skill/command', 'first' }, { 'draft-skill', 'second' } },
            posted
          )
        end
      )
    end

    it('keeps only the server prompt when the command response is lost', function()
      local request = Promise.new()
      connection.operations.send_command = function()
        return request
      end
      local running = messaging.send_user_command({ command = 'review', arguments = '' })
      publish_metadata()
      assert.is_true(vim.wait(1000, function()
        return optimistic.is_sending(observation)
      end))
      local prompt = {
        id = 'msg-command',
        kind = 'user',
        content = { { kind = 'text', text = 'Review the current changes.' } },
      }
      observation:read().entries_by_id[prompt.id] = prompt
      assert.same({ prompt }, optimistic.project(observation, { prompt }))
      request:reject('command response lost')
      local ok, err = pcall(running.wait, running)
      assert.is_false(ok)
      assert.matches('command response lost', tostring(err))
      assert.is_false(optimistic.is_sending(observation))
      assert.same({ prompt }, optimistic.project(observation, { prompt }))
      assert.is_true(released)
    end)

    it('shares draft creation between prompt submission and skill activation', function()
      observation.activate_skill = function()
        assert.is_false(released)
        return Promise.new():resolve(true)
      end
      local skill = messaging.run_skill('review')
      local prompt = messaging.send_message('hello')
      publish_metadata()
      assert.is_true(skill:wait())
      prompt:wait()
      assert.stub(create).was_called(1)
      assert.is_true(released)
    end)
  end)

  it('keeps V1 skill content-pasting behavior separate', function()
    state.session.set_active({ id = 'sess-skill' })
    connection.operations.list_skills = function()
      return Promise.new():resolve({ { name = 'review', content = 'skill instructions' } })
    end
    local submitted
    state.session.active_observation().submit = function(_, params)
      submitted = params
      return successful_submission()
    end
    messaging.run_skill('review', 'Review current changes'):wait()
    assert.equals('skill instructions\n\nReview current changes', submitted.text)
  end)

  it('rejects an unknown skill without submitting a prompt', function()
    state.session.set_active({ id = 'sess-skill' })
    connection.operations.list_skills = function()
      return Promise.new():resolve({})
    end
    local send = stub(messaging, 'send_message')
    local ok, err = pcall(function()
      messaging.run_skill('missing'):wait()
    end)
    assert.is_false(ok)
    assert.matches('Unknown skill: missing', tostring(err))
    assert.stub(send).was_not_called()
    send:revert()
  end)

  it('blocks skill activation in read-only child sessions', function()
    state.session.set_active({ id = 'sess-child', parentID = 'sess-parent' })
    connection.protocol = 'v2'
    state.session.active_observation()._state.session.parentID = 'sess-parent'
    local previous = config.values.child_readonly
    config.values.child_readonly = true
    local list = stub(connection.operations, 'list_skills')
    assert.is_false(messaging.run_skill('review'):wait())
    assert.stub(list).was_not_called()
    list:revert()
    config.values.child_readonly = previous
  end)

  it('sends frozen input through the active Observation', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })

    local create_called = false
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      create_called = true
      assert.equal('hello world', params.text)
      assert.same({}, params.context)
      assert.same({}, params.files)
      assert.same({}, params.agents)
      return successful_submission()
    end

    messaging.send_message('hello world')
    vim.wait(50, function()
      return create_called
    end)
    assert.True(create_called)
    state.session.active_observation().submit = orig
  end)

  it('shows pending text before preparation and reconciles a delayed admission', function()
    state.session.set_active({ id = 'optimistic-send' })
    local observation = state.session.active_observation()
    local preparation = Promise.new()
    local admission = Promise.new()
    local completion = Promise.new()
    local format = stub(config_file, 'get_opencode_config').returns(preparation)
    state.model.clear_model()
    local bind
    observation.submit = function(_, _, _, on_input_id)
      bind = on_input_id
      return admission
    end
    local send = messaging.send_message('instant feedback')
    assert.is_true(vim.wait(1000, function()
      return optimistic.is_sending(observation)
    end))
    assert.equals('instant feedback', optimistic.project(observation, {})[1].content[1].text)
    preparation:resolve({ model = 'test/model' })
    assert.is_true(vim.wait(1000, function()
      return bind ~= nil
    end))
    bind('echo')
    local echo = { id = 'echo', kind = 'user', content = {} }
    observation._state.entries_by_id.echo = echo
    admission:resolve({ kind = 'accepted', input = { id = 'echo' }, completion = completion })
    assert.same({ echo }, optimistic.project(observation, { echo }))
    completion:resolve({ kind = 'session_idle', outcome = 'succeeded', idle_at = 1 })
    send:wait()
    assert.is_false(optimistic.is_sending(observation))
    format:revert()
  end)

  it('creates a session on the first prompt when the tab is a draft', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active(nil)
    local tab = session_tabs.ensure_current()

    local submitted
    local observation = {
      _state = {
        session = { id = 'draft-session' },
        sync = { session = { state = 'unread' } },
      },
      read = function(self)
        return self._state
      end,
      watch = function(self, _, changed)
        self._state.sync.session = { state = 'current' }
        changed(self)
        return function() end
      end,
      submit = function()
        submitted = true
        return successful_submission()
      end,
      validate_message_options = function() end,
      prepare_message = function()
        return {}, {}
      end,
    }
    local session_runtime = require('opencode.services.session_runtime')
    local create = stub(session_runtime, 'create_detached_session').returns(Promise.new():resolve({
      session = { id = 'draft-session' },
      observation = observation,
      connection = connection,
    }))

    local sent = messaging.send_message('hello world')
    assert.is_true(vim.wait(1000, function()
      return sent:is_resolved()
    end))
    assert.equals('draft-session', state.active_session.id)
    assert.is_true(submitted)
    assert.stub(create).was_called(1)
    create:revert()
    session_tabs.reset()
    tab = nil
  end)

  it('sends and clears attachments from the active draft context', function()
    local original_context = context.snapshot()
    local original_session = state.active_session
    local tab = session_tabs.ensure_current()
    local original_tab_context = vim.deepcopy(tab.context_data)
    state.session.clear_active()

    local image_path = '/tmp/pasted_image_draft.png'
    local stale_context = context.snapshot()
    stale_context.mentioned_files = {}
    stale_context.mentioned_subagents = {}
    stale_context.selections = {}
    stale_context.current_file = nil
    stale_context.review_comments = {}
    tab.context_data = stale_context
    context.get_context().mentioned_files = { image_path }
    context.get_context().mentioned_subagents = {}
    context.get_context().selections = {}
    context.get_context().current_file = nil
    context.get_context().review_comments = {}

    local observation = connection:observe({ id = 'draft-attachment' })
    local original_submit = observation.submit
    local submitted
    observation.submit = function(_, params)
      submitted = vim.deepcopy(params)
      return successful_submission()
    end
    local session_runtime = require('opencode.services.session_runtime')
    local create = stub(session_runtime, 'create_detached_session').returns(Promise.new():resolve({
      session = { id = 'draft-attachment' },
      observation = observation,
      connection = connection,
    }))

    assert.is_table(messaging.send_message('inspect screenshot'):wait())

    assert.equals(vim.uri_from_fname(vim.fn.resolve(image_path)), submitted.files[1].server_uri)
    assert.same({}, context.get_context().mentioned_files)
    assert.same({}, tab.context_data.mentioned_files)

    create:revert()
    observation.submit = original_submit
    context.restore(original_context)
    tab.context_data = original_tab_context
    state.session.set_active(original_session)
  end)

  it('does not copy a programmatic prompt into the input when draft creation fails', function()
    local buf = vim.api.nvim_create_buf(false, true)
    state.ui.set_windows({ input_buf = buf })
    state.ui.set_input_content({ 'unfinished' })
    state.session.set_active(nil)
    local tab = session_tabs.ensure_current()

    local session_runtime = require('opencode.services.session_runtime')
    local create = stub(session_runtime, 'create_detached_session').returns(Promise.new():reject('create failed'))
    local sent = messaging.send_message('hello world'):wait()
    assert.is_false(sent)
    assert.same({ 'unfinished' }, state.input_content)
    create:revert()
    session_tabs.reset()
  end)

  it('returns false without error when the draft tab is closed during creation', function()
    local buf = vim.api.nvim_create_buf(false, true)
    state.ui.set_windows({ input_buf = buf })
    state.session.set_active(nil)
    local tab = session_tabs.ensure_current()

    local session_runtime = require('opencode.services.session_runtime')
    local creation = Promise.new()
    local create = stub(session_runtime, 'create_detached_session').returns(creation)
    local sent = messaging.send_message('hello world')
    session_tabs.remove(tab)
    vim.api.nvim_buf_delete(buf, { force = true })
    creation:resolve({
      session = { id = 'draft-session' },
      observation = connection:observe({ id = 'draft-session' }),
      connection = connection,
    })
    local result = sent:wait()
    assert.is_false(result)
    create:revert()
    session_tabs.reset()
  end)

  it('does not submit before the active session fact is current', function()
    state.session.set_active({ id = 'sess1' })
    local observation = state.session.active_observation()
    observation._state.session = nil
    observation._state.sync.session = { state = 'loading' }
    local submit = stub(observation, 'submit')

    assert.is_false(messaging.send_message('hello world'):wait())
    assert.stub(submit).was_not_called()
    submit:revert()
  end)

  it('rejects V2 per-message settings before changing the session or submitting', function()
    state.session.set_active({ id = 'sess-v2' })
    connection.protocol = 'v2'
    local calls = {}
    connection.operations.set_session_agent = function(received, session_id, agent)
      calls[#calls + 1] = { 'agent', received, session_id, agent }
      return Promise.new():resolve(true)
    end
    connection.operations.set_session_model = function(received, session_id, model)
      calls[#calls + 1] = { 'model', received, session_id, model }
      return Promise.new():resolve(true)
    end
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    observation.submit = function()
      calls[#calls + 1] = { 'submit' }
      return successful_submission()
    end

    local ok, err = pcall(function()
      messaging.send_message('hello', { agent = 'plan', model = 'provider/model', variant = 'high' }):wait()
    end)

    assert.is_false(ok)
    assert.matches('does not support per%-message agent', tostring(err))
    assert.same({}, calls)
    observation.submit = original_submit
  end)

  it('passes the selected model to the V2 submission', function()
    state.session.set_active({ id = 'sess-v2' })
    connection.protocol = 'v2'
    local previous_model = state.current_model
    local previous_variant = state.current_variant
    state.model.set_model('provider/selected-model')
    state.model.set_variant('high')
    local calls = {}
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    observation.submit = function(_, _, selected)
      calls[#calls + 1] = { operation = 'submit', selected = selected }
      return successful_submission()
    end

    messaging.send_message('hello'):wait()

    assert.same({
      {
        operation = 'submit',
        selected = { mode = state.current_mode, model = 'provider/selected-model', variant = 'high' },
      },
    }, calls)
    observation.submit = original_submit
    state.model.set_model(previous_model)
    state.model.set_variant(previous_variant)
  end)

  it('passes the selected mode to the V2 submission', function()
    state.session.set_active({ id = 'sess-v2' })
    connection.protocol = 'v2'
    local previous_mode = state.current_mode
    state.model.set_mode('plan')
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    local selected_mode
    observation.submit = function(_, _, selected)
      selected_mode = selected.mode
      return successful_submission()
    end

    messaging.send_message('hello'):wait()

    assert.equal('plan', selected_mode)
    observation.submit = original_submit
    state.model.set_mode(previous_mode)
  end)

  it('does not fetch message defaults for observations that do not need them', function()
    state.session.set_active({ id = 'sess-v2' })
    connection.protocol = 'v2'
    local config_stub = stub(config_file, 'get_opencode_config')
    local agents_stub = stub(config_file, 'get_opencode_agents')
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    observation.submit = function()
      return successful_submission()
    end

    messaging.send_message('hello'):wait()

    assert.stub(config_stub).was_not_called()
    assert.stub(agents_stub).was_not_called()
    observation.submit = original_submit
    config_stub:revert()
    agents_stub:revert()
  end)

  it('passes server defaults to observations that need them', function()
    state.session.set_active({ id = 'sess1' })
    local previous_model = state.current_model
    local previous_mode = state.current_mode
    state.model.set_model(nil)
    state.model.set_mode('plan')
    local config_stub = stub(config_file, 'get_opencode_config').returns(Promise.new():resolve({ model = 'p/default' }))
    local agents_stub = stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan' }))
    local observation = state.session.active_observation()
    local original_prepare = observation.prepare_message
    local received
    observation.prepare_message = function(self, opts, selected)
      received = vim.deepcopy(selected)
      return original_prepare(self, opts, selected)
    end
    local original_submit = observation.submit
    observation.submit = function()
      return successful_submission()
    end

    messaging.send_message('hello'):wait()

    assert.equal('p/default', received.default_model)
    assert.same({ 'plan' }, received.available_agents)
    observation.prepare_message = original_prepare
    observation.submit = original_submit
    config_stub:revert()
    agents_stub:revert()
    state.model.set_model(previous_model)
    state.model.set_mode(previous_mode)
  end)

  it('rejects a V2 default system prompt before submitting', function()
    state.session.set_active({ id = 'sess-v2' })
    connection.protocol = 'v2'
    local previous = config.values.default_system_prompt
    config.values.default_system_prompt = 'configured system prompt'
    local observation = state.session.active_observation()
    local submit = stub(observation, 'submit')

    local ok, err = pcall(function()
      messaging.send_message('hello'):wait()
    end)

    config.values.default_system_prompt = previous
    assert.is_false(ok)
    assert.matches('does not support a per%-message system prompt', tostring(err))
    assert.stub(submit).was_not_called()
    submit:revert()
  end)

  it('persist options in state when sending message', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })
    local orig = state.session.active_observation().submit

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))

    local create_called = false
    state.session.active_observation().submit = function(_, params)
      create_called = true
      assert.equal('hello world', params.text)
      return successful_submission()
    end

    messaging.send_message(
      'hello world',
      { context = { current_file = { enabled = false } }, agent = 'plan', model = 'test/model' }
    )
    assert.same(state.current_context_config, { current_file = { enabled = false } })
    assert.equal(state.current_mode, 'plan')
    assert.equal(state.current_model, 'test/model')
    assert.is_true(create_called)
    state.session.active_observation().submit = orig
    config_file.get_opencode_agents:revert()
  end)

  it('does not switch mode when agent is hidden', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })
    state.model.set_mode('build')

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))

    local captured_params = nil
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      captured_params = params
      return successful_submission()
    end

    messaging.send_message('hello world', { agent = 'hidden-xyz' })
    vim.wait(50, function()
      return captured_params ~= nil
    end)

    assert.equal('build', state.current_mode)
    assert.equal('hidden-xyz', captured_params.agent)

    state.session.active_observation().submit = orig
    config_file.get_opencode_agents:revert()
  end)

  it('switches mode when agent is visible', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })
    state.model.set_mode('build')

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))

    local captured_params = nil
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      captured_params = params
      return successful_submission()
    end

    messaging.send_message('hello world', { agent = 'plan' })
    vim.wait(50, function()
      return captured_params ~= nil
    end)

    assert.equal('plan', state.current_mode)
    assert.equal('plan', captured_params.agent)

    state.session.active_observation().submit = orig
    config_file.get_opencode_agents:revert()
  end)

  it('returns false when active session is a child session', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'child1', parentID = 'parent1' })
    connection.session_facts.child1 = { parentID = 'parent1' }

    local create_called = false
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function()
      create_called = true
      return successful_submission()
    end

    local sent = messaging.send_message('hello world'):wait()
    assert.is_false(sent)
    assert.is_false(create_called)
    state.session.active_observation().submit = orig
  end)

  it('sends message to child session when child_readonly is false', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'child1', parentID = 'parent1' })
    connection.session_facts.child1 = { parentID = 'parent1' }
    local config = require('opencode.config')
    local orig_readonly = config.values.child_readonly
    config.values.child_readonly = false

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'build' }))

    local create_called = false
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function()
      create_called = true
      return successful_submission()
    end

    messaging.send_message('hello world')
    vim.wait(50, function()
      return create_called
    end)
    assert.is_true(create_called)
    state.session.active_observation().submit = orig
    config.values.child_readonly = orig_readonly
    config_file.get_opencode_agents:revert()
  end)

  it('sends inferred agent for child session', function()
    state.ui.set_windows({ mock = 'windows' })
    state.model.set_mode('study') -- set by switch_session inference
    state.session.set_active({ id = 'child1', parentID = 'parent1' })
    connection.session_facts.child1 = { parentID = 'parent1' }
    local config = require('opencode.config')
    local orig_readonly = config.values.child_readonly
    config.values.child_readonly = false

    local captured_params = nil
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      captured_params = params
      return successful_submission()
    end

    messaging.send_message('hello world')
    vim.wait(50, function()
      return captured_params ~= nil
    end)

    assert.equal('study', captured_params.agent)
    state.session.active_observation().submit = orig
    config.values.child_readonly = orig_readonly
  end)

  it('respects explicit agent for child session', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'child1', parentID = 'parent1' })
    connection.session_facts.child1 = { parentID = 'parent1' }
    local config = require('opencode.config')
    local orig_readonly = config.values.child_readonly
    config.values.child_readonly = false

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'study', 'build' }))

    local captured_params = nil
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      captured_params = params
      return successful_submission()
    end

    messaging.send_message('hello world', { agent = 'study' })
    vim.wait(50, function()
      return captured_params ~= nil
    end)

    assert.equal('study', captured_params.agent)
    state.session.active_observation().submit = orig
    config.values.child_readonly = orig_readonly
    config_file.get_opencode_agents:revert()
  end)

  it('sends agent param for parent session', function()
    state.ui.set_windows({ mock = 'windows' })
    state.model.set_mode('build')
    state.session.set_active({ id = 'sess1' })

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'build' }))

    local captured_params = nil
    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      captured_params = params
      return successful_submission()
    end

    messaging.send_message('hello world')
    vim.wait(50, function()
      return captured_params ~= nil
    end)

    assert.equal('build', captured_params.agent)
    state.session.active_observation().submit = orig
    config_file.get_opencode_agents:revert()
  end)

  it('increments and decrements user_message_count correctly', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })
    state.session.set_user_message_count({})

    local count_before = state.user_message_count['sess1'] or 0
    local count_during = nil

    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function()
      count_during = state.user_message_count['sess1']
      return successful_submission({
        id = 'm1',
        content = {},
      })
    end

    messaging.send_message('hello world'):wait()

    local count_after = state.user_message_count['sess1'] or 0

    assert.equal(0, count_before)
    assert.equal(1, count_during)
    assert.equal(0, count_after)

    state.session.active_observation().submit = orig
  end)

  it('keeps the original editor contents, tab and session while message defaults load', function()
    local original_context = context.snapshot()
    local previous_buf, previous_config = state.current_code_buf, state.current_context_config
    session_tabs.reset()
    local first = session_tabs.ensure_current()
    state.session.set_active({ id = 'session-one' })
    state.model.clear_model()
    state.model.set_mode('mode-one')
    local sent_file = '/tmp/sent-before-switch.png'
    local added_file = '/tmp/added-before-switch.png'
    context.restore({ mentioned_files = { sent_file } })
    local buf = vim.fn.bufadd(vim.fn.tempname() .. '.lua')
    vim.fn.bufload(buf)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'from A' })
    vim.api.nvim_set_current_buf(buf)
    state.ui.set_current_code_buf(buf)
    local second = session_tabs.create({ id = 'session-two' })
    second.current_mode = 'mode-two'

    local config_promise = Promise.new()
    local config_stub = stub(config_file, 'get_opencode_config').returns(config_promise)
    local agents_stub =
      stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'mode-one', 'mode-two' }))
    local sent_session
    local sent_params
    local observation = state.session.active_observation()
    observation.submit = function(_, params)
      sent_session = observation:read().session.id
      sent_params = params
      return successful_submission({ id = 'message-one', content = {} })
    end

    local send = messaging.send_message('hello world', { context = { buffer = { enabled = true } } })
    assert.is_true(vim.wait(1000, function()
      return #config_stub.calls > 0
    end))
    context.get_context().mentioned_files = { sent_file, added_file }
    session_tabs.set_context(context.snapshot())
    session_tabs.activate(second)
    context.restore(session_tabs.get_context())
    state.ui.set_current_code_buf(vim.api.nvim_get_current_buf())
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'changed A' })
    vim.api.nvim_buf_delete(buf, { force = true })
    config_promise:resolve({ model = 'test/model' })
    send:wait()

    assert.equals('session-one', sent_session)
    assert.equals('mode-one', sent_params.agent)
    assert.equals('from A', sent_params.context[1].text)
    assert.equals(vim.uri_from_fname(vim.fn.resolve(sent_file)), sent_params.files[1].server_uri)
    assert.equals('test/model', first.current_model)
    assert.equals('mode-two', state.current_mode)
    assert.is_nil(state.current_model)
    assert.same({ added_file }, first.context_data.mentioned_files)
    assert.same({}, context.get_context().mentioned_files)
    assert.equals(0, first.user_message_count['session-one'])
    assert.is_nil(second.user_message_count['session-one'])

    config_stub:revert()
    agents_stub:revert()
    session_tabs.reset()
    state.ui.set_current_code_buf(previous_buf)
    state.context.set_current_context_config(previous_config)
    context.restore(original_context)
  end)

  it('toggles legacy buffer snapshots and omits unchanged content after an accepted send', function()
    local saved_context, saved_config, saved_buf =
      context.snapshot(), state.current_context_config, state.current_code_buf
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'first' }, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    vim.api.nvim_set_current_buf(buf)
    state.ui.set_current_code_buf(buf)
    state.session.set_active({ id = 'buffer-delta' })
    state.context.set_current_context_config({ buffer = { enabled = false } })
    context.restore(nil)
    local sent = {}
    state.session.active_observation().submit = function(_, params)
      sent[#sent + 1] = params.context
      return successful_submission()
    end
    assert.is_true(context.toggle_context('buffer'))
    messaging.send_message('include'):wait()
    messaging.send_message('unchanged'):wait()
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { 'edited' })
    messaging.send_message('changed'):wait()
    assert.is_false(context.toggle_context('buffer'))
    messaging.send_message('disabled'):wait()
    context.restore(saved_context)
    state.context.set_current_context_config(saved_config)
    state.ui.set_current_code_buf(saved_buf)
    vim.api.nvim_buf_delete(buf, { force = true })
    vim.fn.delete(path)
    assert.equals('buffer', sent[1][1].source.kind)
    assert.equals('first', sent[1][1].text)
    assert.same({}, sent[2])
    assert.equals('edited', sent[3][1].text)
    assert.same({}, sent[4])
  end)

  it('checks child permissions before requesting the diff for an attached comment', function()
    local original = context.snapshot()
    connection.protocol = 'v2'
    connection.session_facts['readonly-review'] = { parentID = 'parent' }
    state.session.set_active({ id = 'readonly-review', parentID = 'parent' })
    local comment = review_comment(vim.fn.getcwd() .. '/Makefile', 'readonly-review', '')
    comment.from = 'turn'
    context.restore({ review_comments = { comment } })
    local diff = stub(connection.operations, 'diff_session')
    local result = messaging.send_message('@review-comment-17'):wait()
    context.restore(original)
    assert.is_false(result)
    assert.stub(diff).was_not_called()
  end)

  it('preserves attachments when message preparation fails', function()
    state.session.set_active({ id = 'session-one' })
    state.model.clear_model()
    local original_context = context.snapshot()
    context.get_context().mentioned_files = { '/tmp/attached.lua' }
    context.get_context().selections = {}
    local config_stub = stub(config_file, 'get_opencode_config').returns(Promise.new():reject('config failed'))

    local ok = pcall(function()
      messaging.send_message('hello world'):wait()
    end)

    assert.is_false(ok)
    assert.same({ '/tmp/attached.lua' }, context.get_context().mentioned_files)
    local observation = state.session.active_observation()
    assert.is_false(optimistic.is_sending(observation))
    assert.equals('failed', optimistic.project(observation, {})[1].local_status)
    config_stub:revert()
    context.restore(original_context)
  end)

  it('keeps denied attachments and does not submit the prompt', function()
    local original = context.snapshot()
    local previous_guard = config.values.prompt_guard
    local previous_config = state.current_context_config
    state.context.set_current_context_config({ current_file = { enabled = true } })
    state.session.set_active({ id = 'denied-prompt' })
    context.restore({ mentioned_files = { '/tmp/denied.lua' } })
    local checks, submissions = {}, 0
    config.values.prompt_guard = function(paths)
      checks[#checks + 1] = paths
      return not vim.tbl_contains(paths, '/tmp/denied.lua')
    end
    state.session.active_observation().submit = function()
      submissions = submissions + 1
      return successful_submission()
    end
    local result = messaging.send_message('inspect', { context = { current_file = { enabled = false } } }):wait()
    local remaining = context.snapshot().mentioned_files
    local current_file_enabled = state.current_context_config.current_file.enabled
    state.context.set_current_context_config(previous_config)
    config.values.prompt_guard = previous_guard
    context.restore(original)
    assert.is_false(result)
    assert.is_true(current_file_enabled)
    assert.equals(0, submissions)
    assert.same({ vim.fn.uniq({ '/tmp/denied.lua', vim.fn.resolve('/tmp/denied.lua') }) }, checks)
    assert.same({ '/tmp/denied.lua' }, remaining)
  end)

  it('keeps attachments added for the next prompt when the admission is lost', function()
    local original = context.snapshot()
    state.session.set_active({ id = 'missing-admission' })
    connection.protocol = 'v2'
    context.restore({ mentioned_files = { '/tmp/first.lua' } })
    local admission = Promise.new()
    local submitted
    state.session.active_observation().submit = function(_, params)
      submitted = params
      return admission
    end
    local sending = messaging.send_message('first')
    assert.is_true(vim.wait(1000, function()
      return submitted ~= nil
    end))
    context.ChatContext.add_file('/tmp/next.lua')
    admission:reject('connection lost')
    sending:wait()
    local remaining = context.snapshot().mentioned_files
    context.restore(original)
    assert.equals(vim.uri_from_fname(vim.fn.resolve('/tmp/first.lua')), submitted.files[1].server_uri)
    assert.same({ '/tmp/next.lua' }, remaining)
  end)

  it('decrements user_message_count on error', function()
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })
    state.session.set_user_message_count({})

    local original_context = vim.deepcopy(context.get_context())
    context.get_context().mentioned_files = { '/tmp/attached.lua' }
    context.get_context().selections = {
      {
        file = { path = '/tmp/attached.lua', name = 'attached.lua', extension = 'lua' },
        content = 'selected',
        lines = '1, 2',
      },
    }

    local count_before = state.user_message_count['sess1'] or 0
    local count_during = nil

    local orig = state.session.active_observation().submit
    state.session.active_observation().submit = function()
      count_during = state.user_message_count['sess1']
      return Promise.new():reject('Test error')
    end

    messaging.send_message('hello world'):wait()

    local count_after = state.user_message_count['sess1'] or 0

    assert.equal(0, count_before)
    assert.equal(1, count_during)
    assert.equal(0, count_after)
    assert.is_false(optimistic.is_sending(state.session.active_observation()))
    assert.equals('failed', optimistic.project(state.session.active_observation(), {})[1].local_status)
    assert.same({}, context.get_context().mentioned_files)
    assert.same({}, context.get_context().selections)

    state.session.active_observation().submit = orig
    for key, value in pairs(original_context) do
      context.get_context()[key] = value
    end
  end)

  it('surfaces an unknown V2 wait without consuming it as success', function()
    state.session.set_active({ id = 'sess_v2' })
    connection.protocol = 'v2'
    local observation = state.session.active_observation()
    observation.submit = function()
      return Promise.new():resolve({
        kind = 'accepted',
        input = { id = 'msg-user' },
        completion = Promise.new():reject('admission_unknown'),
      })
    end
    local after_run = stub(messaging, 'after_run')

    local result = messaging.send_message('hello'):wait()

    assert.is_nil(result)
    assert.is_false(optimistic.is_sending(observation))
    assert.equals('unknown', optimistic.project(observation, {})[1].local_status)
    assert.stub(after_run).was_called(1)
    after_run:revert()
  end)

  it('clears attachments before submitting the prompt', function()
    state.context.set_current_context_config({ current_file = { enabled = true } })
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })

    local original_context = vim.deepcopy(context.get_context())
    local original_buf = vim.api.nvim_get_current_buf()
    local current_buf = vim.fn.bufadd(vim.fn.getcwd() .. '/Makefile')
    vim.api.nvim_set_current_buf(current_buf)
    context.get_context().mentioned_files = { '/tmp/attached.lua', '/tmp/pasted_image_123.png' }
    context.get_context().current_file = {
      path = vim.api.nvim_buf_get_name(current_buf),
      name = 'Makefile',
      extension = '',
    }
    context.get_context().selections = {
      {
        file = { path = '/tmp/attached.lua', name = 'attached.lua', extension = 'lua' },
        content = 'selected',
        lines = '1, 2',
      },
    }

    local observed_context
    local original_create_message = state.session.active_observation().submit
    state.session.active_observation().submit = function()
      observed_context = vim.deepcopy(context.get_context())
      return successful_submission()
    end

    messaging.send_message('hello world'):wait()

    assert.same({}, observed_context.mentioned_files)
    assert.same({}, observed_context.selections)
    assert.is_not_nil(observed_context.current_file.sent_at)
    vim.api.nvim_set_current_buf(original_buf)
    assert.same({}, context.get_context().mentioned_files)
    assert.same({}, context.get_context().selections)

    state.session.active_observation().submit = original_create_message
    for key, value in pairs(original_context) do
      context.get_context()[key] = value
    end
  end)

  it('keeps user_message_count nonzero until an accepted submission reaches session idle', function()
    state.session.set_active({ id = 'sess1' })
    state.session.set_user_message_count({})
    local done = Promise.new()
    connection.protocol = 'v2'
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    observation.submit = function()
      return Promise.new():resolve({ kind = 'accepted', input = { id = 'msg-user' }, completion = done })
    end

    local sending = messaging.send_message('hello world')
    assert.is_true(vim.wait(100, function()
      return state.user_message_count.sess1 == 1
    end))
    assert.is_false(sending:is_resolved())
    done:resolve({ kind = 'session_idle', outcome = 'succeeded' })
    assert.equals('session_idle', sending:wait().kind)
    assert.equals(0, state.user_message_count.sess1)

    observation.submit = original_submit
  end)

  it('clears sent attachments from the active context', function()
    state.session.set_active({ id = 'sess1' })

    local original_context = vim.deepcopy(context.get_context())
    local sent_context = {
      current_file = nil,
      cursor_data = nil,
      linter_errors = nil,
      mentioned_files = { '/tmp/attached.lua' },
      mentioned_subagents = {},
      selections = {
        {
          file = { path = '/tmp/attached.lua', name = 'attached.lua', extension = 'lua' },
          content = 'selected',
          lines = '1, 2',
        },
      },
    }
    for key, value in pairs(sent_context) do
      context.get_context()[key] = value
    end

    messaging.after_run('hello')

    assert.same({}, context.get_context().mentioned_files)
    assert.same({}, context.get_context().selections)

    for key, value in pairs(original_context) do
      context.get_context()[key] = value
    end
  end)

  it('preserves a two-argument sent context passed to after_run', function()
    state.session.set_active({ id = 'sess1' })
    local sent_context = {
      mentioned_files = { '/tmp/attached.lua' },
      selections = { { content = 'selected' } },
    }
    messaging.after_run('hello', sent_context)

    assert.same(sent_context, state.last_sent_context)
  end)
end)
