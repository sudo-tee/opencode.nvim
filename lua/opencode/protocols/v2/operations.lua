local util = require('opencode.util')
local Promise = require('opencode.promise')
local http = require('opencode.protocols.http')
local transport = require('opencode.transport')

---@diagnostic disable-next-line: missing-fields
local M = {} --[[@as OpencodeV2Operations]]

---@param location OpencodeLocation
---@param path_map? OpencodeV2PathMap
---@return string
local function location_directory(location, path_map)
  return http.location_directory('V2', location, path_map)
end

local json_request = http.json_request
local map_paths = http.map_paths
local require_table = http.require_table

-- Git doubles the context when deciding whether to merge hunks. Use the largest
-- context whose doubled value fits a signed 32-bit integer, rather than the
-- server's INT_MAX default. This still includes effectively the whole file for
-- side-by-side reconstruction.
local FULL_FILE_CONTEXT = math.floor((2 ^ 31 - 1) / 2)

---@param connection OpencodeV2Connection
---@param attachments boolean
---@return Promise<boolean>
local function require_skill_support(connection, attachments)
  return json_request(connection, 'V2 skill capabilities', 'GET', '/openapi.json'):and_then(function(spec)
    local path = attachments and '/api/session/{sessionID}/prompt' or '/api/experimental/session/{sessionID}/skill'
    local operation = spec.paths[path] and spec.paths[path].post
    if not operation then
      error('OpenCode server does not support native skill activation; update the OpenCode CLI', 0)
    end
    if attachments and not operation.requestBody.content['application/json'].schema.properties.skills then
      error('OpenCode server does not support prompt skill attachments; update the OpenCode CLI', 0)
    end
    return true
  end)
end

---@param connection OpencodeV2Connection
---@param operation string
---@param method OpencodeHttpMethod
---@param path string
---@param body? any
---@param query? table<string, any>
---@return Promise<boolean>
local function empty_request(connection, operation, method, path, body, query)
  return transport
    .request(connection, {
      method = method,
      path = path,
      query = query and http.query_string(query) or nil,
      body = body ~= nil and vim.json.encode(body) or nil,
    })
    :and_then(function(response)
      if response.status < 200 or response.status >= 300 then
        error(string.format('%s HTTP %d: %s', operation, response.status, response.body), 0)
      end
      if response.status ~= 204 or response.body ~= '' then
        error(operation .. ' returned an invalid empty response', 0)
      end
      return true
    end)
end

---@generic T
---@param operation string
---@param value any
---@param reverse_path_map? OpencodeV2PathMap
---@return T
local function unwrap_data(operation, value, reverse_path_map)
  if type(value) ~= 'table' or value.data == nil then
    error(operation .. ' returned an invalid data envelope', 0)
  end
  return map_paths(value.data, reverse_path_map)
end

---@param operation string
---@param value any
---@param reverse_path_map? OpencodeV2PathMap
---@return OpencodeV2Page<table>
local function unwrap_page(operation, value, reverse_path_map)
  if type(value) ~= 'table' or type(value.data) ~= 'table' then
    error(operation .. ' returned an invalid page envelope', 0)
  end
  if value.cursor ~= nil and type(value.cursor) ~= 'table' then
    error(operation .. ' returned an invalid cursor', 0)
  end
  local cursor = {}
  for _, direction in ipairs({ 'previous', 'next' }) do
    local item = value.cursor and value.cursor[direction] or nil
    if item ~= nil and item ~= vim.NIL then
      if type(item) ~= 'string' or item == '' then
        error(operation .. ' returned an invalid cursor', 0)
      end
      cursor[direction] = item
    end
  end
  return {
    data = map_paths(value.data, reverse_path_map),
    cursor = cursor,
  }
end

---@param connection OpencodeV2Connection
function M.get_current_project(connection, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 get_current_project', 'GET', '/api/location', {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    local project = type(value) == 'table' and value.project or nil
    return map_paths(require_table('V2 get_current_project', project), reverse_path_map)
  end)
