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

local successful_submission = support.successful_submission

describe('opencode.services.messaging', function()
  local connection
  local probe
  local replacements
  local persistence = require('opencode.services.session_tab_persistence')
  local server_job = require('opencode.server_job')
  require('opencode.context.providers').register({
    name = 'probe',
    collect = function(ctx)
      return probe and probe(ctx) or {}
    end,
  })

  local function headless_panel()
    stub(require('opencode.ui.ui'), 'prepare_windows').returns(false)
    local model = require('opencode.services.agent_model')
    stub(model, 'ensure_current_mode').returns(Promise.new():resolve(true))
    stub(model, 'sync_from_server')
    return stub(server_job, 'ensure_server')
  end

  local function saved_tab(project, session_id, directory)
    stub(connection.operations, 'get_current_project').returns(Promise.new():resolve({ id = project }))
    stub(persistence, 'load').returns({
      active_index = 1,
      tabs = { { session_id = session_id, directory = directory } },
    })
  end

  local function detached(observation)
    return { session = observation:read().session, observation = observation, connection = connection }
  end

  before_each(function()
    replacements = assert:snapshot()
    probe = nil
    connection = support.mock_connection()
  end)

  after_each(function()
    replacements:revert()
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
    local submitted_context, submitted_skills
    local origin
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
      origin = connection:observe(first.active_session)
      context.restore(nil)
      state.context.set_current_context_config({ current_file = { enabled = true } })
      state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/Makefile'))
      vim.bo[state.current_code_buf].swapfile = false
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
      local submit = origin.submit
      for _, tab in ipairs({ first, other }) do
        local obs = connection:observe(tab.active_session)
        obs.submit = function(receiver, params, selected, bind, dispatch)
          local admission = submit(receiver, params, selected, bind, dispatch)
          if admission:peek() == false then
            return admission
          end
          submitted_context, submitted_skills = params.context, params.skills
          submissions[#submissions + 1] =
            { receiver:read().session.id, params.text, params.files[1] and params.files[1].name }
          return admission
        end
        obs.activate_skill = function(_, id)
          activations[#activations + 1] = { obs:read().session.id, id }
          return Promise.new():resolve(true)
        end
      end
      open = stub(runtime, 'open').returns(Promise.new():resolve('ok'))
      user_commands = stub(config_file, 'get_user_commands').returns(Promise.new():resolve({}))
    end)

    local function new_session(id, directory)
      local ref = { id = id, location = { directory = directory } }
      connection:observe(ref).submit = origin.submit
      return stub(connection.operations, 'create_session', function(_, location)
        return Promise.new():resolve({ id = id, location = location })
      end)
    end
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

    local function use_panel(opening)
      open:revert()
      stub(persistence, 'restore')
      headless_panel().returns(opening or Promise.new():resolve(connection))
    end

    local function replace_draft()
      assert.equals('ok', require('opencode.commands.handlers.session').actions.open_input_new_session():wait())
    end

    local function pause(call, result)
      local entered = Promise.new()
      call.invokes(function()
        entered:resolve(true)
        return result
      end)
      return entered
    end

    it('ignores a late recent-session lookup after Enter in an explicitly new draft', function()
      use_panel()
      session_tabs.reset()
      state.session.clear_active()
      stub(persistence, 'is_initialized').returns(true)
      local recent, commands = Promise.new(), Promise.new()
      stub(connection.operations, 'list_sessions_project').returns(recent)
      new_session('fresh', vim.fn.getcwd())
      local old = runtime.open()
      assert.stub(connection.operations.list_sessions_project).was_called(1)
      replace_draft()
      user_commands.returns(commands)
      catalog:resolve(skills)
      local fresh = workflow.submit_input_prompt()
      assert.stub(user_commands).was_called(1)
      recent:resolve({ { id = 'target-A', location = { directory = vim.fn.getcwd() }, time = { updated = 1 } } })
      old:wait()
      commands:resolve({})
      assert(fresh:wait())
      assert.equals('fresh', submissions[1][1])
    end)

    for _, stage in ipairs({ 'collect', 'creation', 'rejection' }) do
      it('replacing an empty draft retires its ' .. stage .. ' without restoring old input', function()
        use_panel()
        state.session.clear_active()
        local dir, gate = vim.fn.getcwd(), Promise.new()
        local create = new_session('fresh', dir)
        local removed = stub(connection.operations, 'delete_session', connection.operations.delete_session)
        probe = stub()
        local blocked = stage == 'collect' and probe or create
        local entered = pause(blocked, gate)
        set_input({ 'old draft only' })
        local prompt, restore = require('opencode.ui.input_window').take_input()
        local old = messaging.send_message(prompt, nil, restore)
        assert(entered:wait(500))
        replace_draft()
        if stage == 'rejection' then
          gate:reject('old draft creation failed')
          assert.is_false(old:wait())
          assert.same({ '' }, input_lines())
          return
        end
        blocked.returns(
          Promise.new():resolve(stage == 'collect' and {} or { id = 'fresh', location = { directory = dir } })
        )
        assert(messaging.send_message('new draft only'):wait(500))
        gate:resolve(stage == 'collect' and {} or { id = 'late-old', location = { directory = dir } })
        assert.is_false(old:wait())
        assert.equals('fresh', first.active_session.id)
        assert.same({ { 'fresh', 'new draft only', 'Makefile' } }, submissions)
        assert.same({ '' }, input_lines())
        assert.stub(removed).was_called(stage == 'collect' and 0 or 1)
        if stage == 'creation' then
          assert.equals('late-old', removed.calls[1].vals[2])
        end
      end)
    end

    for _, initial in ipairs({ 'session', 'draft' }) do
      it('gives only post-replacement followers to run_new from ' .. initial, function()
        local gate, creation = Promise.new(), Promise.new()
        use_panel(initial == 'draft' and gate)
        local entered = pause(new_session('fresh', vim.fn.getcwd()), creation)
        if initial == 'session' then
          local old = support.record_submissions(origin, gate)
          messaging.send_message('already posting')
          assert.equals(1, #old)
        else
          state.session.clear_active()
        end
        local replacing = workflow.run_new_session('own first')
        local early = messaging.send_message('old follower')
        gate:resolve(initial == 'draft' and connection or successful_submission():wait())
        assert(entered:wait(500))
        assert.is_nil(first.active_session)
        local late = messaging.send_message('new follower')
        creation:resolve({ id = 'fresh', location = { directory = vim.fn.getcwd() } })
        assert(replacing:wait())
        assert.is_false(early:wait())
        assert(late:wait())
        assert.same({ { 'fresh', 'own first', 'Makefile' }, { 'fresh', 'new follower' } }, submissions)
      end)
    end

    for _, stage in ipairs({ 'collecting', 'looking up a command', 'waiting for admission' }) do
      it('reopens A after replacing a tab that was ' .. stage, function()
        use_panel()
        local gate = Promise.new()
        local posted = stage == 'waiting for admission'
        local sent = support.record_submissions(origin, posted and gate or nil)
        local old
        if stage == 'looking up a command' then
          user_commands.returns(gate)
          old = workflow.run_user_command('probe')
          assert.stub(user_commands).was_called(1)
        else
          probe = stub().returns(posted and {} or gate)
          old = messaging.send_message('old')
          probe.returns({})
        end
        assert.equals(posted and 1 or 0, #sent)
        replace_draft()
        state.session.set_active({ id = 'target-A' })
        local fresh = messaging.send_message('reopened')
        if posted then
          gate:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
          assert(old:wait())
          assert(fresh:wait())
          assert.equals(1, #sent[1].files)
          assert.same({}, sent[2].files)
        else
          assert(fresh:wait(500))
          gate:resolve(stage == 'collecting' and {} or { probe = {} })
          assert.is_false(old:wait())
        end
        assert.equals(posted and 2 or 1, #sent)
        assert.equals('reopened', sent[#sent].text)
      end)
    end

    it('registers the first send before a path mapping can submit the second', function()
      local previous, second, entered = config.server.path_map, nil, false
      config.server.path_map = function(path)
        if not entered then
          entered = true
          second = messaging.send_message('second')
        end
        return path
      end
      local first_send = messaging.send_message('first')
      config.server.path_map = previous
      assert(first_send:wait())
      assert(second:wait())
      assert.equals('first', submissions[1][2])
      assert.equals('second', submissions[2][2])
    end)

    it('releases the next send when evaluating the first options fails', function()
      local second
      local opts = setmetatable({}, {
        __index = function()
          second = messaging.send_message('second')
          error('invalid send options')
        end,
      })
      local ok, err = pcall(function()
        messaging.send_message('first', opts):wait()
      end)
      assert.is_false(ok)
      assert.matches('invalid send options', tostring(err), 1, true)
      assert(second:wait(500))
      assert.same({ { 'target-A', 'second', 'Makefile' } }, submissions)
    end)

    it('retired slash catalog cannot change the fresh draft mode', function()
      use_panel()
      state.session.clear_active()
      user_commands.returns(Promise.new():resolve({ probe = { agent = 'from-old-command' } }))
      local gate = Promise.new()
      local lookup = stub(config_file, 'get_opencode_agents').returns(gate)
      stub(config_file, 'get_opencode_config').returns(Promise.new():resolve({}))
      set_input({ '/probe first' })
      local cmd = workflow.submit_input_prompt()
      assert.stub(lookup).was_called(1)
      replace_draft()
      state.model.set_mode('fresh-choice')
      gate:resolve({ 'from-old-command' })
      local result = cmd:wait()
      assert.equals('fresh-choice', state.current_mode)
      assert.is_false(result)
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
        origin:read().session.location = first.active_session.location
        state.context.set_current_cwd(bound_dir)
        first.bound_directory, first.session_locked = bound_dir, true
        local function collected(ctx)
          return { { text = 'common content' }, { text = ctx.cwd } }
        end
        probe = stub().invokes(collected)
        if command == 'run' or change == 'unchanged' then
          -- Successful sends distinguish the old session's accepted history from the new draft's.
          messaging.send_message('seed'):wait()
          context.add_file(editor_dir .. '/Makefile')
          submissions = {}
        end
        local gate = Promise.new()
        use_panel(gate)
        local creating = new_session('new-target', editor_dir)
        local queued = stage == 'queued'
        local visual = command == 'run_new' and change == 'unchanged'
        local old_buf, excerpt, held_requests
        if visual then
          vim.api.nvim_set_current_win(vim.fn.win_getid(vim.fn.winnr('#')))
          old_buf = vim.api.nvim_get_current_buf()
          vim.api.nvim_set_current_buf(state.current_code_buf)
          vim.cmd('normal! ggVj')
          excerpt = table.concat(vim.api.nvim_buf_get_lines(0, 0, 2, false), '\n')
          if queued then
            context.load()
          end
        end
        local admission, collecting
        if queued then
          admission = Promise.new()
          held_requests = support.record_submissions(origin, admission)
          if visual then
            collecting = Promise.new()
            probe.returns(collecting)
          end
          messaging.send_message('hold')
          probe.invokes(collected)
        end
        probe:clear()
        local running = require('opencode.commands.handlers.workflow').command_defs[command].execute({ 'inspect' })
        local sampled = probe.calls[1].vals[1]
        assert.equals(command == 'run' and 'target-A' or nil, sampled.session_id)
        assert.equals(command == 'run' and bound_dir or editor_dir, sampled.cwd)
        assert.equals('Makefile', vim.fn.fnamemodify(vim.api.nvim_buf_get_name(sampled.buf), ':t'))
        if change == 'switch' then
          session_tabs.activate(other)
        elseif change == 'rebind' then
          state.session.set_active({ id = 'rebound' })
        elseif change == 'reconnect' then
          support.mock_connection()
        elseif change == 'relocate' then
          origin:read().session.location = { directory = editor_dir }
        elseif change == 'chdir' then
          vim.fn.chdir(bound_dir)
        end
        local protected = state.active_session and state.active_session.id
        if queued then
          if collecting then
            assert.equals(0, #held_requests)
            collecting:resolve({})
          end
          admission:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        end
        if not visual or queued then
          state.ui.set_current_code_buf(vim.fn.bufadd(vim.fn.getcwd() .. '/README.md'))
        end
        gate:resolve(connection)
        local result = running:wait()
        if visual then
          vim.cmd('normal! ' .. string.char(27))
          vim.api.nvim_set_current_buf(old_buf)
          vim.api.nvim_set_current_win(win)
        end
        if change == 'chdir' then
          vim.fn.chdir(editor_dir)
        end
        assert.stub(probe).was_called(1)
        if command == 'run_new' and change ~= 'unchanged' then
          assert.is_false(result)
          assert.same({}, submissions)
          assert.equals(protected, state.active_session.id)
          assert.stub(creating).was_not_called()
        elseif command == 'run_new' then
          assert.equals(editor_dir, creating.calls[1].vals[2].directory)
          assert.same({ { 'new-target', 'inspect' } }, submissions)
          local selection = table.remove(submitted_context, 1)
          assert.same({ kind = 'selection', file_name = 'Makefile', range = '1, 2' }, selection.source)
          assert.matches(excerpt, vim.json.decode(selection.text).content, 1, true)
          if queued then
            local held = held_requests[1].context[1]
            assert.same(selection.source, held.source)
            assert.same(vim.json.decode(selection.text), vim.json.decode(held.text))
          end
          assert.same({}, context.get_context().selections)
          assert.same({
            { text = '```\ncommon content\n```', source = { kind = 'provider', file_name = 'probe' } },
            { text = '```\n' .. editor_dir .. '\n```', source = { kind = 'provider', file_name = 'probe' } },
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

    for _, case in ipairs({ 'original', 'edited', 'materialized draft' }) do
      it('rejects a late location change without recording the prompt: ' .. case, function()
        local edit = case == 'edited'
        local session = origin:read().session
        session.location = { directory = vim.fn.getcwd() }
        if case == 'materialized draft' then
          state.session.clear_active()
          stub(runtime, 'create_detached_session', function(_, draft)
            session.location = draft.location
            return Promise.new():resolve(detached(origin))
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
        assert.equals(session.id, state.active_session.id)
        session.location = { directory = session.location.directory .. '/moved' }
        local history = stub(require('opencode.history'), 'write')
        local notify = stub(require('opencode.log'), 'notify')
        gate:resolve({ model = 'test/model' })
        local restored = vim.wait(1000, function()
          if edit then
            return vim.iter(notify.calls):any(function(call)
              return call.vals[1]:find('could not restore', 1, true) ~= nil
            end)
          end
          return input_lines()[1] == 'original'
        end)
        assert.is_true(restored)
        assert.stub(history).was_not_called()
        assert.same({}, submissions)
        assert.same({ edit and 'new draft' or 'original' }, input_lines())
      end)
    end

    for _, boundary in ipairs({ 'guard', 'directory' }) do
      it('restores queued input in its materialized draft after a ' .. boundary .. ' rejection', function()
        state.session.clear_active()
        local dir = vim.fn.getcwd()
        state.context.set_current_cwd(dir)
        local creation = Promise.new()
        new_session('created', dir).returns(creation)
        config.values.prompt_guard = function(paths)
          guard_calls[#guard_calls + 1] = paths
          return boundary ~= 'guard' or #guard_calls == 1
        end

        local sending = messaging.send_message('first')
        if boundary == 'directory' then
          state.context.set_current_cwd(dir .. '/lua')
        end
        set_input({ 'second' })
        workflow.submit_input_prompt():wait()
        creation:resolve({ id = 'created', location = { directory = dir } })
        sending:wait()
        assert.is_true(vim.wait(500, function()
          return input_lines()[1] == 'second'
        end))
        assert.same({ { 'created', 'first', 'Makefile' } }, submissions)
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
      connection:observe(first.active_session).submit = function(_, params, _, _, dispatch)
        assert(dispatch())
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

    for _, rebind in ipairs({ false, true }) do
      local outcome = rebind and 'rejects an external rebind' or 'releases the next prompt at POST'
      it('holds a draft while resolving a keyboard command, then ' .. outcome, function()
        state.session.clear_active()
        user_commands.returns(Promise.new():resolve({ probe = { agent = 'build', model = 'test/model' } }))
        local agents, settings, response = Promise.new(), Promise.new(), Promise.new()
        local lookup = stub(config_file, 'get_opencode_agents').returns(agents)
        local observation = connection:observe({ id = 'created' })
        local calls = {}
        stub(runtime, 'create_detached_session', function(_, draft)
          calls[#calls + 1] = 'create'
          observation:read().session.location = draft.location
          return Promise.new():resolve(detached(observation))
        end)
        observation.submit = function(self, request)
          calls[#calls + 1] = self:read().session.id .. ' prompt: ' .. request.text
          return successful_submission()
        end
        connection.operations.send_command = require('opencode.protocols.v2.operations').send_command
        stub(require('opencode.transport'), 'request', function(_, req)
          if req.path:match('/agent$') then
            calls[#calls + 1] = 'configure'
            return settings
          elseif req.path:match('/command$') then
            calls[#calls + 1] = req.path .. ': ' .. vim.json.decode(req.body).text
            return response
          end
          return Promise.new():resolve({ status = 204, body = '' })
        end)

        set_input({ '/probe first' })
        local command = workflow.submit_input_prompt()
        assert.is_true(vim.wait(500, function()
          return #lookup.calls > 0
        end))
        set_input({ 'second' })
        workflow.submit_input_prompt():wait()
        assert.same({}, calls)
        agents:resolve({ 'build' })
        assert.is_true(vim.wait(500, function()
          return calls[2] == 'configure'
        end))
        if rebind then
          state.session.set_active({ id = 'different' })
        end
        settings:resolve({ status = 204, body = '' })
        if not rebind then
          assert.is_true(vim.wait(500, function()
            return #calls == 4
          end))
          assert.is_false(command:is_resolved())
        end
        response:resolve({ status = 204, body = '' })
        assert.equals(not rebind, command:wait())
        assert.same(
          rebind and { 'create', 'configure' }
            or { 'create', 'configure', '/api/session/created/command: first', 'created prompt: second' },
          calls
        )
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
        local cwd = vim.fn.getcwd()
        local new = change:match('^run_new') ~= nil
        local run = new or change == 'run from subdirectory'
        vim.fn.chdir(invocation)
        session_tabs.setup()
        state.ui.set_windows(nil)
        -- The hidden panel remembers a different file from the window issuing the command.
        state.ui.set_current_code_buf(vim.fn.bufadd(cwd .. '/README.md'))
        vim.api.nvim_win_set_buf(win, vim.fn.bufadd(cwd .. '/Makefile'))
        if change ~= 'missing metadata location' then
          connection:observe({ id = 'target-A' }):read().session.location =
            { directory = change == 'metadata moved' and invocation or directory }
        end
        connection.operations.get_session = function(_, id)
          return Promise.new():resolve({ id = id, location = { directory = directory } })
        end
        local startup = Promise.new()
        headless_panel().returns(startup)
        saved_tab('test-open-target-' .. change, 'target-A', directory)
        catalog:resolve(skills)
        probe = function(ctx)
          local file = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t')
          return { { text = (ctx.session_id or 'unbound') .. '/' .. file } }
        end
        local git_dir, git_tree = vim.env.GIT_DIR, vim.env.GIT_WORK_TREE
        if change == 'non-repository directories' then
          vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = root .. '/.git', root
        end
        if new then
          new_session('fresh', invocation)
          if change == 'run_new during foreground restore' then
            persistence.restore(false)
          end
        end
        local running = run and workflow.run('inspect', { new_session = new })
          or workflow.run_skill('review-probe', 'inspect')
        local followup
        if change == 'restore to subdirectory' then
          local selected = { name = 'review-probe', id = 'from-stale-directory' }
          connection.operations.list_skills = function(_, loc)
            skill_calls = skill_calls + 1
            return Promise.new():resolve({ { name = selected.name, id = loc.directory } })
          end
          followup = workflow.run_skill(selected, 'second')
        end
        local temporary = state.active_session_tab
        if change == 'external-rebind' then
          state.session.set_active({ id = 'target-B' })
        end
        state.ui.set_current_code_buf(vim.fn.bufadd(cwd .. '/README.md'))
        state.jobs.set_server(connection)
        startup:resolve(connection)
        local ok, result = pcall(running.wait, running)
        if followup then
          assert(followup:wait())
        end
        vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = git_dir, git_tree
        vim.fn.chdir(cwd)
        config.ui.restore_tabs_on_startup = previous_restore
        config.server.url = previous_url
        assert.is_true(ok, tostring(result))
        if sends then
          if new then
            assert.equals('fresh', session_tabs.get(temporary).active_session.id)
            assert.is_not_nil(session_tabs.owner_of('target-A'))
          else
            assert.is_nil(session_tabs.get(temporary))
          end
          local label = vim.fn.fnamemodify(cwd .. '/Makefile', ':~')
          if followup then
            assert.same({ { id = directory } }, submitted_skills)
            assert.same({ { 'target-A', 'inspect', label }, { 'target-A', 'second' } }, submissions)
            assert.same({ { cwd .. '/Makefile' }, { cwd .. '/Makefile' } }, guard_calls)
          else
            assert.same({ { new and 'fresh' or 'target-A', 'inspect', label } }, submissions)
            assert.same({ { cwd .. '/Makefile' } }, guard_calls)
          end
          assert.same(
            followup and {}
              or { { text = '```\nunbound/Makefile\n```', source = { kind = 'provider', file_name = 'probe' } } },
            submitted_context
          )
          assert.equals(run and 0 or followup and 2 or 1, skill_calls)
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
        review_comments = { support.review_comment(path, 'target-A', 'old line') },
        selections = { { file = { path = path, name = 'Makefile' }, lines = '1-1', content = 'first selection' } },
      })
      local requests = support.record_submissions(origin, Promise.new():reject('lost admission'))
      local sending = messaging.run_skill('review-probe', '@review-comment-17')
      context.update_review_comment(17, 'version-two')
      context.get_context().selections[1].content = 'updated selection'
      catalog:resolve(skills)
      sending:wait()
      assert.equals('version-one', vim.json.decode(requests[1].context[1].text).comments[1].comment)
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

      it('toggles legacy buffer snapshots and omits unchanged content after an accepted send', function()
        connection.protocol = 'v1'
        state.context.set_current_context_config({ buffer = { enabled = false } })
        local function send()
          messaging.send_message('inspect'):wait()
          return request.context
        end
        assert.is_true(context.toggle_context('buffer'))
        local first = send()
        assert.equals('buffer', first[1].source.kind)
        assert.equals(table.concat(lines, '\n'), first[1].text)
        assert.same({}, send())
        vim.api.nvim_buf_set_lines(buf, 0, 1, false, { 'edited' })
        assert.equals(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'), send()[1].text)
        assert.is_false(context.toggle_context('buffer'))
        assert.same({}, send())
      end)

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
        local reviewed = support.review_comment(path, 'target-A', lines[1])
        reviewed.from = 'previous'
        context.restore({ review_comments = { reviewed, vim.tbl_extend('force', reviewed, { id = 18 }) } })
        local diff = Promise.new()
        local lookup = stub(connection.operations, 'diff_session').returns(diff)
        local restored = 0
        local sending = messaging.send_message('@review-comment-17 @review-comment-18', nil, function()
          restored = restored + 1
        end)
        assert.is_true(vim.wait(1000, function()
          return #lookup.calls > 0
        end))
        context.remove_review_comment(17)
        diff:resolve({})
        assert.is_false(sending:wait())
        assert.is_nil(request)
        assert.equals(1, restored)
        assert.equals(18, context.get_review_comments()[1].id)

        diff = Promise.new()
        lookup.returns(diff)
        local retry = messaging.send_message('@review-comment-18')
        edit_and_leave_file()
        diff:resolve({})
        retry:wait()
        assert.same({ vim.fn.resolve(path) }, guard_calls[2])
        assert.same({}, request.files)
        local comment = vim.json.decode(request.context[1].text)
        assert.equals(1, #comment.comments)
        assert.equals('@review-comment-18', comment.comments[1].reference)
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
        Promise.new():resolve(detached(observation))
      )
    end)

    after_each(function()
      create:revert()
      session_tabs.reset()
    end)

    describe('V1 prompts from a draft input', function()
      local buf, windows
      before_each(function()
        windows = state.windows
        buf = vim.api.nvim_create_buf(false, true)
        state.ui.set_windows({ input_buf = buf })
        connection.protocol = 'v1'
      end)
      after_each(function()
        state.ui.set_windows(windows)
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end)

      it('creates a session on the first prompt when the tab is a draft', function()
        local sent = support.record_submissions(observation)
        local sending = messaging.send_message('hello world')
        publish_metadata()
        sending:wait(1000)
        assert.equals('draft-skill', state.active_session.id)
        assert.equals('hello world', sent[1].text)
        assert.stub(create).was_called(1)
      end)

      it('sends and clears attachments from the active draft context', function()
        local saved = context.snapshot()
        context.restore(nil)
        tab.context_data = context.snapshot()
        local image = '/tmp/pasted_image_draft.png'
        context.get_context().mentioned_files = { image }
        local sent = support.record_submissions(observation)
        local sending = messaging.send_message('inspect screenshot')
        publish_metadata()
        assert.is_table(sending:wait())
        assert.equals(1, #sent[1].files, 'the live draft attachment must reach the request')
        assert.equals(vim.uri_from_fname(vim.fn.resolve(image)), sent[1].files[1].server_uri)
        assert.same({}, context.get_context().mentioned_files)
        assert.same({}, tab.context_data.mentioned_files)
        context.restore(saved)
      end)

      it('does not copy a programmatic prompt into the input when draft creation fails', function()
        state.ui.set_input_content({ 'unfinished' })
        create.returns(Promise.new():reject('create failed'))
        assert.is_false(messaging.send_message('hello world'):wait())
        assert.same({ 'unfinished' }, state.input_content)
      end)

      it('returns false without error when the draft tab is closed during creation', function()
        local creation = Promise.new()
        create.returns(creation)
        local sending = messaging.send_message('hello world')
        session_tabs.remove(tab)
        vim.api.nvim_buf_delete(buf, { force = true })
        creation:resolve(detached(observation))
        assert.is_false(sending:wait())
      end)
    end)

    for _, start in ipairs({ 'new session', 'first connection', 'last tab closed' }) do
      it('keeps later input behind collection and admission across ' .. start, function()
        local new = start ~= 'first connection'
        if start == 'last tab closed' then
          session_tabs.remove(tab)
        elseif new then
          state.session.set_active({ id = 'before-new' })
        else
          connection.operations.list_sessions_project = function()
            return Promise.new():resolve({})
          end
          state.jobs.set_server(nil)
        end
        headless_panel().invokes(function()
          state.jobs.set_server(connection)
          return Promise.new():resolve(connection)
        end)
        stub(persistence, 'restore')
        local collection, admission = Promise.new(), Promise.new()
        local requests = support.record_submissions(observation, admission)
        probe = stub().returns(collection)
        local first = messaging.send_message('first', { new_session = new, focus = 'output' })
        probe.returns({})
        local collecting = messaging.send_message('during collect')
        assert.stub(probe).was_called(2)
        assert.stub(create).was_not_called()
        assert.same({}, requests)
        collection:resolve({})
        publish_metadata()
        assert.is_true(vim.wait(500, function()
          return #requests > 0
        end))
        local admitting = messaging.send_message('during admission')
        local before_admission = #requests
        admission:resolve({ kind = 'accepted', completion = Promise.new():resolve(true) })
        first:wait()
        collecting:wait()
        admitting:wait()
        assert.equals(1, before_admission)
        assert.equals(3, #requests)
        assert.equals('first', requests[1].text)
        assert.equals('during collect', requests[2].text)
        assert.equals('during admission', requests[3].text)
        assert.stub(create).was_called(1)
      end)
    end

    it('keeps draft attachments across a concurrent startup restore, then binds queued prompts in order', function()
      local previous = config.ui.restore_tabs_on_startup
      config.ui.restore_tabs_on_startup = true
      persistence.setup()
      local saved = context.snapshot()
      local path = vim.fn.getcwd() .. '/README.md'
      context.restore({ mentioned_files = { path } })
      stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
      saved_tab('draft-restore-race', 'unrelated', vim.fn.getcwd())
      local sent = support.record_submissions(observation)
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
      config.ui.restore_tabs_on_startup = previous
      context.restore(saved)
      assert.equals('draft-skill', tab.active_session.id)
      assert.equals(2, #sent)
      assert.equals('with attachment', sent[1].text)
      assert.equals('queued', sent[2].text)
      assert.equals(vim.uri_from_fname(path), sent[1].files[1].server_uri)
      assert.same({}, sent[2].files)
    end)

    it('waits for session metadata and retains its subscription through native activation', function()
      local activation = Promise.new()
      local activated
      observation.activate_skill = function(_, id, dispatch)
        assert.is_false(released)
        assert.is_true(dispatch())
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
      assert.is_nil(tab.draft_creation)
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
        assert.is_nil(tab.draft_creation)
      end)
    end

    it('returns false when draft creation fails', function()
      create.returns(Promise.new():reject('create failed'))
      assert.is_false(messaging.run_skill('review'):wait())
      assert.is_nil(state.active_session)
      assert.is_nil(tab.draft_creation)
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

    it('keeps only the server prompt when the command response is lost', function()
      local request = Promise.new()
      connection.operations.send_command = function()
        return request
      end
      local running = messaging.with_command(nil, function(turn)
        return messaging.send_user_command({ command = 'review', arguments = '' }, turn)
      end)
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

  it('does not submit before the active session fact is current', function()
    state.session.set_active({ id = 'sess1' })
    local observation = state.session.active_observation()
    observation._state.session = nil
    observation._state.sync.session = { state = 'loading' }
    local submit = stub(observation, 'submit')
    local changed
    observation.watch = function(_, _, callback)
      changed = callback
      return function() end
    end

    local sending = messaging.send_message('hello world')
    assert.is_false(sending:is_resolved())
    assert.stub(submit).was_not_called()
    observation._state.sync.session = { state = 'error', error = 'metadata unavailable' }
    changed()
    assert.is_false(sending:wait())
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

  it('checks child permissions before requesting the diff for an attached comment', function()
    local original = context.snapshot()
    connection.protocol = 'v2'
    connection.session_facts['readonly-review'] = { parentID = 'parent' }
    state.session.set_active({ id = 'readonly-review', parentID = 'parent' })
    local comment = support.review_comment(vim.fn.getcwd() .. '/Makefile', 'readonly-review', '')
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

  it('preserves order across first mount and keeps later attachments when admission is lost', function()
    local original = context.snapshot()
    session_tabs.reset()
    local a = { id = 'missing-admission' }
    state.session.set_active(a)
    connection.protocol = 'v2'
    context.restore({ mentioned_files = { '/tmp/first.lua' } })
    local admission = Promise.new()
    local requests = support.record_submissions(connection:observe(a), admission)
    local sending = messaging.send_message('first')
    assert.is_true(vim.wait(1000, function()
      return #requests == 1
    end))
    state.session.set_active({ id = 'independent' })
    messaging.send_message('other'):wait(500)
    state.session.set_active(a)
    assert.is_nil(session_tabs.current())
    session_tabs.ensure_current()
    state.session.set_active({ id = 'independent' })
    state.session.set_active(a)
    session_tabs.remove(session_tabs.current())
    session_tabs.ensure_current()
    local second = messaging.send_message('second')
    local before = #requests
    context.ChatContext.add_file('/tmp/next.lua')
    admission:reject('connection lost')
    sending:wait()
    second:wait()
    local remaining = context.snapshot().mentioned_files
    session_tabs.reset()
    context.restore(original)
    assert.equals(1, before)
    assert.equals(2, #requests)
    assert.equals(vim.uri_from_fname(vim.fn.resolve('/tmp/first.lua')), requests[1].files[1].server_uri)
    assert.same({}, requests[2].files)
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
    local history = stub(require('opencode.history'), 'write')

    local result = messaging.send_message('hello'):wait()

    assert.is_nil(result)
    assert.is_false(optimistic.is_sending(observation))
    assert.equals('unknown', optimistic.project(observation, {})[1].local_status)
    assert.stub(history).was_called(1)
    assert.stub(history).was_called_with('hello')
    history:revert()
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

    local observed_context, sent
    local original_create_message = state.session.active_observation().submit
    state.session.active_observation().submit = function(_, params)
      observed_context = vim.deepcopy(context.get_context())
      sent = params
      return successful_submission()
    end

    messaging.send_message('hello world'):wait()

    assert.equals('selection', sent.context[1].source.kind)
    assert.is_true(#sent.files >= 2)
    assert.same({}, observed_context.mentioned_files)
    assert.same({}, observed_context.selections)
    assert.equals(vim.api.nvim_buf_get_name(current_buf), observed_context.current_file.path)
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
end)
