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
local same_directory = require('opencode.util').same_directory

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
  local observation, opts, target = lease.observation, input.opts, input.source
  local params = context.ChatContext.assemble_message(prompt, input.editor)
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
  params.system = opts.system
  return params, selected_model, model_update
end

local function id(session)
  return session and session.id
end

local function owns_target(target, input)
  if input.target.revoked then
    return false
  end
  if target.connection and target.connection ~= state.opencode_server then
    return false
  end
  local owner = not target.tab_id and state or session_tabs.get(target.tab_id)
  return owner and id(owner.active_session) == id(target.session)
end

local function can_submit(lease, input)
  local target = input.source
  local view = lease.observation:read()
  local fact = view.session
  if not owns_target(target, input) or not target.connection:is_ready() or not fact or fact.id ~= target.session.id then
    return false
  end
  local location = fact.location
  return view.sync.session.state == 'current'
    and not (fact.parentID and config.child_readonly)
    and (
      (location and same_directory(location.directory, target.server_directory))
      or (not location and not input.require_location)
    )
end

local function consume(input)
  local spent = input.context
  input.context = nil
  context.ChatContext.consume_captures(input.source.tab_id, spent)
  consume_sent_attachments(input.source.tab_id, spent)
end

local function attachment_revoked(input)
  local editor = input.editor
  local revoked = editor.file_count ~= #(input.context.mentioned_files or {})
    or #editor.agents ~= #(input.context.mentioned_subagents or {})
  for _, key in ipairs({ 'selections', 'review_comments' }) do
    for _, item in ipairs(editor[key]) do
      revoked = revoked or item.revoked
    end
  end
  if revoked then
    log.notify('Input not sent: an attachment was removed. Submit again to refresh context.', vim.log.levels.WARN)
    return true
  end
end

