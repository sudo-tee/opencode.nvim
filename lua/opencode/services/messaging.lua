local state = require('opencode.state')
local context = require('opencode.context')
local config = require('opencode.config')
local config_file = require('opencode.config_file')
local Promise = require('opencode.promise')
local log = require('opencode.log')
local session_runtime = require('opencode.services.session_runtime')
local agent_model = require('opencode.services.agent_model')
local session_tabs = require('opencode.state.session_tabs')
local optimistic = require('opencode.state.optimistic')

local M = {}
---@type table<string, OpencodeSubmissionOrder>
local untabbed_turns = {}

local function not_sent()
  log.notify('Input not sent: the submission target changed.', vim.log.levels.WARN)
  return false
end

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

local function id(session)
  return session and session.id
end

local function owns_session(tab_id, session_id)
  local owner = tab_id and session_tabs.get(tab_id) or (not tab_id and state)
  return owner and id(owner.active_session) == session_id
end

local function matches_binding(lease, target, location_required)
  local fact = lease.observation:read().session
  return state.opencode_server == lease.connection
    and lease.connection:is_ready()
    and owns_session(target.tab_id, lease.session.id)
    and fact
    and fact.id == lease.session.id
    and (
      (fact.location and fact.location.directory == target.server_directory)
      or (not fact.location and not location_required)
    )
end

local function can_submit(lease, target, location_required)
  local view = lease.observation:read()
  return matches_binding(lease, target, location_required)
    and view.sync.session.state == 'current'
    and not (view.session.parentID and config.child_readonly)
end

local function owns_target(target)
  return (not target.connection or target.connection == state.opencode_server)
    and owns_session(target.tab_id, id(target.session))
end

