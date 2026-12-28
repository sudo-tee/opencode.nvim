local store = require('opencode.state.store')
local log = require('opencode.log')
local renderer_context = require('opencode.ui.renderer.ctx')

---@class OpencodeSubmissionTurn
---@field source OpencodeSubmissionTarget
---@field target OpencodeSubmissionTarget
---@field context? OpencodeContext
---@field done Promise<nil>
---@field before? Promise<nil>
---@field dispatched? boolean Replacing the draft cannot cancel an operation already sent to the server.

---@class OpencodeSessionTabRuntime
---@field draft_creation? OpencodeDraftCreation
---@field prompt_denied? boolean Result of the last file guard on this tab.
---@field mapping? OpencodePathMapping Mapping of the bound session, independent of the foreground cwd.
---@field id string Logical panel-tab identifier
---@field group string Owning project/server group
---@field active_session OpencodeSession|nil
---@field windows OpencodeWindowState|nil Buffers and the currently mounted panel windows
---@field is_opening boolean
---@field input_content string[]
---@field is_opencode_focused boolean
---@field last_focused_opencode_window string|nil
---@field last_input_window_position integer[]|nil
---@field last_output_window_position integer[]|nil
---@field last_code_win_before_opencode integer|nil
---@field current_code_buf number|nil
---@field current_code_view table|nil
---@field saved_window_options table|nil
---@field display_route string|nil
---@field current_mode string|nil
---@field last_output number
---@field current_context_config OpencodeContextConfig|nil
---@field context_updated_at number|nil
---@field restore_points RestorePoint[]
---@field current_model string|nil
---@field user_mode_model_map table<string, string>
---@field current_model_info table|nil
---@field current_variant string|nil
---@field messages OpencodeMessage[]|nil
---@field current_message OpencodeMessage|nil
---@field pending_permissions PermissionRequest[]
---@field pending_prompt_permissions PermissionRequest[]
---@field pending_questions OpencodeQuestionRequest[]
---@field cost number
---@field tokens_count number
---@field user_message_count table<string, number>
---@field pre_zoom_width integer|nil
---@field last_window_width_ratio number|nil
---@field current_cwd string|nil
---@field bound_directory? string Explicit directory owned by this logical tab
---@field bound_editor_cwd? string Last observed Neovim cwd; distinguishes a binding from an actual directory change
---@field session_locked boolean|nil
---@field _hidden_buffers OpencodeHiddenBuffers|nil
---@field context_data OpencodeContext|nil
---@field renderer_context RendererCtx Renderer state and subscriptions owned by this tab
---@field model_restored_session_id string|nil Session whose saved model has been adopted
---@field background_notifications table<string, boolean> Notifications emitted for pending background prompts

---@class OpencodeSessionTabStateMutations
local M = {}

local RUNTIME_KEYS = {
  'active_session',
  'windows',
  'is_opening',
  'input_content',
  'is_opencode_focused',
  'last_focused_opencode_window',
  'last_input_window_position',
  'last_output_window_position',
  'last_code_win_before_opencode',
  'current_code_buf',
  'current_code_view',
  'saved_window_options',
  'display_route',
  'current_mode',
  'last_output',
  'current_context_config',
  'context_updated_at',
  'restore_points',
  'current_model',
  'user_mode_model_map',
  'current_model_info',
  'current_variant',
  'messages',
  'current_message',
  'pending_permissions',
  'cost',
  'tokens_count',
  'user_message_count',
  'pre_zoom_width',
  'last_window_width_ratio',
  'current_cwd',
  'session_locked',
  '_hidden_buffers',
}

local UI_KEYS = {
  windows = true,
  input_content = true,
  is_opencode_focused = true,
  last_focused_opencode_window = true,
  last_input_window_position = true,
  last_output_window_position = true,
  last_code_win_before_opencode = true,
  current_code_buf = true,
  current_code_view = true,
  saved_window_options = true,
  display_route = true,
  pre_zoom_width = true,
  last_window_width_ratio = true,
  _hidden_buffers = true,
}

local runtimes = {}
local next_id = 1
local setup_done = false
local active_group = ''
---@type table<string, string>
local group_selection = {}

local function notify_change()
  store.update('session_tabs_changed', function(current)
    return (current or 0) + 1
  end)
end

local function new_id()
  local id = 'tab-' .. next_id
  next_id = next_id + 1
  return id
end

