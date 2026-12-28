local state = require('opencode.state')
local context = require('opencode.context')
local ui = require('opencode.ui.ui')
local server_job = require('opencode.server_job')
local input_window = require('opencode.ui.input_window')
local util = require('opencode.util')
local config = require('opencode.config')
local Promise = require('opencode.promise')
local log = require('opencode.log')
local agent_model = require('opencode.services.agent_model')
local session_tabs = require('opencode.state.session_tabs')
local tab_persistence = require('opencode.services.session_tab_persistence')

local M = {}

local active_binding
local directory_change_generation = 0
local group_panel_visible = false
local open_generation = 0

---@class OpencodeSessionLease
---@field session {id: string, location?: OpencodeLocation}
---@field observation OpencodeObservation
---@field connection OpencodeServer
---@field release fun() Idempotent; call after the operation completes, including failures.
---@field selection? OpencodeSessionSelection Choices used to materialize this draft

---@class OpencodeDraftCreation
---@field connection OpencodeServer
---@field result Promise<OpencodeDetachedSession|nil>
---@field ready Promise<boolean>
---@field cancelled boolean
---@field users integer
---@field unsubscribe? fun()
---@field cancel fun()

local function release_active_observation()
  local previous = active_binding
  active_binding = nil
  if previous and previous.unsubscribe then
    previous.unsubscribe()
  end
end

local function observe_active_session()
  local observation = state.session.active_observation()
  local runtime = session_tabs.current()
  if active_binding and active_binding.observation == observation and active_binding.runtime == runtime then
    return
  end
  release_active_observation()
  -- Releasing the last watcher can remove the observation from the connection.
  observation = state.session.active_observation()
  if not observation then
    return
  end

  local binding = {
    observation = observation,
    runtime = runtime,
    last_failure_idle = observation:read().execution.last_idle,
  }
  active_binding = binding
  local session_id = observation:read().session.id
  local connection = state.opencode_server
  local tab_id = state.active_session_tab
  local function is_current()
    return active_binding == binding
      and state.opencode_server == connection
      and connection:is_ready()
      and state.active_session_tab == tab_id
      and state.active_session ~= nil
      and state.active_session.id == session_id
  end
  local function changed()
    if not is_current() then
      return
    end
    local observed = observation:read()
    local execution = observed.execution
    if execution.last_outcome == 'failed' and execution.error and execution.last_idle ~= binding.last_failure_idle then
      binding.last_failure_idle = execution.last_idle
      log.notify(
        execution.error.message or 'Session execution failed. Check OpenCode server logs.',
        vim.log.levels.ERROR
      )
    end
    local sync = observed.sync or {}
    if not (sync.session and sync.session.state == 'current') then
      return
    end
    state.session.update_active_metadata(observed.session)
    local owner = runtime or binding
    if
      ((sync.messages and sync.messages.state == 'current') or observed.session.agent ~= nil)
      and not binding.restoring_model
      and owner.model_restored_session_id ~= session_id
    then
      binding.restoring_model = true
      agent_model
        .initialize_current_model({ restore_from_messages = true, is_current = is_current })
        :and_then(function()
          if is_current() then
            owner.model_restored_session_id = session_id
          end
        end)
        :catch(function(err)
          log.warn('Failed to restore session model for %s: %s', session_id, tostring(err))
        end)
        :finally(function()
          binding.restoring_model = false
        end)
    end
  end
  binding.unsubscribe = observation:watch({ 'session', 'messages', 'execution' }, changed)
  changed()
end

---Fire on_done_thinking whenever any session finishes executing, including sessions not open in Neovim.
---@param subscribe? boolean Defaults to true
function M.setup_done_thinking_events(subscribe)
  local group = vim.api.nvim_create_augroup('OpencodeDoneThinking', { clear = true })
  if subscribe == false then
    return
  end
  vim.api.nvim_create_autocmd('User', {
    group = group,
    pattern = {
      'OpencodeEvent:session.idle',
      'OpencodeEvent:session.execution.succeeded',
      'OpencodeEvent:session.execution.failed',
      'OpencodeEvent:session.execution.interrupted',
    },
    callback = function(args)
      local event = args.data and args.data.event
      local session_id = event and event.properties and event.properties.sessionID
      if type(session_id) == 'string' then
        M.on_session_request_completed(session_id)
      end
    end,
  })
end

---@param enable boolean|nil
local function setup_model_sync_events(enable)
  vim.api.nvim_create_augroup('opencode_model_sync', { clear = true })
  if not enable then
    return
  end
  vim.api.nvim_create_autocmd('User', {
    group = 'opencode_model_sync',
    pattern = {
      'OpencodeEvent:session.model.selected',
      'OpencodeEvent:session.agent.selected',
    },
    callback = function(args)
      local event = args.data and args.data.event
      local props = event and event.properties
      local session = state.active_session
      if not (props and props.sessionID and session and props.sessionID == session.id) then
        return
      end
      if event.type == 'session.agent.selected' then
        agent_model.apply_server_agent(props.agent)
      else
        agent_model.apply_server_selection(props.model)
      end
    end,
  })
end

---Keep active-session metadata and model selection current independently of rendering.
---Disabling releases the observation; enabling also adopts already-loaded facts.
---@param subscribe? boolean Defaults to true
function M.setup_subscriptions(subscribe)
  M.setup_done_thinking_events(subscribe)
  for _, key in ipairs({ 'active_session', 'active_session_tab', 'opencode_server' }) do
    if subscribe == false then
      state.store.unsubscribe(key, observe_active_session)
    else
      state.store.subscribe(key, observe_active_session)
    end
  end
  if subscribe == false then
    release_active_observation()
  else
    observe_active_session()
  end
  setup_model_sync_events(subscribe ~= false)
end

local function current_location()
  return { directory = state.current_cwd or vim.fn.getcwd() }
end

local function session_directory(session_fact)
  return session_fact.location and session_fact.location.directory or session_fact.directory
end

local function server_entry(session, mapping, location)
  return vim.tbl_extend('force', session, { server_mapping = mapping, requested_location = location })
end

local function host_session(session, mapping)
  if session and session.server_mapping then
    mapping = session.server_mapping
    local fields = vim.tbl_extend('force', {}, session)
    fields.server_mapping, fields.requested_location = nil, nil
    fields.location, fields.directory = nil, nil
    local host = require('opencode.protocols.http').map_paths(fields, mapping.to_host)
    local directory = session_directory(session)
    if directory then
      host.location = util.host_location(mapping, { directory = directory }, session.requested_location)
      if session.directory then
        host.directory = host.location.directory
      end
      if not util.same_directory(mapping.to_server(host.location.directory), directory) then
        error('Cannot locate session directory ' .. directory .. ' locally; configure server.reverse_path_map')
      end
    end
    return host, mapping
  end
  return session, mapping
