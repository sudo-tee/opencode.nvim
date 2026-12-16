local util = require('opencode.util')
local config_file = require('opencode.config_file')
---@type OpencodeState
local state = require('opencode.state')
local quick_chat = require('opencode.quick_chat')
local history = require('opencode.history')
local window_handler = require('opencode.commands.handlers.window')
local config = require('opencode.config')
local Promise = require('opencode.promise')
local input_window = require('opencode.ui.input_window')
local ui = require('opencode.ui.ui')
local nvim = vim['api']
local session_runtime = require('opencode.services.session_runtime')
local agent_model = require('opencode.services.agent_model')

local M = {
  actions = {},
}

---@param command string
---@param args string[]|nil
local function schedule_slash_history(command, args)
  local joined_args = args and table.concat(args, ' ') or ''
  vim.schedule(function()
    history.write('/' .. command .. ' ' .. joined_args)
  end)
end

---@param args string[]|nil
---@return string
local function join_args(args)
  if not args then
    return ''
  end
  return table.concat(args, ' ')
end

---@param prompt string
---@param opts? SendMessageOpts
function M.actions.run(prompt, opts)
  opts = vim.tbl_deep_extend('force', { new_session = false, focus = 'output' }, opts or {})
  return require('opencode.services.messaging').send_message(prompt, opts)
end

---@param prompt string
---@param opts? SendMessageOpts
function M.actions.run_new_session(prompt, opts)
  opts = vim.tbl_deep_extend('force', { new_session = true, focus = 'output' }, opts or {})
  return require('opencode.services.messaging').send_message(prompt, opts)
end

---@param skill string|table
---@param prompt? string
M.actions.run_skill = Promise.async(function(skill, prompt, invocation)
  local messaging = require('opencode.services.messaging')
  if not invocation then
    return messaging
      .with_submission(nil, function(input)
        return M.actions.run_skill(skill, prompt, input):await()
      end)
      :await()
  end
  local target = invocation.target
  local opened
  if invocation.before then
    invocation.before:await()
  end
  if target.connection and target.connection ~= state.opencode_server then
    return false
  end
  if
    not target.session
    and target.tab_id == state.active_session_tab
    and not state.active_session
    and not state.ui.is_visible()
  then
    opened = session_runtime.open_target({ new_session = false, focus = 'output' }, target):await()
    if not opened then
      return false
    end
    if type(skill) == 'table' then
      skill = skill.name
    end
  elseif not target.session and not target.tab_id then
    return false
  elseif
    target.tab_id == state.active_session_tab
    and (target.session and target.session.id) == (state.active_session and state.active_session.id)
  then
    session_runtime.open({ new_session = false, focus = 'output' }):await()
  end
  return messaging.run_skill(skill, prompt, invocation, opened):await()
end)

---@param debug_action string
local function run_debug_action(debug_action)
  if not config.debug.enabled then
    vim.notify('Debugging is not enabled in the config', vim.log.levels.WARN)
    return
  end

  local debug_helper = require('opencode.ui.debug_helper')
  return debug_helper[debug_action]()
end

---@param message string|string[]|nil
---@param range? OpencodeSelectionRange
function M.actions.quick_chat(message, range)
  if not range then
    if vim.fn.mode():match('[vV\022]') then
      local visual_range = util.get_visual_range()
      if visual_range then
        range = {
          start = visual_range.start_line,
          stop = visual_range.end_line,
        }
      end
    end
  end

  if type(message) == 'table' then
    message = table.concat(message, ' ')
  end

  if not message or #message == 0 then
    local scope = range and ('[selection: ' .. range.start .. '-' .. range.stop .. ']')
      or '[line: ' .. tostring(nvim.nvim_win_get_cursor(0)[1]) .. ']'
    vim.ui.input({ prompt = 'Quick Chat Message: ' .. scope, win = { relative = 'cursor' } }, function(input)
      if input and input ~= '' then
        local prompt, ctx = util.parse_quick_context_args(input)
        quick_chat.quick_chat(prompt, { context_config = ctx }, range)
      end
    end)
    return
  end

  local prompt, ctx = util.parse_quick_context_args(message)
  quick_chat.quick_chat(prompt, { context_config = ctx }, range)