end

---@type fun(connection: OpencodeV2Connection, location: OpencodeLocation, path_map?: OpencodeV2PathMap, reverse_path_map?: OpencodeV2PathMap): Promise<{model?: string, agent: table<string, {model?: string}>}>
M.get_config = Promise.async(function(connection, location, path_map, reverse_path_map)
  local model = M.get_default_model(connection, location, path_map, reverse_path_map):await()
  local agents = M.list_agents(connection, location, path_map, reverse_path_map):await()
  local config = { agent = {} }
  if model then
    config.model = model.providerID .. '/' .. model.id
  end
  for _, agent in ipairs(agents) do
    config.agent[agent.id] = {
      model = agent.model and (agent.model.providerID .. '/' .. agent.model.id),
    }
  end
  return config
end)

---@param connection OpencodeV2Connection
function M.list_providers(connection, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 list_providers', 'GET', '/api/provider', {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    if type(value) ~= 'table' or type(value.location) ~= 'table' or type(value.data) ~= 'table' then
      error('V2 list_providers returned an invalid location/data envelope', 0)
    end
    return {
      location = value.location,
      data = map_paths(value.data, reverse_path_map),
    }
  end)
end

---@param connection OpencodeV2Connection
---@param location? OpencodeLocation
---@param cursor? string
---@param limit? integer
---@param path_map? OpencodeV2PathMap
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<OpencodeV2Page<table>>
function M.list_sessions(connection, location, cursor, limit, path_map, reverse_path_map)
  local directory = location and location_directory(location, path_map) or nil
  return json_request(connection, 'V2 list_sessions', 'GET', '/api/session', {
    directory = directory,
    cursor = cursor,
    limit = limit,
  }):and_then(function(value)
    return unwrap_page('V2 list_sessions', value, reverse_path_map)
  end)
end

---@param connection OpencodeV2Connection
---@param location? OpencodeLocation
---@param path_map? OpencodeV2PathMap
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<table[]>
local function collect_sessions(connection, location, path_map, reverse_path_map)
  return Promise.async(function()
    local sessions = {}
    local cursor
    local seen = {}
    repeat
      local page = M.list_sessions(connection, location, cursor, 100, path_map, reverse_path_map):await()
      vim.list_extend(sessions, page.data)
      cursor = page.cursor.next
      if cursor ~= nil then
        if seen[cursor] then
          error('V2 list_sessions returned an invalid next cursor', 0)
        end
        seen[cursor] = true
      end
    until cursor == nil
    return sessions
  end)()
end

---@param connection OpencodeV2Connection
function M.list_sessions_project(connection, location, path_map, reverse_path_map)
  return collect_sessions(connection, location, path_map, reverse_path_map)
end

---@param connection OpencodeV2Connection
function M.list_sessions_global(connection, reverse_path_map)
  return collect_sessions(connection, nil, nil, reverse_path_map)
end

---@param connection OpencodeV2Connection
---@return Promise<table<string, {type: 'running'}>>
function M.list_active_sessions(connection)
  return json_request(connection, 'V2 list_active_sessions', 'GET', '/api/session/active'):and_then(function(value)
    local active = require_table('V2 list_active_sessions', unwrap_data('V2 list_active_sessions', value))
    for session_id, state in pairs(active) do
      if type(session_id) ~= 'string' or type(state) ~= 'table' or state.type ~= 'running' then
        error('V2 list_active_sessions returned an invalid response', 0)
      end
    end
    return active
  end)
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<table[]>
function M.list_inbox(connection, session_id, reverse_path_map)
  return json_request(connection, 'V2 list_inbox', 'GET', '/api/session/' .. session_id .. '/inbox'):and_then(
    function(value)
      local inbox = require_table('V2 list_inbox', unwrap_data('V2 list_inbox', value, reverse_path_map))
      for _, item in ipairs(inbox) do
        if
          type(item) ~= 'table'
          or type(item.id) ~= 'string'
          or type(item.sessionID) ~= 'string'
          or type(item.type) ~= 'string'
        then
          error('V2 list_inbox returned an invalid response', 0)
        end
      end
      return inbox
    end
  )