local function submit_message(lease, target, input, prompt)
  local observation, tab_id, session_id = lease.observation, target.tab_id, lease.session.id
  local pending = optimistic.begin(observation, prompt)
  local prepared, params, selected_model, model_update = pcall(prepare_message, lease, target, input, prompt)
  if not prepared then
    optimistic.finish(observation, pending, 'failed')
    error(params, 0)
  end
  session_runtime.update_sent_message_count(tab_id, session_id, 1):await()
  if not can_submit(lease, target, input.require_location) then
    session_runtime.update_sent_message_count(tab_id, session_id, -1):await()
    optimistic.finish(observation, pending, 'failed')
    return not_sent()
  end
  -- Later captures of these attachments are spent too, even if the user reattaches the same value.
  for i = 2, #input.order do
    context.ChatContext.subtract_attachments(input.order[i], input.context)
  end
  consume_sent_attachments(tab_id, input.context)
  local admitted = false
  local ok, result = pcall(function()
    local response = observation
      :submit(params, selected_model, function(input_id)
        optimistic.bind(pending, input_id)
      end)
      :await()
    if type(response) ~= 'table' or (response.kind ~= 'reply' and response.kind ~= 'accepted') then
      error('Invalid prompt result from opencode: ' .. vim.inspect(response))
    end
    admitted = true
    if state.opencode_server == lease.connection and owns_session(tab_id, session_id) then
      M.after_run(prompt, tab_id, input.context)
      agent_model.apply_message_update(tab_id, model_update)
    end
    input.release()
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
  local location = lease.observation:read().session.location
  if type(skill) ~= 'string' then
    if connection == target.connection and (not location or location.directory == target.server_directory) then
      return skill
    end
    skill = skill.name
  end
  local skills = connection.operations
    .list_skills(connection, target.location, target.mapping.to_server, target.mapping.to_host)
    :await()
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
  local source = state.session.submission_target()
  local target = send_opts.new_session and state.session.submission_target(true) or source
  local explicit_context = config.normalize_context(send_opts.context)
  local submission_context = context.ChatContext.submission_snapshot(explicit_context, send_opts.new_session)
  submission_context.review_comments = vim.tbl_filter(function(comment)
    return target.session ~= nil and comment.session_id == target.session.id
  end, submission_context.review_comments or {})
  local capture = context.ChatContext.capture_message(submission_context, explicit_context, nil, target)
  -- Only the unmigrated context switches persist after a command invocation.
  explicit_context.providers = nil
  send_opts.context = explicit_context
  return {
    target = target,
    source = source,
    opts = send_opts,
    context = submission_context,
    capture = capture,
    selected = agent_model.capture_selection(state),
  }
end

---Collections may overlap. Only an earlier submission to this target delays a decision.
local with_turn = Promise.async(function(input, action)
  local target = input.target
  local tab = target.tab_id and session_tabs.get(target.tab_id)
  local key = id(target.session) or target.location.directory
  local order = tab and tab.submission_order or (not tab and untabbed_turns[key])
  if not order or (order.connection and order.connection ~= target.connection) then
    order = { session_id = id(input.source.session), connection = target.connection }
    if tab then
      tab.submission_order = order
    else
      untabbed_turns[key] = order
    end
  end
  local before, done = order.tail, Promise.new()
  order[#order + 1], input.order = input.context, order
  input.before, order.tail = before, done
  local function release()
    if done:is_resolved() then
      return
    end
    local previous = before and before:await()
    table.remove(order, 1)
    done:resolve(input.bound or previous)
    if order.tail == done then
      order.tail = nil
      if not tab and untabbed_turns[key] == order then
        untabbed_turns[key] = nil
      end
    end
  end
  input.release = release
  local ok, result = pcall(function()
    return Promise.wrap(action(input)):await()
  end)
  release()
  if not ok then
    error(result, 0)
  end
  return result
end)

function M.with_submission(opts, action)
  return with_turn(M.capture_submission(opts), action)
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

local function ordered_target(input)
  local captured = input.source
  local earlier = input.before and input.before:await()
  if
    not captured.session
    and earlier
    and (not captured.connection or captured.connection == earlier.connection)
    and (captured.tab_id == earlier.tab_id or captured.tab_id == earlier.restored_from)
  then
    input.bound = earlier
    local restored = earlier.restored_from and earlier.restored_from == captured.tab_id
    if not restored and not vim.deep_equal(captured.location, earlier.location) then
      return nil
    end
    return {
      restored_from = restored and earlier.restored_from or nil,
      tab_id = earlier.tab_id,
      session = earlier.session,
      location = restored and earlier.location or captured.location,
      server_directory = restored and earlier.server_directory or captured.server_directory,
      connection = captured.connection or earlier.connection,
      mapping = captured.mapping,
    }
  end
  return captured
end

---Known commands do not collect attachments, but share the prompt's turn and draft binding.
function M.with_command(invocation, action)
  local function run(input)
    local ordered = ordered_target(input)
    if not ordered or not owns_target(ordered) then
      return not_sent()
    end
    input.target = ordered
    return action(input)
  end
  if invocation then
    return Promise.spawn(function()
      return run(invocation)
    end)
  end
  local target = state.session.submission_target()
  return with_turn(
    { source = target, target = target, context = {}, selected = agent_model.capture_selection(state) },
    run
  )
end

local function acquire(input, target)
  local connection = state.opencode_server
  if not owns_target(target) then
    not_sent()
    return nil
  end
  local draft = connection
    and { connection = connection, location = target.location, choices = input.selected, mapping = target.mapping }
  local lease = session_runtime.ensure_session(target.tab_id, draft):await()
  if lease then
    input.bound = vim.tbl_extend('force', target, { session = lease.session, connection = lease.connection })
  end
  return lease
end

local function run_submission(input, prompt, skill, opened)
  local captured = input.opts.new_session and input.target or ordered_target(input)
  if not captured then
    return not_sent()
  end
  local target = opened or captured
  if opened then
    local restore = opened.restored_from
      and not captured.session
      and not input.opts.new_session
      and (not captured.tab_id or captured.tab_id == opened.restored_from)
    local same_tab = not captured.tab_id or captured.tab_id == opened.tab_id
    local same_session = id(captured.session) == id(opened.session)
    if
      (captured.connection and captured.connection ~= opened.connection) or not (restore or same_tab and same_session)
    then
      return not_sent()
    end
  end
  local entry = input.target
  local cross_directory = entry.location.directory ~= target.location.directory
  if cross_directory then
    if
      not (target.restored_from or captured.restored_from)
      or entry.session
      or not target.session
      or input.opts.new_session
    then
      return not_sent()
    end
    local root = git_worktree(entry.location.directory)
    if not root or root ~= git_worktree(target.location.directory) then
      return not_sent()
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
  local owner = tab_id and session_tabs.get(tab_id)
  if not owns_target(target) then
    return not_sent()
  end
  if session then
    input.bound = target
  end
  input.previous = session and (owner and owner.last_sent_context or (not owner and state.last_sent_context))
  local function available()
    if not tab_id or tab_id == session_tabs.active_id() then
      return context.get_context()
    end
    return owner.context_data
  end
  input.editor, input.capture =
    input.capture(input.previous, input.before and not input.opts.new_session and available), nil
  if not owns_target(target) then
    return not_sent()
  end
  if activate_only and ((tab_id and tab_id ~= state.active_session_tab) or not owns_session(nil, id(session))) then
    return false
  end
  local allowed, reason = context.check_prompt_guard(input.editor.files)
  if owner and (owner.prompt_denied == true) ~= not allowed then
    owner.prompt_denied = not allowed
    if owner.id == state.active_session_tab then
      state.context.set_context_updated_at(vim.uv.hrtime())
    end
  end
  if not allowed then
    log.notify(reason or 'Prompt denied by prompt_guard', vim.log.levels.ERROR)
    return false
  end
  local lease = acquire(input, target)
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

    input.require_location = cross_directory or session_fact.location ~= nil
    if not can_submit(lease, input.bound, input.require_location) then
      return not_sent()
    end

    if activate_only then
      local record = resolve_skill(lease, skill, target)
      if state.session.active_observation() ~= observation then
        error('Active session changed while loading skill')
      end
      if not can_submit(lease, input.bound, input.require_location) then
        return not_sent()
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
    return submit_message(lease, input.bound, input, prompt)
  end
  ---@type boolean, any
  local ok, result = pcall(run)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end

function M.send_message(prompt, opts, restore_unsent)
  return M.with_submission(opts, function(input)
    if opts and opts.new_session ~= nil then
      local source = ordered_target(input)
      if not source then
        return not_sent()
      end
      local active = state.session.submission_target()
      if source.connection ~= active.connection then
        return not_sent()
      end
      if
        opts.new_session
        and (
          source.tab_id ~= input.target.tab_id
          or not vim.deep_equal(input.target.location, state.session.submission_target(true).location)
        )
      then
        return not_sent()
      end
      if
        source.tab_id ~= active.tab_id
        or id(source.session) ~= id(active.session)
        or not vim.deep_equal(source.location, active.location)
      then
        if not opts.new_session and source.tab_id then
          return run_submission(input, prompt)
        end
        return not_sent()
      end
      local opened = session_runtime.open_target(opts, input.target, source):await()
      if not opened then
        return false
      end
      return run_submission(input, prompt, nil, opened)
    end
    local result = run_submission(input, prompt)
    if result == false and restore_unsent then
      restore_unsent(input.bound and input.bound.session.id)
    end
    return result
  end)
end

---@param skill string|table Name or entry from the invocation target's catalog
---@param prompt? string User instructions; omitted or empty activates the skill directly
--- Resolves after activation or prompt completion; rejects on catalog/activation failure.
M.run_skill = Promise.async(function(skill, prompt, invocation, opened)
  if invocation then
    return run_submission(invocation, prompt or '', skill, opened)
  end
  return M.with_submission(nil, function(input)
    return run_submission(input, prompt or '', skill)
  end):await()
end)

---Send a catalog-resolved user command, materializing a draft only when executing it.
---Returns false if no session can be acquired; rejects on request failure.
---@type fun(input: {command: string, arguments: string, model?: string, agent?: string, variant?: string},invocation?:table): Promise<any>
M.send_user_command = Promise.async(
  ---@return any
  function(input, invocation)
    if not invocation then
      return M.with_command(nil, function(turn)
        return M.send_user_command(input, turn)
      end)
    end
    local target = invocation.target
    local lease = acquire(invocation, target)
    if not lease then
      return false
    end
    if not matches_binding(lease, target, false) then
      lease.release()
      return not_sent()
    end
    -- The server can publish the expanded prompt before the command response arrives.
    -- Without an ID to match it, show sending feedback in the footer only.
    local finish_request
    if lease.connection.protocol == 'v2' then
      finish_request = optimistic.begin_request(lease.observation)
    end
    local connection, session_id = lease.connection, lease.session.id
    local ok, result = pcall(function()
      if connection.protocol == 'v2' then
        -- V2 may await agent/model updates before issuing the command POST.
        return connection.operations
          .send_command(connection, session_id, target.location, input, function()
            if not matches_binding(lease, target, false) then
              return not_sent()
            end
            invocation.release()
            return true
          end)
          :await()
      end
      local request = connection.operations.send_command(
        connection,
        session_id,
        target.location,
        input,
        target.mapping.to_server,
        target.mapping.to_host
      )
      invocation.release()
      return request:await()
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
