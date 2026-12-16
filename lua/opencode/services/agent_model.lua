local state = require('opencode.state')
local config_file = require('opencode.config_file')
local util = require('opencode.util')
local Promise = require('opencode.promise')
local log = require('opencode.log')
local session_tabs = require('opencode.state.session_tabs')

local M = {}

---Persist accepted message model/mode/variant to its originating tab, or global state when no tab owns it.
---@param tab_id? string
---@param update OpencodeSessionTabModelUpdate
function M.apply_message_update(tab_id, update)
  if tab_id then
    session_tabs.update_model_state(tab_id, update)
    return
  end

  if update.model then
    state.model.set_model(update.model)
  end
  if update.mode then
    state.model.set_mode(update.mode)
  end
  if update.variant then
    state.model.set_variant(update.variant)
  end
end

local function active_session_fact()
  local observation = state.session.active_observation()
  return observation and observation:read().session or nil
end

---Apply a selected model and remember it as the active mode's override.
---@param provider string
---@param model string
---@return string model_id
function M.set_model(provider, model)
  local model_id = string.format('%s/%s', provider, model)
  state.model.set_model(model_id)
  if state.current_mode then
    state.model.set_mode_model_override(state.current_mode, model_id)
  end
  return model_id
end

---Apply a variant and persist it for the selected model. Nil selects the default.
---@param variant? string
function M.set_variant(variant)
  state.model.set_variant(variant)
  local provider, model
  if state.current_model then
    provider, model = state.current_model:match('^(.-)/(.+)$')
  end
  if provider and model then
    require('opencode.model_state').set_variant(provider, model, variant)
  end
end

M.cycle_variant = Promise.async(function()
  if not state.current_model then
    log.notify('No model selected', vim.log.levels.WARN)
    return
  end

  local provider, model = state.current_model:match('^(.-)/(.+)$')
  if not provider or not model then
    return
  end

  local config_file = require('opencode.config_file')
  config_file.get_opencode_providers():await()
  local model_info = config_file.get_model_info(provider, model)

  if not model_info or not model_info.variants then
    log.notify('Current model does not support variants', vim.log.levels.WARN)
    return
  end

  local variants = {}
  for variant_name, _ in pairs(model_info.variants) do
    table.insert(variants, variant_name)
  end

  util.sort_by_priority(variants, function(item)
    return item
  end, { low = 1, medium = 2, high = 3 })

  if #variants == 0 then
    return
  end

  local total_count = #variants + 1

  local current_index
  if state.current_variant == nil then
    current_index = total_count
  else
    current_index = util.index_of(variants, state.current_variant) or 0
  end

  local next_index = (current_index % total_count) + 1

  local next_variant
  if next_index > #variants then
    next_variant = nil
  else
    next_variant = variants[next_index]
  end

  M.set_variant(next_variant)
end)

local function primary_mode(mode, default_mode, agents)
  if mode and vim.tbl_contains(agents, mode) then
    return mode
  end
  if default_mode and vim.tbl_contains(agents, default_mode) then
    return default_mode
  end
  return agents[1]
end

local function configured_model(cfg, mode)
  local model = cfg and cfg.agent and cfg.agent[mode] and cfg.agent[mode].model
  if model and model ~= '' then
    return model
  end
  if cfg and cfg.model and cfg.model ~= '' then
    return cfg.model
  end
end

local function catalog_default(catalog)
  local providers = vim.tbl_keys(catalog and catalog.default or {})
  table.sort(providers)
  local provider = providers[1]
  return provider and provider .. '/' .. catalog.default[provider]
end

--- Apply mode and resolve its associated model from config.
--- No session guards; callers are responsible for validation.
---@param mode string
local apply_mode = Promise.async(function(mode, target)
  local function current()
    return not target
      or (
        target.tab_id == state.active_session_tab
        and target.connection == state.opencode_server
        and (target.session and target.session.id) == (state.active_session and state.active_session.id)
      )
  end
  if not current() then
    return
  end
  state.model.set_mode(mode)
  local opencode_config = config_file.get_opencode_config(target):await() --[[@as OpencodeConfigFile]]

  local model = state.user_mode_model_map[mode] or configured_model(opencode_config, mode)
  if model and current() then
    state.model.set_model(model)
  end
end)

M.switch_to_mode = Promise.async(function(mode, target, agents)
  local session = active_session_fact()
  if session and session.parentID then
    log.notify('Cannot switch agent in child session', vim.log.levels.WARN)
    return false
  end

  if not mode or mode == '' then
    log.notify('Mode cannot be empty', vim.log.levels.ERROR)
    return false
  end

  local available_agents = agents or config_file.get_opencode_agents(target):await()

  if not vim.tbl_contains(available_agents, mode) then
    log.notify(
      string.format('Invalid mode "%s". Available modes: %s', mode, table.concat(available_agents, ', ')),
      vim.log.levels.ERROR
    )
    return false
  end

  apply_mode(mode, target):await()
  return true
end)

M.ensure_current_mode = Promise.async(function()
  local available_agents = config_file.get_opencode_agents():await()
  if not available_agents or #available_agents == 0 then
    log.notify('No available agents found', vim.log.levels.ERROR)
    return false
  end
  local mode = primary_mode(state.current_mode, require('opencode.config').default_mode, available_agents)
  if mode ~= state.current_mode then
    apply_mode(mode):await()
  end
  return true
end)