end

function M.actions.select_history()
  require('opencode.ui.history_picker').pick()
end

---@param prompt string|nil
local function restore_prompt_history_entry(prompt)
  if not prompt then
    return
  end

  input_window.set_content(prompt)
  require('opencode.ui.mention').restore_mentions(state.windows.input_buf)
end

function M.actions.prev_history()
  if not state.ui.is_visible() then
    return
  end

  local prev_prompt = history.prev()
  restore_prompt_history_entry(prev_prompt)
end

function M.actions.next_history()
  if not state.ui.is_visible() then
    return
  end

  local next_prompt = history.next()
  restore_prompt_history_entry(next_prompt)
end

local function has_custom_input()
  local lines = nvim.nvim_buf_get_lines(0, 0, -1, false)
  local has_content = #lines > 1 or (lines[1] and lines[1] ~= '')

  if not has_content then
    return false
  end

  if history.index == nil then
    return true
  end

  local current_text = table.concat(lines, '\n')
  local entry = history.read()[history.index]
  return entry == nil or current_text ~= entry
end

function M.actions.prev_prompt_history()
  local key = config.get_key_for_function('input_window', 'prev_prompt_history')
  if key ~= '<up>' then
    return M.actions.prev_history()
  end

  local current_line = nvim.nvim_win_get_cursor(0)[1]
  local at_boundary = current_line <= 1

  if at_boundary then
    if has_custom_input() then
      return
    end
    return M.actions.prev_history()
  end

  nvim.nvim_feedkeys(nvim.nvim_replace_termcodes(key, true, false, true), 'n', false)
end

function M.actions.next_prompt_history()
  local key = config.get_key_for_function('input_window', 'next_prompt_history')
  if key ~= '<down>' then
    return M.actions.next_history()
  end

  local current_line = nvim.nvim_win_get_cursor(0)[1]
  local at_boundary = current_line >= nvim.nvim_buf_line_count(0)

  if at_boundary then
    if has_custom_input() then
      return
    end
    return M.actions.next_history()
  end

  nvim.nvim_feedkeys(nvim.nvim_replace_termcodes(key, true, false, true), 'n', false)
end

function M.actions.references()
  require('opencode.ui.reference_picker').pick()
end

for _, action_name in ipairs({ 'debug_output', 'debug_message', 'debug_session' }) do
  M.actions[action_name] = function()
    return run_debug_action(action_name)
  end
end

---@param args string[]
function M.actions.debug(args)
  local debug_helper = require('opencode.ui.debug_helper')
  local subcommand = args[1]
  if subcommand == 'events' then
    if #args > 2 then
      error({ code = 'invalid_arguments', message = 'Usage: :Opencode debug events [filename]' }, 0)
    end
    return debug_helper.save_captured_events(args[2])
  end

  if subcommand == 'log' then
    if #args > 1 then
      error({ code = 'invalid_arguments', message = 'Usage: :Opencode debug log' }, 0)
    end
    return debug_helper.open_log()
  end

  error({ code = 'invalid_arguments', message = 'Invalid debug subcommand. Use: events, log' }, 0)
end

function M.actions.paste_image()
  local image_path = require('opencode.image_handler').save_clipboard_image()
  if not image_path then
    vim.notify('No image found in clipboard.', vim.log.levels.WARN)
    return
  end

  local name = vim.fn.fnamemodify(image_path, ':t')
  require('opencode.ui.mention').mention(function(mention_cb)
    mention_cb(name)
    require('opencode.context').add_file(image_path)
  end)
  vim.notify('Image saved and added to context: ' .. name, vim.log.levels.INFO)
