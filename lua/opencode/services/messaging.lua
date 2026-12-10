local state = require('opencode.state')
local context = require('opencode.context')
local util = require('opencode.util')
local config = require('opencode.config')
local config_file = require('opencode.config_file')
local Promise = require('opencode.promise')
local log = require('opencode.log')
local session_runtime = require('opencode.services.session_runtime')
local agent_model = require('opencode.services.agent_model')
local session_tabs = require('opencode.state.session_tabs')
local optimistic = require('opencode.state.optimistic')

local M = {}

---changedtick covers native completion, which does not fire TextChangedI while the popup is visible.
---@type table<string, {tick: integer?}>
local input_attempts = {}

---@param tab_id? string
---@param submission_context OpencodeContext
local function consume_sent_attachments(tab_id, submission_context)
  if tab_id and session_tabs.active_id() ~= tab_id then
    local runtime = session_tabs.get(tab_id)
    if runtime then
      runtime.context_data = runtime.context_data or vim.deepcopy(submission_context)
      context.consume_attachments(submission_context, runtime.context_data)
    end
    return
  end

  context.consume_attachments(submission_context)
  if tab_id then
    session_tabs.set_context(context.snapshot())
  end
end

---@class PreparedMessage
---@field params table
---@field submission_context OpencodeContext
---@field selected_model {mode?: string, model?: string, variant?: string}
---@field model_update OpencodeSessionTabModelUpdate

---@param observation OpencodeObservation
---@param opts SendMessageOpts
---@param selected OpencodeMessageSelection
---@param submission_context OpencodeContext
---@param params table
---@return PreparedMessage
local function prepare_message(observation, opts, selected, submission_context, params, target)
  local selected_model =
    { mode = selected.mode or selected.default_mode, model = selected.model, variant = selected.variant }
  if observation.needs_message_defaults then
    if opts.model == nil and selected.model == nil then
      local remote_config = config_file.get_opencode_config(target):await()
      selected.default_model = remote_config and remote_config.model ~= '' and remote_config.model or nil
    end
    if opts.agent or selected.mode or selected.default_mode then
      selected.available_agents = config_file.get_opencode_agents(target):await()
    end
  end
  local overrides, model_update = observation:prepare_message(opts, selected)
  params = vim.tbl_extend('force', params, overrides)
  params.system = opts.system or config.default_system_prompt or nil

  return {
    params = params,
    submission_context = submission_context,
    selected_model = selected_model,
    model_update = model_update,
  }
end

---@param prepared PreparedMessage
---@return OpencodeSubmission
local function await_admission(observation, prepared, pending)
  local response = observation
    :submit(prepared.params, prepared.selected_model, function(id)
      optimistic.bind(pending, id)
    end)
    :await()
  if type(response) ~= 'table' or (response.kind ~= 'reply' and response.kind ~= 'accepted') then
    error('Invalid prompt result from opencode: ' .. vim.inspect(response))
  end
  return response
end

---@param response OpencodeSubmission
---@param prompt string
---@param tab_id? string
---@param prepared PreparedMessage
local function complete_submission(response, prompt, tab_id, prepared)
  M.after_run(prompt, tab_id, prepared.submission_context)
  agent_model.apply_message_update(tab_id, prepared.model_update)
  return response.completion:await()
end

local function owns_session(tab_id, session_id)
  local session
  if tab_id then
    local owner = session_tabs.get(tab_id)
    session = owner and owner.active_session
  else
    session = state.active_session
  end
  return session and session.id == session_id
end

---@param prompt string
---@param tab_id? string
---@param session_id string
---@param prepared PreparedMessage
local function submit_message(observation, prompt, tab_id, session_id, prepared, pending)
  local owned = owns_session(tab_id, session_id)
  if tab_id and not owned then
    optimistic.finish(observation, pending, 'failed')
    return false
  end
  if owned then
    consume_sent_attachments(tab_id, prepared.submission_context)
  end
  session_runtime.update_sent_message_count(tab_id, session_id, 1):await()
  local admitted, response = pcall(await_admission, observation, prepared, pending)
  local ok, result = admitted, response
  if admitted then
    ---@cast response OpencodeSubmission
    if owns_session(tab_id, session_id) then
      ok, result = pcall(complete_submission, response, prompt, tab_id, prepared)
    else
      ok, result = pcall(response.completion.await, response.completion)
    end
  end

  session_runtime.update_sent_message_count(tab_id, session_id, -1):await()
  optimistic.finish(observation, pending, not ok and (admitted and 'unknown' or 'failed') or nil)
  if not ok then
    local prefix = admitted and 'Prompt result is unknown: ' or 'Error sending message to session: '
    log.notify(
      string.format('%s%s (session: %s)', prefix, tostring(result), session_id),
      admitted and vim.log.levels.WARN or vim.log.levels.ERROR
    )
    return
  end
  return result
end

