local store = require('opencode.state.store')
local session_tabs = require('opencode.state.session_tabs')
local util = require('opencode.util')

---@class OpencodeSessionStateMutations
local M = {}

---The active tab is the session owner; the store only projects it.
---A session never migrates between tabs: activating a session someone else owns
---activates that owner instead.
---@param session OpencodeSession|nil
local function bind_active_tab(session, mapping)
  local runtime = session_tabs.current()
  if not runtime then
    return
  end
  local owner = session and session.id and session_tabs.owner_of(session.id)
  if owner and owner.id ~= runtime.id then
    session_tabs.activate(owner)
    return
  end
  session_tabs.set_session(runtime, session, mapping)
end

---@param session OpencodeSession|nil
function M.set_active(session, mapping)
  local ref
  if session then
    if type(session.id) ~= 'string' or session.id == '' then
      error('active session requires an id')
    end
    local location = session.location
    if location == nil and type(session.directory) == 'string' then
      location = { directory = session.directory }
    end
    ref = { id = session.id, location = vim.deepcopy(location), title = session.title }
  end
  local previous = store.get('active_session')
  local previous_id = type(previous) == 'table' and previous.id or nil
  if previous_id ~= (ref and ref.id or nil) then
    local runtime = session_tabs.current()
    if runtime then
      runtime.model_restored_session_id = nil
      session_tabs.clear_pending_prompts(runtime.id)
    end
  end

  bind_active_tab(ref, mapping)
  local result = store.batch(function()
    store.set('restore_points', {})
    store.set('last_sent_context', nil)
    store.set('user_message_count', {})
    store.set('cost', type(session) == 'table' and session.cost or 0)
    return store.set('active_session', ref)
  end)
  session_tabs.sync()
  return result
end

---@param session OpencodeSession
---@return table|nil
function M.update_active_metadata(session)
  local active = store.get('active_session')
  if type(active) ~= 'table' or type(session) ~= 'table' or active.id ~= session.id then
    return active
  end

  local location = session.location
  if location == nil and type(session.directory) == 'string' then
    location = { directory = session.directory }
  end
  local tab = session_tabs.current()
  if location and tab then
    tab.mapping = tab.mapping or util.capture_path_map()
    location = { directory = tab.mapping.to_host(location.directory) }
  end
  local updated = { id = active.id, location = vim.deepcopy(location or active.location), title = session.title }
  if vim.deep_equal(active, updated) then
    return active
  end

  bind_active_tab(updated)
  local result = store.set('active_session', updated)
  session_tabs.sync()
  return result
end

---@return OpencodeObservation|nil
function M.active_observation()
  local ref = store.get('active_session')
  local connection = store.get('opencode_server')
  if not ref or not connection or not connection:is_ready() then
    return nil
  end
  return M.observe(connection, ref, session_tabs.current())
end

function M.observe(connection, ref, tab)
  if ref.location and tab and tab.mapping then
    return connection:observe({ id = ref.id, location = { directory = tab.mapping.to_server(ref.location.directory) } })
  end
  return connection:observe(ref)
end

---@param new_session? boolean
---@return OpencodeSubmissionTarget
function M.submission_target(new_session)
  local target = { tab_id = store.get('active_session_tab'), connection = store.get('opencode_server') }
  local tab = session_tabs.current()
  target.mapping = not new_session and tab and tab.mapping or util.capture_path_map()
  if new_session or (not target.tab_id and not store.get('active_session')) then
    target.location = { directory = vim.fn.getcwd() }
  else
    target.session = store.get('active_session')
    local observation = M.active_observation()
    local fact = observation and observation:read().session
    if tab and target.session then
      tab.mapping = target.mapping
    end
    local windows = store.get('windows')
    local buf = vim.api.nvim_get_current_buf()
    local in_panel = windows and (buf == windows.input_buf or buf == windows.output_buf)
    target.server_directory = fact and fact.location and fact.location.directory
    target.location = (target.server_directory and { directory = target.mapping.to_host(target.server_directory) })
      or (target.session and target.session.location)
      or { directory = (tab and tab.bound_directory) or (in_panel and store.get('current_cwd')) or vim.fn.getcwd() }
  end
  target.location = vim.deepcopy(target.location)
  target.server_directory = target.server_directory or target.mapping.to_server(target.location.directory)
  return target
end

function M.clear_active()
  if store.get('active_session') then
    local runtime = session_tabs.current()
    if runtime then
      runtime.model_restored_session_id = nil
      session_tabs.clear_pending_prompts(runtime.id)
    end
  end

  bind_active_tab(nil)
  local result = store.batch(function()
    store.set('restore_points', {})
    store.set('last_sent_context', nil)
    store.set('user_message_count', {})
    store.set('cost', 0)
    return store.set('active_session', nil)
  end)
  session_tabs.sync()
  return result
end

---@return boolean
function M.is_locked()
  return store.get('session_locked') == true
end

---@param value boolean|nil nil = inherit default
function M.set_locked(value)
  if value == nil then
    store.set_raw('session_locked', nil)
  else
    store.set('session_locked', value and true or false)
  end
  session_tabs.sync()
end

---@return boolean new_value
function M.toggle_locked()
  local new_value = not M.is_locked()
  M.set_locked(new_value)
  return new_value
end

---@param points RestorePoint[]
function M.set_restore_points(points)
  local result = store.set('restore_points', points)
  session_tabs.sync()
  return result
end

function M.reset_restore_points()
  local result = store.set('restore_points', {})
  session_tabs.sync()
  return result
end

---@param context OpencodeContext|nil
function M.set_last_sent_context(context)
  local result = store.set('last_sent_context', context)
  session_tabs.sync()
  return result
end

---@param count table<string, number>
function M.set_user_message_count(count)
  local result = store.set('user_message_count', count)
  session_tabs.sync()
  return result
end

return M