end

function M.actions.copy_server_url()
  local connection = state.opencode_server
  if not connection or not connection:is_ready() then
    vim.notify('OpenCode server is not ready.', vim.log.levels.WARN)
    return
  end

  local url = connection.url
  local credential = connection.credential
  if credential and credential.password then
    url = url:gsub('://', '://' .. credential.username .. ':' .. credential.password .. '@', 1)
  end

  vim.fn.setreg('+', url)
  vim.notify('Server URL copied to clipboard.', vim.log.levels.INFO)
end

local function prompt_add_to_context(cmd, output, exit_code)
  local output_window = require('opencode.ui.output_window')
  if not output_window.mounted() then
    return
  end

  local formatted_output = string.format('$ %s\n%s', cmd, output)
  local lines = vim.split(formatted_output, '\n')

  output_window.set_lines(lines)

  local picker = require('opencode.ui.picker')
  picker.select({ 'Yes', 'No' }, {
    prompt = 'Add command + output to context?',
  }, function(choice)
    if choice == 'Yes' then
      local message = string.format('Command: `%s`\nExit code: %d\nOutput:\n```\n%s```', cmd, exit_code, output)
      input_window._append_to_input(message)
    end
    output_window.clear()
    input_window.focus_input()
  end)
end

local function execute_shell_command(command)
  local cmd = command:match('^%s*(.-)%s*$')
  if cmd == '' then
    return
  end

  local shell = vim.o.shell
  local shell_cmd = { shell, '-c', cmd }

  vim.system(shell_cmd, { text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        vim.notify('Command failed with exit code ' .. result.code, vim.log.levels.ERROR)
      end

      local output = result.stdout or ''
      if result.stderr and result.stderr ~= '' then
        output = output .. '\n' .. result.stderr
      end

      prompt_add_to_context(cmd, output, result.code)
    end)
  end)
end

M.actions.submit_input_prompt = Promise.async(function()
  if state.is_opening then
    vim.notify('OpenCode is still loading. Submit again when the panel is ready.', vim.log.levels.INFO)
    return
  end

  if state.display_route then
    state.ui.clear_display_route()
    ui.render_output()
  end

  local input_content, restore_unsent = input_window.take_input()
  if not input_content or input_content == '' then
    return
  end
  ---@cast restore_unsent fun(bound_id?:string)

  if input_content:match('^!') then
    execute_shell_command(input_content:sub(2))
    return
  end

  local key = config.get_key_for_function('input_window', 'slash_commands') or '/'
  if input_content:match('^' .. key) then
    return require('opencode.commands.slash').execute_input(input_content, function(skill, prompt, invocation)
      return M.actions.run_skill(skill, prompt, invocation):and_then(function(result)
        if result == false then
          restore_unsent(invocation.bound and invocation.bound.session.id)
        end
        return result
      end)
    end, restore_unsent, M.actions.run_user_command)
  end

  require('opencode.services.messaging').send_message(input_content, nil, restore_unsent):catch(function(err)
    require('opencode.log').notify('Error sending message: ' .. vim.inspect(err), vim.log.levels.ERROR)
  end)
  if config.ui.input.auto_hide and not input_window.is_hidden() then
    input_window._hide()
  end
end)

---@param key_fn string
local function trigger_input_key(key_fn)
  local char = config.get_key_for_function('input_window', key_fn)
  ui.focus_input({ restore_position = false, start_insert = true })
  nvim.nvim_feedkeys(nvim.nvim_replace_termcodes(char, true, false, true), 'n', false)
end

for _, action_name in ipairs({ 'mention', 'context_items', 'slash_commands' }) do
  M.actions[action_name] = function()
    trigger_input_key(action_name)
  end
end

function M.actions.mention_file()
  local picker = require('opencode.ui.file_picker')
  local context = require('opencode.context')
  require('opencode.ui.mention').mention(function(mention_cb)
    picker.pick(function(file)
      if not file then
        return
      end
      mention_cb(file.path)
      context.add_file(file.path)
    end)
  end)