end

local function sort_sessions(sessions)
  table.sort(sessions, function(a, b)
    if type(a.time) ~= 'table' or a.time.updated == nil or type(b.time) ~= 'table' or b.time.updated == nil then
      error('Session list entry requires time.updated')
    end
    return a.time.updated > b.time.updated
  end)
  return sessions
end

---Manual lock wins over config. A function policy decides per directory change;
---without `cwd` it is evaluated against the current Neovim cwd.
---@param cwd? string Directory the editor is moving to
---@return boolean
function M.is_session_locked(cwd)
  local explicit = state.store.get('session_locked')
  if explicit ~= nil then
    return explicit
  end
  local policy = config.lock_session_to_directory
  if type(policy) ~= 'function' then
    return policy == true
  end
  local session = state.active_session
  if not session then
    return false
  end
  local runtime = session_tabs.current()
  local from = (runtime and runtime.bound_directory)
    or (session.location and session.location.directory)
    or state.current_cwd
  if not from then
    return false
  end
  local ok, result = pcall(policy, {
    from = from,
    to = cwd or vim.fn.getcwd(),
    session = session,
  })
  if not ok then
    vim.notify('lock_session_to_directory failed: ' .. tostring(result), vim.log.levels.WARN)
    return false
  end
  return result == true
end

---@param value boolean
---@return boolean
function M.set_session_lock(value)
  state.session.set_locked(value and true or false)
  return M.is_session_locked()
end

---@return boolean new_value
function M.toggle_session_lock()
  return M.set_session_lock(not M.is_session_locked())
end

---List sessions in the given scope. Always returns a non-nil array.
---@param scope? 'project' | 'global' defaults to project-scoped
---@param target? OpencodeSubmissionTarget
---@return Promise<OpencodeSession[]|GlobalSession[]>
M.list_sessions_by_scope = Promise.async(function(scope, target)
  target = target or state.session.submission_target()
  local project_filter = scope ~= 'global' and not util.is_git_project()
  local connection = target.connection or server_job.ensure_server():await()
  target.connection = connection
  local sessions
  if scope == 'global' then
    sessions = connection.operations.list_sessions_global(connection):await()
  else
    sessions = connection.operations.list_sessions_project(connection, { directory = target.server_directory }):await()
  end
  if type(sessions) ~= 'table' then
    error('Session list operation returned an invalid response')
  end
  sort_sessions(sessions)
  if project_filter then
    sessions = vim.tbl_filter(function(item)
      local directory = session_directory(item)
      return type(directory) == 'string' and vim.startswith(target.server_directory, directory)
    end, sessions)
  end
  return vim.tbl_map(function(session)
    return server_entry(session, target.mapping, target.location)
  end, sessions)
end)

local last_workspace_session = Promise.async(function()
  for _, session_fact in ipairs(M.list_sessions_by_scope('project'):await()) do
    if session_fact.parentID == nil then
      return session_fact
    end
  end
  return nil
end)

---Keep only pickable sessions: non-empty title and matching parent_id.
---@param sessions OpencodeSession[]|GlobalSession[]
---@param parent_id? string nil selects mainline (no parent), otherwise children of parent_id
---@return OpencodeSession[]
function M.filter_pickable_sessions(sessions, parent_id)
  return vim.tbl_filter(function(s)
    return s ~= nil and s.title ~= '' and s.parentID == parent_id
  end, sessions)
end

---@param session_or_id OpencodeSession|string
---@param target? {connection: OpencodeServer, location: OpencodeLocation, mapping: OpencodePathMapping}
---@return OpencodeSession?, OpencodePathMapping?
local function resolve_session(session_or_id, target)
  local selected_session = session_or_id
  local query
  if type(session_or_id) == 'string' then
    query = target or state.session.submission_target()
    local mapping = query.mapping
    local connection = target and target.connection or server_job.ensure_server():await()
    selected_session = connection.operations
      .get_session(connection, session_or_id, query.location, mapping.to_server, target and mapping.to_host)
      :await()
    if not selected_session then
      return nil
    end
  end
  if type(selected_session) ~= 'table' or type(selected_session.id) ~= 'string' then
    error('Session lookup returned an invalid response')
  end
  if query and not target then
    selected_session = server_entry(selected_session, query.mapping, query.location)
  end
  return host_session(selected_session, target and target.mapping)
end

local function activate_session(session, mapping)
  state.model.clear()
  state.session.set_active(session, mapping)
  agent_model.ensure_current_mode():await()
end

---Activate a session and initialize its mode without changing panel visibility or focus.
---@param session_or_id OpencodeSession|string
---@return Promise
M.switch_session = Promise.async(function(session_or_id)
  local session, mapping = resolve_session(session_or_id)
  activate_session(assert(session, 'Session not found: ' .. tostring(session_or_id)), mapping)
end)

---Activate a session, then open the panel or restore its input/output focus.
---Activation failure rejects without changing panel visibility or focus.
---@param session_or_id OpencodeSession|string
---@return Promise
M.select_session = Promise.async(function(session_or_id)
  local selected_session, mapping = resolve_session(session_or_id)
  assert(selected_session, 'Session not found: ' .. tostring(session_or_id))
  local owner = session_tabs.owner_of(selected_session.id)
  if owner and owner.id ~= session_tabs.active_id() then
    -- Hide the outgoing panes before projecting the owner's window state.
    M.switch_session_tab(owner.id):await()
  else
    activate_session(selected_session, mapping)
  end
  if not state.ui.is_visible() then
    M.open()
    return
  end
  ui.focus_active_session()
end)

---@param opts? OpenOpts
M.open_if_closed = Promise.async(function(opts)
  if not state.ui.is_visible() then
    M.open(opts):await()
  end
end)