local function default_runtime(id)
  return {
    id = id,
    group = active_group,
    active_session = nil,
    windows = nil,
    is_opening = false,
    input_content = {},
    is_opencode_focused = false,
    last_focused_opencode_window = nil,
    last_input_window_position = nil,
    last_output_window_position = nil,
    last_code_win_before_opencode = nil,
    current_code_buf = nil,
    current_code_view = nil,
    saved_window_options = nil,
    display_route = nil,
    current_mode = nil,
    last_output = 0,
    current_context_config = nil,
    context_updated_at = nil,
    restore_points = {},
    current_model = nil,
    user_mode_model_map = {},
    current_model_info = nil,
    current_variant = nil,
    messages = nil,
    current_message = nil,
    pending_permissions = {},
    pending_prompt_permissions = {},
    pending_questions = {},
    cost = 0,
    tokens_count = 0,
    user_message_count = {},
    pre_zoom_width = nil,
    last_window_width_ratio = nil,
    current_cwd = vim.fn.getcwd(),
    session_locked = nil,
    _hidden_buffers = nil,
    context_data = nil,
    renderer_context = renderer_context.new(),
    background_notifications = {},
  }
end

local function copy_from_store(runtime)
  for _, key in ipairs(RUNTIME_KEYS) do
    ---@diagnostic disable-next-line: generic-constraint-mismatch
    runtime[key] = store.get(key)
  end
end

local function copy_to_store(runtime)
  for _, key in ipairs(RUNTIME_KEYS) do
    ---@diagnostic disable-next-line: generic-constraint-mismatch
    store.set(key, runtime[key])
  end
end

local function clear_ui(runtime)
  local defaults = default_runtime(runtime.id)
  for key, _ in pairs(UI_KEYS) do
    runtime[key] = defaults[key]
  end
end

local function normalize_session(session)
  if type(session) ~= 'table' or session.location ~= nil or type(session.directory) ~= 'string' then
    return session
  end

  local normalized = vim.deepcopy(session)
  normalized.location = { directory = normalized.directory }
  return normalized
end

local function runtime_from_current(id, preserve_ui)
  local runtime = default_runtime(id)
  copy_from_store(runtime)
  if not preserve_ui then
    clear_ui(runtime)
  end
  runtime.id = id
  return runtime
end

local function capture_runtime(id)
  local runtime = runtimes[id]
  if not runtime then
    return nil
  end

  local session = runtime.active_session
  copy_from_store(runtime)
  runtime.active_session = session
  runtime.id = id
  return runtime
end

---@param session_id string
---@return OpencodeSessionTabRuntime|nil
function M.owner_of(session_id)
  for _, runtime in pairs(runtimes) do
    local active = runtime.active_session
    if active and active.id == session_id then
      return runtime
    end
  end
  return nil
end

---@param context string Operation that just changed the tab registry
local function verify_unique_session_tabs(context)
  local seen = {}
  for _, runtime in pairs(runtimes) do
    local session_id = runtime.active_session and runtime.active_session.id
    if session_id then
      local owner = rawget(seen, session_id)
      if owner then
        error(('session %s is bound to both tab %s and tab %s after %s'):format(session_id, owner, runtime.id, context))
      end
      seen[session_id] = runtime.id
    end
  end
end

---@param group? string Omitted includes every group
---@return OpencodeSessionTabRuntime[]
local function list(group)
  M.sync()
  local tabs = {}
  for _, runtime in pairs(runtimes) do
    if not group or runtime.group == group then
      table.insert(tabs, runtime)
    end
  end
  table.sort(tabs, function(a, b)
    local a_order = tonumber(a.id:match('(%d+)$')) or 0
    local b_order = tonumber(b.id:match('(%d+)$')) or 0
    return a_order < b_order
  end)
  return tabs
end

---@param group? string Defaults to the active project group
---@return OpencodeSessionTabRuntime[]
function M.list(group)
  return list(group or active_group)
end

---@return OpencodeSessionTabRuntime[]
function M.all()
  return list()
end

