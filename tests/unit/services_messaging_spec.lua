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

  it('denies V2 activation when only the current file trips the context bar guard', function()
    state.session.set_active({ id = 'sess-skill' })
    connection.protocol = 'v2'
    local path = vim.fn.getcwd() .. '/Makefile'
    local saved, previous_guard = context.snapshot(), config.values.prompt_guard
    context.restore({ mentioned_files = {}, current_file = { path = path } })
    local calls = {}
    config.values.prompt_guard = function(paths)
      calls[#calls + 1] = paths
      return not vim.tbl_contains(paths, vim.fn.resolve(path))
    end
    local activations = 0
    connection.operations.list_skills = function()
      return Promise.new():resolve({ { id = 'review', name = 'review' } })
    end
    state.session.active_observation().activate_skill = function()
      activations = activations + 1
      return Promise.new():resolve(true)
    end
    local indicator = require('opencode.ui.prompt_guard_indicator').get_status()
    local activated = messaging.run_skill('review'):wait()
    config.values.prompt_guard = previous_guard
    context.restore(saved)
    assert.is_false(indicator)
    assert.is_false(activated)
    assert.equals(0, activations)
    assert.same({ { vim.fn.resolve(path) }, { vim.fn.resolve(path) } }, calls)
  end)

  it('uses a native attachment for V2 skill selection with user instructions', function()
    state.session.set_active({ id = 'sess-skill' })
    connection.protocol = 'v2'
    connection.operations.list_skills = function()
      return Promise.new():resolve({ { id = 'native-review', name = 'review', content = 'private instructions' } })
    end
    local observation = state.session.active_observation()
    local submitted
    observation.submit = function(_, params)
      submitted = params
      return successful_submission()
    end
    messaging.run_skill('review', 'Review current changes'):wait()
    assert.equals('Review current changes', submitted.text)
    assert.same({ { id = 'native-review' } }, submitted.skills)
  end)

  describe('skill invocation target', function()
    local workflow = require('opencode.commands.handlers.workflow').actions
    local runtime = require('opencode.services.session_runtime')
    local first, other, saved, code_buf, input_buf, win, open, catalog, user_commands, skill_calls, guard_calls, submissions
    local previous_guard, previous_windows, previous_config
    local submitted_context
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
        false,
        { relative = 'editor', row = 0, col = 0, width = 24, height = 1, style = 'minimal' }
      )
      state.ui.set_windows({ input_win = win, input_buf = input_buf })
      vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { '/review-probe inspect' })
      catalog, skill_calls, guard_calls, submissions = Promise.new(), 0, {}, {}
      connection.operations.list_skills = function()
        skill_calls = skill_calls + 1
        return catalog
      end
      config.values.prompt_guard = function(paths)
        guard_calls[#guard_calls + 1] = paths
        return true
      end
      for _, tab in ipairs({ first, other }) do
        connection:observe(tab.active_session).submit = function(obs, params)
          submitted_context = params.context
          submissions[#submissions + 1] = { obs:read().session.id, params.text, params.files[1].name }
          return successful_submission()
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
      catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
      running:wait()
      assert.same({ { 'target-A', 'inspect', 'Makefile' } }, submissions)
      assert.equals(path, context.get_context().current_file.path)
      assert.equals(path, first.context_data.current_file.path)
    end)

    for _, case in ipairs({ 'run', 'run_new', 'run_new after switch' }) do
      it('freezes command editor and binds its request: ' .. case, function()
        local command = case:match('^%S+')
        local name = 'command-probe-' .. case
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
        fresh.submit = function(obs, params)
          submitted_context = params.context
          submissions[#submissions + 1] = { obs:read().session.id, params.text, params.files[1].name }
          return successful_submission()
        end
        local created_in
        local create = stub(runtime, 'create_detached_session').invokes(function(_, draft)
          created_in = draft.location.directory
          return Promise.new():resolve({
            session = { id = 'new-target', location = draft.location },
            observation = fresh,
            connection = connection,
          })
        end)
        local running = require('opencode.commands.handlers.workflow').command_defs[command].execute({ 'inspect' })
        local at_entry = vim.deepcopy(seen)
        if case ~= 'run_new' then
          session_tabs.activate(other)
        end
        state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        gate:resolve(connection)
        local result = running:wait()
        create:revert()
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
        if case == 'run_new after switch' then
          assert.is_false(result)
          assert.same({}, submissions)
          assert.equals('target-B', state.active_session.id)
        elseif command == 'run_new' then
          assert.equals(editor_dir, created_in)
          assert.same({ { 'new-target', 'inspect', 'Makefile' } }, submissions)
          assert.same({
            { text = '```\ncommon content\n```', source = { kind = 'provider', file_name = name } },
            { text = '```\n' .. editor_dir .. '\n```', source = { kind = 'provider', file_name = name } },
          }, submitted_context)
        else
          assert.same({ { 'target-A', 'inspect', 'Makefile' } }, submissions)
          assert.same({}, submitted_context)
        end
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
        catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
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
      local creates = 0
      connection.operations.create_session = function()
        creates = creates + 1
        return Promise.new():resolve({ id = 'unexpected' })
      end
      config.values.prompt_guard = function()
        return false
      end
      vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { '/review-probe' })
      local running = workflow.submit_input_prompt()
      catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
      assert.is_false(running:wait())
      assert.equals(0, creates)
      assert.same({ '/review-probe' }, vim.api.nvim_buf_get_lines(input_buf, 0, -1, false))
    end)

    it('restores slash input when its catalog read fails before dispatch', function()
      local pending = Promise.new()
      user_commands.returns(pending)
      local running = workflow.submit_input_prompt()
      pending:reject('catalog offline')
      local ok, err = pcall(function()
        running:wait()
      end)
      assert.is_false(ok)
      assert.matches('catalog offline', tostring(err))
      assert.same({ '/review-probe inspect' }, vim.api.nvim_buf_get_lines(input_buf, 0, -1, false))
      assert.same({}, submissions)
    end)

    it('restores ordinary input denied by the prompt guard', function()
      config.values.prompt_guard = function()
        return false
      end
      local lines = { 'check', 'the draft' }
      vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, lines)
      workflow.submit_input_prompt():wait()
      assert.is_true(vim.wait(1000, function()
        return vim.deep_equal(vim.api.nvim_buf_get_lines(input_buf, 0, -1, false), lines)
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
      catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
      running:wait()
      assert.equals('inspect', submitted)
      assert.same({ '' }, vim.api.nvim_buf_get_lines(input_buf, 0, -1, false))
    end)

    for _, change in ipairs({ 'none', 'edit', 'park' }) do
      it('keeps the original slash input on failed draft creation: ' .. change, function()
        state.session.set_active(nil)
        connection.operations.create_session = function()
          return Promise.new():reject('create failed')
        end
        local lines = { '/review-probe  inspect', 'this file  ' }
        vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, lines)
        local running = workflow.submit_input_prompt()
        if change == 'edit' then
          vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { 'next prompt' })
        elseif change == 'park' then
          session_tabs.activate(other)
        end
        catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
        assert.is_false(running:wait())
        if change == 'park' then
          assert.same(lines, first.input_content)
          assert.same({}, state.input_content)
        else
          assert.same(
            change == 'edit' and { 'next prompt' } or lines,
            vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)
          )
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
        catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
        assert.is_false(running:wait())
        local warning = notify.calls[#notify.calls]
        notify:revert()
        assert.matches('not sent', warning and warning.vals[1] or '')
        assert.same({ '' }, vim.api.nvim_buf_get_lines(input_buf, 0, -1, false))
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
          vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { '/review-probe' })
        end
        local activated = {}
        for _, tab in ipairs({ first, other }) do
          connection:observe(tab.active_session).activate_skill = function(obs, id)
            activated[#activated + 1] = { obs:read().session.id, id }
            return Promise.new():resolve(true)
          end
        end
        local running = workflow.submit_input_prompt()
        if edit ~= 'remove' then
          session_tabs.activate(other)
          state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        end
        catalog:resolve({ { name = 'review-probe', id = 'A-only' } })
        local ok, result = pcall(function()
          return running:wait()
        end)
        hooks.unregister_hook('before', hook)
        assert.is_true(ok, tostring(result))
        assert.same(edit == 'add' and { { 'target-A', 'inspect', 'Makefile' } } or {}, submissions)
        assert.same(edit == 'remove' and { { 'target-A', 'A-only' } } or {}, activated)
        assert.equals(1, skill_calls)
      end)
    end
    it('dispatches a same-named user command without skill effects', function()
      local pending = Promise.new()
      local user_catalog = { ['review-probe'] = { description = 'user command' } }
      user_commands.returns(pending)
      local show =
        stub(require('opencode.commands.handlers.window').actions, 'open_input').returns(Promise.new():resolve(true))
      local commands = {}
      connection.operations.send_command = function(_, id, _, params)
        commands[#commands + 1] = { id, params.command, params.arguments }
        return Promise.new():resolve(true)
      end
      local running = workflow.submit_input_prompt()
      session_tabs.activate(other)
      user_commands.returns(Promise.new():resolve(user_catalog))
      pending:resolve(user_catalog)
      running:wait()
      show:revert()
      assert.same({ { 'target-B', 'review-probe', 'inspect' } }, commands)
      assert.same({}, submissions)
      assert.same({}, guard_calls)
      assert.equals(0, skill_calls)
    end)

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

    for _, change in ipairs({ 'restore', 'external-rebind', 'cross-directory restore' }) do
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
        local directory = change == 'cross-directory restore' and cwd .. '/lua' or cwd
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
        catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
        local name = 'cold-' .. change
        require('opencode').register_context_provider({
          name = name,
          collect = function(ctx)
            local file = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t')
            return { { text = (ctx.session_id or 'unbound') .. '/' .. file } }
          end,
        })
        local running = workflow.run_skill('review-probe', 'inspect')
        local temporary = state.active_session_tab
        if change == 'external-rebind' then
          state.session.set_active({ id = 'target-B' })
        end
        state.ui.set_current_code_buf(vim.fn.bufadd(cwd .. '/README.md'))
        state.jobs.set_server(connection)
        startup:resolve(connection)
        local ok, result = pcall(function()
          return running:wait()
        end)
        sync:revert()
        mode:revert()
        ui:revert()
        load:revert()
        server:revert()
        config.ui.restore_tabs_on_startup = previous_restore
        config.server.url = previous_url
        config.context.providers[name] = { enabled = false }
        assert.is_true(ok, tostring(result))
        if change == 'restore' then
          assert.is_nil(session_tabs.get(temporary))
          assert.same({ { 'target-A', 'inspect', 'Makefile' } }, submissions)
          assert.same(
            { { text = '```\nunbound/Makefile\n```', source = { kind = 'provider', file_name = name } } },
            submitted_context
          )
          assert.equals(1, skill_calls)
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
      vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { '/review-probe' })
      local activations = {}
      for _, tab in ipairs({ first, other }) do
        connection:observe(tab.active_session).activate_skill = function(_, id)
          activations[#activations + 1] = id
          return Promise.new():resolve(true)
        end
      end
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
        review_comments = {
          {
            id = 17,
            file = path,
            session_id = 'target-A',
            side = 'after',
            start_line = 1,
            end_line = 1,
            anchor_side_line = 1,
            context_before = {},
            context_after = {},
            code = 'old line',
            comment = 'version-one',
          },
        },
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
      catalog:resolve({ { name = 'review-probe', id = 'selected-skill' } })
      sending:wait()
      assert.equals('version-one', vim.json.decode(submitted.context[1].text).comments[1].comment)
      assert.equals('version-two', context.get_review_comments()[1].comment)
      assert.equals('updated selection', context.get_context().selections[1].content)
    end)
  end)

  describe('actions in draft sessions', function()
    local create
    local observation
    local ready
    local released
    local tab

    before_each(function()
      session_tabs.reset()
      state.session.set_active(nil)
      tab = session_tabs.ensure_current()
      connection.protocol = 'v2'
      observation = connection:observe({ id = 'draft-skill' })
      observation._state.sync.session.state = 'unread'
      released = false
      ready = nil
      observation.watch = function(_, _, changed)
        ready = function()
          observation._state.sync.session.state = 'current'
          changed(observation)
        end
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
      assert.is_true(vim.wait(1000, function()
        return ready ~= nil
      end))
      ready()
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
        assert.is_true(vim.wait(1000, function()
          return ready ~= nil
        end))
        ready()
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
        assert.is_true(vim.wait(1000, function()
          return ready ~= nil
        end))
        ready()
        local ok, err = pcall(function()
          running:wait()
        end)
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
      assert.is_true(vim.wait(1000, function()
        return ready ~= nil
      end))
      session_tabs.remove(tab)
      assert.is_false(running:wait())
      assert.is_true(released)
      assert.stub(activate).was_not_called()
      activate:revert()
    end)

    it('executes a user-defined command from a draft through its command handler', function()
      connection.protocol = 'v2'
      local window = require('opencode.commands.handlers.window')
      local open = stub(window.actions, 'open_input').returns(Promise.new():resolve(true))
      local catalog = stub(config_file, 'get_user_commands').returns(Promise.new():resolve({ review = {} }))
      local request = Promise.new()
      local sent
      connection.operations.send_command = function(_, session_id, _, input)
        assert.is_false(released)
        sent = { session_id = session_id, input = input }
        return request
      end
      local running = require('opencode.commands.handlers.workflow').actions.run_user_command('review', { 'changes' })
      assert.is_true(vim.wait(1000, function()
        return ready ~= nil
      end))
      ready()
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

    it('keeps only the server prompt when the command response is lost', function()
      local request = Promise.new()
      connection.operations.send_command = function()
        return request
      end
      local running = messaging.send_user_command({ command = 'review', arguments = '' })
      assert.is_true(vim.wait(1000, function()
        return ready ~= nil
      end))
      ready()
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
      local ok, err = pcall(function()
        running:wait()
      end)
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
      assert.is_true(vim.wait(1000, function()
        return ready ~= nil
      end))
      ready()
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

    assert.equals(vim.uri_from_fname(image_path), submitted.files[1].server_uri)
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

  it('uses explicit provider policy only for that submission without replacing the bound tab policy', function()
    state.session.set_active({ id = 'bound-policy' })
    local name = 'policy-scope-probe'
    local policy = { providers = { [name] = { value = 'tab' } } }
    local original = state.current_context_config
    state.context.set_current_context_config(vim.deepcopy(policy))
    local observations = {}
    require('opencode').register_context_provider({
      name = name,
      collect = function(ctx, opts)
        observations[#observations + 1] = { ctx.session_id, opts.value }
        return {}
      end,
    })
    state.session.active_observation().submit = function()
      return successful_submission()
    end
    messaging.send_message('explicit', { context = { providers = { [name] = { value = 'once' } } } }):wait()
    messaging.send_message('ordinary'):wait()
    local after = state.current_context_config
    config.context.providers[name] = { enabled = false }
    state.context.set_current_context_config(original)
    assert.same(policy, after)
    assert.same({ { 'bound-policy', 'once' }, { 'bound-policy', 'tab' } }, observations)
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

  it('keeps an in-flight send bound to its original tab and session', function()
    local original_context = context.snapshot()
    session_tabs.reset()
    local first = session_tabs.ensure_current()
    state.session.set_active({ id = 'session-one' })
    state.model.clear_model()
    state.model.set_mode('mode-one')
    local sent_file = '/tmp/sent-before-switch.png'
    local added_file = '/tmp/added-before-switch.png'
    context.get_context().mentioned_files = { sent_file }
    context.get_context().mentioned_subagents = {}
    context.get_context().selections = {}
    context.get_context().review_comments = {}
    context.get_context().current_file = nil
    local second = session_tabs.create({ id = 'session-two' })
    second.current_mode = 'mode-two'

    local config_promise = Promise.new()
    local config_requested = false
    local config_stub = stub(config_file, 'get_opencode_config').invokes(function()
      config_requested = true
      return config_promise
    end)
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

    local send = messaging.send_message('hello world')
    assert.is_true(vim.wait(1000, function()
      return config_requested
    end))
    context.get_context().mentioned_files = { sent_file, added_file }
    session_tabs.set_context(context.snapshot())
    session_tabs.activate(second)
    context.restore(session_tabs.get_context())
    config_promise:resolve({ model = 'test/model' })
    send:wait()

    assert.equals('session-one', sent_session)
    assert.equals('mode-one', sent_params.agent)
    assert.equals(vim.uri_from_fname(sent_file), sent_params.files[1].server_uri)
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
    context.restore(original_context)
  end)

  it('keeps the original buffer when message defaults wait', function()
    local base_context = require('opencode.context.base_context')
    local original_get_current_buf = base_context.get_current_buf
    local original_context = context.snapshot()
    local original_model = state.current_model
    local a_path = vim.fn.tempname() .. '.lua'
    local b_path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'from A' }, a_path)
    vim.fn.writefile({ 'from B' }, b_path)
    local a_buf = vim.fn.bufadd(a_path)
    local b_buf = vim.fn.bufadd(b_path)
    vim.fn.bufload(a_buf)
    vim.fn.bufload(b_buf)
    local target_buf = a_buf
    local target_win = vim.api.nvim_get_current_win()
    base_context.get_current_buf = function()
      return target_buf, target_win
    end
    context.get_context().mentioned_files = {}
    context.get_context().selections = {}
    context.get_context().review_comments = {}
    context.get_context().current_file = nil
    state.model.clear_model()
    state.session.set_active({ id = 'session-buffer-freeze' })

    local defaults = Promise.new()
    local requested = false
    local config_stub = stub(config_file, 'get_opencode_config').invokes(function()
      requested = true
      return defaults
    end)
    local submitted
    local observation = state.session.active_observation()
    local original_submit = observation.submit
    observation.submit = function(_, params)
      submitted = params
      return successful_submission()
    end

    local sending = messaging.send_message('hello', { context = { buffer = { enabled = true } } })
    assert.is_true(vim.wait(1000, function()
      return requested
    end))
    target_buf = b_buf
    vim.api.nvim_buf_set_lines(a_buf, 0, -1, false, { 'changed A' })
    vim.api.nvim_buf_delete(a_buf, { force = true })
    defaults:resolve({ model = 'provider/model' })
    sending:wait()

    assert.equals('from A', submitted.context[1].text)

    observation.submit = original_submit
    config_stub:revert()
    base_context.get_current_buf = original_get_current_buf
    context.restore(original_context)
    state.model.set_model(original_model)
    vim.api.nvim_buf_delete(b_buf, { force = true })
  end)

  it('toggles legacy buffer snapshots and omits unchanged content after an accepted send', function()
    local saved_context, saved_config, saved_buf =
      context.snapshot(), state.current_context_config, state.current_code_buf
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'first' }, path)
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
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

  it('uses the editor contents and path label from skill invocation while the catalog waits', function()
    local cwd = vim.fn.getcwd()
    local original = context.snapshot()
    local code_buf = state.current_code_buf
    local original_config = state.current_context_config
    local original_guard = config.values.prompt_guard
    local buf = vim.fn.bufadd(cwd .. '/Makefile')
    vim.fn.bufload(buf)
    local first_line = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    local body = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    state.ui.set_current_code_buf(buf)
    state.context.set_current_context_config({ buffer = { enabled = true }, current_file = { enabled = true } })
    context.restore(nil)
    connection.protocol = 'v2'
    state.session.set_active({ id = 'skill-freeze' })
    local catalog = Promise.new()
    local listed = false
    connection.operations.list_skills = function()
      listed = true
      return catalog
    end
    local checks = {}
    config.values.prompt_guard = function(paths)
      checks[#checks + 1] = paths
      return true
    end
    local submitted
    state.session.active_observation().submit = function(_, params)
      submitted = params
      return successful_submission()
    end
    local sending = messaging.run_skill('review', 'review this file')
    assert.is_true(listed)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'changed while waiting' })
    state.ui.set_current_code_buf(vim.api.nvim_get_current_buf())
    vim.cmd.lcd(vim.fn.fnamemodify(cwd, ':h'))
    catalog:resolve({ { id = 'skill-1', name = 'review' } })
    sending:wait()
    vim.cmd.lcd(cwd)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { first_line })
    state.ui.set_current_code_buf(code_buf)
    state.context.set_current_context_config(original_config)
    context.restore(original)
    config.values.prompt_guard = original_guard
    assert.same({ { vim.fn.resolve(cwd .. '/Makefile') } }, checks)
    assert.equals('Makefile', submitted.files[1].name)
    assert.equals(body, submitted.context[1].text)
    assert.same({ { id = 'skill-1' } }, submitted.skills)
  end)

  it('checks child permissions before requesting the diff for an attached comment', function()
    local original = context.snapshot()
    connection.protocol = 'v2'
    connection.session_facts['readonly-review'] = { parentID = 'parent' }
    state.session.set_active({ id = 'readonly-review', parentID = 'parent' })
    context.get_context().review_comments = {
      {
        id = 1,
        file = vim.fn.getcwd() .. '/Makefile',
        session_id = 'readonly-review',
        from = 'turn',
        start_line = 1,
        end_line = 1,
        code = '',
        comment = 'review',
        side = 'after',
        context_before = {},
        context_after = {},
        anchor_side_line = 1,
      },
    }
    local calls = 0
    connection.operations.diff_session = function()
      calls = calls + 1
      return Promise.new():resolve({})
    end
    local result = messaging.send_message('@review-comment-1'):wait()
    context.restore(original)
    assert.is_false(result)
    assert.equals(0, calls)
  end)

  it('retains the guarded file label and reviewed text while a diff is outstanding', function()
    local cwd = vim.fn.getcwd()
    local path = cwd .. '/Makefile'
    local buf = vim.fn.bufadd(path)
    vim.fn.bufload(buf)
    local first = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1]
    local previous_buf = state.current_code_buf
    local previous_guard = config.values.prompt_guard
    local previous = context.snapshot()
    local previous_config = state.current_context_config
    state.ui.set_current_code_buf(buf)
    connection.protocol = 'v2'
    state.session.set_active({ id = 'waiting-for-diff' })
    context.restore({
      review_comments = {
        {
          id = 17,
          session_id = 'waiting-for-diff',
          from = 'previous',
          file = path,
          side = 'after',
          start_line = 1,
          end_line = 1,
          anchor_side_line = 1,
          code = first,
          comment = 'review this line',
          context_before = {},
          context_after = {},
        },
      },
    })
    local checks = {}
    config.values.prompt_guard = function(paths)
      checks[#checks + 1] = paths
      return true
    end
    local diff = Promise.new()
    local requested = false
    connection.operations.diff_session = function()
      requested = true
      return diff
    end
    local submitted
    state.session.active_observation().submit = function(_, params)
      submitted = params
      return successful_submission()
    end
    local sending = messaging.send_message('@review-comment-17', { context = { current_file = { enabled = true } } })
    local waiting = vim.wait(1000, function()
      return requested
    end)
    vim.cmd.lcd(vim.fn.fnamemodify(cwd, ':h'))
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'edited during diff' })
    diff:resolve({})
    sending:wait()
    vim.cmd.lcd(cwd)
    vim.api.nvim_buf_set_lines(buf, 0, 1, false, { first })
    state.ui.set_current_code_buf(previous_buf)
    state.context.set_current_context_config(previous_config)
    config.values.prompt_guard = previous_guard
    context.restore(previous)
    assert.is_true(waiting)
    assert.same({ { vim.fn.resolve(path) } }, checks)
    assert.same({}, submitted.files)
    local comment = vim.json.decode(submitted.context[1].text)
    assert.equals('Makefile', comment.file)
    assert.equals(first, comment.comments[1].code)
    assert.is_nil(comment.comments[1].current)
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
    assert.same({ { '/tmp/denied.lua' } }, checks)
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
    assert.equals(vim.uri_from_fname('/tmp/first.lua'), submitted.files[1].server_uri)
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
    state.ui.set_windows({ mock = 'windows' })
    state.session.set_active({ id = 'sess1' })

    local original_context = vim.deepcopy(context.get_context())
    context.get_context().mentioned_files = { '/tmp/attached.lua', '/tmp/pasted_image_123.png' }
    context.get_context().current_file = {
      path = '/tmp/current.lua',
      name = 'current.lua',
      extension = 'lua',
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

  it('updates the visible provider preview at admission while completion is still pending', function()
    connection.protocol = 'v2'
    local win = vim.api.nvim_get_current_win()
    local windows = state.windows
    local tab = session_tabs.create({ id = 'admission-preview' })
    session_tabs.activate(tab)
    state.ui.set_windows({ input_win = win })
    require('opencode.ui.context_bar').setup()
    require('opencode').register_context_provider({
      name = 'admission',
      collect = function()
        return { { text = 'report' } }
      end,
    })
    local ack, completion = Promise.new(), Promise.new()
    local requests = {}
    connection:observe(tab.active_session).submit = function(_, params)
      requests[#requests + 1] = params
      return #requests == 1 and ack or successful_submission()
    end
    local first = messaging.send_message('first')
    local function shows(status)
      return vim.wo[win].winbar:find('admission: admission (' .. status .. ')', 1, true) ~= nil
    end
    assert.is_true(vim.wait(500, function()
      return #requests == 1 and shows('send')
    end))
    ack:resolve({ kind = 'accepted', input_id = 'confirmed', completion = completion })
    local updated = vim.wait(500, function()
      return shows('unchanged')
    end)
    local picker_view
    for _, item in
      ipairs(require('opencode.ui.completion.context').get_source().complete({ trigger_char = '#' }):wait())
    do
      if item.label == 'admission' then
        picker_view = item.documentation
      end
    end
    messaging.send_message('second'):wait()
    local pending = not first:is_resolved()
    completion:resolve({ kind = 'session_idle' })
    first:wait()
    config.context.providers.admission = { enabled = false }
    session_tabs.reset()
    state.ui.set_windows(windows)
    assert.is_true(updated)
    assert.is_true(pending)
    assert.matches('unchanged', picker_view)
    assert.equals('```\nreport\n```', requests[1].context[1].text)
    assert.same({}, requests[2].context)
  end)
end)