---@class InitializeCurrentModelOpts
---@field restore_from_messages? boolean Restore model/mode from the most recent session message
---@field is_current? fun(): boolean Prevent writes after the requesting session is detached

---@param opts? InitializeCurrentModelOpts
---@return string|nil The current model
M.initialize_current_model = Promise.async(function(opts)
  opts = opts or {}
  local function is_current()
    return not opts.is_current or opts.is_current()
  end
  if not is_current() then
    return
  end

  local observation = state.session.active_observation()
  local observed = observation and observation:read() or nil
  if opts.restore_from_messages and observed then
    -- The session fact is the server's own record of the selection; message
    -- history only approximates it and may fail to load at all.
    local fact = observed.session
    if fact and fact.agent then
      M.apply_server_agent(fact.agent)
    end
    local fact_model = fact and fact.model
    if fact_model and fact_model.providerID and fact_model.modelID then
      M.apply_server_selection(fact_model)
      return state.current_model
    end

    local order = observed.entry_order or {}
    local is_child = fact and fact.parentID ~= nil
    local start_idx, end_idx, step = #order, 1, -1
    if is_child then
      start_idx, end_idx, step = 1, #order, 1
    end
    for i = start_idx, end_idx, step do
      local entry = observed.entries_by_id[order[i]]
      if entry and entry.model and entry.model.modelID and entry.model.providerID then
        local model_str = entry.model.providerID .. '/' .. entry.model.modelID
        local should_restore_mode = false
        if entry.agent and not (fact and fact.agent) and state.current_mode ~= entry.agent then
          should_restore_mode = is_child
          if not should_restore_mode then
            local available_agents = config_file.get_opencode_agents():await()
            should_restore_mode = vim.tbl_contains(available_agents, entry.agent)
          end
        end
        if not is_current() then
          return
        end
        if state.current_model ~= model_str then
          state.model.set_model(model_str)
        end
        if should_restore_mode then
          state.model.set_mode(entry.agent)
        end
        return state.current_model
      end
    end
  end

  if state.current_model then
    return state.current_model
  end

  local cfg = config_file.get_opencode_config():await()
  if not is_current() then
    return
  end
  local model = configured_model(cfg, state.current_mode)
  if not model then
    local catalog = config_file.get_opencode_providers():await()
    if not is_current() then
      return
    end
    model = catalog_default(catalog)
  end
  if model then
    state.model.set_model(model)
  end

  return state.current_model
end)

---@class OpencodeCreationChoices: OpencodeSessionSelection
---@field default_mode? string
---@field mode_models table<string,string>

---@param owner OpencodeState|OpencodeSessionTabRuntime
---@return OpencodeCreationChoices
function M.capture_selection(owner)
  return {
    mode = owner.current_mode,
    model = owner.current_model,
    variant = owner.current_variant,
    default_mode = require('opencode.config').default_mode,
    mode_models = vim.deepcopy(owner.user_mode_model_map or {}),
  }
end

---Resolve missing fields in the creation request, without projecting them into a tab.
---@param connection OpencodeV1Connection|OpencodeV2Connection
---@param location OpencodeLocation
---@param choices OpencodeCreationChoices
---@param mapping? OpencodePathMapping
---@return OpencodeSessionSelection
M.resolve_session_selection = Promise.async(function(connection, location, choices, mapping)
  mapping = mapping or util.capture_path_map()
  local target = { connection = connection, location = location, mapping = mapping }
  local mode = primary_mode(choices.mode, choices.default_mode, config_file.get_opencode_agents(target):await())
  if not mode then
    error('Cannot resolve session agent')
  end
  local model = choices.model
  if mode ~= choices.mode then
    model = choices.mode_models[mode]
  end
  if not model then
    model = configured_model(config_file.get_opencode_config(target):await(), mode) or choices.model
  end
  if not model then
    model = catalog_default(
      connection.operations.get_model_catalog(connection, location, mapping.to_server, mapping.to_host):await()
    )
  end
  local variant = choices.variant
  if model ~= choices.model then
    variant = state.model.saved_variant(model)
  end
  return { mode = mode, model = model, variant = variant }
end)

---Apply a server-side model selection ({id or modelID, providerID, variant?})
---to local state; same-value calls are no-ops.
---@param model? table
function M.apply_server_selection(model)
  local model_id = model and (model.id or model.modelID)
  if not (model and model_id and model.providerID) then
    return
  end
  local model_str = model.providerID .. '/' .. model_id
  if state.current_model ~= model_str then
    state.model.set_model(model_str)
  end
  if model.variant ~= nil and state.current_variant ~= model.variant then
    state.model.set_variant(model.variant)
  end
end

---@param agent? string
function M.apply_server_agent(agent)
  if type(agent) ~= 'string' or agent == '' or state.current_mode == agent then
    return
  end
  state.model.set_mode(agent)
end

---Pull the authoritative session model from the server so state converges on
---panel open; live changes arrive via session.model.selected events.
---@return Promise|nil nil when there is no ready connection or active session
function M.sync_from_server()
  local connection = state.opencode_server
  local session = state.active_session
  if not (connection and session and session.id and connection:is_ready()) then
    return nil
  end
  return connection.operations
    .get_session(connection, session.id, session.location, util.apply_path_map, util.apply_reverse_path_map)
    :and_then(function(fact)
      M.apply_server_selection(fact and fact.model)
    end)
    :catch(function(err)
      log.warn('Failed to sync session model from server: %s', tostring(err))
    end)
end

return M
