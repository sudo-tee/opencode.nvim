local Promise = require('opencode.promise')
local sha1 = require('opencode.sha1')
local util = require('opencode.util')
local server_job = require('opencode.server_job')
local M = {
  config_promise = nil,
  project_promise = nil,
  providers_promise = nil,
}
local cache_connection

local function sync_cache_connection()
  local connection = require('opencode.state').opencode_server
  if connection ~= cache_connection then
    cache_connection = connection
    M.config_promise = nil
    M.project_promise = nil
    M.providers_promise = nil
  end
  return connection
end

local resource = Promise.async(function(name, location, connection, mapping)
  if not connection then
    connection = server_job.ensure_server():await()
    sync_cache_connection()
  end
  local operation = connection and connection.operations and connection.operations[name]
  if type(operation) ~= 'function' then
    error('Connection does not support ' .. name)
  end
  return operation(
    connection,
    location or { directory = require('opencode.state').current_cwd or vim.fn.getcwd() },
    mapping and mapping.to_server or util.apply_path_map,
    mapping and mapping.to_host or util.apply_reverse_path_map
  )
end)

---@type fun(target?: {connection:OpencodeServer, location:OpencodeLocation, mapping?:OpencodePathMapping}): Promise<OpencodeConfigFile|nil>
M.get_opencode_config = Promise.async(function(target)
  local request
  if not target then
    sync_cache_connection()
    request = M.config_promise
  end
  if not request then
    local mapping = target and target.mapping
    request = Promise.retry(function()
      return resource('get_config', target and target.location, target and target.connection, mapping)
    end, 3, 500)
    if not target then
      M.config_promise = request
    end
  end
  local ok, result = pcall(function()
    return request:await()
  end)

  if not ok then
    if M.config_promise == request then
      M.config_promise = nil
    end
    vim.notify('Error fetching Opencode config: ' .. vim.inspect(result), vim.log.levels.ERROR)
    return nil
  end

  return result
end)

---@type fun(directory?: string): Promise<OpencodeProject|nil>
M.get_opencode_project = Promise.async(function(directory)
  sync_cache_connection()
  if directory then
    return resource('get_current_project', { directory = directory }):await()
  end
  if not M.project_promise then
    M.project_promise = Promise.retry(function()
      return resource('get_current_project')
    end, 3, 500)
  end
  local ok, result = pcall(function()
    return M.project_promise:await()
  end)
  if not ok then
    M.project_promise = nil
    vim.notify('Error fetching Opencode project: ' .. vim.inspect(result), vim.log.levels.ERROR)
    return nil
  end

  return result --[[@as OpencodeProject|nil]]
end)

---Get the snapshot storage path for the current workspace
---Matches opencode's Global.Path.data + "snapshot" + projectId + Hash.fast(worktree)
---Can be overridden via config.snapshot_path (base path, project_id and worktree_hash are appended)
---@type fun(directory?: string): Promise<string>
M.get_workspace_snapshot_path = Promise.async(function(directory)
  local cwd = directory or vim.fn.getcwd()
  local project = M.get_opencode_project(cwd):await() --[[@as OpencodeProject|nil]]
  if not project then
    return ''
  end
  local data_home = require('opencode.config').snapshot_path
  if not data_home or data_home == '' then
    data_home = vim.uv.os_getenv('XDG_DATA_HOME')
    if not data_home or data_home == '' then
      data_home = vim.uv.os_homedir() .. '/.local/share'
    end
    data_home = vim.fs.joinpath(data_home, 'opencode')
  end
  local worktree_hash = sha1(cwd)
  if not worktree_hash then
    return ''
  end
  local path = vim.fs.joinpath(data_home, 'snapshot', project.id, worktree_hash)
  return vim.fs.normalize(path)
end)

---The server can answer a location's catalog before it has merged that location's
---config, so the answer read earlier for this connection can lack models or list
---ones the config replaces. A read still in flight is kept: its answer is as
---current as a new request's.
---@param opts? { refresh?: boolean } Read the catalog again instead of reusing the last settled answer
---@return Promise<OpencodeProvidersResponse|nil>
function M.get_opencode_providers(opts)
  sync_cache_connection()
  local request = M.providers_promise
  if not request or (opts and opts.refresh and request:is_resolved()) then
    request = resource('get_model_catalog')
    M.providers_promise = request
  end
  return request:catch(function(err)
    vim.notify('Error fetching Opencode providers: ' .. vim.inspect(err), vim.log.levels.ERROR)
    -- A refreshed request owns the cache now; a superseded failure must not drop it.
    if M.providers_promise == request then
      M.providers_promise = nil
    end
    return nil
  end)
end

--- Get model information for a specific provider and model
--- @param provider string Provider ID
--- @param model string Model ID
--- @return OpencodeModel|nil Model information with variants
M.get_model_info = function(provider, model)
  local providers_response = M.get_opencode_providers():peek()

  local providers = providers_response and providers_response.providers or {}

  local filtered_providers = vim.tbl_filter(function(p)
    return p.id == provider
  end, providers)

  if #filtered_providers == 0 then
    return nil
  end

  local model_info = filtered_providers[1] and filtered_providers[1].models and filtered_providers[1].models[model]
    or nil
  if not model_info or not model_info.variants or not vim.islist(model_info.variants) then
    return model_info
  end

  local normalized = vim.deepcopy(model_info)
  normalized.variants = {}
  for _, variant in ipairs(model_info.variants) do
    if type(variant) == 'table' and type(variant.id) == 'string' then
      normalized.variants[variant.id] = variant
    end
  end
  return normalized
end

---@type fun(target?: {connection:OpencodeServer, location:OpencodeLocation, mapping?:OpencodePathMapping}): Promise<string[]>
M.get_opencode_agents = Promise.async(function(target)
  local empty_agents = {}
  local mapping = target and target.mapping
  return Promise.retry(function()
    return resource('list_primary_agents', target and target.location, target and target.connection, mapping):and_then(
      function(agents)
        if agents and #agents > 0 then
          return agents
        end
        return Promise.new():reject(empty_agents)
      end
    )
  end, 3, 500)
    :catch(function(err)
      if err == empty_agents then
        return {}
      end
      return Promise.new():reject(err)
    end)
    :await()
end)

---@type fun(): Promise<string[]>
M.get_subagents = Promise.async(function()
  return resource('list_subagents'):await() or {}
end)

---@param target? OpencodeSubmissionTarget
---@return Promise<table<string, table>|nil>
function M.get_user_commands(target)
  target = target or require('opencode.state').session.submission_target()
  return resource('get_user_commands', target.location, target.connection, target.mapping)
end

---@param target? OpencodeSubmissionTarget
---@return Promise<OpencodeSkill[]>
function M.get_skills(target)
  local state = require('opencode.state')
  target = target or state.session.submission_target()
  local connection = target.connection or state.opencode_server
  if not (connection and connection.operations and connection.operations.list_skills) then
    return Promise.new():resolve({})
  end
  return resource('list_skills', target.location, connection, target.mapping)
end

---Does this opencode user command take arguments?
---@param command OpencodeCommand
---@return boolean
function M.command_takes_arguments(command)
  return command.template and command.template:find('$ARGUMENTS') ~= nil or false
end

return M