end

---@param connection OpencodeV2Connection
---@param selected? OpencodeSessionSelection
function M.create_session(connection, location, input, path_map, reverse_path_map, selected)
  local body = map_paths(type(input) == 'table' and vim.deepcopy(input) or {}, path_map)
  if selected then
    if body.agent == nil then
      body.agent = selected.mode
    end
    if body.model == nil and body.agent == selected.mode and selected.model then
      local provider, model = selected.model:match('^(.-)/(.+)$')
      if not provider or not model then
        error('V2 create_session model must use provider/model format')
      end
      body.model = { providerID = provider, id = model, variant = selected.variant }
    end
  end
  body.location = { directory = location_directory(location, path_map) }
  return json_request(connection, 'V2 create_session', 'POST', '/api/session', nil, body):and_then(function(value)
    local session = unwrap_data('V2 create_session', value, reverse_path_map)
    return require_table('V2 create_session', session)
  end)
end

---@param connection OpencodeV2Connection
function M.get_session(connection, session_id, _location, _path_map, reverse_path_map)
  return json_request(connection, 'V2 get_session', 'GET', '/api/session/' .. session_id):and_then(function(value)
    local session = unwrap_data('V2 get_session', value, reverse_path_map)
    return require_table('V2 get_session', session)
  end)
end

---@param connection OpencodeV2Connection
function M.delete_session(connection, session_id)
  return empty_request(connection, 'V2 delete_session', 'DELETE', '/api/session/' .. session_id)
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param _location? OpencodeLocation
---@param title string
function M.rename_session(connection, session_id, _location, title)
  return empty_request(connection, 'V2 rename_session', 'PATCH', '/api/session/' .. session_id, {
    title = title,
  })
end

function M.init_session()
  error('V2 does not provide session initialization')
end

function M.share_session()
  error('V2 2.0.1 does not provide session sharing')
end

function M.unshare_session()
  error('V2 2.0.1 does not provide session sharing')
end

---@param connection OpencodeV2Connection
function M.summarize_session(connection, session_id)
  return json_request(connection, 'V2 summarize_session', 'POST', '/api/session/' .. session_id .. '/compact', nil, {
    delivery = 'steer',
  }):and_then(function(value)
    local admission = unwrap_data('V2 summarize_session', value)
    if type(admission) ~= 'table' or type(admission.id) ~= 'string' then
      error('V2 summarize_session returned an invalid admission', 0)
    end
    return admission
  end)
end

---@param connection OpencodeV2Connection
function M.fork_session(connection, session_id, _location, input, _path_map, reverse_path_map)
  local message_id = input and input.messageID
  if message_id == '' then
    error('V2 fork_session requires a valid messageID')
  end

  -- OpenCode 2.0.4 replaced the required boundary object with an optional before ID.
  local version = connection.version and vim.version.parse(connection.version)
  local body
  if version and version < vim.version.parse('2.0.4') then
    body = { boundary = message_id and { type = 'before', messageID = message_id } or { type = 'through' } }
  else
    body = message_id and { before = message_id } or vim.empty_dict()
  end
  return json_request(connection, 'V2 fork_session', 'POST', '/api/session/' .. session_id .. '/fork', nil, body):and_then(
    function(value)
      return require_table('V2 fork_session', unwrap_data('V2 fork_session', value, reverse_path_map))
    end
  )
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param _location? OpencodeLocation
---@param input {messageID: string}
---@param _path_map? OpencodeV2PathMap
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<SessionRevertInfo>
function M.revert_message(connection, session_id, _location, input, _path_map, reverse_path_map)
  ---@type fun(value: any): SessionRevertInfo
  local decode_revert = function(value)
    local result = require_table('V2 revert_message', unwrap_data('V2 revert_message', value, reverse_path_map))
    ---@cast result SessionRevertInfo
    return result
  end
  return json_request(connection, 'V2 revert_message', 'POST', '/api/session/' .. session_id .. '/revert/stage', nil, {
    messageID = input.messageID,
    files = true,
  }):and_then(decode_revert)