---Adopt the initial registry, or park it and resume another project's runtimes.
---Inactive runtimes remain addressable by id for in-flight sends and notifications.
---@param group string
---@param cwd string
function M.switch_group(group, cwd)
  M.sync()
  if active_group == '' then
    for _, runtime in pairs(runtimes) do
      runtime.group = group
      if not runtime.active_session and not runtime.bound_directory then
        runtime.current_cwd = cwd
      end
    end
    active_group = group
    local current = runtimes[store.get('active_session_tab')]
    if current and not current.active_session and not current.bound_directory then
      store.set('current_cwd', cwd)
    end
    return
  end
  group_selection[active_group] = M.active_id()
  active_group = group
  local selected = group_selection[group] and runtimes[group_selection[group]]
  if not selected then
    selected = M.list(group)[1]
  end
  if not selected then
    selected = default_runtime(new_id())
    selected.current_cwd = cwd
    runtimes[selected.id] = selected
  end
  M.activate(selected)
  notify_change()
end

---@param id string
---@return OpencodeSessionTabRuntime|nil
function M.get(id)
  return runtimes[id]
end

---@param session_id string|nil
---@return OpencodeSessionTabRuntime|nil
function M.find_by_session_id(session_id)
  if not session_id or session_id == '' then
    return nil
  end

  M.sync()
  for _, runtime in pairs(runtimes) do
    if runtime.active_session and runtime.active_session.id == session_id then
      return runtime
    end

    local render_state = runtime.renderer_context and runtime.renderer_context.render_state
    if render_state and render_state.get_task_part_by_child_session then
      local ok, task_part = pcall(render_state.get_task_part_by_child_session, render_state, session_id)
      if not ok then
        log.warn('task part lookup failed for %s: %s', session_id, tostring(task_part))
      elseif task_part then
        return runtime
      end
    end
  end
end

---@param tab_id string
---@param permission PermissionRequest
function M.add_pending_permission(tab_id, permission)
  local runtime = runtimes[tab_id]
  if not runtime or not permission or not permission.id then
    return
  end

  for index, existing in ipairs(runtime.pending_prompt_permissions) do
    if existing.id == permission.id then
      runtime.pending_prompt_permissions[index] = permission
      notify_change()
      return
    end
  end

  table.insert(runtime.pending_prompt_permissions, permission)
  notify_change()
end

---@param tab_id string
---@param permission_id string
function M.remove_pending_permission(tab_id, permission_id)
  local runtime = runtimes[tab_id]
  if not runtime or not permission_id then
    return
  end

  for index, permission in ipairs(runtime.pending_prompt_permissions) do
    if permission.id == permission_id then
      table.remove(runtime.pending_prompt_permissions, index)
      notify_change()
      return
    end
  end
end

---@param tab_id string
---@param question OpencodeQuestionRequest
function M.add_pending_question(tab_id, question)
  local runtime = runtimes[tab_id]
  if not runtime or not question or not question.id then
    return
  end

  for index, existing in ipairs(runtime.pending_questions) do
    if existing.id == question.id then
      runtime.pending_questions[index] = question
      notify_change()
      return
    end
  end

  table.insert(runtime.pending_questions, question)
  notify_change()
end

---@param tab_id string
---@param question_id string
function M.remove_pending_question(tab_id, question_id)
  local runtime = runtimes[tab_id]
  if not runtime or not question_id then
    return
  end

  for index, question in ipairs(runtime.pending_questions) do
    if question.id == question_id then
      table.remove(runtime.pending_questions, index)
      notify_change()
      return
    end
  end
end

---@param tab_id string
function M.clear_pending_prompts(tab_id)
  local runtime = runtimes[tab_id]
  if not runtime then
    return
  end

  local active = M.active_id() == tab_id
  local has_pending = #runtime.pending_permissions > 0
    or #runtime.pending_prompt_permissions > 0
    or #runtime.pending_questions > 0
  if active then
    has_pending = has_pending or #(store.get('pending_permissions') or {}) > 0
  end
  if not has_pending then
    return
  end

  runtime.pending_permissions = {}
  runtime.pending_prompt_permissions = {}
  runtime.pending_questions = {}
  if active then
    store.batch(function()
      store.set('pending_permissions', {})
    end)
  end
  notify_change()
end

---@return OpencodeSessionTabRuntime|nil
function M.current()
  local runtime = runtimes[store.get('active_session_tab')]
  ---@diagnostic disable-next-line: unnecessary-if
  if runtime then
    capture_runtime(runtime.id)
  end
  return runtime
end

---@return string|nil
function M.active_id()
  return store.get('active_session_tab')
end

---@param group string
---@return string|nil
function M.selection(group)
  return group == active_group and M.active_id() or group_selection[group]
end

---@return boolean
function M.is_current_bound()
  return M.current() ~= nil
end

