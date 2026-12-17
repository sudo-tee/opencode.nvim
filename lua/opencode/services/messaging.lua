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
local function prepare_message(lease, input, prompt)
  local observation, opts, target = lease.observation, input.opts, input.bound
  local params = context.ChatContext.assemble_message(prompt, input.editor, input.context)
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

local function in_foreground(target)
  return (not target.tab_id or target.tab_id == state.active_session_tab)
    and id(state.active_session) == id(target.session)
end

local function owns_target(target)
  if target.connection and target.connection ~= state.opencode_server then
    return false
  end
  local owner = not target.tab_id and state or session_tabs.get(target.tab_id)
  return owner and id(owner.active_session) == id(target.session)
end

local function bound_view(lease, input)
  local target = input.bound
  local view = lease.observation:read()
  local fact = view.session
  if not owns_target(target) or not target.connection:is_ready() or not fact or fact.id ~= target.session.id then
    return nil
  end
  local location = fact.location
  return ((location and location.directory == target.server_directory) or (not location and not input.require_location))
    and view
end

local function can_submit(lease, input)
  local view = bound_view(lease, input)
  return view and view.sync.session.state == 'current' and not (view.session.parentID and config.child_readonly)
end

local function submit_message(lease, input, prompt)
  local observation, tab_id, session_id = lease.observation, input.bound.tab_id, lease.session.id
  local pending = optimistic.begin(observation, prompt)
  local prepared, params, selected_model, model_update = pcall(prepare_message, lease, input, prompt)
  if not prepared then
    optimistic.finish(observation, pending, 'failed')
    error(params, 0)
  end
  session_runtime.update_sent_message_count(tab_id, session_id, 1):await()
  if not can_submit(lease, input) then
    session_runtime.update_sent_message_count(tab_id, session_id, -1):await()
    optimistic.finish(observation, pending, 'failed')
    return not_sent()
  end
  -- Later captures of these attachments are spent too, even if the user reattaches the same value.
  for i = 2, #input.order do
    local later = input.order[i].context
    if later then
      context.ChatContext.subtract_attachments(later, input.context)
    end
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
    if owns_target(input.bound) then
      if tab_id then
        session_tabs.set_last_sent_context(tab_id, input.context)
      else
        state.session.set_last_sent_context(vim.deepcopy(input.context))
      end
      require('opencode.history').write(prompt)
      vim.g.opencode_abort_count = 0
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

