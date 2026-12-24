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
    location = util.host_location(tab.mapping, location, active.location)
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

---@param target? { session?: OpencodeSession, connection?: OpencodeServer, mapping?: OpencodePathMapping }
---@return OpencodeObservation|nil
function M.active_observation(target)
  local ref = store.get('active_session')
  local connection = store.get('opencode_server')
  if target then
    ref, connection = target.session, target.connection
  end
  if not ref or not connection or not connection:is_ready() then
    return nil
  end
  return M.observe(connection, ref, target)
end

function M.observe(connection, ref, owner)
  if ref.location then
    owner = owner or session_tabs.owner_of(ref.id)
    local map = owner and owner.mapping and owner.mapping.to_server or util.apply_path_map
    return connection:observe({ id = ref.id, location = { directory = map(ref.location.directory) } })
  end
  return connection:observe(ref)
end

function M.submission_owner()
  return {
    tab_id = store.get('active_session_tab'),
    connection = store.get('opencode_server'),
    session = store.get('active_session'),
  }
end

function M.submission_origin(new_session, target)
  target = target or M.submission_owner()
  if new_session then
    target.session = nil
  end
  local session = target.session
  local tab = target.tab_id and session_tabs.get(target.tab_id)
  local mapping = not new_session and tab and tab.mapping or util.capture_path_map()
  if tab and session then
    tab.mapping = mapping
  end
  local location = session and session.location
  if not location and not new_session and (tab or session) then
    local windows = store.get('windows')
    local buf = vim.api.nvim_get_current_buf()
    local in_panel = windows and (buf == windows.input_buf or buf == windows.output_buf)
    location =
      { directory = (tab and tab.bound_directory) or (in_panel and store.get('current_cwd')) or vim.fn.getcwd() }
  end
  target.mapping, target.location = mapping, vim.deepcopy(location or { directory = vim.fn.getcwd() })
  return target
end

---@param new_session? boolean
---@return OpencodeSubmissionTarget
function M.submission_target(new_session, origin)
  local target = origin or M.submission_origin(new_session)
  local observation = target.session and M.active_observation(target)
  local fact = observation and observation:read().session
  if fact and fact.location then
    target.server_directory = fact.location.directory
    target.location = vim.deepcopy(util.host_location(target.mapping, fact.location, target.session.location))
  end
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

function M.in_foreground(target)
  local active = store.get('active_session')
  return not target.revoked
    and (not target.connection or target.connection == store.get('opencode_server'))
    and (not target.tab_id or target.tab_id == store.get('active_session_tab'))
    and (target.session and target.session.id) == (active and active.id)
end

---@param count table<string, number>
function M.set_user_message_count(count)
  local result = store.set('user_message_count', count)
  session_tabs.sync()
  return result
end

return M
