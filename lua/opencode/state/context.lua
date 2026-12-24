local store = require('opencode.state.store')

---@class OpencodeContextStateMutations
local M = {}

-- The latest admission belongs to the remote session, not to the tab displaying it.
---@type table<string,table<string,string>>
local accepted = {}

function M.reset_accepted()
  accepted = {}
end

function M.accepted(session_id)
  return accepted[session_id]
end

-- Undo must invalidate even the first in-flight request, before any fingerprints exist.
function M.begin_submission(session_id)
  accepted[session_id] = accepted[session_id] or {}
  return accepted[session_id]
end

function M.set_accepted(connection, session_id, fingerprints)
  if connection ~= store.get('opencode_server') then
    return
  end
  accepted[session_id] = fingerprints
  local active = store.get('active_session')
  if active and active.id == session_id then
    M.set_context_updated_at()
  end
end

---@param config OpencodeContextConfig|nil
function M.set_current_context_config(config)
  return store.set('current_context_config', config)
end

function M.update_current_context_config(change)
  return store.update('current_context_config', function(current)
    return vim.tbl_deep_extend('force', {}, current or {}, change)
  end)
end

function M.set_context_updated_at()
  return store.set('context_updated_at', (store.get('context_updated_at') or 0) + 1)
end

---@param cwd string|nil
function M.set_current_cwd(cwd)
  return store.set('current_cwd', cwd)
end

return M