end

--- Runs a user-defined command by name.
---@param name string
---@param args? string[]
function M.actions.run_user_command(name, args, invocation, user_commands)
  local messaging = require('opencode.services.messaging')
  return messaging.with_command(invocation, function(turn)
    local target, selected = turn.target, turn.selected
    if not user_commands then
      if target.tab_id == state.active_session_tab then
        if target.session then
          window_handler.actions.open_input():await()
        else
          local opened =
            session_runtime.open_target({ new_session = false, focus = 'input', start_insert = true }, target):await()
          if not opened then
            return false
          end
          target = opened
          turn.target = opened
        end
      end
      user_commands =
        config_file.get_user_commands(target.location.directory, target.connection, target.mapping):await()
    end
    local command_cfg = user_commands and user_commands[name]
    if not command_cfg then
      vim.notify('Unknown user command: ' .. name, vim.log.levels.WARN)
      return
    end

    local model = command_cfg.model or selected.model
    local agent = command_cfg.agent or selected.mode

    if command_cfg.agent then
      local available_agents = config_file.get_opencode_agents(target):await()
      if vim.tbl_contains(available_agents, agent) then
        agent_model.switch_to_mode(agent, target, available_agents):await()
      end
    end

    local result = messaging
      .send_user_command({
        command = name,
        arguments = join_args(args),
        model = model,
        agent = agent,
        variant = selected.variant,
      }, turn)
      :await()
    if result ~= false then
      schedule_slash_history(name, args)
    end
    return result
  end)
end

function M.actions.first_message()
  require('opencode.ui.navigation').goto_first_message()
end

function M.actions.next_message()
  require('opencode.ui.navigation').goto_next_message()
end

function M.actions.prev_message()
  require('opencode.ui.navigation').goto_prev_message()
end

function M.actions.next_user_message()
  require('opencode.ui.navigation').goto_next_user_message()
end

function M.actions.prev_user_message()
  require('opencode.ui.navigation').goto_prev_user_message()
end

function M.actions.clear_selections()
  require('opencode.context').clear_selections()
  vim.notify('Selections cleared', vim.log.levels.INFO)
end

function M.actions.clear_files()
  require('opencode.context').clear_files()
  vim.notify('Mentioned files cleared', vim.log.levels.INFO)
end

function M.actions.jump_to_file()
  require('opencode.ui.navigation').jump_to_file_at_cursor()
end

function M.actions.jump_to_target_at_cursor()
  require('opencode.ui.navigation').jump_to_target_at_cursor()
end

function M.actions.toggle_tool_output()
  local action_text = config.ui.output.tools.show_output and 'Hiding' or 'Showing'
  vim.notify(action_text .. ' tool output display', vim.log.levels.INFO)
  config.values.ui.output.tools.show_output = not config.ui.output.tools.show_output
  ui.render_output_from_cache()
end

function M.actions.toggle_reasoning_output()
  local action_text = config.ui.output.tools.show_reasoning_output and 'Hiding' or 'Showing'
  vim.notify(action_text .. ' reasoning output display', vim.log.levels.INFO)
  config.values.ui.output.tools.show_reasoning_output = not config.ui.output.tools.show_reasoning_output
  ui.render_output_from_cache()
end

---Navigate to a file location (file_path, optional line, optional col).
---@param file_path string
---@param line? number
---@param col? number
function M.actions.navigate_to_location(file_path, line, col)
  require('opencode.ui.navigation').navigate_to_location(file_path, line, col)
end