---@param id? string
function M.sync(id)
  id = id or store.get('active_session_tab')
  if id and runtimes[id] then
    capture_runtime(id)
  end
end

---@param context_data OpencodeContext|nil
function M.set_context(context_data)
  local runtime = M.current()
  if runtime then
    runtime.context_data = vim.deepcopy(context_data --[[@as table]]) --[[@as OpencodeContext?]]
  end
end

---@return OpencodeContext|nil
function M.get_context()
  local runtime = M.current()
  return runtime and runtime.context_data or nil
end

---@param tab_id string
---@param session_id string
---@param delta integer
function M.update_user_message_count(tab_id, session_id, delta)
  local runtime = runtimes[tab_id]
  if not runtime then
    return
  end

  ---@type table<string, number>
  local counts = vim.deepcopy(runtime.user_message_count or {})
  local next_count = (counts[session_id] or 0) + delta
  counts[session_id] = math.max(0, next_count)
  runtime.user_message_count = counts

  if store.get('active_session_tab') == tab_id then
    store.set('user_message_count', counts)
  end
end

---@class OpencodeSessionTabModelUpdate
---@field model? string
---@field mode? string
---@field variant? string

---@param tab_id string
---@param update OpencodeSessionTabModelUpdate
function M.update_model_state(tab_id, update)
  local runtime = runtimes[tab_id]
  if not runtime then
    return
  end

  if update.model ~= nil then
    if runtime.current_model ~= update.model then
      runtime.current_variant = require('opencode.state.model').saved_variant(update.model)
    end
    runtime.current_model = update.model
  end
  if update.mode ~= nil then
    runtime.current_mode = update.mode
  end
  if update.variant ~= nil then
    runtime.current_variant = update.variant
  end

  if store.get('active_session_tab') == tab_id then
    store.batch(function()
      if update.model ~= nil then
        store.set('current_model', update.model)
        store.set('current_variant', runtime.current_variant)
      end
      if update.mode ~= nil then
        store.set('current_mode', update.mode)
      end
      if update.variant ~= nil then
        store.set('current_variant', update.variant)
      end
    end)
  end
end

-- Admission follows the remote session; attachment edits follow the originating draft.
---@type OpencodeSubmissionTurn[]
local turns = {}

function M.edit_captures(drop, tab_id)
  for _, turn in ipairs(turns) do
    if not turn.target.revoked and turn.source.tab_id == tab_id and turn.context then
      drop(turn.context)
    end
  end
end

local function belongs(turn, session_id, tab_id, connection)
  local target = turn.source
  return (not turn.target.revoked or turn.dispatched)
    and (target.session and target.session.id) == session_id
    and (session_id or target.tab_id == tab_id)
    and (not target.connection or target.connection == connection)
end

local function mount_current(preserve_ui)
  local runtime = runtime_from_current(new_id(), preserve_ui)
  runtimes[runtime.id] = runtime
  for _, turn in ipairs(turns) do
    if not turn.source.tab_id then
      turn.source.tab_id = runtime.id
    end
  end
  renderer_context.select(runtime.renderer_context)
  store.set('active_session_tab', runtime.id)
  verify_unique_session_tabs('mount_current')
  return runtime
end