M.check_cwd = function()
  local runtime = session_tabs.current()
  if config.ui.restore_tabs_on_startup then
    if runtime and runtime.bound_directory then
      runtime.bound_editor_cwd = vim.fn.getcwd()
      state.context.set_current_cwd(runtime.bound_directory)
    end
    return
  end
  if runtime and runtime.bound_directory then
    local cwd = vim.fn.getcwd()
    if runtime.bound_editor_cwd == cwd or M.is_session_locked(cwd) then
      runtime.bound_editor_cwd = cwd
      state.context.set_current_cwd(runtime.bound_directory)
      return
    end
    runtime.bound_directory = nil
    runtime.bound_editor_cwd = nil
  end
  if state.current_cwd ~= vim.fn.getcwd() then
    log.debug(
      'CWD changed since last check, resetting session and context',
      { current_cwd = state.current_cwd, new_cwd = vim.fn.getcwd() }
    )
    local locked = M.is_session_locked(vim.fn.getcwd())
    state.context.set_current_cwd(vim.fn.getcwd())
    if locked then
      return
    end
    state.session.clear_active()
    context.unload_attachments()
  end
end

---@param replacing_draft? boolean
local function prepare_group_switch(replacing_draft)
  group_panel_visible = group_panel_visible or state.ui.is_visible()
  state.ui.set_opening(false)
  session_tabs.set_context(context.get_context())
  if state.ui.is_visible() then
    ui.prepare_session_tab_switch()
    ui.hide_visible_windows(state.windows, true)
  end
  if replacing_draft and state.ui.inspect_hidden_buffers() then
    ui.drop_hidden_snapshot()
  end
  session_tabs.sync()
end

---@class OpencodeSubmissionTarget
---@field revoked? boolean
---@field tab_id? string
---@field restored_from? string Placeholder replaced by this open's verified selection.
---@field session? OpencodeSession
---@field connection? OpencodeServer
---@field location OpencodeLocation
---@field server_directory string Expected location in observation coordinates.
---@field mapping OpencodePathMapping

---@param opts? OpenOpts
---@param invocation? OpencodeSubmissionTarget
---@param source? OpencodeSubmissionTarget Binding before this open may change the foreground tab.
---@return OpencodeSubmissionTarget?
local function open(opts, invocation, source)
  source = source or invocation
  opts = opts or { focus = 'input', new_session = false }
  open_generation = open_generation + 1
  local request = open_generation
  local editor_cwd = vim.fs.normalize(vim.fn.getcwd())
  local mapping = invocation and invocation.mapping or util.capture_path_map(editor_cwd)
  local existing_tab = session_tabs.current()
  local tabs_initialized = not config.ui.restore_tabs_on_startup or tab_persistence.is_initialized()
  local draft_tab_id = tabs_initialized and existing_tab and not state.active_session and existing_tab.id

  local initial = session_tabs.ensure_current()
  local selected_id, selected_session = initial.id, initial.active_session
  local restored_from
  session_tabs.set_context(context.get_context())

  state.ui.set_opening(true)

  local created_windows
  local load_editor = not ui.is_opencode_focused()
  local function prepare_windows(open_action)
    if not opts.new_session and load_editor then
      context.load(source ~= nil)
    end
    created_windows = ui.prepare_windows(open_action, opts)
  end

  local server_ok, server = pcall(function()
    local previous = session_tabs.current()
    local pinned = state.active_session and M.is_session_locked() and tab_persistence.is_initialized()
    local restoring
    if not pinned then
      restoring = tab_persistence.restore(opts.new_session == true, prepare_group_switch)
    end
    -- A pending restore may be waiting for the service itself. Show the
    -- panel now, then remount only if restoration replaces its active tab.
    local mounted_early = restoring and not restoring:is_resolved() and session_tabs.current() == previous
    if mounted_early then
      prepare_windows(opts.open_action or state.ui.resolve_open_windows_action())
    end
    if restoring then
      local restored = restoring:await()
      if not opts.new_session and restored and restored.replaced == selected_id then
        restored_from = restored.replaced
        selected_id, selected_session = restored.tab_id, restored.session
      end
    end
    if request ~= open_generation then
      return nil
    end
    if vim.fs.normalize(vim.fn.getcwd()) ~= editor_cwd then
      error('Working directory changed while opening panel')
    end
    local switched = session_tabs.current() ~= previous
    if switched then
      context.restore(session_tabs.get_context())
    end
    if not mounted_early or (switched and group_panel_visible) then
      state.ui.set_opening(true)
      local open_action = opts.open_action
      if switched and (mounted_early or open_action == 'reuse_visible') then
        open_action = nil
      end
      prepare_windows(open_action or state.ui.resolve_open_windows_action())
    end
    group_panel_visible = false
    return server_job.ensure_server():await()
  end)
  if request ~= open_generation then
    return nil
  end
  if not server_ok then
    state.ui.set_opening(false)
    error(server, 0)
  end

  if not server then
    state.ui.set_opening(false)
    error('Server failed to start', 0)
  end

  if
    (source and (state.opencode_server ~= server or (source.connection and server ~= source.connection)))
    or opts.new_session
      and (session_tabs.active_id() ~= selected_id or (state.active_session and state.active_session.id) ~= (selected_session and selected_session.id) or (source and source.session and not vim.deep_equal(
        source.location,
        state.session.submission_target().location
      )) or (source and vim.fs.normalize(vim.fn.getcwd()) ~= editor_cwd))
  then
    state.ui.set_opening(false)
    return nil
  end
  if
    source
    and not opts.new_session
    and selected_id == initial.id
    and (initial.active_session and initial.active_session.id) == (selected_session and selected_session.id)
  then
    session_tabs.continue_submissions(initial, selected_session, server)
  end
  M.check_cwd()

  local ok, err = pcall(function()
    if opts.new_session then
      session_tabs.replace_draft(initial, invocation, server)
      context.clear_files()
      context.clear_selections()
      if load_editor then
        context.load(source ~= nil)
      end
      state.session.clear_active()
      selected_session = nil
      agent_model.ensure_current_mode():await()
    else
      agent_model.ensure_current_mode():await()
      -- Reopening an intentional draft must not adopt another tab's recent session.
      local preserve_draft = draft_tab_id and session_tabs.active_id() == draft_tab_id
      if
        not state.active_session
        and not opts.draft
        and not preserve_draft
        and tab_persistence.can_restore_draft(initial)
      then
        local resumed, recent = pcall(function()
          return last_workspace_session():await()
        end)
        if request ~= open_generation then
          return
        end
        if not resumed then
          log.warn('Failed to resume the most recent session: ' .. tostring(recent))
        elseif recent and session_tabs.active_id() == selected_id and tab_persistence.can_restore_draft(initial) then
          recent, mapping = host_session(recent, mapping)
          session_tabs.continue_submissions(initial, recent, server, initial)
          state.session.set_active(recent, mapping)
          restored_from = initial.id
          selected_session = recent
        end
        -- No server session here: the first prompt creates one (messaging.send_message).
      elseif not state.display_route and created_windows and ui.is_output_empty() then
        ui.render_output()
      end
    end

    state.ui.set_panel_focused(ui.is_opencode_focused())
  end)

  if request ~= open_generation then
    return nil
  end
  state.ui.set_opening(false)

  if not ok then
    vim.notify('Error opening panel: ' .. tostring(err), vim.log.levels.ERROR)
    error(err, 0)
  end

  -- Re-sync model/variant from the server: switch events only carry increments,
  -- so anything the user changed in the TUI while this client was unfocused
  -- converges only through this GET on open.
  agent_model.sync_from_server()

  local location = (selected_session and selected_session.location)
    or (invocation and invocation.location)
    or { directory = editor_cwd }
  return {
    restored_from = restored_from,
    tab_id = selected_id,
    session = selected_session,
    connection = server,
    location = vim.deepcopy(location),
    server_directory = mapping.to_server(location.directory),
    mapping = mapping,
  }