local original_max_messages = config.ui.output.max_messages
function M.actions.toggle_max_messages()
  local current = config.ui.output.max_messages
  local next_val
  if type(current) == 'number' and current > 0 then
    next_val = nil
  else
    next_val = original_max_messages or 20
  end

  local action_text = next_val == nil and 'Disabling' or 'Enabling'
  local val_text = next_val == nil and 'none' or tostring(next_val)
  vim.notify(action_text .. ' message limit to ' .. val_text, vim.log.levels.INFO)
  config.values.ui.output.max_messages = next_val
  ui.render_output_from_cache()
end

M.actions.review = Promise.async(function(args)
  local new_session = session_runtime.create_new_session('Code review checklist for diffs and PRs'):await()
  if not new_session then
    vim.notify('Failed to create new session', vim.log.levels.ERROR)
    return
  end
  if not require('opencode.services.agent_model').initialize_current_model():await() or not state.current_model then
    vim.notify('No model selected', vim.log.levels.ERROR)
    return
  end

  state.session.set_active(new_session)
  local messaging = require('opencode.services.messaging')
  return messaging.with_command(nil, function(turn)
    window_handler.actions.open_input():await()
    local result = messaging
      .send_user_command({
        command = 'review',
        arguments = join_args(args),
        model = turn.selected.model,
        agent = turn.selected.mode,
        variant = turn.selected.variant,
      }, turn)
      :await()
    if result ~= false then
      schedule_slash_history('review', args)
    end
    return result
  end)
end)

M.actions.add_visual_selection = Promise.async(
  ---@param opts? {open_input?: boolean}
  ---@param range OpencodeSelectionRange
  function(opts, range)
    opts = vim.tbl_extend('force', { open_input = true }, opts or {})
    local context = require('opencode.context')
    local added = context.add_visual_selection(range)

    if added and opts.open_input then
      window_handler.actions.open_input():await()
    end
  end
)

M.actions.add_visual_selection_inline = Promise.async(
  ---@param opts? {open_input?: boolean}
  ---@param range OpencodeSelectionRange
  function(opts, range)
    opts = vim.tbl_extend('force', { open_input = true }, opts or {})
    local context = require('opencode.context')
    local text = context.build_inline_selection_text(range)

    if not text then
      return
    end

    window_handler.actions.open_input():await()
    input_window._append_to_input(text)
    vim.schedule(function()
      if vim.fn.mode() ~= 'n' then
        nvim.nvim_feedkeys(nvim.nvim_replace_termcodes('<Esc>', true, false, true), 'n', false)
      end
    end)
  end
)