end

---@param connection OpencodeV2Connection
function M.unrevert_messages(connection, session_id)
  return empty_request(connection, 'V2 unrevert_messages', 'DELETE', '/api/session/' .. session_id .. '/revert')
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param cursor? string
---@param limit? integer
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<OpencodeV2Page<table>>
function M.list_messages(connection, session_id, cursor, limit, reverse_path_map)
  return json_request(connection, 'V2 list_messages', 'GET', '/api/session/' .. session_id .. '/message', {
    cursor = cursor,
    limit = limit,
  }):and_then(function(value)
    return unwrap_page('V2 list_messages', value, reverse_path_map)
  end)
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param from? string
---@param to? string
---@param reverse_path_map? OpencodeV2PathMap
---@return Promise<OpencodeV2FileDiff[]>
function M.diff_session(connection, session_id, from, to, reverse_path_map)
  return json_request(connection, 'V2 diff_session', 'GET', '/api/session/' .. session_id .. '/diff', {
    context = FULL_FILE_CONTEXT,
    from = from,
    to = to,
  }):and_then(function(value)
    return require_table('V2 diff_session', unwrap_data('V2 diff_session', value, reverse_path_map))
  end)
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param agent string
function M.set_session_agent(connection, session_id, agent)
  return empty_request(connection, 'V2 set_session_agent', 'POST', '/api/session/' .. session_id .. '/agent', {
    agent = agent,
  })
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param model OpencodeV2ModelInput
function M.set_session_model(connection, session_id, model)
  return empty_request(connection, 'V2 set_session_model', 'POST', '/api/session/' .. session_id .. '/model', {
    model = model,
  })
end

---@alias OpencodeV2Dispatch fun(stage?: 'settings'):boolean
-- Only the final POST spends attachments or releases the next command.
local function prepare_session(connection, session_id, agent, model, dispatch)
  if agent then
    M.set_session_agent(connection, session_id, agent):await()
    if model and dispatch and not dispatch('settings') then
      return false
    end
  end
  if model then
    M.set_session_model(connection, session_id, model):await()
  end
  return not dispatch or dispatch()
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param _location? OpencodeLocation
---@param input OpencodeV2CommandInput
---@param dispatch? OpencodeV2Dispatch
function M.send_command(connection, session_id, _location, input, dispatch)
  return Promise.async(function()
    local model
    if input.model then
      local provider_id, model_id = input.model:match('^(.-)/(.+)$')
      if not provider_id or not model_id then
        error('V2 send_command model must use provider/model format')
      end
      model = { providerID = provider_id, id = model_id, variant = input.variant }
    end
    if not prepare_session(connection, session_id, input.agent, model, dispatch) then
      return false
    end
    return empty_request(connection, 'V2 send_command', 'POST', '/api/session/' .. session_id .. '/command', {
      name = input.command,
      text = input.arguments or '',
      files = input.files,
      agents = input.agents,
      skills = input.skills,
    }):await()
  end)()
end