end

M.open = Promise.async(function(opts, invocation)
  if open(opts, invocation) then
    return 'ok'
  end
end)

---The binding established by this open, never one imposed by a concurrent action.
M.open_target = Promise.async(open)

---@param selected? OpencodeSessionSelection
local create_session = Promise.async(function(connection, location, title_or_opts, selected, mapping)
  local session_request = {}

  if type(title_or_opts) == 'string' then
    session_request = { title = title_or_opts }
  elseif type(title_or_opts) == 'table' and next(title_or_opts) ~= nil then
    session_request = title_or_opts
  end

  local session_response = connection.operations
    .create_session(connection, location, session_request, mapping.to_server, nil, selected)
    :catch(function(err)
      vim.notify('Error creating new session: ' .. vim.inspect(err), vim.log.levels.ERROR)
    end)
    :await()

  if session_response and session_response.id then
    local entry = server_entry(session_response, mapping, location)
    entry.location = session_response.location
      or { directory = session_response.directory or mapping.to_server(location.directory) }
    return entry
  end
end)

---Apply resolved choices only if the initiating tab still has the selection we read.
local function current_creation(target)
  local tab_id, session = state.active_session_tab, state.active_session
  local owner = target.tab_id and target.tab_id ~= tab_id and session_tabs.get(target.tab_id) or state
  local choices = agent_model.capture_selection(owner)
  local connection = target.connection or server_job.ensure_server():await()
  local selected = agent_model.resolve_session_selection(connection, target.location, choices, target.mapping):await()
  if
    (not target.tab_id or target.tab_id == tab_id)
    and tab_id == state.active_session_tab
    and session == state.active_session
    and choices.mode == state.current_mode
    and choices.model == state.current_model
    and choices.variant == state.current_variant
  then
    agent_model.apply_message_update(tab_id, selected)
  end
  return connection, selected
end

---@param title_or_opts string|boolean|table|nil
---@param target {location:OpencodeLocation,mapping:OpencodePathMapping,connection?:OpencodeServer,tab_id?:string}
M.create_session_entry = Promise.async(function(title_or_opts, target)
  local connection, selected = current_creation(target)
  return create_session(connection, target.location, title_or_opts, selected, target.mapping):await()
end)

---@param title_or_opts? string|boolean|table
---@param target? {location:OpencodeLocation,mapping:OpencodePathMapping}
---@return Promise<OpencodeSession|nil>
M.create_new_session = Promise.async(function(title_or_opts, target)
  target = target or { location = current_location(), mapping = util.capture_path_map() }
  return host_session(M.create_session_entry(title_or_opts, target):await())
end)

---@class OpencodeDetachedSession
---@field session OpencodeSession
---@field connection OpencodeServer
---@field observation OpencodeObservation
---@field selection OpencodeSessionSelection

local function delete_session(connection, session_id, location, path_map)
  return connection.operations.delete_session(connection, session_id, location, path_map):and_then(function(deleted)
    assert(deleted, 'Server declined to delete session: ' .. session_id)
  end)
end

---@class OpencodeDraftRequest
---@field mapping OpencodePathMapping
---@field connection OpencodeV1Connection|OpencodeV2Connection
---@field location OpencodeLocation
---@field choices OpencodeCreationChoices

---Create and observe a session without activating it or opening the panel.
---Rejects on startup or observation failure, or when creation returns no session.
---@param title_or_opts? string|boolean|table
---@param draft? OpencodeDraftRequest
---@return Promise<OpencodeDetachedSession>
M.create_detached_session = Promise.async(function(title_or_opts, draft)
  local mapping = draft and draft.mapping or util.capture_path_map()
  local connection, location, selected
  if draft then
    connection, location = draft.connection, draft.location
    selected = agent_model.resolve_session_selection(connection, location, draft.choices, mapping):await()
  else
    location = current_location()
    connection, selected = current_creation({ mapping = mapping, location = location })
  end
  local session = create_session(connection, location, title_or_opts, selected, mapping):await()
  if not session then
    error('Failed to create detached session')
  end
  local native = session.location
  session = host_session(session)
  local ok, observation = pcall(function()
    return connection:observe({ id = session.id, location = native })
  end)
  if not ok then
    local deleted, delete_error = pcall(function()
      delete_session(connection, session.id, native):await()
    end)
    if not deleted then
      log.warn('Failed to delete detached session after observation failure: %s', vim.inspect(delete_error))
    end
    error(observation, 0)
  end
  return { session = session, connection = connection, observation = observation, selection = selected }
end)

---@param entry OpencodeDraftCreation
local function release_draft_observation(entry)
  local unsubscribe = entry.unsubscribe
  entry.unsubscribe = nil
  if unsubscribe then
    unsubscribe()
  end
end

---@param detached OpencodeDetachedSession
local function discard_detached(detached, mapping)
  local connection, session = detached.connection, detached.session
  if not connection:is_ready() then
    log.warn('Could not delete abandoned draft %s: connection closed', session.id)
    return
  end
  delete_session(connection, session.id, session.location, mapping.to_server):catch(function(err)
    log.warn('Failed to delete abandoned draft session %s: %s', session.id, vim.inspect(err))
  end)
end