M.command_defs = {
  quick_chat = {
    desc = 'Quick chat about the cursor line (±10 lines) or visual selection',
    range = true,
    nargs = '+',
    complete = false,
    execute = function(args, range)
      return M.actions.quick_chat(args, range)
    end,
  },
  review = {
    desc = 'Review changes (commit/branch/pr), defaults to uncommitted changes',
    nargs = '+',
    execute = function(args, range)
      return M.actions.review(args, range)
    end,
  },
  run = {
    desc = 'Run prompt in current session',
    execute = function(args)
      local opts, prompt = util.parse_run_args(args)
      if prompt == '' then
        error({ code = 'invalid_arguments', message = 'Prompt required' }, 0)
      end
      return M.actions.run(prompt, opts)
    end,
  },
  run_new = {
    desc = 'Run prompt in new session',
    execute = function(args)
      local opts, prompt = util.parse_run_args(args)
      if prompt == '' then
        error({ code = 'invalid_arguments', message = 'Prompt required' }, 0)
      end
      return M.actions.run_new_session(prompt, opts)
    end,
  },
  command = {
    desc = 'Run user-defined command',
    completion_provider_id = 'user_commands',
    execute = function(args)
      local name = args[1]
      if not name or name == '' then
        error({ code = 'invalid_arguments', message = 'Command name required' }, 0)
      end
      return M.actions.run_user_command(name, vim.list_slice(args, 2))
    end,
  },
  skill = {
    desc = 'Activate a skill or run it with user instructions',
    nargs = '+',
    execute = function(args)
      local name = args[1]
      if not name or name == '' then
        error({ code = 'invalid_arguments', message = 'Skill name required' }, 0)
      end
      return M.actions.run_skill(name, table.concat(vim.list_slice(args, 2), ' '))
    end,
  },
  history = {
    desc = 'Select from prompt history',
    execute = M.actions.select_history,
  },
  -- action name alias for keymap compatibility
  select_history = { desc = 'Select from history', execute = M.actions.select_history },
  submit_input_prompt = {
    desc = 'Submit current input prompt',
    execute = M.actions.submit_input_prompt,
  },
  prev_prompt_history = {
    desc = 'Navigate to previous prompt history item',
    execute = M.actions.prev_prompt_history,
  },
  next_prompt_history = {
    desc = 'Navigate to next prompt history item',
    execute = M.actions.next_prompt_history,
  },
  mention_file = {
    desc = 'Mention file in current input context',
    execute = M.actions.mention_file,
  },
  mention = {
    desc = 'Open mention picker in input window',
    execute = M.actions.mention,
  },
  slash_commands = {
    desc = 'Open slash commands picker in input window',
    execute = M.actions.slash_commands,
  },
  context_items = {
    desc = 'Open context items picker in input window',
    execute = M.actions.context_items,
  },
  first_message = {
    desc = 'Load history and go to the first message',
    execute = M.actions.first_message,
  },
  next_message = {
    desc = 'Navigate to next message in output window',
    execute = M.actions.next_message,
  },
  prev_message = {
    desc = 'Navigate to previous message in output window',
    execute = M.actions.prev_message,
  },
  next_user_message = {
    desc = 'Navigate to next user message in output window',
    execute = M.actions.next_user_message,
  },
  prev_user_message = {
    desc = 'Navigate to previous user message in output window',
    execute = M.actions.prev_user_message,
  },
  clear_selections = {
    desc = 'Clear only selections from context',
    execute = M.actions.clear_selections,
  },
  clear_files = {
    desc = 'Clear only mentioned files from context',
    execute = M.actions.clear_files,
  },
  jump_to_file = {
    desc = 'Jump to file at cursor in output window',
    execute = M.actions.jump_to_file,
  },
  jump_to_target_at_cursor = {
    desc = 'Jump to target at cursor in output window',
    execute = M.actions.jump_to_target_at_cursor,
  },
  debug_output = {
    desc = 'Open raw output debug view',
    execute = M.actions.debug_output,
  },
  debug_message = {
    desc = 'Open raw message debug view',
    execute = M.actions.debug_message,
  },
  debug_session = {
    desc = 'Open raw session debug view',
    execute = M.actions.debug_session,
  },
  debug = {
    desc = 'Export captured events or open plugin log',
    completions = { 'events', 'log' },
    nested_subcommand = { allow_empty = false },
    execute = M.actions.debug,
  },
  toggle_tool_output = {
    desc = 'Toggle tool output visibility in the output window',
    execute = M.actions.toggle_tool_output,
  },
  toggle_reasoning_output = {
    desc = 'Toggle reasoning output visibility in the output window',
    execute = M.actions.toggle_reasoning_output,
  },
  toggle_max_messages = {
    desc = 'Toggle maximum number of rendered messages',
    execute = M.actions.toggle_max_messages,
  },
  paste_image = {
    desc = 'Paste image from clipboard and add to context',
    execute = M.actions.paste_image,
  },
  copy_server_url = {
    desc = 'Copy server URL to clipboard',
    execute = M.actions.copy_server_url,
  },
  references = {
    desc = 'Browse code references from conversation',
    execute = M.actions.references,
  },
  add_visual_selection = {
    desc = 'Add current visual selection to context',
    execute = M.actions.add_visual_selection,
  },
  add_visual_selection_inline = {
    desc = 'Insert visual selection as inline code block in the input buffer',
    execute = M.actions.add_visual_selection_inline,
  },
}

return M
