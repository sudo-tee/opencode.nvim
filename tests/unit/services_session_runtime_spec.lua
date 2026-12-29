local loaded = rawget(_G, '__opencode_service_spec_loaded') or {}
_G.__opencode_service_spec_loaded = loaded
if loaded.services_session_runtime_spec then
  return
end
loaded.services_session_runtime_spec = true

local session_runtime = require('opencode.services.session_runtime')
local messaging = require('opencode.services.messaging')
local agent_model = require('opencode.services.agent_model')
local config_file = require('opencode.config_file')
local config = require('opencode.config')
local state = require('opencode.state')
local store = require('opencode.state.store')
local ui = require('opencode.ui.ui')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local assert = require('luassert')
local flush = require('opencode.ui.renderer.flush')
local support = require('tests.unit.services_spec_support')

describe('opencode.services.session_runtime', function()
  local original
  local original_restore_tabs_on_startup

  local function set_session_fact(session_id, parent_id)
    local connection = state.opencode_server
    connection.session_facts[session_id] = { id = session_id, parentID = parent_id }
    connection.observations[session_id] = nil
  end

  before_each(function()
    original = support.snapshot_state()
    -- Tabs are not part of the snapshot; leftovers from earlier specs would
    -- otherwise be bound to the sessions these tests activate.
    state.session_tabs.reset()
    -- Keep open() away from snapshots in the real stdpath('state').
    original_restore_tabs_on_startup = config.ui.restore_tabs_on_startup
    config.ui.restore_tabs_on_startup = false

    vim.fn.executable = function(_)
      return 1
    end
    vim.system = function(_cmd, _opts)
      return {
        wait = function()
          return { stdout = 'opencode 0.6.3' }
        end,
      }
    end
    vim.schedule = function(fn)
      fn()
    end

    stub(ui, 'create_windows').returns({
      mock = 'windows',
      input_buf = 1,
      output_buf = 2,
      input_win = 3,
      output_win = 4,
    })
    stub(ui, 'clear_output')
    stub(ui, 'render_output')
    stub(ui, 'focus_input')
    stub(ui, 'focus_output')
    stub(ui, 'is_output_empty').returns(true)
    support.mock_connection()
  end)

  after_each(function()
    support.restore_state(original)
    config.ui.restore_tabs_on_startup = original_restore_tabs_on_startup

    for _, fn in ipairs({
      'create_windows',
      'clear_output',
      'render_output',
      'focus_input',
      'focus_output',
      'is_output_empty',
    }) do
      if ui[fn] and ui[fn].revert then
        ui[fn]:revert()
      end
    end
  end)

  describe('is_session_or_ancestor_deleted', function()
    local root = { id = 'root', parentID = nil }
    local child = { id = 'child', parentID = 'root' }
    local grandchild = { id = 'grandchild', parentID = 'child' }
    local unrelated = { id = 'unrelated', parentID = nil }
    local all_sessions = { root, child, grandchild, unrelated }

    it('returns true when the session itself is in the delete set', function()
      assert.is_true(session_runtime.is_session_or_ancestor_deleted('child', { child = true }, all_sessions))
    end)

    it('returns true when the direct parent is in the delete set', function()
      assert.is_true(session_runtime.is_session_or_ancestor_deleted('child', { root = true }, all_sessions))
    end)

    it('returns true when a grandparent is in the delete set', function()
      assert.is_true(session_runtime.is_session_or_ancestor_deleted('grandchild', { root = true }, all_sessions))
    end)

    it('returns false when an unrelated session is deleted', function()
      assert.is_false(session_runtime.is_session_or_ancestor_deleted('child', { unrelated = true }, all_sessions))
    end)

    it('returns false when only a sibling is deleted', function()
      local sibling = { id = 'sibling', parentID = 'root' }
      assert.is_false(
        session_runtime.is_session_or_ancestor_deleted(
          'child',
          { sibling = true },
          { root, child, sibling, grandchild }
        )
      )
    end)

    it('returns false for a root session when an unrelated root is deleted', function()
      assert.is_false(session_runtime.is_session_or_ancestor_deleted('root', { unrelated = true }, all_sessions))
    end)

    it('returns true for root session when root itself is deleted', function()
      assert.is_true(session_runtime.is_session_or_ancestor_deleted('root', { root = true }, all_sessions))
    end)
  end)

  describe('create_new_session defaults', function()
    for _, override in ipairs({ false, true }) do
      it(
        'validates a restored child agent before creating an independent root, model override: ' .. tostring(override),
        function()
          local connection = state.opencode_server
          connection.protocol = 'v2'
          local directory = vim.fn.getcwd()
          state.context.set_current_cwd(directory)
          connection.session_facts.child = { parentID = 'parent' }
          state.session.set_active({ id = 'child', location = { directory = directory } })
          local observed = state.session.active_observation():read()
          observed.entry_order = { 'old-reply' }
          observed.entries_by_id['old-reply'] = {
            id = 'old-reply',
            kind = 'assistant',
            agent = 'hidden-child',
            model = { providerID = 'provider', modelID = 'child' },
          }
          agent_model.initialize_current_model({ restore_from_messages = true }):wait()
          assert.equals('hidden-child', state.current_mode)
          state.model.set_variant('child-variant')
          state.model.set_mode_model_map(override and { build = 'custom/preferred' } or {})
          local locations = {}
          connection.operations.list_primary_agents = function(_, location)
            locations[#locations + 1] = location.directory
            return Promise.new():resolve({ 'build' })
          end
          connection.operations.get_config = function()
            return Promise.new()
              :resolve({ model = 'provider/global', agent = { build = { model = 'provider/build' } } })
          end
          local selected
          connection.operations.create_session = function(_, _, _, _, _, choices)
            selected = choices
            return Promise.new():resolve({ id = 'independent-root' })
          end
          session_runtime.create_new_session('independent-root'):wait()
          local model = override and 'custom/preferred' or 'provider/build'
          assert.same({ directory }, locations)
          assert.same({ mode = 'build', model = model, variant = state.model.saved_variant(model) }, selected)
          assert.equals('build', state.current_mode)
          assert.equals(model, state.current_model)
        end
      )
    end

    for _, source in ipairs({ 'session', 'config', 'options' }) do
      it('sends V1 quick chat with the ' .. source .. ' selection', function()
        local connection = state.opencode_server
        connection.protocol = 'v1'
        state.model.clear()
        state.model.set_mode_model_map({})
        connection.operations.list_primary_agents = function()
          return Promise.new():resolve({ 'build' })
        end
        connection.operations.get_config = function()
          return Promise.new():resolve({ model = 'provider/global', agent = { build = { model = 'provider/build' } } })
        end
        local quick = config.values.quick_chat
        local old_agent, old_model = quick.default_agent, quick.default_model
        quick.default_agent = source ~= 'session' and 'configured' or nil
        quick.default_model = source ~= 'session' and 'provider/configured' or nil
        local created, request
        connection.operations.create_session = function(_, _, _, _, _, choices)
          created = choices
          return Promise.new():resolve({ id = 'detached-chat' })
        end
        connection:observe({ id = 'detached-chat' }).request_reply = function(_, params)
          request = params
          return { stop = function() end, promise = Promise.new():reject('finished recording quick chat request') }
        end
        require('opencode.quick_chat')
          .quick_chat('inspect', source == 'options' and { agent = 'explicit', model = 'provider/explicit' } or {})
          :wait()
        quick.default_agent, quick.default_model = old_agent, old_model
        assert.same(
          { mode = 'build', model = 'provider/build', variant = state.model.saved_variant('provider/build') },
          created
        )
        local expected = ({ session = 'build', config = 'configured', options = 'explicit' })[source]
        assert.equals(expected, request.agent)
        assert.same({ providerID = 'provider', modelID = expected }, request.model)
      end)
    end

    for _, explicit in ipairs({ false, true }) do
      it('passes neutral selections at creation, explicit options: ' .. tostring(explicit), function()
        local connection = state.opencode_server
        connection.protocol = 'v2'
        state.model.clear()
        state.model.set_mode_model_map({})
        local previous_mode = config.default_mode
        config.default_mode = 'orchestrator'
        connection.operations.list_primary_agents = function()
          return Promise.new():resolve({ 'orchestrator' })
        end
        connection.operations.get_config = function()
          return Promise.new():resolve({
            model = 'opencode/gemini-4-argon',
            agent = { orchestrator = { model = 'opencode-go/glm-5.3-flash' } },
          })
        end
        local request, selection
        connection.operations.create_session = function(_, _, input, _, _, selected)
          request = input
          selection = selected
          return Promise.new():resolve({
            id = 'new-session',
            model = input.model or { providerID = 'opencode-go', id = 'glm-5.3-flash' },
          })
        end
        local input = explicit
            and {
              title = 'Explicit',
              agent = 'other',
              model = { providerID = 'custom', id = 'chosen', variant = 'high' },
            }
          or 'Default'
        local ok, err = pcall(function()
          local session = session_runtime.create_new_session(input):wait()
          assert.same(explicit and input or { title = 'Default' }, request)
          assert.same({ mode = 'orchestrator', model = 'opencode-go/glm-5.3-flash' }, selection)
          state.session.set_active(session)
          connection.operations.get_session = function()
            return Promise.new():resolve(session)
          end
          agent_model.sync_from_server():wait()
          assert.equals(explicit and 'custom/chosen' or 'opencode-go/glm-5.3-flash', state.current_model)
        end)
        config.default_mode = previous_mode
        assert.is_true(ok, tostring(err))
      end)
    end

    it('keeps V1 creation requests unchanged', function()
      local request
      state.opencode_server.operations.create_session = function(_, _, input)
        request = input
        return Promise.new():resolve({ id = 'v1-session' })
      end
      assert.equals('v1-session', session_runtime.create_new_session('Legacy'):wait().id)
      assert.same({ title = 'Legacy' }, request)
    end)
  end)

  describe('open', function()
    it('restores persisted tabs before mounting windows when restoration completes immediately', function()
      local persistence = require('opencode.services.session_tab_persistence')
      local order = {}
      local restore = stub(persistence, 'restore').invokes(function(background)
        assert.is_false(background)
        table.insert(order, 'restore')
        return Promise.new():resolve(nil)
      end)
      local prepare = stub(ui, 'prepare_windows').invokes(function()
        table.insert(order, 'windows')
        return false
      end)
      local ok, err = pcall(function()
        session_runtime.open({ new_session = false }):wait()
        assert.same({ 'restore', 'windows' }, order)
      end)
      restore:revert()
      prepare:revert()
      assert.is_true(ok, tostring(err))
    end)

    it('mounts the loading panel without waiting for tab restoration', function()
      local persistence = require('opencode.services.session_tab_persistence')
      local restoring = Promise.new()
      local restore = stub(persistence, 'restore').returns(restoring)
      local prepare = stub(ui, 'prepare_windows').returns(true)
      local opening = session_runtime.open({ new_session = false })
      local ok, err = pcall(function()
        assert.stub(prepare).was_called(1)
        assert.is_true(state.is_opening)
        assert.is_false(opening:is_resolved())
        restoring:resolve(nil)
        opening:wait()
        assert.stub(prepare).was_called(1)
        assert.is_false(state.is_opening)
      end)
      restore:revert()
      prepare:revert()
      assert.is_true(ok, tostring(err))
    end)

    for _, visible in ipairs({ true, false }) do
      it(
        'keeps the loading panel ' .. (visible and 'open' or 'closed') .. ' when the active tab is restored',
        function()
          local persistence = require('opencode.services.session_tab_persistence')
          local restoring = Promise.new()
          local before_switch
          local restore = stub(persistence, 'restore').invokes(function(_, callback)
            before_switch = callback
            return restoring
          end)
          local prepare = stub(ui, 'prepare_windows').returns(true)
          local is_visible = stub(state.ui, 'is_visible').returns(visible)
          local prepare_switch = stub(ui, 'prepare_session_tab_switch')
          local hide = stub(ui, 'hide_visible_windows')
          local inspect = stub(state.ui, 'inspect_hidden_buffers').returns(nil)
          local opening = session_runtime.open({ new_session = false })
          local ok, err = pcall(function()
            assert.stub(prepare).was_called(1)
            before_switch(true)
            state.session_tabs.activate(state.session_tabs.create({ id = 'restored' }))
            restoring:resolve(nil)
            opening:wait()
            assert.stub(prepare).was_called(visible and 2 or 1)
            assert.is_false(state.is_opening)
          end)
          inspect:revert()
          hide:revert()
          prepare_switch:revert()
          is_visible:revert()
          restore:revert()
          prepare:revert()
          assert.is_true(ok, tostring(err))
        end
      )
    end

    it('mounts windows before server startup when there is nothing to restore', function()
      local server_job = require('opencode.server_job')
      local connection = state.opencode_server
      local starting = Promise.new()
      local ensure = stub(server_job, 'ensure_server').returns(starting)
      local prepare = stub(ui, 'prepare_windows').returns(false)
      local opening = session_runtime.open({ new_session = false })
      local mounted = #prepare.calls
      starting:resolve(connection)
      local ok, err = pcall(function()
        opening:wait()
      end)
      ensure:revert()
      prepare:revert()
      assert.equals(1, mounted)
      assert.is_true(ok, tostring(err))
    end)

    it("creates windows if they don't exist", function()
      state.ui.set_windows(nil)
      session_runtime.open({ new_session = false, focus = 'input' }):wait()
      assert.truthy(state.windows)
      assert.same({
        mock = 'windows',
        input_buf = 1,
        output_buf = 2,
        input_win = 3,
        output_win = 4,
      }, state.windows)
    end)

    for _, case in ipairs({
      { action = 'reuse_visible', created = false, restore_position = false },
      { action = 'restore_hidden', restored = true, created = false, restore_position = true },
      { action = 'restore_hidden', restored = false, created = true, restore_position = true },
      { action = 'create_fresh', created = true, restore_position = true },
    }) do
      it('prepares ' .. case.action .. ' windows with restore result ' .. tostring(case.restored), function()
        state.context.set_current_cwd(vim.fn.getcwd())
        state.session.set_active({ id = 'existing-session' })
        state.ui.clear_display_route()
        local restore = stub(ui, 'restore_hidden_windows').returns(case.restored)
        local clear_hidden = stub(state.ui, 'clear_hidden_window_state')
        local guard = stub(session_runtime, 'is_prompting_allowed').returns(true)
        local ok, err = pcall(function()
          session_runtime.open({ focus = 'input', start_insert = true, open_action = case.action }):wait()
          assert.stub(ui.create_windows).was_called(case.created and 1 or 0)
          assert.stub(restore).was_called(case.action == 'restore_hidden' and 1 or 0)
          assert.stub(clear_hidden).was_called(case.restored == false and 1 or 0)
          assert.stub(guard).was_called(case.restore_position and 1 or 0)
          assert.stub(ui.focus_input).was_called_with({
            restore_position = case.restore_position,
            start_insert = true,
          })
          assert.stub(ui.render_output).was_called(case.created and 1 or 0)
          assert.is_false(state.is_opening)
        end)
        restore:revert()
        clear_hidden:revert()
        guard:revert()
        assert.is_true(ok, tostring(err))
      end)
    end

    it('clears the opening flag when window preparation fails', function()
      ui.create_windows:revert()
      stub(ui, 'create_windows').invokes(function()
        error('window creation failed')
      end)
      local ok, err = pcall(function()
        session_runtime.open({ open_action = 'create_fresh' }):wait()
      end)
      assert.is_false(ok)
      assert.is_truthy(tostring(err):find('window creation failed', 1, true))
      assert.is_false(state.is_opening)
    end)

    for _, rejects in ipairs({ true, false }) do
      it('clears the opening flag when server startup ' .. (rejects and 'rejects' or 'returns nil'), function()
        local server_job = require('opencode.server_job')
        local ensure = stub(server_job, 'ensure_server').invokes(function()
          if rejects then
            return Promise.new():reject('startup failed')
          end
          return Promise.new():resolve(nil)
        end)
        local ok, err = pcall(function()
          session_runtime.open({ focus = 'output', open_action = 'create_fresh' }):wait()
        end)
        ensure:revert()
        assert.is_false(ok)
        assert.is_truthy(tostring(err):find(rejects and 'startup failed' or 'Server failed to start', 1, true))
        assert.is_false(state.is_opening)
        assert.stub(ui.focus_output).was_called_with({ restore_position = true })
      end)
    end

    it('ensure the current cwd is correct when opening', function()
      local cwd = vim.fn.getcwd()
      state.context.set_current_cwd(nil)
      session_runtime.open({ new_session = false, focus = 'input' }):wait()
      assert.equal(cwd, state.current_cwd)
    end)

    it('reload the active_session if cwd has changed since last session', function()
      local original_getcwd = vim.fn.getcwd

      state.ui.set_windows(nil)
      state.session.set_active({ id = 'old-session' })
      state.context.set_current_cwd('/some/old/path')
      vim.fn.getcwd = function()
        return '/some/new/path'
      end
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({
          { id = 'new_cwd-test-session', title = 'new', time = { updated = 3 } },
        })
      end

      session_runtime.open({ new_session = false, focus = 'input' }):wait()

      assert.truthy(state.active_session)
      assert.equal('new_cwd-test-session', state.active_session.id)
      vim.fn.getcwd = original_getcwd
    end)

    it('leaves the new-session tab empty until the first prompt', function()
      state.ui.set_windows(nil)
      state.session.set_active({ id = 'old-session' })
      session_runtime.open({ new_session = true, focus = 'input' }):wait()
      assert.is_nil(state.active_session)
    end)

    it('leaves a new session tab empty instead of resuming the last session', function()
      state.ui.set_windows(nil)
      state.session.set_active({ id = 'old-session' })
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({
          { id = 'recent-session', title = 'recent', time = { updated = 5 } },
        })
      end
      local create = stub(session_runtime, 'create_new_session').returns(Promise.new():resolve({ id = 'eager' }))

      session_runtime.open_session_tab():wait()

      assert.stub(create).was_not_called()
      assert.is_nil(state.active_session)
      create:revert()
    end)

    it('still resumes the most recent session on first open without an existing tab', function()
      state.session_tabs.reset()
      state.session.set_active(nil)
      state.context.set_current_cwd(vim.fn.getcwd())
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({ { id = 'recent-session', title = 'recent', time = { updated = 5 } } })
      end

      session_runtime.open({ new_session = false, focus = 'input' }):wait()

      assert.equals('recent-session', state.active_session.id)
    end)

    for _, focus in ipairs({ 'input', 'output' }) do
      it('preserves an existing draft when reopening ' .. focus .. ' beside a real session', function()
        local tabs = state.session_tabs
        state.context.set_current_cwd(vim.fn.getcwd())
        state.session.set_active({ id = 'real-session' })
        local first = tabs.ensure_current()
        local draft = tabs.create(nil)
        tabs.activate(draft)
        state.ui.set_input_content({ 'unfinished draft' })
        local list = stub(state.opencode_server.operations, 'list_sessions_project').returns(Promise.new():resolve({
          { id = 'real-session', title = 'real', time = { updated = 5 } },
        }))
        local create = stub(session_runtime, 'create_detached_session')

        session_runtime.open({ new_session = false, focus = focus }):wait()

        assert.equals(draft.id, tabs.active_id())
        assert.is_nil(state.active_session)
        assert.is_nil(draft.active_session)
        assert.equals('real-session', first.active_session.id)
        assert.same({ 'unfinished draft' }, state.input_content)
        assert.stub(list).was_not_called()
        assert.stub(create).was_not_called()
        list:revert()
        create:revert()
      end)
    end

    it('keeps attached selection context in its draft when opening input', function()
      local context = require('opencode.context')
      local tabs = state.session_tabs
      local original_context = context.snapshot()
      state.context.set_current_cwd(vim.fn.getcwd())
      state.session.set_active({ id = 'real-session' })
      context.clear_selections()
      local first = tabs.ensure_current()
      tabs.set_context(context.snapshot())
      local draft = tabs.create(nil)
      tabs.activate(draft)
      state.ui.set_input_content({ 'unfinished draft' })
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({ { id = 'real-session', title = 'real', time = { updated = 5 } } })
      end
      local selection = {
        content = 'local gate = Promise.new()',
        lines = '580, 580',
        file = { path = '/tmp/session_runtime.lua', name = 'session_runtime.lua', extension = 'lua' },
      }
      local add = stub(context, 'add_visual_selection').invokes(function()
        context.add_selection(selection)
        return true
      end)
      local create = stub(session_runtime, 'create_detached_session')

      require('opencode.commands.handlers.workflow').actions
        .add_visual_selection({}, { start = 580, stop = 580 })
        :wait()

      assert.equals(draft.id, tabs.active_id())
      assert.is_nil(state.active_session)
      assert.same({ selection }, context.get_context().selections)
      assert.same({ selection }, draft.context_data.selections)
      assert.same({}, first.context_data.selections)
      assert.same({ 'unfinished draft' }, state.input_content)
      assert.equals('real-session', first.active_session.id)
      assert.stub(create).was_not_called()
      add:revert()
      create:revert()
      context.restore(original_context)
    end)

    it('captures the visual selection of a file opened while the panel was closed', function()
      local context = require('opencode.context')
      local original_context, original_buf = context.snapshot(), vim.api.nvim_get_current_buf()
      local original_code_buf, original_code_win = state.current_code_buf, state.last_code_win_before_opencode
      local path = vim.fn.getcwd() .. '/README.md'
      context.clear_selections()
      state.context.set_current_cwd(vim.fn.getcwd())
      state.ui.set_windows(nil)
      local previous = vim.fn.bufadd(vim.fn.getcwd() .. '/Makefile')
      state.ui.set_code_context(vim.api.nvim_get_current_win(), previous)
      local current = vim.fn.bufadd(path)
      vim.fn.bufload(current)
      vim.api.nvim_set_current_buf(current)
      vim.cmd('normal! ggVj')

      session_runtime.open({ new_session = false, focus = 'input' }):wait()

      local selections = context.get_context().selections
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', false)
      vim.api.nvim_set_current_buf(original_buf)
      vim.api.nvim_buf_delete(current, { force = true })
      vim.api.nvim_buf_delete(previous, { force = true })
      state.ui.set_code_context(original_code_win, original_code_buf)
      context.restore(original_context)

      assert.equals(1, #selections)
      assert.equals(path, selections[1].file.path)
      assert.equals('1, 2', selections[1].lines)
    end)

    it('clears old attachments before loading editor context for a new session', function()
      local context = require('opencode.context')
      local calls = {}
      local clear_files = stub(context, 'clear_files').invokes(function()
        table.insert(calls, 'clear_files')
      end)
      local clear_selections = stub(context, 'clear_selections').invokes(function()
        table.insert(calls, 'clear_selections')
      end)
      local load = stub(context, 'load').invokes(function()
        table.insert(calls, 'load')
      end)
      local unload_attachments = stub(context, 'unload_attachments')

      state.ui.set_windows(nil)
      session_runtime.open({ new_session = true, focus = 'input' }):wait()

      assert.same({ 'clear_files', 'clear_selections', 'load' }, calls)
      assert.stub(unload_attachments).was_not_called()

      clear_files:revert()
      clear_selections:revert()
      load:revert()
      unload_attachments:revert()
    end)

    it('focuses the appropriate window', function()
      state.ui.set_windows(nil)
      ui.focus_input:revert()
      ui.focus_output:revert()
      local input_focused, output_focused = false, false
      stub(ui, 'focus_input').invokes(function()
        input_focused = true
      end)
      stub(ui, 'focus_output').invokes(function()
        output_focused = true
      end)

      session_runtime.open({ new_session = false, focus = 'input' }):wait()
      assert.is_true(input_focused)
      assert.is_false(output_focused)

      input_focused, output_focused = false, false
      session_runtime.open({ new_session = false, focus = 'output' }):wait()
      assert.is_false(input_focused)
      assert.is_true(output_focused)
    end)

    it('leaves the tab empty when no active session and no last session exists', function()
      state.ui.set_windows(nil)
      state.session.set_active(nil)
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({})
      end

      session_runtime.open({ new_session = false, focus = 'input' }):wait()

      assert.is_nil(state.active_session)
    end)

    it('resets is_opening flag when error occurs', function()
      state.ui.set_windows(nil)
      store.set('is_opening', false)

      local original_ensure_current_mode = agent_model.ensure_current_mode
      agent_model.ensure_current_mode = function()
        error('Test error in ensure_current_mode')
      end

      local notify_stub = stub(vim, 'notify')
      local result_promise = session_runtime.open({ new_session = true, focus = 'input' })

      local ok, err = pcall(function()
        result_promise:wait()
      end)

      assert.is_false(ok)
      assert.truthy(err)
      assert.is_false(state.is_opening)
      assert.stub(notify_stub).was_called()

      agent_model.ensure_current_mode = original_ensure_current_mode
      notify_stub:revert()
    end)
  end)

  describe('setup', function()
    it('registers key subscriptions only once across repeated setup calls', function()
      local original_opencode = package.loaded['opencode']
      package.loaded['opencode'] = nil

      local opencode = require('opencode')
      local config = require('opencode.config')
      local highlight = require('opencode.ui.highlight')
      local commands = require('opencode.commands')
      local completion = require('opencode.ui.completion')
      local keymap = require('opencode.keymap')
      local context = require('opencode.context')
      local context_bar = require('opencode.ui.context_bar')
      local reference_picker = require('opencode.ui.reference_picker')
      local subscriptions = {}

      local original_subscribe = state.store.subscribe
      state.store.subscribe = function(key, cb)
        table.insert(subscriptions, key)
        return cb
      end

      local stubs = {
        stub(config, 'setup'),
        stub(highlight, 'setup'),
        stub(commands, 'setup'),
        stub(completion, 'setup'),
        stub(keymap, 'setup'),
        stub(context, 'setup'),
        stub(context_bar, 'setup'),
        stub(reference_picker, 'setup'),
        stub(session_runtime, 'opencode_ok').returns(true),
      }

      opencode.setup()
      local first_count = #subscriptions
      opencode.setup()

      for _, item in ipairs(stubs) do
        if item.revert then
          item:revert()
        end
      end
      state.store.subscribe = original_subscribe
      package.loaded['opencode'] = original_opencode

      assert.is_true(first_count > 0)
      assert.are.equal(first_count, #subscriptions)
    end)
  end)

  describe('detached session creation', function()
    local ensure_server
    local resolve_selection
    local server_job = require('opencode.server_job')

    before_each(function()
      resolve_selection = stub(agent_model, 'resolve_session_selection').returns(
        Promise.new():resolve({ mode = 'custom-agent', model = 'provider/model' })
      )
    end)

    after_each(function()
      if ensure_server then
        ensure_server:revert()
        ensure_server = nil
      end
      if resolve_selection then
        resolve_selection:revert()
        resolve_selection = nil
      end
    end)

    it('creates the session with the resolved agent selection', function()
      local received
      local connection = {
        operations = {
          create_session = function(_, _, _, _, _, selected)
            received = selected
            return Promise.new():resolve({ id = 'detached-id' })
          end,
        },
        observe = function()
          return {}
        end,
      }
      ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))

      session_runtime.create_detached_session():wait()

      assert.same({ mode = 'custom-agent', model = 'provider/model' }, received)
    end)

    for _, case in ipairs({
      { fact = { location = { directory = '/remote' } }, location = { directory = '/remote' } },
      { fact = { directory = '/legacy' }, location = { directory = '/legacy' } },
      { fact = {}, location = { directory = vim.fn.getcwd() } },
    }) do
      it('creates and observes on the same connection at ' .. case.location.directory, function()
        local active = state.active_session
        local windows = state.windows
        local fact = vim.tbl_extend('force', { id = 'detached-id' }, case.fact)
        local observation = {}
        local connection = { operations = {} }
        connection.operations.create_session = function(actual, _, request)
          assert.equals(connection, actual)
          assert.same({ title = 'Detached' }, request)
          return Promise.new():resolve(fact)
        end
        connection.observe = function(actual, ref)
          assert.equals(connection, actual)
          assert.same({ id = 'detached-id', location = case.location }, ref)
          return observation
        end
        ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
        state.context.set_current_cwd(vim.fn.getcwd())
        local result = session_runtime.create_detached_session('Detached'):wait()
        assert.stub(ensure_server).was_called(1)
        assert.equals(connection, result.connection)
        assert.equals(observation, result.observation)
        assert.same(case.location, result.session.location)
        assert.same(case.fact.location, fact.location)
        assert.equals(active, state.active_session)
        assert.equals(windows, state.windows)
        assert.stub(ui.create_windows).was_not_called()
      end)
    end

    it('rejects when session creation returns no session', function()
      local connection = {
        operations = {
          create_session = function()
            return Promise.new():resolve(nil)
          end,
        },
      }
      ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
      local result = session_runtime.create_detached_session()
      assert.is_true(result:is_rejected())
    end)

    it('deletes a newly created session when observation setup fails', function()
      local deleted
      local connection = {
        operations = {
          create_session = function()
            return Promise.new():resolve({ id = 'detached-id' })
          end,
          delete_session = function(_, id)
            deleted = id
            return Promise.new():resolve()
          end,
        },
        observe = function()
          error('observation unavailable')
        end,
      }
      ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
      local result = session_runtime.create_detached_session()
      assert.is_true(result:is_rejected())
      assert.equals('detached-id', deleted)
    end)
  end)

  describe('session selection command', function()
    after_each(function()
      local picker = require('opencode.ui.session_picker')
      if picker.select.revert then
        picker.select:revert()
      end
    end)

    it('restores focus on cancellation only when the panel is visible', function()
      local visible = stub(state.ui, 'is_visible').returns(true)
      local switch = stub(session_runtime, 'select_session')
      stub(require('opencode.ui.session_picker'), 'select').invokes(function(_, cb)
        cb(nil)
      end)
      local list = stub(session_runtime, 'list_sessions_by_scope').returns(
        Promise.new():resolve({ { id = 'root', title = 'Root' } })
      )
      local actions = require('opencode.commands.handlers.session').actions
      actions.select_session(nil, 'project'):wait()
      assert.stub(ui.focus_input).was_called(1)
      visible.returns(false)
      actions.select_session(nil, 'project'):wait()
      assert.stub(ui.focus_input).was_called(1)
      assert.stub(switch).was_not_called()
      visible:revert()
      switch:revert()
      list:revert()
    end)

    it('filters sessions by title and parentID', function()
      local mock_sessions = {
        { id = 'session1', title = 'First session', time = { updated = 1 }, parentID = nil },
        { id = 'session2', title = '', time = { updated = 2 }, parentID = nil },
        { id = 'session3', title = 'Third session', time = { updated = 3 }, parentID = nil },
      }
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve(mock_sessions)
      end
      local passed
      stub(require('opencode.ui.session_picker'), 'select').invokes(function(sessions, cb)
        passed = sessions
        cb(sessions[1])
      end)
      ui.render_output:revert()
      stub(ui, 'render_output')

      state.ui.set_windows({ input_buf = 1, output_buf = 2 })
      require('opencode.commands.handlers.session').actions.select_session(nil):wait()
      assert.equal(2, #passed)
      assert.equal('session3', passed[1].id)
      assert.truthy(state.active_session)
      assert.equal('session3', state.active_session.id)
    end)

    it('filters child sessions by parentID', function()
      local mock_sessions = {
        { id = 'root1', title = 'Root', time = { updated = 1 }, parentID = nil },
        { id = 'child1', title = 'Child 1', time = { updated = 2 }, parentID = 'root1' },
        { id = 'child2', title = 'Child 2', time = { updated = 3 }, parentID = 'root1' },
        { id = 'child3', title = 'Child of other', time = { updated = 4 }, parentID = 'root2' },
      }
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve(mock_sessions)
      end
      local passed
      stub(require('opencode.ui.session_picker'), 'select').invokes(function(sessions, cb)
        passed = sessions
        cb(nil)
      end)

      state.ui.set_windows({ input_buf = 1, output_buf = 2 })
      require('opencode.commands.handlers.session').actions.select_session('root1'):wait()
      assert.equal(2, #passed)
      assert.equal('child2', passed[1].id)
      assert.equal('child1', passed[2].id)
    end)
  end)

  describe('list_sessions_by_scope', function()
    it('starts the server when listing sessions before the panel opens', function()
      local server_job = require('opencode.server_job')
      local connection = state.opencode_server
      local ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
      state.jobs.clear_server()

      local sessions = session_runtime.list_sessions_by_scope('project'):wait()

      assert.is_table(sessions)
      assert.stub(ensure_server).was_called()
      ensure_server:revert()
    end)
  end)

  describe('session switching presentation', function()
    local input_window = require('opencode.ui.input_window')

    it('activates through the runtime without opening or focusing the panel', function()
      local open = stub(session_runtime, 'open')
      session_runtime.switch_session('root1'):wait()
      assert.equal('root1', state.active_session.id)
      assert.stub(open).was_not_called()
      assert.stub(ui.focus_input).was_not_called()
      assert.stub(ui.focus_output).was_not_called()
      open:revert()
    end)

    it('opens a hidden panel only after activation succeeds', function()
      local pending = Promise.new()
      local activate = stub(session_runtime, 'switch_session').returns(pending)
      local visible = stub(state.ui, 'is_visible').returns(false)
      local open = stub(session_runtime, 'open').returns(Promise.new():resolve())
      local switched = session_runtime.select_session('root1')
      assert.stub(open).was_not_called()
      pending:resolve()
      switched:wait()
      assert.stub(open).was_called(1)
      activate:revert()
      visible:revert()
      open:revert()
    end)

    it('leaves the panel alone when activation fails', function()
      local activate = stub(session_runtime, 'switch_session').returns(Promise.new():reject('lookup failed'))
      local open = stub(session_runtime, 'open')
      local switched = session_runtime.select_session('missing')
      assert.is_true(switched:is_rejected())
      assert.stub(open).was_not_called()
      assert.stub(ui.focus_input).was_not_called()
      assert.stub(ui.focus_output).was_not_called()
      activate:revert()
      open:revert()
    end)

    it('hides input window when switching to a child session', function()
      set_session_fact('child1', 'parent1')
      state.ui.set_windows({ mock = 'windows', input_buf = 1, output_buf = 2, input_win = 3, output_win = 4 })
      local orig_is_visible = state.ui.is_visible
      state.ui.is_visible = function()
        return true
      end
      stub(input_window, 'is_hidden').returns(false)
      stub(input_window, '_hide')

      session_runtime.select_session('child1'):wait()

      assert.stub(input_window._hide).was_called()
      assert.stub(ui.focus_output).was_called()

      input_window.is_hidden:revert()
      input_window._hide:revert()
      state.ui.is_visible = orig_is_visible
    end)

    it('shows input window when switching to a non-child session', function()
      set_session_fact('root1', nil)
      state.ui.set_windows({ mock = 'windows', input_buf = 1, output_buf = 2, input_win = 3, output_win = 4 })
      local orig_is_visible = state.ui.is_visible
      state.ui.is_visible = function()
        return true
      end
      stub(input_window, 'is_hidden').returns(true)
      stub(input_window, '_show')

      session_runtime.select_session('root1'):wait()

      assert.stub(input_window._show).was_called()
      assert.stub(ui.focus_input).was_called()

      input_window.is_hidden:revert()
      input_window._show:revert()
      state.ui.is_visible = orig_is_visible
    end)

    it('does not hide input when already hidden on child session switch', function()
      set_session_fact('child1', 'parent1')
      state.ui.set_windows({ mock = 'windows', input_buf = 1, output_buf = 2, input_win = 3, output_win = 4 })
      local orig_is_visible = state.ui.is_visible
      state.ui.is_visible = function()
        return true
      end
      stub(input_window, 'is_hidden').returns(true)
      stub(input_window, '_hide')

      session_runtime.select_session('child1'):wait()

      assert.stub(input_window._hide).was_not_called()
      assert.stub(ui.focus_output).was_called()

      input_window.is_hidden:revert()
      input_window._hide:revert()
      state.ui.is_visible = orig_is_visible
    end)
  end)

  describe('cancel', function()
    after_each(function()
      vim.g.opencode_abort_count = nil
    end)

    it('interrupts the captured active Observation', function()
      state.session.set_active({ id = 'session_to_interrupt' })
      local observation = state.session.active_observation()
      local interrupt = stub(observation, 'interrupt').returns(Promise.new():resolve(true))
      vim.g.opencode_abort_count = 0

      session_runtime.cancel():wait()

      assert.stub(interrupt).was_called(1)
      interrupt:revert()
    end)
  end)

  describe('child session UI guards', function()
    local input_window = require('opencode.ui.input_window')

    after_each(function()
      state.session.clear_active()
    end)

    it('toggle_pane does not show input when in a child session', function()
      set_session_fact('child1', 'parent1')
      state.session.set_active({ id = 'child1' })
      stub(input_window, 'focus_input')

      -- Simulate being in the output window (not input)
      state.ui.set_windows({
        input_win = -1,
        output_win = vim.api.nvim_get_current_win(),
        input_buf = 1,
        output_buf = 2,
      })

      ui.toggle_pane()

      assert.stub(input_window.focus_input).was_not_called()
      input_window.focus_input:revert()
    end)

    it('focus_input is a no-op when in a child session', function()
      set_session_fact('child1', 'parent1')
      state.session.set_active({ id = 'child1' })
      stub(input_window, 'is_hidden').returns(true)
      stub(input_window, '_show')

      ui.focus_input()

      assert.stub(input_window._show).was_not_called()
      input_window.is_hidden:revert()
      input_window._show:revert()
    end)

    it('toggle_pane shows input when child_readonly is false', function()
      set_session_fact('child1', 'parent1')
      state.session.set_active({ id = 'child1' })
      local config = require('opencode.config')
      local orig_readonly = config.values.child_readonly
      config.values.child_readonly = false
      stub(input_window, 'focus_input')

      state.ui.set_windows({
        input_win = -1,
        output_win = vim.api.nvim_get_current_win(),
        input_buf = 1,
        output_buf = 2,
      })

      ui.toggle_pane()

      assert.stub(input_window.focus_input).was_called()
      input_window.focus_input:revert()
      config.values.child_readonly = orig_readonly
    end)

    it('focus_input works when child_readonly is false', function()
      state.ui.set_windows({ mock = 'windows', input_buf = 1, output_buf = 2 })
      set_session_fact('child1', 'parent1')
      state.session.set_active({ id = 'child1' })
      local config = require('opencode.config')
      local orig_readonly = config.values.child_readonly
      config.values.child_readonly = false

      -- Revert the before_each stub so we call the real focus_input
      ui.focus_input:revert()

      local reached_is_hidden = false
      local orig_is_hidden = input_window.is_hidden
      input_window.is_hidden = function()
        reached_is_hidden = true
        return true
      end
      local orig_show = input_window._show
      input_window._show = function() end

      ui.focus_input()

      assert.is_true(reached_is_hidden)
      input_window.is_hidden = orig_is_hidden
      input_window._show = orig_show
      config.values.child_readonly = orig_readonly
      -- Re-stub for after_each cleanup
      stub(ui, 'focus_input')
    end)

    it('select_session does not hide input when child_readonly is false', function()
      set_session_fact('child1', 'parent1')
      state.ui.set_windows({ mock = 'windows', input_buf = 1, output_buf = 2, input_win = 3, output_win = 4 })
      local orig_is_visible = state.ui.is_visible
      state.ui.is_visible = function()
        return true
      end
      local config = require('opencode.config')
      local orig_readonly = config.values.child_readonly
      config.values.child_readonly = false

      stub(input_window, 'is_hidden').returns(false)
      stub(input_window, '_hide')

      session_runtime.select_session('child1'):wait()

      assert.stub(input_window._hide).was_not_called()
      assert.stub(ui.focus_input).was_called()

      input_window.is_hidden:revert()
      input_window._hide:revert()
      state.ui.is_visible = orig_is_visible
      config.values.child_readonly = orig_readonly
    end)
  end)

  describe('send_message', function()
    it('delegates message-sending coverage to services_messaging_spec', function()
      -- This spec focuses on session_runtime responsibilities.
      -- Message pipeline behavior is owned and asserted in services_messaging_spec.lua.
      assert.is_true(true)
    end)
  end)

  describe('_on_user_message_count_change', function()
    it('flushes deferred markdown render when thinking completes', function()
      local flush_stub = stub(flush, 'flush_pending_on_data_rendered')

      session_runtime._on_user_message_count_change(nil, { sess1 = 0 }, { sess1 = 1 }):wait()

      assert.stub(flush_stub).was_called()
      flush_stub:revert()
    end)
  end)

  describe('markdown rendering metadata', function()
    it('defers markdown rendering until the output tab becomes current', function()
      local output_window = require('opencode.ui.output_window')
      local buf = vim.api.nvim_create_buf(false, true)
      local win = vim.api.nvim_open_win(buf, false, {
        relative = 'editor',
        width = 20,
        height = 5,
        row = 0,
        col = 0,
        style = 'minimal',
      })

      state.ui.set_windows({ output_buf = buf, output_win = win })
      vim.api.nvim_buf_set_var(buf, 'opencode_markdown_namespace', 0)

      local output_tab = vim.api.nvim_get_current_tabpage()
      vim.cmd('tabnew')
      local current_tab = vim.api.nvim_get_current_tabpage()
      local current_win = vim.api.nvim_get_current_win()

      local defer_stub = stub(vim, 'defer_fn').invokes(function(cb)
        cb()
        return {
          is_closing = function()
            return false
          end,
          close = function() end,
        }
      end)
      local original_exists = vim.fn.exists
      vim.fn.exists = function(name)
        if name == ':RenderMarkdown' then
          return 2
        end
        return original_exists(name)
      end
      local cmd_stub = stub(vim, 'cmd')

      flush.trigger_on_data_rendered()

      assert.equals(output_window.markdown_namespace, vim.b[buf].opencode_markdown_namespace)
      assert.stub(cmd_stub).was_not_called()
      assert.equals(current_tab, vim.api.nvim_get_current_tabpage())
      assert.equals(current_win, vim.api.nvim_get_current_win())

      vim.api.nvim_set_current_tabpage(output_tab)
      flush.flush_pending_on_data_rendered()

      assert.stub(cmd_stub).was_called_with(':RenderMarkdown buf_enable')

      cmd_stub:revert()
      defer_stub:revert()
      vim.fn.exists = original_exists
      state.ui.set_windows(nil)
      vim.api.nvim_set_current_tabpage(current_tab)
      vim.cmd('tabclose')
      pcall(vim.api.nvim_win_close, win, true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end)

    it('defers output buffer writes while the output window is in another tab', function()
      local ctx = require('opencode.ui.renderer.ctx').current()
      local buf = vim.api.nvim_create_buf(false, true)
      local win = vim.api.nvim_open_win(buf, false, {
        relative = 'editor',
        width = 20,
        height = 5,
        row = 0,
        col = 0,
        style = 'minimal',
      })
      local output_tab = vim.api.nvim_get_current_tabpage()

      state.ui.set_windows({ output_buf = buf, output_win = win })
      ctx:reset()
      flush.begin_bulk_mode()
      ctx.bulk_buffer_lines = { 'deferred output' }

      vim.cmd('tabnew')
      local background_tab = vim.api.nvim_get_current_tabpage()
      flush.end_bulk_mode()

      assert.same({ '' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.is_true(ctx.bulk_mode)

      vim.api.nvim_set_current_tabpage(output_tab)
      require('opencode.ui.renderer').resume_deferred_rendering()

      assert.same({ 'deferred output', '' }, vim.api.nvim_buf_get_lines(buf, 0, -1, false))
      assert.is_false(ctx.bulk_mode)

      ctx:reset()
      state.ui.set_windows(nil)
      vim.api.nvim_set_current_tabpage(background_tab)
      vim.cmd('tabclose')
      pcall(vim.api.nvim_win_close, win, true)
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end)
  end)

  describe('cancel', function()
    it('aborts running session even when ui is not visible', function()
      state.ui.set_windows(nil)
      state.session.set_active({ id = 'sess1' })
      store.set('job_count', 1)
      local observation = state.session.active_observation()
      local interrupt = stub(observation, 'interrupt').returns(Promise.new():resolve(true))

      session_runtime.cancel():wait()

      assert.stub(interrupt).was_called()
      assert.stub(ui.focus_input).was_not_called()
      interrupt:revert()
    end)

    it('aborts when the model is processing on the server but no client request is in flight', function()
      state.session.set_active({ id = 'sess1' })
      store.set('job_count', 0)
      local observation = state.session.active_observation()
      local interrupt = stub(observation, 'interrupt').returns(Promise.new():resolve(true))

      session_runtime.cancel():wait()

      assert.stub(interrupt).was_called()
      interrupt:revert()
    end)

    it('does not count cancel toward the server-restart threshold when no client request is in flight', function()
      state.session.set_active({ id = 'sess1' })
      store.set('job_count', 0)
      vim.g.opencode_abort_count = 0

      for _ = 1, 5 do
        session_runtime.cancel():wait()
      end

      assert.is_equal(0, vim.g.opencode_abort_count)

      store.set('job_count', 1)
      vim.g.opencode_abort_count = 0
      session_runtime.cancel():wait()
      assert.is_equal(1, vim.g.opencode_abort_count)
    end)

    it('counts automatic cancellation even after the pending request count is cleared', function()
      state.session.set_active({ id = 'sess1' })
      store.set('job_count', 0)
      vim.g.opencode_abort_count = 0

      session_runtime.cancel('sess1', nil, { count_abort = true }):wait()

      assert.is_equal(1, vim.g.opencode_abort_count)
    end)

    it('does not release a Connection without process-release capability', function()
      local server_job = require('opencode.server_job')
      local connection = state.opencode_server
      local close = stub(connection, 'close').returns(Promise.new():resolve(true))
      local ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
      state.session.set_active({ id = 'sess1' })
      store.set('job_count', 1)
      vim.g.opencode_abort_count = 0

      for _ = 1, 3 do
        session_runtime.cancel():wait()
      end

      assert.equals(connection, state.opencode_server)
      assert.stub(close).was_not_called()
      assert.stub(ensure_server).was_not_called()
      close:revert()
      ensure_server:revert()
    end)
  end)

  describe('opencode_ok (version checks)', function()
    local original_system
    local original_executable
    local saved_cli

    local function mock_vim_system(result)
      return function(_cmd, _opts, on_exit)
        if on_exit then
          result.code = 0
          on_exit(result)
        end

        return {
          wait = function()
            return result
          end,
        }
      end
    end

    before_each(function()
      original_system = vim.system
      original_executable = vim.fn.executable
      saved_cli = state.opencode_cli_version
    end)

    after_each(function()
      vim.system = original_system
      vim.fn.executable = original_executable
      state.jobs.set_opencode_cli_version(saved_cli)
    end)

    it('returns false when opencode executable is missing', function()
      vim.fn.executable = function(_)
        return 0
      end
      assert.is_false(session_runtime.opencode_ok():await())
    end)

    it('returns false when version is below required', function()
      vim.fn.executable = function(_)
        return 1
      end
      vim.system = mock_vim_system({ stdout = 'opencode 0.4.1' })
      state.jobs.set_opencode_cli_version(nil)
      store.set('required_version', '0.4.2')
      assert.is_false(session_runtime.opencode_ok():await())
    end)

    it('returns true when version equals required', function()
      vim.fn.executable = function(_)
        return 1
      end
      vim.system = mock_vim_system({ stdout = 'opencode 0.4.2' })
      state.jobs.set_opencode_cli_version(nil)
      store.set('required_version', '0.4.2')
      assert.is_true(session_runtime.opencode_ok():await())
    end)

    it('returns true when version is above required', function()
      vim.fn.executable = function(_)
        return 1
      end
      vim.system = mock_vim_system({ stdout = 'opencode 0.5.0' })
      state.jobs.set_opencode_cli_version(nil)
      store.set('required_version', '0.4.2')
      assert.is_true(session_runtime.opencode_ok():await())
    end)
  end)

  describe('handle_directory_change', function()
    local context

    before_each(function()
      context = require('opencode.context')
      stub(context, 'unload_attachments')
    end)

    after_each(function()
      context.unload_attachments:revert()
    end)

    it('clears active session and context', function()
      state.session.set_active({ id = 'old-session' })
      state.session.set_last_sent_context({ some = 'context' })

      session_runtime.handle_directory_change():wait()

      assert.truthy(state.active_session)
      assert.equal('test-session', state.active_session.id)
      assert.is_nil(state.last_sent_context)
      assert.stub(context.unload_attachments).was_called()
    end)

    it('loads last workspace session for new directory', function()
      local calls = 0
      state.opencode_server.operations.list_sessions_project = function()
        calls = calls + 1
        return Promise.new():resolve({ { id = 'test-session', title = 'test', time = { updated = 2 } } })
      end
      session_runtime.handle_directory_change():wait()

      assert.truthy(state.active_session)
      assert.equal('test-session', state.active_session.id)
      assert.equal(1, calls)
    end)

    it('creates new session when no last session exists', function()
      state.opencode_server.operations.list_sessions_project = function()
        return Promise.new():resolve({})
      end

      session_runtime.handle_directory_change():wait()

      assert.truthy(state.active_session)
      assert.truthy(state.active_session.id)
    end)

    it('preserves active session when locked', function()
      session_runtime.set_session_lock(true)
      state.session.set_active({ id = 'locked-session' })

      session_runtime.handle_directory_change():wait()

      assert.equal('locked-session', state.active_session.id)
      assert.stub(context.unload_attachments).was_not_called()
      session_runtime.set_session_lock(false)
    end)

    it('toggle_session_lock overrides config.lock_session_to_directory=true', function()
      local original = config.lock_session_to_directory
      config.lock_session_to_directory = true
      state.session.set_locked(nil)

      assert.is_true(session_runtime.is_session_locked())

      local new_value = session_runtime.toggle_session_lock()
      assert.is_false(new_value)
      assert.is_false(session_runtime.is_session_locked())

      new_value = session_runtime.toggle_session_lock()
      assert.is_true(new_value)
      assert.is_true(session_runtime.is_session_locked())

      config.lock_session_to_directory = original
      state.session.set_locked(nil)
    end)
  end)

  describe('switch_to_mode', function()
    it('delegates model/mode switch coverage to services_agent_model_spec', function()
      assert.is_true(true)
    end)
  end)

  describe('initialize_current_model', function()
    -- Keep only integration-level guardrails here; detailed behavior stays in services_agent_model_spec.lua.
    it('keeps the current user-selected model and mode by default', function()
      state.model.set_model('openai/gpt-4.1')
      state.model.set_mode('plan')
      state.session.set_active({ id = 'session-model' })
      local observed = state.session.active_observation():read()
      observed.entry_order = { 'm1' }
      observed.entries_by_id.m1 = {
        id = 'm1',
        session_id = 'session-model',
        kind = 'assistant',
        content = {},
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'build',
      }

      local model = agent_model.initialize_current_model():wait()

      assert.equal('openai/gpt-4.1', model)
      assert.equal('openai/gpt-4.1', state.current_model)
      assert.equal('plan', state.current_mode)
    end)

    it('restores the latest session model and mode when explicitly requested', function()
      state.model.set_model('openai/gpt-4.1')
      state.model.set_mode('plan')

      stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))

      state.session.set_active({ id = 'session-model' })
      local observed = state.session.active_observation():read()
      observed.entry_order = { 'm1' }
      observed.entries_by_id.m1 = {
        id = 'm1',
        session_id = 'session-model',
        kind = 'assistant',
        content = {},
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'build',
      }

      local model = agent_model.initialize_current_model({ restore_from_messages = true }):wait()

      assert.equal('anthropic/claude-3-opus', model)
      assert.equal('anthropic/claude-3-opus', state.current_model)
      assert.equal('build', state.current_mode)

      config_file.get_opencode_agents:revert()
    end)
  end)
end)