---@param observation OpencodeObservation
---@param ready Promise<boolean>
local function watch_session_metadata(observation, ready)
  local function changed()
    local sync = observation:read().sync.session
    if sync.state == 'current' or sync.state == 'error' then
      ready:resolve(sync.state == 'current')
    end
  end
  local unsubscribe = observation:watch({ 'session' }, changed)
  changed()
  return unsubscribe
end

---@param tab_id string
---@param entry OpencodeDraftCreation
---@param draft OpencodeDraftRequest
local materialize_draft = Promise.async(function(tab_id, entry, draft)
  local connection = draft.connection
  local created, detached = pcall(function()
    return M.create_detached_session(nil, draft):await()
  end)
  if not created then
    log.warn('draft session creation failed: %s', tostring(detached))
    return nil
  end
  ---@cast detached OpencodeDetachedSession
  local owner = session_tabs.get(tab_id)
  if entry.cancelled or not owner or owner.active_session or state.opencode_server ~= connection then
    discard_detached(detached, draft.mapping)
    return nil
  end

  entry.unsubscribe = watch_session_metadata(detached.observation, entry.ready)
  local ready = entry.ready:await()
  owner = session_tabs.get(tab_id)
  if not ready or entry.cancelled or not owner or owner.active_session or state.opencode_server ~= connection then
    discard_detached(detached, draft.mapping)
    return nil
  end
  session_tabs.continue_submissions(owner, detached.session, connection)
  if session_tabs.active_id() == tab_id then
    state.session.set_active(detached.session, draft.mapping)
  else
    session_tabs.set_session(owner, detached.session, draft.mapping)
  end
  return detached
end)

---@param connection OpencodeServer
---@param session OpencodeSession
---@param ready Promise<boolean>
---@return OpencodeSessionLease
local function retain_session(connection, session, ready)
  local observation = state.session.observe(connection, session)
  ---@type (fun())?
  local unsubscribe = watch_session_metadata(observation, ready)
  return {
    session = session,
    connection = connection,
    observation = observation,
    release = function()
      if unsubscribe then
        unsubscribe()
        unsubscribe = nil
      end
    end,
  }
end

---Explicitly materialize a draft; observation getters remain side-effect free.
---Concurrent callers share creation and hold independent leases on its metadata subscription.
---Returns nil on creation/metadata failure, missing draft, or cancellation (including tab close).
---Rejects on unexpected observation/runtime failure.
---Both existing and newly created sessions require current metadata before submission.
---tab_id defaults to the active tab; a supplied tab never follows tab switches.
---@type fun(tab_id?: string, draft?: OpencodeDraftRequest): Promise<OpencodeSessionLease|nil>
M.ensure_session = Promise.async(
  ---@param tab_id? string
  ---@return OpencodeSessionLease|nil
  function(tab_id, draft)
    tab_id = tab_id or state.active_session_tab
    local connection = state.opencode_server
    if not connection or not connection:is_ready() then
      return nil
    end
    local runtime = tab_id and session_tabs.get(tab_id)
    if tab_id and not runtime then
      return nil
    end
    local session = runtime and runtime.active_session or (not tab_id and state.active_session)
    if session then
      local ready = Promise.new()
      local lease = retain_session(connection, session, ready)
      local cancel_if_closed
      if runtime and not ready:is_resolved() then
        -- Removing a local tab leaves its remote session and in-flight GET alive.
        cancel_if_closed = function()
          if session_tabs.get(runtime.id) ~= runtime then
            ready:resolve(false)
          end
        end
        state.store.subscribe('session_tabs_changed', cancel_if_closed)
        cancel_if_closed()
      end
      local current = ready:await()
      if cancel_if_closed then
        state.store.unsubscribe('session_tabs_changed', cancel_if_closed)
      end
      if not current then
        lease.release()
        return nil
      end
      return lease
    end
    if not runtime then
      return nil
    end
    ---@cast tab_id string
    local entry = runtime.draft_creation
    if entry and entry.connection ~= connection then
      entry.cancel()
      entry = nil
    end
    if not entry then
      ---@type OpencodeDraftCreation
      local creation = {
        connection = connection,
        result = Promise.new(),
        ready = Promise.new(),
        cancelled = false,
        users = 0,
        cancel = function() end,
      }
      entry = creation
      creation.cancel = function()
        creation.cancelled = true
        creation.ready:resolve(false)
        release_draft_observation(creation)
      end
      runtime.draft_creation = creation
      local function finish(detached)
        if runtime.draft_creation == creation then
          runtime.draft_creation = nil
        end
        if not detached then
          creation.cancel()
        end
      end
      local owner = tab_id == session_tabs.active_id() and state or runtime
      materialize_draft(tab_id, creation, draft or {
          connection = connection,
          location = { directory = owner.current_cwd or vim.fn.getcwd() },
          choices = agent_model.capture_selection(owner),
          mapping = util.capture_path_map(),
        })
        :and_then(function(detached)
          finish(detached)
          creation.result:resolve(detached)
        end)
        :catch(function(err)
          finish(nil)
          creation.result:reject(err)
        end)
    end
    entry.users = entry.users + 1
    local detached = entry.result:await()
    if not detached then
      return nil
    end
    local released = false
    return {
      session = detached.session,
      observation = detached.observation,
      selection = detached.selection,
      connection = connection,
      release = function()
        if released then
          return
        end
        released = true
        entry.users = entry.users - 1
        if entry.users == 0 then
          release_draft_observation(entry)
        end
      end,
    }
  end
)

---Rename a session without mutating the supplied fact or prompting for input.
---@param session OpencodeSession
---@param title string
---@param native_location? OpencodeLocation Captured when renaming an observed session.
---@return Promise<OpencodeSession> Updated copy; rejects if disconnected or the operation fails.
M.rename_session = Promise.async(function(session, title, native_location)
  local connection = state.opencode_server
  if not connection or not connection:is_ready() then
    error('Connection is not ready')
  end
  local location = native_location
    or session.location
    or (session.directory and { directory = session.directory })
    or (state.active_session and state.active_session.location)
    or current_location()
  local path_map = not (native_location or session.server_mapping) and util.capture_path_map().to_server or nil
  connection.operations.rename_session(connection, session.id, location, title, path_map):await()
  local updated = vim.deepcopy(session)
  updated.title = title
  return updated
end)