local function submit_message(lease, input, prompt)
  local observation, tab_id, session_id = lease.observation, input.source.tab_id, lease.session.id
  local pending = optimistic.begin(observation, prompt)
  local prepared, params, selected_model, model_update = pcall(prepare_message, lease, input, prompt)
  if not prepared then
    optimistic.finish(observation, pending, 'failed')
    error(params, 0)
  end
  session_runtime.update_sent_message_count(tab_id, session_id, 1):await()
  local admitted = false
  local ok, result = pcall(function()
    local function dispatch(stage)
      if attachment_revoked(input) then
        return false
      end
      if not can_submit(lease, input) then
        return not_sent()
      end
      if input.editor.previous and input.editor.previous ~= state.context.accepted(session_id) then
        log.notify('Input not sent: session history changed. Submit again to refresh context.', vim.log.levels.WARN)
        return false
      end
      if not stage then
        input.dispatched = true
        input.editor.previous = state.context.begin_submission(session_id)
        consume(input)
      end
      return true
    end
    if not dispatch(lease.connection.protocol == 'v2' and 'settings' or nil) then
      return false
    end
    local response = observation
      :submit(params, selected_model, function(input_id)
        optimistic.bind(pending, input_id)
      end, dispatch)
      :await()
    if response == false then
      return false
    end
    if type(response) ~= 'table' or (response.kind ~= 'reply' and response.kind ~= 'accepted') then
      error('Invalid prompt result from opencode: ' .. vim.inspect(response))
    end
    admitted = true
    if input.editor.previous == state.context.accepted(session_id) then
      state.context.set_accepted(lease.connection, session_id, input.editor.providers.fingerprints)
    end
    if owns_target(input.source, input) then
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
    if input.restore_unsent and not input.dispatched then
      return false
    end
    return
  end
  return result
end

local function resolve_skill(lease, skill, input)
  local connection = lease.connection
  local origin, target = input.target, input.source
  if type(skill) ~= 'string' then
    -- The catalog belongs to the invocation, even when a preceding turn restored the session.
    if
      not target.restored_from
      and connection == origin.connection
      and same_directory(origin.server_directory, target.server_directory)
    then
      return skill
    end
    skill = skill.name
  end
  local skills = config_file.get_skills(target):await()
  for _, entry in ipairs(skills) do
    if entry.name == skill then
      return entry
    end
  end
  error('Unknown skill: ' .. skill)
end

---Register with store identity alone: reading options or mapping a path can already start another send.
---Collection may overlap; the predecessor controls order, never destination.
local with_turn = Promise.async(function(input, action)
  local done = Promise.new()
  input.done = done
  local source = state.session.submission_owner()
  input.source, input.target = source, source
  session_tabs.enqueue(input)
  local function release()
    if done:is_resolved() then
      return
    end
    if input.before then
      input.before:await()
    end
    session_tabs.release_turn(input)
    done:resolve(nil)
  end
  input.release = release
  local ok, result = pcall(function()
    state.session.submission_origin(false, source)
    input.selected = agent_model.capture_selection(state)
    return Promise.wrap(action(input, source)):await()
  end)
  release()
  if input.restore_unsent and not input.dispatched and not input.target.revoked and (not ok or result == false) then
    input.restore_unsent(id(input.source.session))
  end
  if not ok then
    error(result, 0)
  end
  return result
end)

---@param opts? SendMessageOpts
function M.with_submission(opts, action, restore_unsent)
  return with_turn({ restore_unsent = restore_unsent }, function(input, source)
    ---@type OpencodeContextConfig
    local explicit_context = config.normalize_context(opts and opts.context)
    -- Recipes freeze their own overrides so a malformed option only excludes its source.
    local providers = explicit_context.providers
    explicit_context.providers = nil
    opts = vim.deepcopy(vim.tbl_extend('force', {}, opts or {}, { context = explicit_context }))
    explicit_context.providers = providers
    opts.system = opts.system or config.default_system_prompt
    input.opts = opts
    if input.target.revoked then
      return not_sent()
    end
    if opts.new_session then
      input.target = state.session.submission_origin(true, { tab_id = source.tab_id, connection = source.connection })
    end
    input.context = opts.new_session
        and {
          mentioned_subagents = vim.list_slice(context.get_context().mentioned_subagents or {}),
        }
      or context.snapshot()
    local editor = context.ChatContext.capture_editor(input.context, explicit_context)
    state.session.submission_target(nil, source)
    if opts.new_session then
      state.session.submission_target(true, input.target)
    end
    input.capture = context.ChatContext.capture_message(input.context, explicit_context, input.target, editor)
    return action(input)
  end)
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

local function with_session(input, target, action)
  if not owns_target(target, input) then
    return not_sent()
  end
  local connection = state.opencode_server
  local draft = connection
    and { connection = connection, location = target.location, choices = input.selected, mapping = target.mapping }
  local lease = session_runtime.ensure_session(target.tab_id, draft):await()
  if not lease then
    return false
  end
  input.source = vim.tbl_extend('force', target, { session = lease.session, connection = lease.connection })
  local ok, result = pcall(action, lease)
  lease.release()
  if not ok then
    error(result, 0)
  end
  return result
end

local function resolve_target(input, skill_panel, command_panel)
  if input.before then
    input.before:await()
  end
  local source = input.source
  if input.target.revoked then
    return not_sent()
  end
  local entry, opts = input.target, input.opts
  local captured = opts.new_session and entry or source
  local panel
  if command_panel and not source.session and source.tab_id == state.active_session_tab then
    panel = command_panel
  elseif skill_panel then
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
      session_runtime.open(skill_panel, entry):await()
    end
  elseif opts.new_session ~= nil then
    local active = state.session.submission_target()
    if source.connection ~= active.connection then
      return not_sent()
    end
    if
      opts.new_session
      and (source.tab_id ~= entry.tab_id or not same_directory(entry.location.directory, vim.fn.getcwd()))
    then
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
    if input.before then
      input.before:await()
    end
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
  local cross_directory = not same_directory(entry.location.directory, target.location.directory)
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
  input.require_location = cross_directory
  -- Materializing the draft changes its session, not the directory the caller authorized.
  if not target.restored_from and not captured.restored_from then
    target.server_directory = entry.server_directory
  end
  return target
end

---Known commands do not collect attachments, but share the prompt's turn and draft binding.
function M.with_command(invocation, action, panel)
  local function run(input)
    local target = resolve_target(input, nil, panel)
    if not target or not owns_target(target, input) then
      return false
    end
    input.target = target
    return action(input)
  end
  if invocation then
    return Promise.spawn(function()
      return run(invocation)
    end)
  end
  return with_turn({ opts = {} }, function(input, source)
    state.session.submission_target(nil, source)
    return run(input)
  end)
end

local function run_submission(input, prompt, skill, skill_panel)
  local target = resolve_target(input, skill_panel)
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
  if not owns_target(target, input) then
    return not_sent()
  end
  input.editor = input.capture(id(session), prompt)
  input.capture = nil
  if not activate_only and attachment_revoked(input) then
    return false
  end
  if not owns_target(target, input) then
    return not_sent()
  end
  if activate_only and not state.session.in_foreground(target) then
    return false
  end
  local allowed, reason = context.check_prompt_guard(input.editor.files)
  if owner and (owner.prompt_denied == true) ~= not allowed then
    owner.prompt_denied = not allowed
    if owner.id == state.active_session_tab then
      state.context.set_context_updated_at()
    end
  end
  if not allowed then
    log.notify(reason or 'Prompt denied by prompt_guard', vim.log.levels.ERROR)
    return false
  end
  return with_session(input, target, function(lease)
    local observation = lease.observation
    local fact = observation:read().session
    input.require_location = input.require_location or (fact and fact.location ~= nil)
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
      return observation
        :activate_skill(record.id, function()
          if not state.session.in_foreground(input.source) or not can_submit(lease, input) then
            return not_sent()
          end
          input.dispatched = true
          return true
        end)
        :await()
    end

    local send_opts = input.opts
    observation:validate_message_options(send_opts)
    if session and state.session.in_foreground(target) then
      if not skill and next(send_opts.context) then
        state.context.update_current_context_config(send_opts.context)
      end
      context.load(true)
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
    return run_submission(input, prompt)
  end, restore_unsent)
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
---@type fun(input: {command: string, arguments: string, model?: string, agent?: string, variant?: string},invocation:table): Promise<any>
M.send_user_command = Promise.async(
  ---@return any
  function(input, invocation)
    local target = invocation.target
    return with_session(invocation, target, function(lease)
      if not can_submit(lease, invocation) then
        return not_sent()
      end
      local connection, session_id = lease.connection, lease.session.id
      local send = connection.operations.send_command
      if connection.protocol ~= 'v2' then
        invocation.dispatched = true
        local request =
          send(connection, session_id, target.location, input, target.mapping.to_server, target.mapping.to_host)
        invocation.release()
        return request:await()
      end
      -- V2 may await agent/model updates before POST. The expanded prompt has no local ID.
      local finish = optimistic.begin_request(lease.observation)
      local ok, result = pcall(function()
        return send(connection, session_id, target.location, input, function(stage)
          if not can_submit(lease, invocation) then
            return not_sent()
          end
          if not stage then
            invocation.dispatched = true
            invocation.release()
          end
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