---@param input OpencodeV2SubmitInput
---@param path_map? OpencodeV2PathMap
local function prompt_body(input, path_map)
  if input.system ~= nil then
    error('V2 submit does not support a per-message system prompt')
  end
  if input.tools and next(input.tools) ~= nil then
    error('V2 submit does not support per-message tool selection')
  end
  if input.variant ~= nil and input.model == nil then
    error('V2 submit requires a model for its variant')
  end

  -- Editor context travels as named file attachments, never inside the
  -- visible text: the wire has no metadata-carrying text parts (V1 expressed
  -- this as synthetic parts with metadata.context_type), and text-embedded
  -- payloads render as raw JSON to humans. The "editor-context:" name prefix
  -- lets the reading side map attachments back onto the same contract entry
  -- V1 produces.
  local body = { id = input.id, files = {} }
  for _, item in ipairs(input.context) do
    local source = item.source
    local name = 'editor-context:' .. source.kind
    if source.file_name ~= nil then
      name = name .. ':' .. tostring(source.file_name)
    end
    if source.range ~= nil then
      name = name .. ':' .. tostring(source.range)
    end
    body.files[#body.files + 1] = {
      uri = 'data:text/plain;base64,' .. vim.base64.encode(item.text),
      name = name,
    }
  end

  local text = input.text
  ---@param value? OpencodeV2Mention
  local function mention(value)
    if value == nil then
      return nil
    end
    if value.start_byte < 0 or value.end_byte < value.start_byte or value.end_byte > #text then
      error('V2 submit received invalid mention')
    end
    local start = util.utf16_index_from_byte(text, value.start_byte)
    local finish = util.utf16_index_from_byte(text, value.end_byte)
    if
      not start
      or not finish
      or util.byte_index_from_utf16(text, start) ~= value.start_byte
      or util.byte_index_from_utf16(text, finish) ~= value.end_byte
    then
      error('V2 submit mention must use UTF-8 codepoint boundaries')
    end
    return {
      start = start,
      ['end'] = finish,
      text = text:sub(value.start_byte + 1, value.end_byte),
    }
  end

  body.text = text
  if #input.files > 0 then
    for _, file in ipairs(input.files) do
      if (file.bytes == nil) == (file.server_uri == nil) then
        error('V2 submit received invalid file')
      end
      local uri
      if file.bytes ~= nil then
        uri = 'data:' .. file.media_type .. ';base64,' .. vim.base64.encode(file.bytes)
      end
      local server_uri = file.server_uri
      if server_uri and server_uri:match('^file:///') then
        local path = vim.uri_to_fname(server_uri)
        if path_map then
          path = path_map(path)
        end
        uri = vim.uri_from_fname(path)
      elseif not uri then
        error('V2 submit server_uri must be an absolute file URI')
      end
      body.files[#body.files + 1] = { uri = uri, name = file.name, mention = mention(file.mention) }
    end
  end
  if #body.files == 0 then
    body.files = nil
  end
  if #input.agents > 0 then
    body.agents = {}
    for _, agent in ipairs(input.agents) do
      body.agents[#body.agents + 1] = { name = agent.name, mention = mention(agent.mention) }
    end
  end
  if input.skills and #input.skills > 0 then
    body.skills = {}
    for _, skill in ipairs(input.skills) do
      body.skills[#body.skills + 1] = { id = skill.id, mention = mention(skill.mention) }
    end
  end
  return body
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param input OpencodeV2SubmitInput
---@param path_map? OpencodeV2PathMap
---@param reverse_path_map? OpencodeV2PathMap
---@param dispatch? OpencodeV2Dispatch
---@return Promise<OpencodeV2Admission|false>
function M.submit(connection, session_id, input, path_map, reverse_path_map, dispatch)
  local body = prompt_body(input, path_map)
  return Promise.async(function()
    if input.skills and #input.skills > 0 then
      require_skill_support(connection, true):await()
      if (input.agent or input.model) and dispatch and not dispatch('settings') then
        return false
      end
    end
    local model = input.model
      and { providerID = input.model.providerID, id = input.model.modelID, variant = input.variant }
    if not prepare_session(connection, session_id, input.agent, model, dispatch) then
      return false
    end
    local value = json_request(
      connection,
      'V2 submit',
      'POST',
      '/api/session/' .. session_id .. '/prompt',
      nil,
      body,
      path_map
    ):await()
    local admission = unwrap_data('V2 submit', value, reverse_path_map)
    if type(admission) ~= 'table' or type(admission.id) ~= 'string' then
      error('V2 submit returned an invalid admission', 0)
    end
    return admission
  end)()
end

---@param connection OpencodeV2Connection
---@param session_id string
---@param skill_id string
---@return Promise<boolean>
function M.activate_skill(connection, session_id, skill_id, dispatch)
  return Promise.async(function()
    require_skill_support(connection, false):await()
    if dispatch and not dispatch() then
      return false
    end
    return empty_request(
      connection,
      'V2 activate_skill',
      'POST',
      '/api/experimental/session/' .. session_id .. '/skill',
      {
        id = skill_id,
      }
    ):await()
  end)()
end

---@param connection OpencodeV2Connection
function M.interrupt(connection, session_id)
  return json_request(connection, 'V2 interrupt', 'POST', '/api/session/' .. session_id .. '/interrupt'):and_then(
    function(value)
      if type(value) ~= 'table' or type(value.interrupted) ~= 'boolean' then
        error('V2 interrupt returned an invalid response', 0)
      end
      return value.interrupted
    end
  )
end

---@param connection OpencodeV2Connection
function M.list_permissions(connection, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 list_permissions', 'GET', '/api/permission/request', {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    return unwrap_data('V2 list_permissions', value, reverse_path_map)
  end)
end

---@param connection OpencodeV2Connection
function M.reply_permission(connection, session_id, request_id, answer)
  return empty_request(
    connection,
    'V2 reply_permission',
    'POST',
    '/api/session/' .. session_id .. '/permission/' .. request_id .. '/reply',
    { decision = answer.reply, message = answer.message }
  )
end

---@param connection OpencodeV2Connection
function M.list_questions(connection, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 list_questions', 'GET', '/api/form', {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    return unwrap_data('V2 list_questions', value, reverse_path_map)
  end)
end

---@param connection OpencodeV2Connection
function M.reply_question(connection, session_id, request_id, answer)
  return empty_request(
    connection,
    'V2 reply_question',
    'POST',
    '/api/session/' .. session_id .. '/form/' .. request_id .. '/reply',
    { answer = answer }
  )
end

---@param connection OpencodeV2Connection
function M.cancel_question(connection, session_id, request_id)
  return empty_request(
    connection,
    'V2 cancel_question',
    'DELETE',
    '/api/session/' .. session_id .. '/form/' .. request_id
  )
end

---@param connection OpencodeV2Connection
local function data_list(connection, operation, path, location, path_map, reverse_path_map)
  return json_request(connection, operation, 'GET', path, {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    local data = unwrap_data(operation, value, reverse_path_map)
    return require_table(operation, data)
  end)
end

---@param connection OpencodeV2Connection
function M.list_agents(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 list_agents', '/api/agent', location, path_map, reverse_path_map)
end

---@param connection OpencodeV2Connection
function M.list_models(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 list_models', '/api/model', location, path_map, reverse_path_map)
end

---@param connection OpencodeV2Connection
function M.get_default_model(connection, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 get_default_model', 'GET', '/api/model/default', {
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    if value.data == vim.NIL then
      return nil
    end
    return unwrap_data('V2 get_default_model', value, reverse_path_map)
  end)
end

---@param connection OpencodeV2Connection
M.get_model_catalog = Promise.async(function(connection, location, path_map, reverse_path_map)
  local provider_response = M.list_providers(connection, location, path_map, reverse_path_map):await()
  local models = M.list_models(connection, location, path_map, reverse_path_map):await()
  local default_model = M.get_default_model(connection, location, path_map, reverse_path_map):await()
  local providers = {}
  local providers_by_id = {}

  for _, provider in ipairs(provider_response.data) do
    if type(provider) ~= 'table' or type(provider.id) ~= 'string' then
      error('V2 model catalog received an invalid provider', 0)
    end
    local item = vim.tbl_extend('force', {}, provider, { models = {} })
    providers[#providers + 1] = item
    providers_by_id[item.id] = item
  end
  for _, model in ipairs(models) do
    local provider_id = model.providerID
    local model_id = model.id or model.modelID
    if type(provider_id) ~= 'string' or type(model_id) ~= 'string' then
      error('V2 model catalog received an invalid model', 0)
    end
    local provider = providers_by_id[provider_id]
    if not provider then
      provider = { id = provider_id, name = provider_id, models = {} }
      providers[#providers + 1] = provider
      providers_by_id[provider_id] = provider
    end
    provider.models[model_id] = vim.tbl_extend('force', {}, model, { id = model_id })
  end

  local defaults = {}
  if default_model and default_model.providerID and (default_model.modelID or default_model.id) then
    defaults[default_model.providerID] = default_model.modelID or default_model.id
  end
  return { providers = providers, default = defaults }
end)

local function select_agents(entries, accepts)
  local result = {}
  for _, agent in ipairs(entries) do
    local id = agent.id or agent.name
    if id and agent.disable ~= true and agent.hidden ~= true and accepts(agent.mode) then
      result[#result + 1] = id
    end
  end
  table.sort(result)
  return result
end

---@param connection OpencodeV2Connection
function M.list_primary_agents(connection, location, path_map, reverse_path_map)
  return M.list_agents(connection, location, path_map, reverse_path_map):and_then(function(entries)
    return select_agents(entries, function(mode)
      return mode == 'primary' or mode == 'all'
    end)
  end)
end

---@param connection OpencodeV2Connection
function M.list_subagents(connection, location, path_map, reverse_path_map)
  return M.list_agents(connection, location, path_map, reverse_path_map):and_then(function(entries)
    return select_agents(entries, function(mode)
      return mode == 'subagent' or mode == 'all'
    end)
  end)
end

---@param connection OpencodeV2Connection
function M.get_user_commands(connection, location, path_map, reverse_path_map)
  return M.list_commands(connection, location, path_map, reverse_path_map):and_then(function(commands)
    local result = {}
    for _, command in ipairs(commands) do
      if command.name then
        result[command.name] = command
      end
    end
    return result
  end)
end

---@param connection OpencodeV2Connection
function M.list_commands(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 list_commands', '/api/command', location, path_map, reverse_path_map)
end

---@param connection OpencodeV2Connection
function M.list_skills(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 list_skills', '/api/skill', location, path_map, reverse_path_map)
end

---@param connection OpencodeV2Connection
function M.list_mcp_servers(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 list_mcp_servers', '/api/mcp', location, path_map, reverse_path_map):and_then(
    function(entries)
      ---@cast entries OpencodeV2McpServer[]
      ---@type table<string, OpencodeV2McpPickerServer>
      local servers = {}
      for _, entry in ipairs(entries) do
        servers[entry.name] = {
          status = entry.status.status,
          error = entry.status.error,
          integrationID = entry.integrationID,
        }
      end
      return servers
    end
  )
end

---@param connection OpencodeV2Connection
function M.find_files(connection, query, location, path_map, reverse_path_map)
  return json_request(connection, 'V2 find_files', 'GET', '/api/fs/find', {
    query = query,
    type = 'file',
    location = { directory = location_directory(location, path_map) },
  }):and_then(function(value)
    local data = require_table('V2 find_files', unwrap_data('V2 find_files', value, reverse_path_map))
    local paths = {}
    for index, entry in ipairs(data) do
      if type(entry) ~= 'table' or type(entry.path) ~= 'string' then
        error('V2 find_files returned an invalid response', 0)
      end
      paths[index] = entry.path
    end
    return paths
  end)
end

---@param connection OpencodeV2Connection
function M.get_file_status(connection, location, path_map, reverse_path_map)
  return data_list(connection, 'V2 get_file_status', '/api/vcs/status', location, path_map, reverse_path_map):and_then(
    function(data)
      local files = {}
      for index, entry in ipairs(data) do
        if type(entry) ~= 'table' or type(entry.file) ~= 'string' then
          error('V2 get_file_status returned an invalid response', 0)
        end
        files[index] = {
          path = entry.file,
          added = entry.additions,
          removed = entry.deletions,
          status = entry.status,
        }
      end
      return files
    end
  )
end

---@param connection OpencodeV2Connection
function M.connect_mcp(connection, name, location, path_map)
  if type(name) ~= 'string' or name == '' then
    error('V2 connect_mcp requires a server name')
  end
  return empty_request(connection, 'V2 connect_mcp', 'POST', '/api/experimental/mcp/' .. name .. '/connect', nil, {
    location = { directory = location_directory(location, path_map) },
  })
end

---@param connection OpencodeV2Connection
function M.disconnect_mcp(connection, name, location, path_map)
  if type(name) ~= 'string' or name == '' then
    error('V2 disconnect_mcp requires a server name')
  end
  return empty_request(
    connection,
    'V2 disconnect_mcp',
    'POST',
    '/api/experimental/mcp/' .. name .. '/disconnect',
    nil,
    {
      location = { directory = location_directory(location, path_map) },
    }
  )
end

---@param connection OpencodeV2Connection
function M.subscribe_events(connection, on_chunk, on_disconnect)
  return transport.stream(connection, { method = 'GET', path = '/api/event' }, on_chunk, on_disconnect)
end

---Every (method, path) this module issues, written in the server's own
---/openapi.json template form. Consumed by the startup drift check
---(opencode.protocols.contract_check) and the offline contract spec; keep in
---sync with the request calls above.
M.contract = {
  { 'GET', '/api/agent' },
  { 'GET', '/api/command' },
  { 'GET', '/api/form' },
  { 'GET', '/api/fs/find' },
  { 'GET', '/api/location' },
  { 'GET', '/api/mcp' },
  { 'GET', '/api/model' },
  { 'GET', '/api/model/default' },
  { 'GET', '/api/permission/request' },
  { 'GET', '/api/provider' },
  { 'GET', '/api/session' },
  { 'GET', '/api/session/active' },
  { 'GET', '/api/session/{sessionID}' },
  { 'GET', '/api/session/{sessionID}/diff' },
  { 'GET', '/api/session/{sessionID}/inbox' },
  { 'GET', '/api/session/{sessionID}/message' },
  { 'GET', '/api/skill' },
  { 'GET', '/api/vcs/status' },
  { 'DELETE', '/api/session/{sessionID}' },
  { 'DELETE', '/api/session/{sessionID}/form/{formID}' },
  { 'DELETE', '/api/session/{sessionID}/revert' },
  { 'PATCH', '/api/session/{sessionID}' },
  { 'POST', '/api/experimental/mcp/{server}/connect' },
  { 'POST', '/api/experimental/mcp/{server}/disconnect' },
  { 'POST', '/api/experimental/session/{sessionID}/skill' },
  { 'POST', '/api/session' },
  { 'POST', '/api/session/{sessionID}/agent' },
  { 'POST', '/api/session/{sessionID}/command' },
  { 'POST', '/api/session/{sessionID}/compact' },
  { 'POST', '/api/session/{sessionID}/form/{formID}/reply' },
  { 'POST', '/api/session/{sessionID}/fork' },
  { 'POST', '/api/session/{sessionID}/interrupt' },
  { 'POST', '/api/session/{sessionID}/model' },
  { 'POST', '/api/session/{sessionID}/permission/{requestID}/reply' },
  { 'POST', '/api/session/{sessionID}/prompt' },
  { 'POST', '/api/session/{sessionID}/revert/stage' },
}

return M
