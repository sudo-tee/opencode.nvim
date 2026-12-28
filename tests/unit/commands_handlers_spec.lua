local assert = require('luassert')
local stub = require('luassert.stub')

local function activate_session(state, session_fact, entries)
  local entry_order = {}
  local entries_by_id = {}
  for _, entry in ipairs(entries or {}) do
    entry_order[#entry_order + 1] = entry.id
    entries_by_id[entry.id] = entry
  end
  local observation = {
    read = function()
      return { session = session_fact, entry_order = entry_order, entries_by_id = entries_by_id }
    end,
  }
  local connection = { observations = {}, operations = {} }
  function connection:is_ready()
    return true
  end
  function connection:observe()
    return observation
  end
  state.jobs.set_server(connection)
  state.session.set_active(session_fact)
  return observation
end

describe('opencode.commands.handlers', function()
  local tracked_modules = {
    'opencode.state',
    'opencode.promise',
    'opencode.services.session_runtime',
    'opencode.services.messaging',
    'opencode.services.agent_model',
    'opencode.commands',
    'opencode.commands.handlers.window',
    'opencode.commands.handlers.agent',
    'opencode.commands.handlers.surface',
    'opencode.commands.handlers.workflow',
    'opencode.commands.handlers.session',
    'opencode.commands.handlers.diff',
    'opencode.commands.handlers.permission',
  }

  local original_loaded = {}
  local original_preload = {}

  before_each(function()
    original_loaded = {}
    original_preload = {}
    for _, module_name in ipairs(tracked_modules) do
      original_loaded[module_name] = package.loaded[module_name]
      original_preload[module_name] = package.preload[module_name]
      package.loaded[module_name] = nil
      package.preload[module_name] = nil
    end
  end)

  after_each(function()
    for _, module_name in ipairs(tracked_modules) do
      package.loaded[module_name] = original_loaded[module_name]
      package.preload[module_name] = original_preload[module_name]
    end
  end)

  it('fails fast when duplicate command_def key is registered across handler modules', function()
    package.preload['opencode.commands.handlers.window'] = function()
      return {
        command_defs = {
          duplicate = { desc = 'dup', execute = function() end },
        },
      }
    end
    package.preload['opencode.commands.handlers.session'] = function()
      return {
        command_defs = {
          duplicate = { desc = 'dup', execute = function() end },
        },
      }
    end
    package.preload['opencode.commands.handlers.diff'] = function()
      return { command_defs = {} }
    end
    package.preload['opencode.commands.handlers.permission'] = function()
      return { command_defs = {} }
    end
    package.preload['opencode.commands.handlers.agent'] = function()
      return { command_defs = {} }
    end
    package.preload['opencode.commands.handlers.workflow'] = function()
      return { command_defs = {} }
    end
    package.preload['opencode.commands.handlers.surface'] = function()
      return { command_defs = {} }
    end

    local ok, err = pcall(require, 'opencode.commands')

    assert.is_false(ok)
    assert.match("Duplicate command definition 'duplicate'", err)
  end)

  it('exposes command_defs with completions and nested_subcommand from handler modules', function()
    local commands = require('opencode.commands')
    local defs = commands.get_commands()

    assert.same({ 'plan', 'build', 'select' }, defs.agent.completions)
    assert.same({ allow_empty = false }, defs.agent.nested_subcommand)

    assert.same({ 'open', 'next', 'prev', 'close' }, defs.diff.completions)
    assert.same({ allow_empty = true }, defs.diff.nested_subcommand)

    assert.same({ 'all', 'this' }, defs.revert.completions)
    assert.same({ 'prompt', 'session' }, defs.revert.sub_completions)

    assert.same({ 'file', 'all' }, defs.restore.completions)

    assert.same({ 'accept', 'accept_all', 'deny' }, defs.permission.completions)
    assert.same({ allow_empty = false }, defs.permission.nested_subcommand)

    assert.same({
      'new',
      'tab',
      'tabs',
      'next_tab',
      'prev_tab',
      'close_tab',
      'select',
      'navigate',
      'compact',
      'share',
      'unshare',
      'agents_init',
      'rename',
      'toggle_lock',
    }, defs.session.completions)
    assert.same({ allow_empty = false }, defs.session.nested_subcommand)

    assert.same({ 'next', 'new', 'previous', 'select', 'close' }, defs.tab.completions)
    assert.same({ allow_empty = false }, defs.tab.nested_subcommand)

    assert.same({ 'input', 'output' }, defs.open.completions)
    assert.same({ 'events', 'log' }, defs.debug.completions)
    assert.same({ allow_empty = false }, defs.debug.nested_subcommand)
    assert.equal('user_commands', defs.command.completion_provider_id)
  end)

  it('routes debug events and log commands to the debug helper', function()
    local workflow = require('opencode.commands.handlers.workflow')
    local debug_helper = require('opencode.ui.debug_helper')
    local save_events = stub(debug_helper, 'save_captured_events')
    local open_log = stub(debug_helper, 'open_log')

    workflow.command_defs.debug.execute({ 'events', '/tmp/events.json' })
    workflow.command_defs.debug.execute({ 'log' })

    assert.stub(save_events).was_called_with('/tmp/events.json')
    assert.stub(open_log).was_called()

    local ok, err = pcall(workflow.command_defs.debug.execute, { 'events', 'a.json', 'extra' })
    save_events:revert()
    open_log:revert()
    assert.is_false(ok)
    assert.same({ code = 'invalid_arguments', message = 'Usage: :Opencode debug events [filename]' }, err)
  end)

  it('keeps command semantic validation in window handler (open target)', function()
    local window = require('opencode.commands.handlers.window')
    local ok, err = pcall(window.command_defs.open.execute, { 'sideways' })

    assert.is_false(ok)
    assert.same({
      code = 'invalid_arguments',
      message = 'Invalid target. Use: input or output',
    }, err)
  end)

  it('returns actionable invalid subcommand errors for agent/session/diff handlers', function()
    local agent = require('opencode.commands.handlers.agent')
    local session = require('opencode.commands.handlers.session')
    local diff = require('opencode.commands.handlers.diff')

    local ok_agent, err_agent = pcall(agent.command_defs.agent.execute, { 'unknown' })
    local ok_session, err_session = pcall(session.command_defs.session.execute, { 'unknown' })
    local ok_diff, err_diff = pcall(diff.command_defs.diff.execute, { 'unknown' })

    assert.is_false(ok_agent)
    assert.same({
      code = 'invalid_arguments',
      message = 'Invalid agent subcommand. Use: ' .. table.concat(agent.command_defs.agent.completions, ', '),
    }, err_agent)

    assert.is_false(ok_session)
    assert.same({
      code = 'invalid_arguments',
      message = 'Invalid session subcommand. Use: ' .. table.concat(session.command_defs.session.completions, ', '),
    }, err_session)

    assert.is_false(ok_diff)
    assert.same({
      code = 'invalid_arguments',
      message = 'Invalid diff subcommand. Use: ' .. table.concat(diff.command_defs.diff.completions, ', '),
    }, err_diff)
  end)

  it('keeps help rendering stable in narrow output windows', function()
    local surface = require('opencode.commands.handlers.surface')
    local window = require('opencode.commands.handlers.window')
    local state = require('opencode.state')
    local ui = require('opencode.ui.ui')

    local open_input_stub = stub(window.actions, 'open_input')
    local is_visible_stub = stub(state.ui, 'is_visible').returns(true)
    local set_route_stub = stub(state.ui, 'set_display_route')
    local render_lines_stub = stub(ui, 'render_lines')
    local width_stub = stub(vim.api, 'nvim_win_get_width').returns(20)

    local original_windows = state.store.get('windows')
    local test_windows = vim.deepcopy(original_windows or {})
    test_windows.output_win = 1
    state.store.set_raw('windows', test_windows)

    local ok = pcall(surface.actions.help)

    state.store.set_raw('windows', original_windows)
    open_input_stub:revert()
    is_visible_stub:revert()
    set_route_stub:revert()
    render_lines_stub:revert()
    width_stub:revert()

    assert.is_true(ok)
    assert.stub(render_lines_stub).was_called()
  end)

  it('keeps command semantic routing in diff revert handler (session target -> nil snapshot)', function()
    local called = {}
    local diff = require('opencode.commands.handlers.diff')
    local original_revert_all = diff.actions.diff_revert_all
    local original_revert_this = diff.actions.diff_revert_this
    local original_revert_all_last_prompt = diff.actions.diff_revert_all_last_prompt
    local original_revert_this_last_prompt = diff.actions.diff_revert_this_last_prompt

    diff.actions.diff_revert_all = function(snapshot_id)
      called.scope = 'all'
      called.snapshot_id = snapshot_id
    end
    diff.actions.diff_revert_this = function(_)
      error('should not call diff_revert_this for all scope')
    end
    diff.actions.diff_revert_all_last_prompt = function()
      error('should not call last_prompt path for session target')
    end
    diff.actions.diff_revert_this_last_prompt = function()
      error('should not call last_prompt path for session target')
    end

    diff.command_defs.revert.execute({ 'all', 'session' })

    diff.actions.diff_revert_all = original_revert_all
    diff.actions.diff_revert_this = original_revert_this
    diff.actions.diff_revert_all_last_prompt = original_revert_all_last_prompt
    diff.actions.diff_revert_this_last_prompt = original_revert_this_last_prompt

    assert.equal('all', called.scope)
    assert.is_nil(called.snapshot_id)
  end)

  -- navigate_session_tree tests
  it('navigate parent + direct selects the parent session', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'child1', parentID = 'root1', title = 'Child 1' })
    local switched_to
    local original = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    session_handler.actions.navigate_session_tree('parent', 'direct', false, 'notify')

    require('opencode.services.session_runtime').select_session = original
    assert.equal('root1', switched_to)
  end)

  it('navigate parent + direct notifies when no parent with empty_policy=notify', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'root1', parentID = nil, title = 'Root' })
    local switched_to = nil
    local original = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local notify_stub = stub(vim, 'notify')
    session_handler.actions.navigate_session_tree('parent', 'direct', false, 'notify')

    require('opencode.services.session_runtime').select_session = original
    assert.is_nil(switched_to)
    assert.stub(notify_stub).was_called()
    notify_stub:revert()
  end)

  it('navigate parent + direct no-ops when no parent with empty_policy=noop', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'root1', parentID = nil, title = 'Root' })
    local switched_to = nil
    local original = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local notify_stub = stub(vim, 'notify')
    session_handler.actions.navigate_session_tree('parent', 'direct', false, 'noop')

    require('opencode.services.session_runtime').select_session = original
    assert.is_nil(switched_to)
    assert.stub(notify_stub).was_not_called()
    notify_stub:revert()
  end)

  it('navigate child + picker calls select_session with active.id', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'child1', parentID = 'root1', title = 'Child 1' })
    local selected_with
    local original = require('opencode.commands.handlers.session').actions.select_session
    require('opencode.commands.handlers.session').actions.select_session = function(parent_id)
      selected_with = parent_id
    end

    session_handler.actions.navigate_session_tree('child', 'picker', false, 'notify')

    require('opencode.commands.handlers.session').actions.select_session = original
    assert.equal('child1', selected_with)
  end)

  it('navigate sibling + picker calls select_session with active.parentID', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'child1', parentID = 'root1', title = 'Child 1' })
    local selected_with
    local original = require('opencode.commands.handlers.session').actions.select_session
    require('opencode.commands.handlers.session').actions.select_session = function(parent_id)
      selected_with = parent_id
    end

    session_handler.actions.navigate_session_tree('sibling', 'picker', false, 'notify')

    require('opencode.commands.handlers.session').actions.select_session = original
    assert.equal('root1', selected_with)
  end)

  it('navigate sibling + picker falls back to nil when active has no parent', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    activate_session(state, { id = 'root1', parentID = nil, title = 'Root' })
    local selected_with = 'sentinel'
    local original = require('opencode.commands.handlers.session').actions.select_session
    require('opencode.commands.handlers.session').actions.select_session = function(parent_id)
      selected_with = parent_id
    end

    session_handler.actions.navigate_session_tree('sibling', 'picker', false, 'notify')

    require('opencode.commands.handlers.session').actions.select_session = original
    assert.is_nil(selected_with)
  end)

  it('navigate nil active notifies with empty_policy=notify', function()
    local session_handler = require('opencode.commands.handlers.session')
    local state = require('opencode.state')

    state.session.set_active(nil)
    local notify_stub = stub(vim, 'notify')

    session_handler.actions.navigate_session_tree('forward', 'direct', false, 'notify')

    assert.stub(notify_stub).was_called()
    notify_stub:revert()
  end)

  it('navigate nil active no-ops with empty_policy=noop', function()
    local session_handler = require('opencode.commands.handlers.session')
    local state = require('opencode.state')

    state.session.set_active(nil)
    local notify_stub = stub(vim, 'notify')

    session_handler.actions.navigate_session_tree('forward', 'direct', false, 'noop')

    assert.stub(notify_stub).was_not_called()
    notify_stub:revert()
  end)

  it('navigate forward + direct switches to more recent session', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    local sessions = {
      { id = 's3', parentID = nil, title = 'S3', time = { updated = 3000 } },
      { id = 's2', parentID = nil, title = 'S2', time = { updated = 2000 } },
      { id = 's1', parentID = nil, title = 'S1', time = { updated = 1000 } },
    }
    activate_session(state, sessions[2])

    local orig_list = session_runtime.list_sessions_by_scope
    session_runtime.list_sessions_by_scope = function()
      return sessions
    end
    local switched_to
    local orig_switch = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local result = session_handler.actions.navigate_session_tree('forward', 'direct', false, 'notify')
    if result and result.wait then
      result:wait()
    end

    session_runtime.list_sessions_by_scope = orig_list
    require('opencode.services.session_runtime').select_session = orig_switch
    assert.equal('s3', switched_to.id)
  end)

  it('navigate backward + direct switches to older session', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    local sessions = {
      { id = 's3', parentID = nil, title = 'S3', time = { updated = 3000 } },
      { id = 's2', parentID = nil, title = 'S2', time = { updated = 2000 } },
      { id = 's1', parentID = nil, title = 'S1', time = { updated = 1000 } },
    }
    activate_session(state, sessions[2])

    local orig_list = session_runtime.list_sessions_by_scope
    session_runtime.list_sessions_by_scope = function()
      return sessions
    end
    local switched_to
    local orig_switch = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local result = session_handler.actions.navigate_session_tree('backward', 'direct', false, 'notify')
    if result and result.wait then
      result:wait()
    end

    session_runtime.list_sessions_by_scope = orig_list
    require('opencode.services.session_runtime').select_session = orig_switch
    assert.equal('s1', switched_to.id)
  end)

  it('navigate forward + wrap: newest session wraps to oldest', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    local sessions = {
      { id = 's3', parentID = nil, title = 'S3', time = { updated = 3000 } },
      { id = 's2', parentID = nil, title = 'S2', time = { updated = 2000 } },
      { id = 's1', parentID = nil, title = 'S1', time = { updated = 1000 } },
    }
    activate_session(state, sessions[1]) -- newest, index 1

    local orig_list = session_runtime.list_sessions_by_scope
    session_runtime.list_sessions_by_scope = function()
      return sessions
    end
    local switched_to
    local orig_switch = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local result = session_handler.actions.navigate_session_tree('forward', 'direct', true, 'notify')
    if result and result.wait then
      result:wait()
    end

    session_runtime.list_sessions_by_scope = orig_list
    require('opencode.services.session_runtime').select_session = orig_switch
    assert.equal('s1', switched_to.id) -- wrap to oldest
  end)

  it('navigate backward + wrap: oldest session wraps to newest', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    local sessions = {
      { id = 's3', parentID = nil, title = 'S3', time = { updated = 3000 } },
      { id = 's2', parentID = nil, title = 'S2', time = { updated = 2000 } },
      { id = 's1', parentID = nil, title = 'S1', time = { updated = 1000 } },
    }
    activate_session(state, sessions[3]) -- oldest, index 3

    local orig_list = session_runtime.list_sessions_by_scope
    session_runtime.list_sessions_by_scope = function()
      return sessions
    end
    local switched_to
    local orig_switch = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local result = session_handler.actions.navigate_session_tree('backward', 'direct', true, 'notify')
    if result and result.wait then
      result:wait()
    end

    session_runtime.list_sessions_by_scope = orig_list
    require('opencode.services.session_runtime').select_session = orig_switch
    assert.equal('s3', switched_to.id) -- wrap to newest
  end)

  it('navigate forward + no-wrap + empty_policy=notify notifies at newest', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')

    local sessions = {
      { id = 's3', parentID = nil, title = 'S3', time = { updated = 3000 } },
    }
    activate_session(state, sessions[1])

    local orig_list = session_runtime.list_sessions_by_scope
    session_runtime.list_sessions_by_scope = function()
      return sessions
    end
    local switched_to
    local orig_switch = require('opencode.services.session_runtime').select_session
    require('opencode.services.session_runtime').select_session = function(session_id)
      switched_to = session_id
    end

    local notify_stub = stub(vim, 'notify')
    local result = session_handler.actions.navigate_session_tree('forward', 'direct', false, 'notify')
    if result and result.wait then
      result:wait()
    end

    session_runtime.list_sessions_by_scope = orig_list
    require('opencode.services.session_runtime').select_session = orig_switch
    assert.is_nil(switched_to)
    assert.stub(notify_stub).was_called()
    notify_stub:revert()
  end)

  -- normalize_navigate_args tests via command_defs
  it('non-direction string is treated as session ID, notifies when no active session', function()
    local session_handler = require('opencode.commands.handlers.session')
    local state = require('opencode.state')
    local notify_stub = stub(vim, 'notify')
    state.session.clear_active()
    local ok = pcall(session_handler.command_defs.navigate_session_tree.execute, { 'up' })
    assert.is_true(ok)
    assert.stub(notify_stub).was_called()
    notify_stub:revert()
  end)

  it('normalize_navigate_args rejects invalid interaction', function()
    local session_handler = require('opencode.commands.handlers.session')
    local ok, err = pcall(session_handler.command_defs.navigate_session_tree.execute, { 'parent', 'modal' })
    assert.is_false(ok)
    assert.equal('invalid_arguments', err.code)
  end)

  it('normalize_navigate_args rejects invalid wrap', function()
    local session_handler = require('opencode.commands.handlers.session')
    local ok, err = pcall(session_handler.command_defs.navigate_session_tree.execute, { 'forward', 'direct', 'yes' })
    assert.is_false(ok)
    assert.equal('invalid_arguments', err.code)
  end)

  it('normalize_navigate_args rejects invalid empty_policy', function()
    local session_handler = require('opencode.commands.handlers.session')
    local ok, err =
      pcall(session_handler.command_defs.navigate_session_tree.execute, { 'forward', 'direct', 'false', 'silent' })
    assert.is_false(ok)
    assert.equal('invalid_arguments', err.code)
  end)

  -- subcommand routing test
  it('session subcommand navigate routes to navigate_session_tree', function()
    local session_handler = require('opencode.commands.handlers.session')
    local called = false
    local original = session_handler.actions.navigate_session_tree
    session_handler.actions.navigate_session_tree = function()
      called = true
    end

    session_handler.command_defs.session.execute({ 'navigate', 'forward' })

    session_handler.actions.navigate_session_tree = original
    assert.is_true(called)
  end)

  it('tab subcommands route to panel tab actions', function()
    local session_handler = require('opencode.commands.handlers.session')
    local called_with = {}
    local original_actions = {
      next = session_handler.actions.next_session_tab,
      new = session_handler.actions.open_session_tab,
      previous = session_handler.actions.prev_session_tab,
      select = session_handler.actions.select_session_tab,
      close = session_handler.actions.close_session_tab,
    }

    session_handler.actions.next_session_tab = function()
      called_with.next = true
    end
    session_handler.actions.open_session_tab = function(title)
      called_with.new = title
    end
    session_handler.actions.prev_session_tab = function()
      called_with.previous = true
    end
    session_handler.actions.select_session_tab = function(index)
      called_with.select = index
    end
    session_handler.actions.close_session_tab = function()
      called_with.close = true
    end

    session_handler.command_defs.tab.execute({ 'next' })
    session_handler.command_defs.tab.execute({ 'new', 'named', 'tab' })
    session_handler.command_defs.tab.execute({ 'previous' })
    session_handler.command_defs.tab.execute({ 'select', '2' })
    session_handler.command_defs.tab.execute({ 'close' })

    session_handler.actions.next_session_tab = original_actions.next
    session_handler.actions.open_session_tab = original_actions.new
    session_handler.actions.prev_session_tab = original_actions.previous
    session_handler.actions.select_session_tab = original_actions.select
    session_handler.actions.close_session_tab = original_actions.close

    assert.is_true(called_with.next)
    assert.equal('named tab', called_with.new)
    assert.is_true(called_with.previous)
    assert.equal('2', called_with.select)
    assert.is_true(called_with.close)
  end)

  it('navigate_session_tree command_defs execute routes to action', function()
    local session_handler = require('opencode.commands.handlers.session')
    local called_with = {}
    local original = session_handler.actions.navigate_session_tree
    session_handler.actions.navigate_session_tree = function(direction, interaction, wrap, empty_policy)
      called_with = { direction = direction, interaction = interaction, wrap = wrap, empty_policy = empty_policy }
    end

    session_handler.command_defs.navigate_session_tree.execute({ 'forward', 'direct', 'true', 'noop' })

    session_handler.actions.navigate_session_tree = original
    assert.equal('forward', called_with.direction)
    assert.equal('direct', called_with.interaction)
    assert.is_true(called_with.wrap)
    assert.equal('noop', called_with.empty_policy)
  end)

  it('navigate_session_tree opens a session in a tab when requested', function()
    local session_handler = require('opencode.commands.handlers.session')
    local session_runtime = require('opencode.services.session_runtime')
    local state = require('opencode.state')
    state.session.set_active({ id = 'parent-session' })

    local opened_id
    local original = session_runtime.open_session_in_tab_by_id
    session_runtime.open_session_in_tab_by_id = function(session_id)
      opened_id = session_id
    end

    session_handler.actions.navigate_session_tree('child-session', 'tab')

    session_runtime.open_session_in_tab_by_id = original
    assert.equal('child-session', opened_id)
  end)

  it('invalidates only the session whose history changed after compaction or redo', function()
    local state = require('opencode.state')
    local Promise = require('opencode.promise')
    local active_session = state.active_session
    local active_connection = state.opencode_server
    local config = require('opencode.config')
    local model, map = state.current_model, config.server.path_map
    local host = vim.fn.getcwd()
    local native = host .. '/remote'
    config.server.path_map = native
    local observation = activate_session(
      state,
      { id = 'A', location = { directory = native }, revert = { messageID = 'user-1' } },
      {
        { id = 'user-1', kind = 'user', content = {} },
        { id = 'assistant-1', kind = 'assistant', content = {} },
        { id = 'user-2', kind = 'user', content = {} },
      }
    )
    local reverted
    function observation:revert_message(message_id)
      reverted = message_id
      return Promise.new():resolve({ messageID = message_id })
    end

    state.session.set_active({ id = 'A', location = { directory = host } })
    state.model.set_model('test/model')
    local connection = state.opencode_server
    connection.operations.summarize_session = require('opencode.protocols.v1.operations').summarize_session
    local queries, notices = {}, {}
    local request = stub(require('opencode.transport'), 'request', function(_, req)
      queries[#queries + 1] = vim.uri_decode(req.query)
      return Promise.new():resolve({ status = 200, body = vim.json.encode(#queries == 2) })
    end)
    local notify = stub(vim, 'notify', function(text)
      notices[#notices + 1] = text
    end)
    local actions = require('opencode.commands.handlers.session').actions
    state.context.set_accepted(connection, 'A', { file = 'old' })
    state.context.set_accepted(connection, 'B', { file = 'other' })
    actions.compact_session()
    assert.is_true(vim.wait(500, function()
      return #notices == 1
    end))
    assert.matches('declined', notices[1])
    assert.same({ file = 'old' }, state.context.accepted('A'))
    actions.compact_session({ id = 'B', location = { directory = host .. '/elsewhere' } })
    assert.is_true(vim.wait(500, function()
      return #notices == 2
    end))
    assert.matches('successfully', notices[2])
    assert.is_nil(state.context.accepted('B'))
    assert.same({ file = 'old' }, state.context.accepted('A'))
    actions.redo()
    assert.is_true(vim.wait(500, function()
      return state.context.accepted('A') == nil
    end))
    assert.equals('user-2', reverted)
    assert.same({ 'directory=' .. native, 'directory=' .. native .. '/elsewhere' }, queries)
    notify:revert()
    request:revert()
    config.server.path_map = map
    state.model.set_model(model)
    state.jobs.set_server(active_connection)
    state.session.set_active(active_session)
  end)

  describe('copy_message', function()
    local state
    local active_session
    local active_connection

    before_each(function()
      state = require('opencode.state')
      active_session = state.active_session
      active_connection = state.opencode_server
    end)

    after_each(function()
      state.jobs.set_server(active_connection)
      state.session.set_active(active_session)
    end)

    it('copies original non-synthetic text parts in order without trimming', function()
      activate_session(state, { id = 'session-copy' }, {
        {
          id = 'user-message',
          kind = 'user',
          content = {
            { kind = 'text', text = '  first  ' },
            { kind = 'text', text = 'synthetic', synthetic = true },
            { kind = 'tool', text = 'tool output' },
            { kind = 'text', text = nil },
            { kind = 'text', text = 1 },
            { kind = 'text', text = 'second\nline' },
            { kind = 'text', text = '   ' },
          },
        },
      })
      local setreg_stub = stub(vim.fn, 'setreg')

      require('opencode.commands.handlers.session').actions.copy_message('user-message')

      assert.stub(setreg_stub).was_called_with('+', '  first  \n\nsecond\nline')
      setreg_stub:revert()
    end)

    it('does not replace the register when no valid message text exists', function()
      activate_session(state, { id = 'session-copy' }, {
        {
          id = 'empty-message',
          kind = 'user',
          content = {
            { kind = 'text', text = ' ', synthetic = false },
            { kind = 'text', text = nil },
            { kind = 'text', text = false },
            { kind = 'tool', text = 'tool output' },
          },
        },
      })
      local setreg_stub = stub(vim.fn, 'setreg')
      local notify_stub = stub(vim, 'notify')

      require('opencode.commands.handlers.session').actions.copy_message('empty-message')

      assert.stub(setreg_stub).was_not_called()
      assert.stub(notify_stub).was_called_with('No message text to copy', vim.log.levels.WARN)
      notify_stub:revert()
      setreg_stub:revert()
    end)

    it('does not copy missing or non-user messages', function()
      activate_session(state, { id = 'session-copy' }, {
        {
          id = 'assistant-message',
          kind = 'assistant',
          content = { { kind = 'text', text = 'assistant text' } },
        },
      })
      local setreg_stub = stub(vim.fn, 'setreg')
      local notify_stub = stub(vim, 'notify')
      local session = require('opencode.commands.handlers.session')

      session.actions.copy_message('missing-message')
      session.actions.copy_message('assistant-message')

      assert.stub(setreg_stub).was_not_called()
      assert.stub(notify_stub).was_called_with('No user message to copy', vim.log.levels.WARN)
      notify_stub:revert()
      setreg_stub:revert()
    end)
  end)
end)