local function resolve_skill(lease, skill, input)
  local connection = lease.connection
  local origin, target = input.target, input.bound
  if type(skill) ~= 'string' then
    -- The catalog belongs to the invocation, even when a preceding turn restored the session.
    if
      not target.restored_from
      and connection == origin.connection
      and origin.server_directory == target.server_directory
    then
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
local function capture_submission(opts)
  local send_opts = vim.deepcopy(opts or {})
  -- Only run_new must validate a different session before replacing it with a draft.
  local source = state.session.submission_target()
  local target = send_opts.new_session and state.session.submission_target(true) or source
  ---@type OpencodeContextConfig
  local explicit_context = config.normalize_context(send_opts.context)
  local submission_context = context.ChatContext.submission_snapshot(explicit_context, send_opts.new_session)
  submission_context.review_comments = vim.tbl_filter(function(comment)
    return target.session ~= nil and comment.session_id == target.session.id
  end, submission_context.review_comments or {})
  local capture = context.ChatContext.capture_message(submission_context, explicit_context, nil, target)
  -- Provider overrides apply to this submission only.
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
  local order = session_tabs.submission_order(target, id(input.source.session))
  local last, done = order[#order], Promise.new()
  local before = last and last.done
  input.order, input.before = order, before
  order[#order + 1] = { context = input.context, done = done }
  local function release()
    if done:is_resolved() then
      return
    end
    local previous = before and before:await()
    table.remove(order, 1)
    done:resolve(input.bound or previous)
    session_tabs.release_order(target, order)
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
  return with_turn(capture_submission(opts), action)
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
  if captured.session or not earlier or (captured.connection and captured.connection ~= earlier.connection) then
    return captured
  end
  local restored = earlier.restored_from and earlier.restored_from == captured.tab_id
  if earlier.tab_id ~= captured.tab_id and not restored then
    return captured
  end
  input.bound = earlier
  if restored then
    return vim.tbl_extend('force', earlier, { mapping = captured.mapping })
  end
  if not vim.deep_equal(captured.location, earlier.location) then
    return nil
  end
  return vim.tbl_extend('force', captured, { session = earlier.session, connection = earlier.connection })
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
  return with_turn({ source = target, target = target, selected = agent_model.capture_selection(state) }, run)
end

local function with_session(input, target, action)
  if not owns_target(target) then
    return not_sent()
  end
  local connection = state.opencode_server
  local draft = connection
    and { connection = connection, location = target.location, choices = input.selected, mapping = target.mapping }
  local lease = session_runtime.ensure_session(target.tab_id, draft):await()
  if not lease then
    return false
  end
  input.bound = vim.tbl_extend('force', target, { session = lease.session, connection = lease.connection })
  local ok, result = pcall(action, lease)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end

local function resolve_target(input, skill_panel)
  local source = ordered_target(input)
  if not source then
    return not_sent()
  end
  local entry, opts = input.target, input.opts
  local captured = opts.new_session and entry or source
  local panel
  if skill_panel then
    -- Focusing a bound skill must not change its destination. Only a hidden draft may resume a session.
    if entry.connection and entry.connection ~= state.opencode_server then
      return false
    end
    local current = entry.tab_id == state.active_session_tab and id(entry.session) == id(state.active_session)
    if current and not entry.session and not state.ui.is_visible() then
      panel = skill_panel
    elseif not entry.session and not entry.tab_id then
      return false
    elseif current then
      session_runtime.open(skill_panel):await()
    end
  elseif opts.new_session ~= nil then
    local active = state.session.submission_target()
    if source.connection ~= active.connection then
      return not_sent()
    end
    if opts.new_session and (source.tab_id ~= entry.tab_id or entry.location.directory ~= vim.fn.getcwd()) then
      return not_sent()
    end
    if
      source.tab_id == active.tab_id
      and id(source.session) == id(active.session)
      and vim.deep_equal(source.location, active.location)
    then
      panel = opts
    elseif opts.new_session or not source.tab_id then
      return not_sent()
    end
  end
  local target = captured
  if panel then
    target = session_runtime.open_target(panel, entry, skill_panel and entry or source):await()
    if not target then
      return false
    end
    local restore = target.restored_from
      and not captured.session
      and not opts.new_session
      and (not captured.tab_id or captured.tab_id == target.restored_from)
    local same_tab = not captured.tab_id or captured.tab_id == target.tab_id
    local same_session = id(captured.session) == id(target.session)
    if
      (captured.connection and captured.connection ~= target.connection) or not (restore or same_tab and same_session)
    then
      return not_sent()
    end
  end
  local cross_directory = entry.location.directory ~= target.location.directory
  if cross_directory then
    if
      not (target.restored_from or captured.restored_from)
      or entry.session
      or not target.session
      or opts.new_session
    then
      return not_sent()
    end
    local root = git_worktree(entry.location.directory)
    if not root or root ~= git_worktree(target.location.directory) then
      return not_sent()
    end
  end
  return target, cross_directory
end

local function run_submission(input, prompt, skill, skill_panel)
  local target, cross_directory = resolve_target(input, skill_panel)
  if not target then
    return false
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
  local function available()
    if not tab_id or tab_id == session_tabs.active_id() then
      return context.get_context()
    end
    return owner.context_data
  end
  input.editor = input.capture(
    session and (owner or state).last_sent_context,
    input.before and not input.opts.new_session and available
  )
  input.capture = nil
  if not owns_target(target) then
    return not_sent()
  end
  if activate_only and not in_foreground(target) then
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
  return with_session(input, target, function(lease)
    local observation = lease.observation
    local observed = observation:read()
    local session_fact = observed.session
    if not session_fact or observed.sync.session.state ~= 'current' then
      if activate_only then
        error('Session metadata is not ready')
      end
      log.notify('Session metadata is not ready', vim.log.levels.WARN)
      return false
    end

    input.require_location = cross_directory or session_fact.location ~= nil
    if not can_submit(lease, input) then
      return not_sent()
    end

    if activate_only then
      local record = resolve_skill(lease, skill, input)
      if state.session.active_observation() ~= observation then
        error('Active session changed while loading skill')
      end
      if not can_submit(lease, input) then
        return not_sent()
      end
      return observation:activate_skill(record.id):await()
    end

    local send_opts = input.opts
    observation:validate_message_options(send_opts, config.default_system_prompt)
    if session and in_foreground(target) then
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
      local record = resolve_skill(lease, skill, input)
      if lease.connection.protocol == 'v2' then
        send_opts.skills = { { id = record.id } }
      else
        prompt = record.content .. (prompt ~= '' and '\n\n' .. prompt or '')
      end
    end
    return submit_message(lease, input, prompt)
  end)
end

function M.send_message(prompt, options, restore_unsent)
  return M.with_submission(options, function(input)
    local result = run_submission(input, prompt)
    if result == false and input.opts.new_session == nil and restore_unsent then
      restore_unsent(input.bound and input.bound.session.id)
    end
    return result
  end)
end

---@param skill string|table Name or entry from the invocation target's catalog
---@param prompt? string User instructions; omitted or empty activates the skill directly
--- Resolves after activation or prompt completion; rejects on catalog/activation failure.
function M.run_skill(skill, prompt, invocation, panel)
  local function run(input)
    return run_submission(input, prompt or '', skill, panel)
  end
  if invocation then
    return Promise.spawn(function()
      return run(invocation)
    end)
  end
  return M.with_submission(nil, run)
end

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
    return with_session(invocation, target, function(lease)
      if not bound_view(lease, invocation) then
        return not_sent()
      end
      local connection, session_id = lease.connection, lease.session.id
      local send = connection.operations.send_command
      if connection.protocol ~= 'v2' then
        local request =
          send(connection, session_id, target.location, input, target.mapping.to_server, target.mapping.to_host)
        invocation.release()
        return request:await()
      end
      -- V2 may await agent/model updates before POST. The expanded prompt has no local ID.
      local finish = optimistic.begin_request(lease.observation)
      local ok, result = pcall(function()
        return send(connection, session_id, target.location, input, function()
          if not bound_view(lease, invocation) then
            return not_sent()
          end
          invocation.release()
          return true
        end):await()
      end)
      finish()
      if not ok then
        error(result, 0)
      end
      return result
    end)
  end
)

return M