---Check whether any session id in `delete_ids` is the session itself or an ancestor
---@param session_id string
---@param delete_ids table<string, boolean>
---@param all_sessions OpencodeSession[]
---@return boolean
function M.is_session_or_ancestor_deleted(session_id, delete_ids, all_sessions)
  local session_map = {}
  for _, s in ipairs(all_sessions) do
    session_map[s.id] = s
  end

  local current_id = session_id
  while current_id do
    if delete_ids[current_id] then
      return true
    end
    local s = session_map[current_id]
    current_id = s and s.parentID or nil
  end
  return false
end

---@param sessions_to_delete OpencodeSession[] Sessions to delete sequentially.
---@param candidates OpencodeSession[] Ordered replacement candidates from the current selection.
---@param on_deleted? fun(session: OpencodeSession) Called after each successful deletion.
---@return Promise Deletes after replacing an affected active session; rejects on operation failure.
M.delete_sessions = Promise.async(function(sessions_to_delete, candidates, on_deleted)
  local connection = state.opencode_server
  local mapping = util.capture_path_map()
  local to_delete_ids = {}
  for _, s in ipairs(sessions_to_delete) do
    to_delete_ids[s.id] = true
  end

  local deleting_current = false
  if state.active_session then
    local all_sessions = Promise.wrap(M.list_sessions_by_scope('project')):await()
    deleting_current = M.is_session_or_ancestor_deleted(state.active_session.id, to_delete_ids, all_sessions)
  end

  if deleting_current then
    local remaining = vim.tbl_filter(function(item)
      return not to_delete_ids[item.id]
    end, candidates)

    if #remaining > 0 then
      M.select_session(remaining[1]):await()
    else
      vim.notify('deleting current session, creating new session')
      state.model.clear()
      state.session.set_active(M.create_new_session():await())
      agent_model.ensure_current_mode():await()
    end
  end

  for _, session in ipairs(sessions_to_delete) do
    delete_session(
      connection,
      session.id,
      session.location or (session.directory and { directory = session.directory }),
      not session.server_mapping and mapping.to_server or nil
    ):await()
    state.context.set_accepted(connection, session.id, nil)
    if on_deleted then
      on_deleted(session)
    end
  end
end)

---@param session OpencodeSession
---@param message_id? string Omit to fork the complete session.
---@param origin? OpencodeSubmissionTarget Local binding for a server-side observation.
---@return Promise<OpencodeSession|nil> Rejects on operation failure.
M.fork_session = Promise.async(function(session, message_id, origin)
  if origin then
    session = server_entry(session, origin.mapping, origin.location)
  end
  local connection = state.opencode_server
  local mapping = session.server_mapping or util.capture_path_map()
  local fork = connection.operations
    .fork_session(
      connection,
      session.id,
      session.location
        or (session.directory and { directory = session.directory })
        or (origin and { directory = origin.server_directory })
        or current_location(),
      message_id and { messageID = message_id } or {},
      not session.server_mapping and mapping.to_server or nil
    )
    :await()
  return server_entry(fork, mapping, session.requested_location)
end)

---Mount an existing session in a new logical panel tab.
---@param selected_session OpencodeSession|nil Nil mounts a tab with no session; the first prompt creates one.
---@param directory? string Explicit tab directory; omitted preserves existing behavior.
---@param mapping? OpencodePathMapping Mapping used to read the session.
---@return Promise<OpencodeSession|nil>
M.open_session_in_tab = Promise.async(function(selected_session, directory, mapping)
  selected_session, mapping = host_session(selected_session, mapping)
  if selected_session and not selected_session.id then
    return nil
  end

  for _, runtime in ipairs(session_tabs.list()) do
    if selected_session and runtime.active_session and runtime.active_session.id == selected_session.id then
      if directory then
        runtime.bound_directory = directory
        runtime.bound_editor_cwd = vim.fn.getcwd()
        runtime.current_cwd = directory
        if session_tabs.active_id() == runtime.id then
          state.context.set_current_cwd(directory)
        end
      end
      M.switch_session_tab(runtime.id):await()
      return selected_session
    end
  end

  session_tabs.set_context(context.get_context())
  if state.ui.is_visible() then
    ui.prepare_session_tab_switch()
    ui.hide_visible_windows(state.windows, true)
  end
  session_tabs.sync()

  local runtime = session_tabs.create(selected_session, mapping)
  if directory then
    runtime.bound_directory = directory
    runtime.bound_editor_cwd = vim.fn.getcwd()
    runtime.current_cwd = directory
  end
  session_tabs.activate(runtime)
  context.restore(session_tabs.get_context())
  state.model.clear()

  M.open({
    focus = 'input',
    start_insert = true,
    new_session = false,
    draft = selected_session == nil,
    open_action = 'create_fresh',
  }):await()

  return selected_session
end)

---@class OpencodeOpenSessionOpts
---@field directory string Existing local directory (relative paths resolve against Neovim cwd)
---@field new? boolean Always create a session; incompatible with session_id
---@field session_id? string Open this session in the supplied directory
---@field title? string Title for a newly created session

---Open a directory-bound logical tab without changing Neovim cwd.
---Defaults to the latest root session in that directory, creating one if absent.
---Rejects on invalid options, startup, lookup, creation, or panel failure.
---@param opts OpencodeOpenSessionOpts
---@return Promise<OpencodeSession>
M.open_session = Promise.async(function(opts)
  if opts.new and opts.session_id then
    error('new and session_id are mutually exclusive')
  end
  if opts.directory == '' then
    error('Session directory cannot be empty')
  end
  local directory = vim.fs.normalize(vim.fn.fnamemodify(opts.directory, ':p'))
  if vim.fn.isdirectory(directory) ~= 1 then
    error('Session directory does not exist: ' .. directory)
  end
  local location = { directory = directory }
  local mapping = util.capture_path_map()
  local expected_directory = vim.fs.normalize(mapping.to_host(mapping.to_server(directory)))
  local connection = server_job.ensure_server():await()
  local selected_session
  if opts.session_id then
    selected_session =
      resolve_session(opts.session_id, { connection = connection, location = location, mapping = mapping })
    if not selected_session then
      error('Session not found: ' .. opts.session_id)
    end
    local selected_directory = session_directory(selected_session)
    if selected_directory and vim.fs.normalize(selected_directory) ~= expected_directory then
      error('Session belongs to a different directory: ' .. selected_directory)
    end
  elseif not opts.new then
    local sessions =
      connection.operations.list_sessions_project(connection, location, mapping.to_server, mapping.to_host):await()
    for _, candidate in ipairs(sort_sessions(sessions)) do
      local candidate_directory = session_directory(candidate)
      if
        not candidate.parentID
        and candidate_directory
        and vim.fs.normalize(candidate_directory) == expected_directory
      then
        selected_session = candidate
        break
      end
    end
  end
  if not selected_session then
    selected_session = connection.operations
      .create_session(connection, location, { title = opts.title }, mapping.to_server, mapping.to_host)
      :await()
    if not selected_session then
      error('Failed to create session')
    end
  end
  selected_session = vim.tbl_extend('force', {}, selected_session, { location = location })
  M.open_session_in_tab(selected_session, directory, mapping):await()
  return selected_session
end)

