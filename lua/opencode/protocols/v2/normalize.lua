local util = require('opencode.util')
local log = require('opencode.log')
local v = require('opencode.shape')
local shared_decode_editor_context = require('opencode.protocols.observation').decode_editor_context
local editor_context_wire_types = require('opencode.protocols.observation').EDITOR_CONTEXT_WIRE_TYPES

--- Returns the first key in `value` (from `keys`) that is non-nil.
local function first(value, keys)
  for _, key in ipairs(keys) do
    if value[key] ~= nil then
      return value[key]
    end
  end
end

--- Validates `value` against shorthand or explicit schemas.
local function shape(value, spec, message)
  local full_message = message and 'V2 observation: ' .. message or nil
  return v.validate(value, spec, full_message)
end

local mention_shape = v.object({
  start = v.integer():min(0),
  ['end'] = v.integer():min(0),
  text = 'string',
}):constraint(function(value)
  return value['end'] >= value.start
end, 'valid prompt mention')

local model_shape = v.object({ providerID = 'string', id = 'string' }):convert(function(value)
  return { providerID = value.providerID, modelID = value.id, variant = value.variant }
end)

local function inbox_shape(status)
  return v.object({
    id = 'string',
    sessionID = 'string',
    type = 'string',
    timeCreated = 'number',
    delivery = { 'steer', 'queue' },
  }):convert(function(item)
    return {
      id = item.id,
      session_id = item.sessionID,
      kind = item.type,
      delivery = item.delivery,
      status = status or 'pending',
      created_at_ms = item.timeCreated,
    }
  end)
end

---One changed file as the server reports it in edit/write permission metadata.
local permission_preview_file_shape = v.object({
  file = v.optional('string'),
  path = v.optional('string'),
  patch = v.optional('string'),
  diff = v.optional('string'),
}):convert(function(file)
  return { path = file.file or file.path, diff = file.patch or file.diff }
end)