---The active tab's buffer and store are the authority; writing the parked runtime alone is overwritten by the next sync.
---@param tab_id string
---@param prompt string
local function restore_prompt(tab_id, prompt)
  local lines = vim.split(prompt, '\n', { plain = true })
  if session_tabs.active_id() == tab_id then
    state.ui.set_input_content(lines)
    require('opencode.ui.input_window').set_content(lines)
    return
  end
  local runtime = session_tabs.get(tab_id)
  if runtime then
    runtime.input_content = lines
  end
end

local function resolve_skill(lease, skill, target)
  local connection = lease.connection
  local location = lease.observation:read().session.location or target.location
  if type(skill) ~= 'string' then
    if connection == target.connection and vim.deep_equal(location, target.location) then
      return skill
    end
    skill = skill.name
  end
  local skills =
    connection.operations.list_skills(connection, location, util.apply_path_map, util.apply_reverse_path_map):await()
  for _, entry in ipairs(skills) do
    if entry.name == skill then
      return entry
    end
  end
  error('Unknown skill: ' .. skill)
end

---@return OpencodeSubmissionTarget
local function selected_target()
  local session = state.active_session
  local observation = state.session.active_observation()
  local fact = observation and observation:read().session
  return {
    tab_id = state.active_session_tab,
    session = session,
    connection = state.opencode_server,
    location = fact and fact.location or session and session.location or {
      directory = state.current_cwd or vim.fn.getcwd(),
    },
  }
end

---@param opts? SendMessageOpts
local function capture_submission(opts)
  local send_opts = vim.deepcopy(opts or {})
  send_opts.context = vim.tbl_deep_extend('force', {}, state.current_context_config or {}, send_opts.context or {})
  local submission_context = context.ChatContext.submission_snapshot(send_opts.context)
  local session = state.active_session
  submission_context.review_comments = vim.tbl_filter(function(comment)
    return session and comment.session_id == session.id
  end, submission_context.review_comments or {})
  submission_context.automatic_context = {}
  return {
    opts = send_opts,
    context = submission_context,
    editor = context.ChatContext.capture_message(submission_context, send_opts.context),
    previous = state.last_sent_context and vim.deepcopy(state.last_sent_context),
    selected = agent_model.capture_selection(state),
  }
end

local function acquire_target(target, choices)
  if target.session and not target.tab_id then
    local connection = target.connection
    if connection and connection:is_ready() then
      return session_runtime.retain_session(connection, target.session)
    end
    return nil
  end
  return session_runtime
    .ensure_session(
      target.tab_id,
      { connection = target.connection or state.opencode_server, location = target.location, choices = choices }
    )
    :await()
end

local function send_message(target, prompt, input, skill)
  local tab_id, session = target.tab_id, target.session
  if target.connection and state.opencode_server ~= target.connection then
    return false
  end
  local owner = tab_id and session_tabs.get(tab_id)
  if tab_id and (not owner or (owner.active_session and owner.active_session.id) ~= (session and session.id)) then
    return false
  end
  if not tab_id and not session then
    return false
  end
  local windows = owner and owner.windows or state.windows
  local attempt
  if not session and tab_id and not skill then
    attempt = { tick = windows and windows.input_buf and state.ui.get_buffer_changedtick(windows.input_buf) }
    input_attempts[tab_id] = attempt
  end
  local send_opts, submission_context, captured = input.opts, input.context, input.editor
  local allowed, err_msg = util.check_prompt_allowed(
    config.prompt_guard,
    vim.tbl_map(function(file)
      return file.normalized
    end, captured.files)
  )
  if not allowed then
    log.notify(err_msg or 'Prompt denied by prompt_guard', vim.log.levels.ERROR)
    return false
  end
  local lease = acquire_target(target, input.selected)
  if not lease then
    if attempt and tab_id then
      local buf = windows and windows.input_buf
      local current_tick = buf and state.ui.get_buffer_changedtick(buf)
      if
        input_attempts[tab_id] == attempt
        and session_tabs.get(tab_id)
        and current_tick
        and current_tick == attempt.tick
      then
        restore_prompt(tab_id, prompt)
      end
    end
    return false
  end
  local observation = lease.observation
  local function send()
    local observed = observation:read()
    local session_fact = observed.session
    if
      not session_fact
      or not observed.sync
      or not observed.sync.session
      or observed.sync.session.state ~= 'current'
    then
      log.notify('Session metadata is not ready', vim.log.levels.WARN)
      return false
    end

    if session_fact.parentID and config.child_readonly then
      return false
    end

    observation:validate_message_options(send_opts, config.default_system_prompt)
    if session and not skill and owns_session(nil, session.id) then
      state.context.set_current_context_config(send_opts.context)
      context.load()
      if tab_id then
        session_tabs.set_context(context.snapshot())
      end
    end
    if skill then
      local record = resolve_skill(lease, skill, target)
      if lease.connection.protocol == 'v2' then
        send_opts.skills = { { id = record.id } }
      else
        prompt = record.content .. (prompt ~= '' and '\n\n' .. prompt or '')
      end
    end
    local pending = optimistic.begin(observation, prompt)
    local prepared_ok, prepared = pcall(function()
      local params = context.ChatContext.assemble_message(prompt, captured, input.previous, submission_context)
      local selected = vim.tbl_extend('force', {}, lease.selection or input.selected)
      return prepare_message(
        observation,
        send_opts,
        selected,
        submission_context,
        params,
        { connection = lease.connection, location = session_fact.location or target.location }
      )
    end)
    if not prepared_ok then
      optimistic.finish(observation, pending, 'failed')
      error(prepared, 0)
    end
    return submit_message(observation, prompt, tab_id, session_fact.id, prepared, pending)
  end
  ---@type boolean, any
  local ok, result = pcall(send)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end