---@param turn OpencodeSubmissionTurn
function M.enqueue(turn)
  local target = turn.source
  for i = #turns, 1, -1 do
    if belongs(turns[i], target.session and target.session.id, target.tab_id, target.connection) then
      turn.before = turns[i].done
      break
    end
  end
  turns[#turns + 1] = turn
end

function M.release_turn(turn)
  for i, pending in ipairs(turns) do
    if pending == turn then
      table.remove(turns, i)
      return
    end
  end
end

---@return OpencodeSessionTabRuntime
function M.ensure_current()
  local id = store.get('active_session_tab')
  if id and runtimes[id] then
    capture_runtime(id)
    renderer_context.select(runtimes[id].renderer_context)
    return runtimes[id]
  end

  local session = store.get('active_session')
  local existing = session and session.id and M.owner_of(session.id)
  if existing then
    M.activate(existing)
    return existing
  end

  return mount_current(false)
end

---@param runtime OpencodeSessionTabRuntime
function M.activate(runtime)
  if type(runtime) == 'string' then
    runtime = runtimes[runtime]
  end
  if not runtime then
    return false
  end

  local previous_id = store.get('active_session_tab')
  if previous_id and previous_id ~= runtime.id then
    capture_runtime(previous_id)
  end

  renderer_context.select(runtime.renderer_context)
  if previous_id ~= runtime.id then
    store.batch(function()
      copy_to_store(runtime)
      store.set('active_session_tab', runtime.id)
    end)
  else
    capture_runtime(runtime.id)
  end

  verify_unique_session_tabs('activate')
  return true
end

---@param session OpencodeSession|nil
---@return OpencodeSessionTabRuntime
function M.create(session, mapping)
  if session and session.id then
    local existing = M.owner_of(session.id)
    if existing then
      log.warn('session %s already has tab %s; reusing it instead of creating a second one', session.id, existing.id)
      return existing
    end
  end

  local runtime = runtime_from_current(new_id(), false)
  runtime.active_session = normalize_session(session)
  if runtime.active_session and runtime.active_session.location then
    runtime.mapping = mapping or require('opencode.util').capture_path_map()
  end
  runtime.messages = nil
  runtime.current_message = nil
  runtime.pending_permissions = {}
  runtime.pending_prompt_permissions = {}
  runtime.pending_questions = {}
  runtime.restore_points = {}
  runtime.user_message_count = {}
  runtime.cost = 0
  runtime.tokens_count = 0
  runtimes[runtime.id] = runtime
  notify_change()
  verify_unique_session_tabs('create')
  return runtime
end

---@param runtime OpencodeSessionTabRuntime
---@param session OpencodeSession?
---@param connection OpencodeServer
---@param source? OpencodeSessionTabRuntime Placeholder being restored, possibly in the same tab.
function M.continue_submissions(runtime, session, connection, source)
  local origin = source or runtime
  local from, to = origin.active_session and origin.active_session.id, session and session.id
  local previous
  for _, turn in ipairs(turns) do
    local target = turn.source
    if not turn.target.revoked and target.tab_id == origin.id and belongs(turn, from, origin.id, connection) then
      local location = session and session.location or target.location
      turn.source = vim.tbl_extend('force', target, {
        tab_id = runtime.id,
        session = session,
        connection = connection,
        location = location,
        server_directory = source and target.mapping.to_server(location.directory) or target.server_directory,
        restored_from = source and origin.id or target.restored_from,
      })
      -- Restoring a draft can discover an earlier admission in the same remote session.
      turn.before = previous or turn.before
    end
    if belongs(turn, to, runtime.id, connection) then
      previous = turn.done
    end
  end
end

---@param runtime OpencodeSessionTabRuntime
---@param invocation? OpencodeSubmissionTarget Only this run_new requested the replacement.
---@param connection OpencodeServer
function M.replace_draft(runtime, invocation, connection)
  for _, turn in ipairs(turns) do
    if turn.source.tab_id == runtime.id then
      if invocation and turn.target == invocation then
        turn.source = vim.tbl_extend('force', invocation, { tab_id = runtime.id, connection = connection })
      else
        turn.target.revoked = true
      end
    end
  end
  local entry = runtime.draft_creation
  if entry then
    runtime.draft_creation = nil
    entry.cancel()
  end
end

---@param runtime OpencodeSessionTabRuntime
---@param session OpencodeSession|nil
function M.set_session(runtime, session, mapping)
  if (runtime.active_session and runtime.active_session.id) ~= (session and session.id) then
    runtime.prompt_denied = nil
    runtime.mapping = session and (mapping or (session.location and require('opencode.util').capture_path_map()))
  end
  runtime.active_session = normalize_session(session)
  verify_unique_session_tabs('set_session')
  notify_change()
end

---@param runtime OpencodeSessionTabRuntime
function M.remove(runtime)
  if not runtime then
    return
  end
  if runtime.draft_creation then
    runtime.draft_creation.cancel()
  end
  runtime.renderer_context:close()
  runtimes[runtime.id] = nil
  notify_change()
  verify_unique_session_tabs('remove')
  if store.get('active_session_tab') == runtime.id then
    renderer_context.select()
    store.set('active_session_tab', nil)
  end
end

---Reset the in-memory tab registry. Intended for teardown and tests.
function M.reset()
  turns = {}
  for _, runtime in pairs(runtimes) do
    runtime.renderer_context:close()
  end
  renderer_context.select()
  runtimes = {}
  active_group = ''
  group_selection = {}
  next_id = 1
  setup_done = false
  store.set_raw('active_session_tab', nil)
end

function M.setup()
  if setup_done then
    return
  end
  setup_done = true

  mount_current(true)
end

return M