---The server moved the diff between versions. Accept every known location
---(`filepath`/`diff`, `files[].file`/`files[].patch`) so a future move degrades
---to an empty preview instead of dropping it.
local permission_preview_shape = v.object({
  command = v.optional('string'),
  diff = v.optional('string'),
  filePath = v.optional('string'),
  filepath = v.optional('string'),
  path = v.optional('string'),
  files = v.optional(v.array(permission_preview_file_shape)),
}):convert(function(metadata)
  local files = metadata.files or {}
  local path = metadata.filepath or metadata.filePath or metadata.path or (files[1] and files[1].path)
  local diff = metadata.diff
  if diff == nil then
    local patches = {}
    for _, file in ipairs(files) do
      if file.diff and file.diff ~= '' then
        patches[#patches + 1] = file.diff
      end
    end
    diff = #patches > 0 and table.concat(patches, '\n') or nil
  end
  return { command = metadata.command, diff = diff, path = path }
end)

local permission_source_shape = v.object({ type = v.literal('tool'), messageID = 'string', id = 'string' })

local permission_shape = v.object({
  id = 'string',
  sessionID = 'string',
  action = 'string',
  resources = v.table(),
  metadata = v.optional(permission_preview_shape),
  source = v.optional(permission_source_shape),
  message = v.optional('string'),
}):convert(function(request)
  local preview = request.metadata
  if request.source then
    preview = preview or {}
    preview.source = { message_id = request.source.messageID, call_id = request.source.id }
  end
  return {
    id = request.id,
    session_id = request.sessionID,
    action = request.action,
    resources = vim.deepcopy(request.resources),
    choices = {
      { value = 'once', label = 'Allow once', description = 'Allow this request once' },
      { value = 'always', label = 'Always allow', description = 'Save an allow rule' },
      { value = 'reject', label = 'Reject', description = 'Reject this request' },
    },
    status = 'pending',
    message = request.message,
    source = vim.deepcopy(request.source),
    preview = vim.deepcopy(preview),
  }
end)

local question_shape = v.object({
  id = 'string',
  sessionID = 'string',
  fields = v.array(v.object({ key = 'string', type = 'string' })),
}):convert(function(form)
  local fields, unavailable = {}, nil
  for _, field in ipairs(form.fields) do
    if field.when ~= nil or field.type == 'external' then
      unavailable = 'conditional and external fields require the native client'
    end
    fields[#fields + 1] = {
      key = field.key,
      prompt = field.description,
      title = field.title,
      type = field.type,
      required = field.required,
      options = vim.deepcopy(field.options),
      custom = field.custom,
      minimum = field.minimum,
      maximum = field.maximum,
      min_items = field.minItems,
      max_items = field.maxItems,
    }
  end
  return {
    id = form.id,
    session_id = form.sessionID,
    title = form.title,
    fields = fields,
    status = 'pending',
    unavailable_reason = unavailable,
  }
end)

local file_source_shape = v.union(
  v.object({ type = v.literal('uri'), uri = 'string' }):convert(function(value)
    return { kind = 'resource', uri = value.uri }
  end),
  v.object({ type = v.literal('inline') }):transform(function()
    return nil
  end)
)

local file_shape = v.object({
  mime = 'string',
  data = 'string',
  source = file_source_shape,
})

local function numeric_shape(keys)
  local spec = {}
  for _, key in ipairs(keys) do
    spec[key] = v.optional('number')
  end
  return v.object(spec):convert(function(value)
    local result = {}
    for _, key in ipairs(keys) do
      if value[key] ~= nil then
        result[key] = value[key]
      end
    end
    return result
  end)
end

local message_time_shape = numeric_shape({ 'created', 'streamed', 'completed' })
local token_usage_shape = v.object({
  input = v.optional('number'),
  output = v.optional('number'),
  reasoning = v.optional('number'),
  cache = v.optional(numeric_shape({ 'read', 'write' })),
}):convert(function(value)
  local result = {}
  for _, key in ipairs({ 'input', 'output', 'reasoning', 'cache' }) do
    if value[key] ~= nil then
      result[key] = value[key]
    end
  end
  return result
end)

--- Fails with `message` unless `value` is one of `options`.
local function one_of(value, options, message)
  return v.enum(options):parse(value, 'V2 observation: ' .. message)
end

---@param value any
---@return table|nil
local function mapped_error(value)
  if value == nil then
    return nil
  end
  if type(value) ~= 'table' then
    return { message = tostring(value) }
  end
  local retryable = value.retryable
  if retryable == nil then
    retryable = value.isRetryable
  end
  local result = {
    type = first(value, { 'name', 'type', 'tag' }),
    message = value.message,
    status = first(value, { 'status', 'statusCode' }),
    retryable = retryable,
    provider_id = value.providerID,
    ref = value.ref,
    retries = value.retries,
  }
  if not next(result) then
    result.type = 'unknown'
  end
  return result
end

---@param value OpencodeV2MessageTime|nil
---@return OpencodeV2MessageTime|nil
local function mapped_time(value)
  if value == nil then
    return nil
  end
  local result = message_time_shape:parse(value, 'V2 observation: invalid message time')
  ---@cast result OpencodeV2MessageTime
  return result
end

---@param value OpencodeV2TokenUsage|nil
---@return OpencodeV2TokenUsage|nil
local function mapped_tokens(value)
  if value == nil then
    return nil
  end
  local result = token_usage_shape:parse(value, 'V2 observation: invalid token usage')
  ---@cast result OpencodeV2TokenUsage
  return result
end

---@param value OpencodeV2ModelReference|nil
---@return OpencodeV2NormalizedModel|nil
local function mapped_model(value)
  if value == nil then
    return nil
  end
  local result = model_shape:parse(value, 'V2 observation: invalid model reference')
  ---@cast result OpencodeV2NormalizedModel
  return result
end

local session_shape = v.object({
  id = 'string',
  projectID = 'string',
  location = { directory = 'string' },
  time = { created = 'number', updated = 'number' },
}):convert(function(info)
  return {
    id = info.id,
    parentID = info.parentID,
    projectID = info.projectID,
    agent = info.agent,
    model = mapped_model(info.model),
    cost = info.cost,
    tokens = mapped_tokens(info.tokens),
    outcome = info.outcome,
    time = {
      created = info.time.created,
      updated = info.time.updated,
      idle = info.time.idle,
      viewed = info.time.viewed,
      archived = info.time.archived,
    },
    title = info.title,
    location = vim.deepcopy(info.location),
    subpath = info.subpath,
    metadata = vim.deepcopy(info.metadata),
    permissions = vim.deepcopy(info.permissions),
    revert = vim.deepcopy(info.revert),
  }
end)

---@param value OpencodeV2ValidatedFileMention|nil
---@param text string
---@return OpencodeV2Mention|nil
local function mapped_mention(value, text)
  if value == nil then
    return nil
  end
  if not mention_shape:is(value) then
    log.warn('dropping malformed prompt mention: %s', vim.inspect(value))
    return nil
  end
  if not util.is_utf16_boundary(text, value.start) or not util.is_utf16_boundary(text, value['end']) then
    log.warn('dropping prompt mention outside UTF-16 boundaries: %s', vim.inspect(value))
    return nil
  end
  local start_byte = util.byte_index_from_utf16(text, value.start)
  local end_byte = util.byte_index_from_utf16(text, value['end'])
  if not start_byte or not end_byte then
    log.warn('dropping prompt mention with stale text range: %s', vim.inspect(value))
    return nil
  end
  ---@cast start_byte integer
  ---@cast end_byte integer
  if text:sub(start_byte + 1, end_byte) ~= value.text then
    -- Servers store the offsets captured at mention time; edits to the
    -- surrounding text leave them stale. A misplaced mention only loses its
    -- text anchor, so drop it instead of failing the whole message page.
    log.warn('dropping prompt mention with stale text range: %s', vim.inspect(value))
    return nil
  end
  ---@type OpencodeV2Mention
  local mention = { text = value.text, start_byte = start_byte, end_byte = end_byte }
  return mention
end

---Part identity synthesized by this plugin for content the server sends
---without an id. Opaque equality key: never decoded back into components.
---@param owner_id string
---@param kind string
---@param key string|integer
---@return string
local function synthetic_id(owner_id, kind, key)
  if owner_id:find(':', 1, true) then
    error('V2 observation: message id must not contain ":": ' .. owner_id)
  end
  return owner_id .. ':' .. kind .. ':' .. tostring(key)
end

local function mapped_file(file, prompt_text)
  local parsed = file_shape:parse(file, 'V2 observation: invalid file attachment')
  ---@cast parsed OpencodeV2ValidatedFileAttachment
  file = parsed
  ---@type OpencodeV2NormalizedFileAttachment
  local result = {
    kind = 'file',
    uri = 'data:' .. file.mime .. ';base64,' .. file.data,
    media_type = file.mime,
    name = file.name,
    mention = mapped_mention(file.mention, prompt_text),
  }
  if file.source ~= nil then
    result.source = file.source
  end
  return result
end

local tool_result_shape = v.union(
  v.object({ type = v.literal('text'), text = 'string' }):convert(function(value)
    return { kind = 'text', text = value.text }
  end),
  v.object({ type = v.literal('file'), uri = 'string', mime = 'string' }):convert(function(value)
    return { kind = 'file', uri = value.uri, media_type = value.mime, name = value.name }
  end)
)

local tool_file_change_shape = v.object({
  file = v.optional('string'),
  relativePath = v.optional('string'),
  filePath = v.optional('string'),
  path = v.optional('string'),
  patch = v.optional('string'),
  diff = v.optional('string'),
}):convert(function(file)
  return {
    path = first(file, { 'file', 'relativePath', 'filePath', 'path' }),
    diff = first(file, { 'patch', 'diff' }),
  }
end)

local file_tool_input_shape = v.object({
  filePath = v.optional('string'),
  path = v.optional('string'),
  content = v.optional('string'),
}):convert(function(input)
  return {
    path = first(input, { 'filePath', 'path' }),
    content = input.content,
  }
end)

local skill_metadata_shape = v.object({ name = v.optional('string') })
local shell_tool_input_shape = v.object({ command = v.optional('string'), description = v.optional('string') })
local tool_metadata_shape = v.object({
  diff = v.optional('string'),
  files = v.optional(v.array(tool_file_change_shape)),
})
local subagent_metadata_shape = v.object({ sessionID = v.optional('string'), status = v.optional('string') })
local shell_metadata_shape = v.object({ shellID = v.optional('string'), status = v.optional('string') })
local background_notification_shape = v.object({
  source = v.enum({ 'shell', 'subagent' }),
  agent = v.optional('string'),
  shellID = v.optional('string'),
  childID = v.optional('string'),
  state = 'string',
  exit = v.optional('number'),
  signal = v.optional('string'),
  timeout = v.optional('boolean'),
  truncated = v.optional('boolean'),
})

---@class OpencodeV2ToolChange
---@field path string
---@field diff string

---@alias OpencodeV2ToolMetadataApplier fun(result: table, metadata: table): nil

local tool_part_shape = v.object({
  id = 'string',
  name = 'string',
  state = v.object({ status = v.enum({ 'streaming', 'running', 'completed', 'error' }) }),
  time = v.object({ created = 'number' }),
})

local assistant_text_shape = v.object({ type = v.literal('text'), text = 'string' })
local assistant_reasoning_shape = v.object({
  type = v.literal('reasoning'),
  text = 'string',
  time = v.optional(v.object({
    created = v.optional('number'),
    completed = v.optional('number'),
  })),
})

local message_info_shape = v.object({ id = 'string', type = 'string' })
local user_message_shape = v.object({
  text = 'string',
  files = v.optional(v.array(v.any())),
  agents = v.optional(v.array(v.any())),
  skills = v.optional(v.array(v.any())),
})
local assistant_message_shape = v.object({ agent = 'string', content = v.array(v.any()) })
local retry_shape = v.object({ attempt = 'number', at = 'number' })
local skill_message_shape = v.object({ skill = 'string', name = 'string', text = 'string' })
local shell_message_shape = v.object({ shellID = 'string', command = 'string', status = 'string' })
local compaction_message_shape = v.object({ status = 'string', reason = 'string' })
local agent_switch_shape = v.object({ agent = 'string' })
local location_switch_shape = v.object({ location = v.table() })
local editor_context_file_shape = v.object({ name = 'string', data = 'string' })

---@param value table
---@return OpencodeV2NormalizedToolResult
local function mapped_tool_result(value)
  local result = tool_result_shape:parse(value, 'V2 observation: invalid tool result content')
  ---@cast result OpencodeV2NormalizedToolResult
  return result
end

---@param result table
---@param name string
---@param input any
local function apply_tool_input(result, name, input)
  if name == 'bash' or name == 'shell' then
    local parsed = shell_tool_input_shape:parse(input, 'V2 observation: invalid shell tool input')
    result.command = parsed.command
    result.description = parsed.description
    return
  end
  if name ~= 'read' and name ~= 'edit' and name ~= 'write' then
    return
  end
  local parsed = file_tool_input_shape:parse(input, 'V2 observation: invalid file tool input')

  if parsed.path == nil then
    return
  end

  result.target = { path = parsed.path }
  if parsed.content ~= nil then
    result.target.content = parsed.content
  end
end

---@param result table
---@param metadata table
---@return nil
local function apply_skill_metadata(result, metadata)
  local parsed = skill_metadata_shape:parse(metadata, 'V2 observation: invalid skill metadata')
  if parsed.name == nil then
    return
  end
  result.input = result.input or {}
  if type(result.input.name) ~= 'string' then
    result.input.name = parsed.name
  end
end

--- A one-entry change list if both `path` and `diff` are valid, else empty.
---@param path string?
---@param diff string?
---@return OpencodeV2ToolChange[]
local function single_file_change(path, diff)
  if type(path) == 'string' and type(diff) == 'string' then
    return { { path = path, diff = diff } }
  end
  return {}
end

---@param result table
---@param metadata table
---@return nil
local function apply_edit_metadata(result, metadata)
  local parsed = tool_metadata_shape:parse(metadata, 'V2 observation: invalid tool metadata')
  local target_path = result.target and result.target.path

  local changes = single_file_change(target_path, parsed.diff)
  if #changes == 0 and parsed.files then
    -- `edit` tools only ever touch one file, so fall back to the metadata's
    -- own diff for that same target path.
    for _, file in ipairs(parsed.files) do
      vim.list_extend(changes, single_file_change(target_path, file.diff))
    end
  end
  if #changes > 0 then
    result.changes = changes
  end
end

---@param result table
---@param metadata table
---@return nil
local function apply_patch_metadata(result, metadata)
  local parsed = tool_metadata_shape:parse(metadata, 'V2 observation: invalid tool metadata')
  local changes = {}
  if parsed.files == nil then
    return
  end
  for _, file in ipairs(parsed.files) do
    vim.list_extend(changes, single_file_change(file.path, file.diff))
  end
  if #changes > 0 then
    result.changes = changes
  end
end

-- Backgrounded jobs complete the tool with metadata status still running.
---@param result table
---@param id string?
---@param status string?
local function apply_background(result, id, status)
  if id and result.state == 'completed' and status == 'running' then
    result.background = { id = id }
  end
end

local function apply_subagent_metadata(result, metadata)
  local parsed = subagent_metadata_shape:parse(metadata, 'V2 observation: invalid subagent metadata')
  if parsed.sessionID then
    result.child_session = { id = parsed.sessionID }
  end
  apply_background(result, parsed.sessionID, parsed.status)
end

local function apply_shell_metadata(result, metadata)
  local parsed = shell_metadata_shape:parse(metadata, 'V2 observation: invalid shell metadata')
  apply_background(result, parsed.shellID, parsed.status)
end

local function apply_search_metadata(result, metadata)
  local count = metadata.count or metadata.matches
  if count ~= nil then
    v.number():parse(count, 'V2 observation: invalid search count')
    result.search = { count = count, truncated = metadata.truncated }
  end
end

---@type table<string, OpencodeV2ToolMetadataApplier?>
local tool_metadata_appliers = {
  skill = apply_skill_metadata,
  edit = apply_edit_metadata,
  patch = apply_patch_metadata,
  apply_patch = apply_patch_metadata,
  subagent = apply_subagent_metadata,
  shell = apply_shell_metadata,
  bash = apply_shell_metadata,
  grep = apply_search_metadata,
  glob = apply_search_metadata,
}

---@param result table
---@param name string
---@param metadata any
---@return nil
local function apply_tool_metadata(result, name, metadata)
  local applier = tool_metadata_appliers[name]
  if applier == nil or metadata == nil then
    return
  end
  v.expect(type(metadata) == 'table', 'V2 observation: invalid tool metadata')
  ---@cast metadata table
  applier(result, metadata)
end

---@param result table
---@param metadata any
local function apply_question_result(result, metadata)
  if result.name ~= 'question' or result.state ~= 'completed' then
    return
  end

  local text = {}
  for _, item in ipairs(result.result) do
    if item.kind == 'text' then
      text[#text + 1] = item.text
    end
  end
  result.answer_text = table.concat(text, '\n')

  local questions = result.input and result.input.questions
  local values = type(metadata) == 'table' and metadata.answers
  if not vim.islist(questions) or not vim.islist(values) or #questions ~= #values then
    return
  end
  local answers = {}
  for index, question in ipairs(questions) do
    local selected = values[index]
    if type(question) ~= 'table' or not vim.islist(selected) then
      return
    end
    for _, value in ipairs(selected) do
      if type(value) ~= 'string' then
        return
      end
    end
    answers[index] = {
      question = type(question.question) == 'string' and question.question or nil,
      header = type(question.header) == 'string' and question.header or nil,
      values = vim.deepcopy(selected),
    }
  end
  result.answers = answers
end

local function mapped_tool(part)
  tool_part_shape:parse(part, 'V2 observation: invalid assistant tool content')
  local status = part.state.status
  local result = {
    kind = 'tool',
    call_id = part.id,
    name = part.name,
    state = status,
    executed = part.executed,
    time = {
      created = part.time.created,
      started = part.time.ran,
      completed = part.time.completed,
    },
  }
  if status == 'streaming' then
    v.string():parse(part.state.input, 'V2 observation: invalid streaming tool input')
    result.input_text = part.state.input
  else
    v.table():parse(part.state.input, 'V2 observation: invalid tool input')
    result.input = vim.deepcopy(part.state.input)
    apply_tool_input(result, part.name, result.input)
  end
  if status == 'completed' or status == 'error' then
    if status == 'completed' then
      v.array(v.any()):parse(part.state.content, 'V2 observation: completed tool is missing result content')
    end
    if part.state.content ~= nil then
      result.result = {}
      for _, item in ipairs(part.state.content) do
        result.result[#result.result + 1] = mapped_tool_result(item)
      end
    end
    result.error = mapped_error(part.state.error)
  end
  apply_tool_metadata(result, part.name, part.state.metadata)
  apply_question_result(result, part.state.metadata)
  if part.name == 'grep' and result.search == nil and result.result then
    for _, item in ipairs(result.result) do
      if item.kind == 'text' then
        local count = item.text:match('^Found (%d+) match')
        if count then
          result.search = { count = tonumber(count) }
          break
        elseif item.text:match('^No matches found') then
          result.search = { count = 0 }
          break
        end
      end
    end
  end
  return result
end

-- Assistant content parts are mapped the same data-driven way message
-- kinds are below: dispatch on `type` instead of an if/elseif chain.
local assistant_content_mappers = {
  text = function(part)
    assistant_text_shape:parse(part, 'V2 observation: invalid assistant text content')
    return { kind = 'text', text = part.text }
  end,
  reasoning = function(part)
    assistant_reasoning_shape:parse(part, 'V2 observation: invalid assistant reasoning content')
    return {
      kind = 'reasoning',
      text = part.text,
      time = part.time and { created = part.time.created, completed = part.time.completed } or nil,
    }
  end,
  tool = mapped_tool,
}

local function mapped_assistant_content(part)
  shape(part, {}, 'invalid assistant content')
  local mapper = assistant_content_mappers[part.type]
  v.expect(mapper ~= nil, 'V2 observation: unknown assistant content type: ' .. tostring(part.type))
  return mapper(part)
end

local function base_entry(session_id, info)
  message_info_shape:parse(info, 'V2 observation: invalid message info')
  return {
    id = info.id,
    session_id = session_id,
    kind = info.type,
    time = mapped_time(info.time),
    content = {},
  }
end

local function mapped_idle(_, info)
  one_of(info.outcome, { 'succeeded', 'failed', 'interrupted' }, 'invalid idle message')
  return nil
end

local function mapped_editor_context(file, context_name, source_name)
  editor_context_file_shape:parse(file, 'V2 observation: invalid editor context attachment')
  local ok, text = pcall(vim.base64.decode, file.data)
  if not ok then
    return {
      kind = 'editor_context',
      synthetic = true,
      ignored = file.ignored,
      source = { kind = 'attachment', file_name = file.name },
      text = 'Cannot decode attachment: invalid base64',
    }
  end
  local context_entry, decode_err = shared_decode_editor_context(
    context_name,
    text,
    file.name,
    true,
    file.ignored,
    source_name ~= '' and source_name or nil
  )
  v.expect(not decode_err, 'V2 observation: ' .. tostring(decode_err))
  v.expect(context_entry ~= nil, 'V2 observation: invalid ' .. tostring(context_name) .. ' editor context attachment')
  ---@cast context_entry table
  return context_entry
end

local function append_user_file(entry, file, index, text)
  shape(file, {}, 'invalid file attachment')
  local source_kind, source_name
  if type(file.name) == 'string' then
    source_kind, source_name = file.name:match('^editor%-context:([^:]+):?(.*)$')
  end
  local context_name = source_kind and (editor_context_wire_types[source_kind] or source_kind)

  local part
  if not context_name then
    part = mapped_file(file, text)
  else
    part = mapped_editor_context(file, context_name, source_name)
  end
  part.id = synthetic_id(entry.id, 'file', index)
  entry.content[#entry.content + 1] = part
end

local function mapped_user(entry, info)
  user_message_shape:parse(info, 'V2 observation: invalid user message')
  entry.content[1] = { kind = 'text', text = info.text }

  local attachment_index = 0
  for _, file in ipairs(info.files or {}) do
    attachment_index = attachment_index + 1
    append_user_file(entry, file, attachment_index, info.text)
  end
  for _, agent in ipairs(info.agents or {}) do
    shape(agent, { name = 'string' }, 'invalid agent attachment')
    entry.content[#entry.content + 1] = {
      kind = 'agent',
      name = agent.name,
      mention = mapped_mention(agent.mention, info.text),
    }
  end
  for _, skill in ipairs(info.skills or {}) do
    shape(skill, { id = 'string', name = 'string' }, 'invalid skill attachment')
    entry.content[#entry.content + 1] = {
      kind = 'skill',
      skill_id = skill.id,
      name = skill.name,
      text = skill.text,
      mention = mapped_mention(skill.mention, info.text),
    }
  end
  return entry
end

local function mapped_assistant(entry, info)
  assistant_message_shape:parse(info, 'V2 observation: invalid assistant message')
  entry.agent = info.agent
  entry.model = mapped_model(info.model)
  entry.snapshot = vim.deepcopy(info.snapshot)
  entry.finish = info.finish
  entry.cost = info.cost
  entry.tokens = mapped_tokens(info.tokens)
  entry.error = mapped_error(info.error)
  if info.retry ~= nil then
    retry_shape:parse(info.retry, 'V2 observation: invalid assistant retry')
    entry.retry = {
      attempt = info.retry.attempt,
      scheduled_at = info.retry.at,
      error = mapped_error(info.retry.error),
    }
  end
  local ordinals = { text = 0, reasoning = 0 }
  for _, part in ipairs(info.content) do
    local content = mapped_assistant_content(part)
    local coordinate
    if part.type == 'tool' then
      coordinate = content.call_id
    else
      coordinate = ordinals[part.type]
      ordinals[part.type] = coordinate + 1
    end
    content.id = synthetic_id(info.id, part.type, coordinate)
    entry.content[#entry.content + 1] = content
  end
  return entry
end

---@param metadata any
---@return boolean
local function is_background_notification(metadata)
  return type(metadata) == 'table' and (metadata.source == 'shell' or metadata.source == 'subagent')
end

---@param metadata table
---@param text string
---@return OpencodeV2BackgroundResult
local function mapped_background_result(metadata, text)
  local parsed = background_notification_shape:parse(metadata, 'V2 observation: invalid background notification')
  ---@cast parsed {source: 'shell'|'subagent', agent?: string, shellID?: string, childID?: string, state: string, exit?: number, signal?: string, timeout?: boolean, truncated?: boolean}
  local id = parsed.source == 'shell' and parsed.shellID or parsed.childID
  v.expect(id ~= nil, 'V2 observation: background notification is missing its job id')
  ---@cast id string
  -- Commands may contain redirects, so a bare '>' is not the end of the envelope.
  local body = text:match('^<%a+.->\r?\n(.-)\r?\n?</%a+>%s*$')
  return {
    source = parsed.source,
    agent = parsed.agent,
    id = id,
    state = parsed.state,
    exit = parsed.exit,
    signal = parsed.signal,
    timeout = parsed.timeout,
    truncated = parsed.truncated,
    -- The model-facing envelope wraps the output in <shell ...>/<subagent ...> tags.
    text = body or text,
  }
end

local function mapped_text_message(entry, info)
  v.string():parse(info.text, 'V2 observation: invalid ' .. info.type .. ' message')
  entry.description = info.description
  entry.content[1] = { kind = 'text', text = info.text }
  if info.type == 'synthetic' and is_background_notification(info.metadata) then
    entry.background_result = mapped_background_result(info.metadata, info.text)
  end
  return entry
end

local function mapped_skill_message(entry, info)
  skill_message_shape:parse(info, 'V2 observation: invalid skill message')
  entry.skill_id = info.skill
  entry.name = info.name
  entry.content[1] = { kind = 'text', text = info.text }
  return entry
end

local function mapped_shell(entry, info)
  shell_message_shape:parse(info, 'V2 observation: invalid shell message')
  entry.shell_id = info.shellID
  entry.command = info.command
  entry.state = info.status
  entry.exit = info.exit
  entry.content[1] = {
    kind = 'shell',
    command = entry.command,
    state = entry.state,
    exit = entry.exit,
    text = info.output ~= nil and (type(info.output) == 'string' and info.output or info.output.output) or '',
    truncated = type(info.output) == 'table' and info.output.truncated or nil,
  }
  return entry
end

local function mapped_compaction(entry, info)
  compaction_message_shape:parse(info, 'V2 observation: invalid compaction message')
  entry.state = info.status
  entry.reason = info.reason
  entry.summary = info.summary
  entry.recent = info.recent
  entry.model = mapped_model(info.model)
  entry.error = mapped_error(info.error)
  entry.cost = info.cost
  entry.tokens = mapped_tokens(info.tokens)
  entry.content[1] = {
    kind = 'compaction',
    state = entry.state,
    reason = entry.reason,
    summary = entry.summary,
    recent = entry.recent,
    error = entry.error,
  }
  return entry
end

local function mapped_agent_switch(entry, info)
  agent_switch_shape:parse(info, 'V2 observation: invalid agent-switched message')
  entry.agent = info.agent
  entry.previous = info.previous
  return entry
end

local function mapped_model_switch(entry, info)
  entry.model = mapped_model(info.model)
  entry.previous = mapped_model(info.previous)
  return entry
end

local function mapped_location_switch(entry, info)
  location_switch_shape:parse(info, 'V2 observation: invalid location-switched message')
  entry.location = vim.deepcopy(info.location)
  entry.project_id = info.projectID
  entry.subpath = info.subpath
  if info.previous ~= nil then
    entry.previous = {
      location = vim.deepcopy(info.previous.location),
      project_id = info.previous.projectID,
      subpath = info.previous.subpath,
    }
  end
  entry.content[1] = {
    kind = 'location',
    directory = entry.location.directory,
    previous_directory = entry.previous and entry.previous.location.directory,
  }
  return entry
end

local message_mappers = {
  idle = mapped_idle,
  user = mapped_user,
  assistant = mapped_assistant,
  synthetic = mapped_text_message,
  system = mapped_text_message,
  skill = mapped_skill_message,
  shell = mapped_shell,
  compaction = mapped_compaction,
  ['agent-switched'] = mapped_agent_switch,
  ['model-switched'] = mapped_model_switch,
  ['location-switched'] = mapped_location_switch,
}

---@param session_id string
---@param info table
---@return table|nil
local function mapped_message(session_id, info)
  local entry = base_entry(session_id, info)
  local mapper = message_mappers[info.type]
  v.expect(mapper ~= nil, 'V2 observation: unknown message type: ' .. tostring(info.type))
  return mapper(entry, info)
end

---@param info table
---@return OpencodeV2Session
local function mapped_session(info)
  local result = session_shape:parse(info, 'V2 observation: invalid session info')
  ---@cast result OpencodeV2Session
  return result
end

---@param item table
---@param status? string
---@return OpencodeV2InboxItem
local function mapped_inbox(item, status)
  local result = inbox_shape(status):parse(item, 'V2 observation: invalid inbox item')
  ---@cast result OpencodeV2InboxItem
  return result
end

---@param request table
---@return OpencodeV2PermissionRequest
local function mapped_permission(request)
  local result = permission_shape:parse(request, 'V2 observation: invalid permission request')
  ---@cast result OpencodeV2PermissionRequest
  return result
end

---Request metadata stays authoritative; only the explicitly linked tool can fill missing preview fields.
---@param state OpencodeObservationState
---@return boolean
local function enrich_permission_previews(state)
  local changed = false
  for _, request in pairs(state.permission_requests_by_id) do
    local preview = request.preview
    local source = preview and preview.source
    local entry = source and state.entries_by_id[source.message_id]
    if request.status == 'pending' and preview and source and entry then
      for _, content in ipairs(entry.content) do
        ---@cast content {kind: string, call_id?: string, command?: string, description?: string, target?: {path: string}, changes?: OpencodeV2ToolChange[]}
        if content.kind == 'tool' and content.call_id == source.call_id then
          if not request.message and content.description then
            request.message = content.description
            changed = true
          end
          if not preview.command and content.command then
            preview.command = content.command
            changed = true
          end
          if not preview.path and content.target then
            preview.path = content.target.path
            changed = true
          end
          local changes = content.changes
          if not preview.diff and changes and #changes == 1 then
            local change = changes[1]
            if not preview.path or preview.path == change.path then
              preview.diff = change.diff
              preview.path = change.path
              changed = true
            end
          end
        end
      end
    end
  end
  return changed
end

---@param form table
---@return OpencodeV2QuestionRequest
local function mapped_question(form)
  local result = question_shape:parse(form, 'V2 observation: invalid form request')
  ---@cast result OpencodeV2QuestionRequest
  return result
end

return {
  mapped_error = mapped_error,
  mapped_tokens = mapped_tokens,
  mapped_model = mapped_model,
  mapped_tool_result = mapped_tool_result,
  apply_tool_input = apply_tool_input,
  apply_tool_metadata = apply_tool_metadata,
  apply_question_result = apply_question_result,
  mapped_message = mapped_message,
  mapped_session = mapped_session,
  mapped_inbox = mapped_inbox,
  mapped_permission = mapped_permission,
  enrich_permission_previews = enrich_permission_previews,
  mapped_question = mapped_question,
  synthetic_id = synthetic_id,
  is_background_notification = is_background_notification,
}
