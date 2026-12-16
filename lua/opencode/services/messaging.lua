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
    session_tabs.set_context(context.get_context())
  end
end

---@param lease OpencodeSessionLease
---@param prompt string
local function prepare_message(lease, target, input, prompt)
  local observation, opts = lease.observation, input.opts
  local params = context.ChatContext.assemble_message(prompt, input.editor, input.previous, input.context)
  ---@type OpencodeMessageSelection
  local selected = vim.tbl_extend('force', {}, lease.selection or input.selected)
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
  return params, selected_model, model_update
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

local function submit_message(lease, session, target, input, prompt)
  local observation, tab_id, session_id = lease.observation, target.tab_id, session.id
  local pending = optimistic.begin(observation, prompt)
  local prepared, params, selected_model, model_update = pcall(
    prepare_message,
    lease,
    { connection = lease.connection, location = session.location or target.location },
    input,
    prompt
  )
  if not prepared then
    optimistic.finish(observation, pending, 'failed')
    error(params, 0)
  end
  local owned = owns_session(tab_id, session_id)
  if tab_id and not owned then
    optimistic.finish(observation, pending, 'failed')
    return false
  end
  if owned then
    consume_sent_attachments(tab_id, input.context)
  end
  session_runtime.update_sent_message_count(tab_id, session_id, 1):await()
  local admitted = false
  local ok, result = pcall(function()
    local response = observation
      :submit(params, selected_model, function(id)
        optimistic.bind(pending, id)
      end)
      :await()
    if type(response) ~= 'table' or (response.kind ~= 'reply' and response.kind ~= 'accepted') then
      error('Invalid prompt result from opencode: ' .. vim.inspect(response))
    end
    admitted = true
    if owns_session(tab_id, session_id) then
      M.after_run(prompt, tab_id, input.context)
      agent_model.apply_message_update(tab_id, model_update)
    end
    return response.completion:await()
  end)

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

---@param opts? SendMessageOpts
function M.capture_submission(opts)
  local send_opts = vim.deepcopy(opts or {})
  local target = state.session.submission_target(send_opts.new_session)
  local explicit_context = config.normalize_context(send_opts.context)
  local previous = target.session and state.last_sent_context and vim.deepcopy(state.last_sent_context)
  local submission_context = context.ChatContext.submission_snapshot(explicit_context, send_opts.new_session)
  submission_context.review_comments = vim.tbl_filter(function(comment)
    return target.session and comment.session_id == target.session.id
  end, submission_context.review_comments or {})
  local editor = context.ChatContext.capture_message(submission_context, explicit_context, nil, previous, target)
  -- Only the unmigrated context switches persist after a command invocation.
  explicit_context.providers = nil
  send_opts.context = explicit_context
  return {
    target = target,
    opts = send_opts,
    context = submission_context,
    editor = editor,
    previous = previous,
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

local function git_worktree(directory)
  local ok, result = pcall(function()
    -- GIT_DIR and GIT_WORK_TREE inherited from the editor must not override either directory.
    return Promise.system({ 'git', 'rev-parse', '--show-toplevel' }, {
      cwd = directory,
      clear_env = true,
      env = { PATH = vim.env.PATH },
    }):await()
  end)
  return ok and result.stdout
end

local function run_submission(input, prompt, skill, opened)
  local captured = input.target
  local target = opened or captured
  if
    opened
    and (
      (captured.connection and captured.connection ~= opened.connection)
      or (captured.session and captured.session.id ~= (opened.session and opened.session.id))
    )
  then
    return false
  end
  local cross_directory = captured.location.directory ~= target.location.directory
  if cross_directory then
    if captured.tab_id or captured.session or not target.session or input.opts.new_session then
      return false
    end
    local root = git_worktree(captured.location.directory)
    if not root or root ~= git_worktree(target.location.directory) then
      return false
    end
  end
  local tab_id, session = target.tab_id, target.session
  local connection = state.opencode_server
  local activate_only = skill
    and assert(connection, 'Connection is not ready').protocol == 'v2'
    and not prompt:match('%S')
  if not tab_id and not session then
    if skill then
      error('No active session observation')
    end
    return false
  end
  if target.connection and connection ~= target.connection then
    return false
  end
  if activate_only then
    if
      (tab_id and tab_id ~= state.active_session_tab)
      or (session and session.id) ~= (state.active_session and state.active_session.id)
      or not session_runtime.is_prompting_allowed(input.editor.files)
    then
      return false
    end
  else
    local owner = tab_id and session_tabs.get(tab_id)
    if tab_id and (not owner or (owner.active_session and owner.active_session.id) ~= (session and session.id)) then
      return false
    end
    local allowed, err_msg = context.check_prompt_guard(input.editor.files)
    if not allowed then
      log.notify(err_msg or 'Prompt denied by prompt_guard', vim.log.levels.ERROR)
      return false
    end
  end
  local lease = acquire_target(target, input.selected)
  if not lease then
    return false
  end
  local observation = lease.observation
  local function run()
    local observed = observation:read()
    local session_fact = observed.session
    if
      not session_fact
      or not observed.sync
      or not observed.sync.session
      or observed.sync.session.state ~= 'current'
    then
      if activate_only then
        error('Session metadata is not ready')
      end
      log.notify('Session metadata is not ready', vim.log.levels.WARN)
      return false
    end

    if session_fact.id ~= lease.session.id or (cross_directory and not session_fact.location) then
      return false
    end
    if session_fact.location and session_fact.location.directory ~= target.location.directory then
      return false
    end
    if session_fact.parentID and config.child_readonly then
      return false
    end

    if activate_only then
      local record = resolve_skill(lease, skill, target)
      if state.session.active_observation() ~= observation then
        error('Active session changed while loading skill')
      end
      return observation:activate_skill(record.id):await()
    end

    local send_opts = input.opts
    observation:validate_message_options(send_opts, config.default_system_prompt)
    if session and (not tab_id or session_tabs.active_id() == tab_id) and owns_session(nil, session.id) then
      if not skill and next(send_opts.context) then
        state.context.set_current_context_config(
          vim.tbl_deep_extend('force', {}, state.current_context_config or {}, send_opts.context)
        )
      end
      context.load()
      if tab_id then
        session_tabs.set_context(context.get_context())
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
    return submit_message(lease, session_fact, target, input, prompt)
  end
  ---@type boolean, any
  local ok, result = pcall(run)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end

M.send_message = Promise.async(function(prompt, opts)
  local input = M.capture_submission(opts)
  if opts and opts.new_session ~= nil then
    local opened = session_runtime.open_target(opts, input.target.location):await()
    if not opened then
      return false
    end
    return run_submission(input, prompt, nil, opened)
  end
  return run_submission(input, prompt)
end)

---@param skill string|table Name or entry from the invocation target's catalog
---@param prompt? string User instructions; omitted or empty activates the skill directly
--- Resolves after activation or prompt completion; rejects on catalog/activation failure.
M.run_skill = Promise.async(function(skill, prompt, invocation, opened)
  return run_submission(invocation or M.capture_submission(), prompt or '', skill, opened)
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
      if not runtime.context_data and submission_context then
        runtime.context_data = vim.deepcopy(submission_context)
      end
      session_tabs.set_last_sent_context(tab_id, submission_context or runtime.context_data)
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