---@param session_id string
---@return Promise<OpencodeSession|nil>
M.open_session_in_tab_by_id = Promise.async(function(session_id)
  local selected_session, mapping = resolve_session(session_id)
  if not selected_session then
    return nil
  end
  return M.open_session_in_tab(selected_session, nil, mapping):await()
end)

---Open a new session in a logical tab inside the Opencode panel.
---@param title? string Named tabs create the session up front; untitled ones stay empty until the first prompt.
---@return Promise<OpencodeSession|nil>
M.open_session_tab = Promise.async(function(title)
  local runtime = session_tabs.current()
  local directory = runtime and runtime.bound_directory
  if not title then
    return M.open_session_in_tab(nil, directory):await()
  end
  local target = {
    location = directory and { directory = directory } or current_location(),
    mapping = runtime and runtime.mapping or util.capture_path_map(),
  }
  local new_session = M.create_new_session(title, target):await()
  if not new_session then
    return nil
  end
  return M.open_session_in_tab(new_session, directory, target.mapping):await()
end)

---Switch to a logical tab inside the Opencode panel.
---@param tab_id string
---@return Promise<OpencodeSession|nil>
M.switch_session_tab = Promise.async(function(tab_id)
  local runtime = session_tabs.get(tab_id)
  if not runtime then
    return nil
  end

  if session_tabs.active_id() == tab_id then
    return runtime.active_session
  end

  session_tabs.set_context(context.get_context())
  if state.ui.is_visible() then
    ui.prepare_session_tab_switch()
    ui.hide_visible_windows(state.windows, true)
  end
  session_tabs.sync()
  session_tabs.activate(runtime)
  context.restore(session_tabs.get_context())

  if runtime.bound_directory then
    runtime.bound_editor_cwd = vim.fn.getcwd()
  end
  local focus = state.last_focused_opencode_window == 'output' and 'output' or 'input'
  M.open({
    focus = focus,
    new_session = false,
    open_action = 'restore_hidden',
    draft = runtime.active_session == nil,
  }):await()

  return runtime.active_session
end)

---Switch to a logical panel tab by its displayed index.
---@param index integer|string
---@return Promise<OpencodeSession|nil>
M.switch_session_tab_by_index = Promise.async(function(index)
  index = tonumber(index)
  if not index or index < 1 or index % 1 ~= 0 then
    return nil
  end

  local runtime = session_tabs.list()[index]
  if not runtime then
    return nil
  end

  return M.switch_session_tab(runtime.id):await()
end)