M.send_message = Promise.async(function(prompt, opts)
  return send_message(selected_target(), prompt, capture_submission(opts))
end)

local function activate_skill(lease, skill, target)
  local observation = lease.observation --[[@as OpencodeV2Observation]]
  local observed = observation:read()
  local session = observed.session
  if not session or not observed.sync or not observed.sync.session or observed.sync.session.state ~= 'current' then
    error('Session metadata is not ready')
  end
  if session.parentID and config.child_readonly then
    return false
  end
  if not session_runtime.is_prompting_allowed() then
    return false
  end
  local record = resolve_skill(lease, skill, target)
  if state.session.active_observation() ~= observation then
    error('Active session changed while loading skill')
  end
  return observation:activate_skill(record.id):await()
end

local function sends_prompt(connection, prompt)
  return not connection or connection.protocol ~= 'v2' or (prompt and prompt:match('%S')) ~= nil
end

function M.skill_invocation()
  return { target = selected_target(), input = capture_submission() }
end

---@param skill string|table Name or entry from the invocation target's catalog
---@param prompt? string User instructions; omitted or empty activates the skill directly
--- Resolves after activation or prompt completion; rejects on catalog/activation failure.
M.run_skill = Promise.async(function(skill, prompt, invocation)
  invocation = invocation or M.skill_invocation()
  local target = invocation.target
  local connection = assert(state.opencode_server, 'Connection is not ready')
  if not target.tab_id and not target.session then
    error('No active session observation')
  end
  if sends_prompt(connection, prompt) then
    return send_message(target, prompt or '', invocation.input, skill)
  end
  if
    (target.connection and connection ~= target.connection)
    or (target.tab_id and target.tab_id ~= state.active_session_tab)
    or (target.session and target.session.id) ~= (state.active_session and state.active_session.id)
  then
    return false
  end
  local lease = acquire_target(target, invocation.input.selected)
  if not lease then
    return false
  end
  ---@type boolean, any
  local ok, result = pcall(activate_skill, lease, skill, target)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end)

---Send a catalog-resolved user command, materializing a draft only when executing it.
---Returns false if no session can be acquired; rejects on request failure.
---@type fun(input: {command: string, arguments: string, model?: string, agent?: string, variant?: string}): Promise<any>
M.send_user_command = Promise.async(
  ---@return any
  function(input)
    local connection = state.opencode_server
    if not connection or not connection:is_ready() then
      error('Connection is not ready')
    end
    local lease = session_runtime.ensure_session():await()
    if not lease then
      return false
    end
    -- The server can publish the expanded prompt before the command response arrives.
    -- Without an ID to match it, show sending feedback in the footer only.
    local finish_request
    if lease.connection.protocol == 'v2' then
      finish_request = optimistic.begin_request(lease.observation)
    end
    local ok, result = pcall(function()
      return lease.connection.operations
        .send_command(
          lease.connection,
          lease.session.id,
          lease.session.location,
          input,
          util.apply_path_map,
          util.apply_reverse_path_map
        )
        :await()
    end)
    if finish_request then
      finish_request()
    end
    lease.release()
    if not ok then
      error(result, 0)
    end
    return result
  end
)

---@param prompt string
---@param tab_id? string|OpencodeContext
---@param submission_context? OpencodeContext
function M.after_run(prompt, tab_id, submission_context)
  if type(tab_id) == 'table' and submission_context == nil then
    submission_context = tab_id
    tab_id = nil
  end
  ---@cast tab_id string?
  ---@cast submission_context OpencodeContext?

  if tab_id then
    local runtime = session_tabs.get(tab_id)
    if runtime then
      local source_context = runtime.context_data or submission_context
      local runtime_context = source_context and vim.deepcopy(source_context)
      if runtime_context then
        runtime.context_data = runtime_context
      end
      session_tabs.set_last_sent_context(tab_id, submission_context or runtime_context)
    end
  else
    local context_sent = vim.deepcopy(submission_context or context.get_context())
    if not submission_context then
      context.consume_attachments(context_sent)
    end
    state.session.set_last_sent_context(context_sent)
  end
  require('opencode.history').write(prompt)
  vim.g.opencode_abort_count = 0
end

return M