---Switch to the next or previous logical panel tab.
---@param direction 1|-1
---@return Promise<OpencodeSession|nil>
M.cycle_session_tab = Promise.async(function(direction)
  local tabs = session_tabs.list()
  if #tabs < 2 then
    return nil
  end

  local current_id = session_tabs.active_id()
  local current_index = 1
  for index, runtime in ipairs(tabs) do
    if runtime.id == current_id then
      current_index = index
      break
    end
  end

  local next_index = ((current_index - 1 + direction) % #tabs) + 1
  return M.switch_session_tab(tabs[next_index].id):await()
end)

---Close a logical panel tab.
---@param tab_id? string Close selected tab, or the active tab when omitted.
---@return boolean
function M.close_session_tab(tab_id)
  local runtime
  if tab_id then
    runtime = session_tabs.get(tab_id)
    if not runtime then
      return false
    end
  else
    runtime = session_tabs.current()
  end
  if not runtime then
    return false
  end

  local active_id = session_tabs.active_id()
  if tab_id and active_id ~= runtime.id then
    ui.delete_window_buffers(runtime.windows, runtime._hidden_buffers)
    session_tabs.remove(runtime)
    return true
  end

  local tabs = session_tabs.list()
  if #tabs == 1 then
    session_tabs.set_context(context.get_context())
    ui.teardown_visible_windows(state.windows)
    session_tabs.remove(runtime)
    state.session.clear_active()
    return true
  end

  local next_runtime
  for _, candidate in ipairs(tabs) do
    if candidate.id ~= runtime.id then
      next_runtime = candidate
      break
    end
  end

  session_tabs.set_context(context.get_context())
  if state.ui.is_visible() then
    ui.prepare_session_tab_switch()
    ui.hide_visible_windows(state.windows, true)
  end
  session_tabs.sync()
  ui.delete_window_buffers(runtime.windows, runtime._hidden_buffers)
  session_tabs.remove(runtime)
  session_tabs.activate(next_runtime)
  context.restore(session_tabs.get_context())

  M.open({
    focus = 'input',
    new_session = false,
    open_action = 'restore_hidden',
  })
  return true
end

---@param session_id? string
---@param tab_id? string
---@param opts? { count_abort?: boolean }
M.cancel = Promise.async(function(session_id, tab_id, opts)
  local target_runtime = tab_id and session_tabs.get(tab_id) or session_tabs.current()
  local target_session = target_runtime and target_runtime.active_session or (not tab_id and state.active_session)
  local observation = session_id and state.opencode_server and state.opencode_server:observe({ id = session_id })
    or state.session.active_observation()

  if observation then
    local pending_count = target_runtime
        and target_runtime.user_message_count
        and session_id
        and target_runtime.user_message_count[session_id]
      or nil
    local request_running = (tab_id and pending_count and pending_count > 0) or state.jobs.is_running()
    if request_running or (opts and opts.count_abort) then
      vim.g.opencode_abort_count = (vim.g.opencode_abort_count or 0) + 1
    end

    local observed = observation:read()
    for _, request in pairs(observed.permission_requests_by_id or {}) do
      if request.status == 'pending' and (not session_id or request.session_id == session_id) then
        pcall(function()
          observation:reply_permission(request.id, 'reject'):await()
        end)
      end
    end

    local ok, result = pcall(function()
      return observation:interrupt():await()
    end)

    if not ok then
      vim.notify('Abort error: ' .. vim.inspect(result), vim.log.levels.ERROR)
    end

    local connection = state.opencode_server
    if
      (vim.g.opencode_abort_count or 0) >= 3
      and connection
      and connection.can_release_process
      and connection:can_release_process()
    then
      vim.notify('Re-starting Opencode server', vim.log.levels.WARN)
      vim.g.opencode_abort_count = 0
      connection:close():await()
      state.jobs.clear_server()
      state.jobs.set_server(server_job.ensure_server():await() --[[@as OpencodeServer]])
    end
  end

  if
    target_session
    and target_session.id == (state.active_session and state.active_session.id)
    and state.ui.is_visible()
  then
    require('opencode.ui.footer').clear()
    input_window.set_content('')
    require('opencode.history').index = nil
    ui.focus_input()
  end
end)

M.opencode_ok = Promise.async(function()
  if vim.fn.executable(config.opencode_executable) == 0 then
    vim.notify(
      'opencode command not found - please install and configure opencode before using this plugin',
      vim.log.levels.ERROR
    )
    return false
  end

  if not state.opencode_cli_version then
    local promise = Promise.system({ config.opencode_executable, '--version' }):and_then(function(result)
      local out = (result and result.stdout or ''):gsub('%s+$', '')
      out = out:match('(%d+%%.%d+%%.%d+)') or out
      return Promise.new():resolve(out)
    end) ---@type Promise<string>
    state.jobs.set_opencode_cli_version(promise)
  end

  local required = state.required_version
  local current_version = state.opencode_cli_version:await()

  if not current_version or current_version == '' then
    vim.notify(string.format('Unable to detect opencode CLI version. Requires >= %s', required), vim.log.levels.ERROR)
    return false
  end

  if not util.is_version_greater_or_equal(current_version, required) then
    vim.notify(
      string.format('Unsupported opencode CLI version: %s. Requires >= %s', current_version, required),
      vim.log.levels.ERROR
    )
    return false
  end

  return true
end)

---@param completed_session OpencodeSession
local function notify_done_thinking(completed_session)
  local hook = config.hooks and config.hooks.on_done_thinking
  if not hook or not completed_session or not completed_session.id then
    return
  end
  pcall(hook, completed_session)
end

M._on_user_message_count_change = Promise.async(function()
  require('opencode.ui.renderer.flush').flush_pending_on_data_rendered()
end)

---Track a local send against its originating tab and session.
---@param tab_id? string
---@param session_id string
---@param delta integer
---@return Promise<nil>
function M.update_sent_message_count(tab_id, session_id, delta)
  local runtime = tab_id and session_tabs.get(tab_id)
  if tab_id and not runtime then
    return Promise.new():resolve(nil)
  end

  local counts = runtime and runtime.user_message_count or state.user_message_count
  local old_count = counts[session_id] or 0
  local new_count = math.max(0, old_count + delta)
  if tab_id then
    session_tabs.update_user_message_count(tab_id, session_id, delta)
  else
    local updated_counts = vim.deepcopy(counts)
    updated_counts[session_id] = new_count
    state.session.set_user_message_count(updated_counts)
  end
  return Promise.new():resolve(nil)
end

---Notify completion of the last outstanding local request for a session.
---@param session_id string
---@return Promise<nil>
M.on_session_request_completed = Promise.async(function(session_id)
  if not session_id or not (config.hooks and config.hooks.on_done_thinking) then
    return
  end

  local connection = state.opencode_server
  if not connection or not connection:is_ready() then
    return
  end
  local completed_session = connection.operations
    .get_session(connection, session_id, current_location(), util.apply_path_map, util.apply_reverse_path_map)
    :await()
  if completed_session then
    notify_done_thinking(completed_session)
  end
end)

M._on_current_permission_change = Promise.async(function(_, new, old)
  local permission_requested = #old < #new
  if config.hooks and config.hooks.on_permission_requested and permission_requested then
    local observation = state.session.active_observation()
    local local_session = observation and observation:read().session or {}
    pcall(config.hooks.on_permission_requested, local_session)
  end
end)

---@param cwd? string Directory from DirChanged; defaults to Neovim cwd.
M.handle_directory_change = Promise.async(function(cwd)
  directory_change_generation = directory_change_generation + 1
  local request = directory_change_generation
  cwd = cwd or vim.fn.getcwd()
  local locked = M.is_session_locked(cwd)
  log.debug('Working directory change %s', vim.inspect({ cwd = cwd, locked = locked }))

  if locked and state.active_session then
    local runtime = session_tabs.current()
    if runtime and runtime.bound_directory then
      runtime.bound_editor_cwd = cwd
    else
      state.context.set_current_cwd(cwd)
    end
    vim.notify(
      'Session locked, staying on [' .. state.active_session.id .. '] in new working dir [' .. cwd .. ']',
      vim.log.levels.INFO
    )
    return
  end

  if config.ui.restore_tabs_on_startup then
    local visible = state.ui.is_visible() or group_panel_visible
    local previous = session_tabs.current()
    local restoring = tab_persistence.restore(false, prepare_group_switch, cwd)
    if restoring then
      restoring:await()
    end
    -- A newer DirChanged owns the panel after an asynchronous lookup.
    if request ~= directory_change_generation or vim.fs.normalize(vim.fn.getcwd()) ~= vim.fs.normalize(cwd) then
      return
    end
    local current = session_tabs.current()
    if current ~= previous or group_panel_visible then
      context.restore(session_tabs.get_context())
      if visible then
        M.open({ focus = 'input', new_session = false, open_action = 'restore_hidden' }):await()
        if state.active_session then
          ui.render_output()
        end
      end
      group_panel_visible = false
    end
    for _, tab in ipairs(session_tabs.list()) do
      if tab.bound_directory then
        tab.bound_editor_cwd = cwd
      end
    end
    if current and not current.bound_directory then
      state.context.set_current_cwd(current.current_cwd or cwd)
    end
    return
  end

  vim.notify('Loading last session for new working dir [' .. cwd .. ']', vim.log.levels.INFO)

  local runtime = session_tabs.current()
  if runtime then
    runtime.bound_directory = nil
    runtime.bound_editor_cwd = nil
  end
  state.context.set_current_cwd(cwd)
  state.session.clear_active()
  context.unload_attachments()

  state.session.set_active(host_session(last_workspace_session():await() or M.create_new_session():await()))

  log.debug('Loaded session for new working dir ' .. vim.inspect({ session = state.active_session }))
end)

return M
