local Promise = require('opencode.promise')
local config = require('opencode.config')
local config_file = require('opencode.config_file')
local commands = require('opencode.commands')
local log = require('opencode.log')
local slash_commands = require('opencode.slash_commands')
local slash_registry = require('opencode.services.slash_registry')

local M = {}

---@return table<string, OpencodeSlashCommandSpec>
local function build_builtin_slash_command_definitions()
  local command_defs = commands.get_commands()
  local slash_defs = {}

  for slash_cmd, preset in pairs(slash_commands.get_definitions()) do
    local cmd_str = preset.cmd_str
    local command_def = command_defs[preset.command_name]
    local desc = 'Run :Opencode ' .. cmd_str
    if command_def and command_def.desc then
      desc = command_def.desc
    end

    slash_defs[slash_cmd] = {
      command_name = preset.command_name,
      preset_args = vim.deepcopy(preset.preset_args or {}),
      -- Keep cmd_str for help/introspection and parseability checks, but execute via structured fields.
      cmd_str = cmd_str,
      desc = desc,
      args = command_def and command_def.nargs ~= nil or preset.args or false,
    }
  end

  return slash_defs
end

local builtin_slash_command_definitions = build_builtin_slash_command_definitions()

---@return table<string, OpencodeSlashCommandSpec>
function M.get_builtin_command_definitions()
  return builtin_slash_command_definitions
end

---@param command_name string
---@param args string[]|nil
---@return any
local function dispatch_parsed(command_name, args, execute)
  local parsed = commands.build_parsed_intent(command_name, args or {})
  return commands.execute_parsed_intent(parsed, execute)
end

---@param slash_cmd string
---@param def OpencodeSlashCommandSpec
---@return OpencodeSlashCommand|nil
local function to_runtime_slash_command(slash_cmd, def)
  local fn = def.fn
  if not fn and type(def.command_name) == 'string' then
    local command_name = def.command_name
    local preset_args = vim.deepcopy(def.preset_args or {})
    fn = function(args)
      local merged_args = vim.list_extend(vim.deepcopy(preset_args), args or {})
      return dispatch_parsed(command_name, merged_args)
    end
  end

  if type(fn) ~= 'function' then
    log.notify(string.format("Slash command '%s' has no executable handler", slash_cmd), vim.log.levels.WARN)
    return nil
  end

  return {
    slash_cmd = slash_cmd,
    desc = def.desc,
    fn = fn,
    args = def.args or false,
  }
end

function M.execute_builtin(slash_cmd, args)
  local custom = slash_registry.list()[slash_cmd:sub(2)]
  if custom then
    local parsed = commands.build_parsed_intent(slash_cmd, args or {})
    return commands.execute_parsed_intent(parsed, custom.fn)
  end
  local def = M.get_builtin_command_definitions()[slash_cmd]
  if not def then
    return
  end
  local command = to_runtime_slash_command(slash_cmd, def)
  return command and command.fn(args)
end

local function custom_command(slash_cmd, def)
  return {
    slash_cmd = slash_cmd,
    desc = def.desc,
    args = def.args == true,
    fn = function(args)
      return M.execute_builtin(slash_cmd, args)
    end,
  }
end

local function user_command(name, def)
  return {
    slash_cmd = '/' .. name,
    desc = def.description or 'User command',
    args = true,
    fn = function(args)
      return dispatch_parsed('command', vim.list_extend({ name }, args or {}))
    end,
  }
end

local function list_skills(connection, location, mapping)
  local ok, skills = pcall(function()
    mapping = mapping or require('opencode.util').capture_path_map()
    return connection.operations.list_skills(connection, location, mapping.to_server, mapping.to_host):await()
  end)
  return ok and skills or {}
end

local function skill_command(skill, invocation, run_skill)
  return {
    slash_cmd = '/' .. skill.name,
    desc = skill.description or 'Skill',
    args = true,
    fn = function(args)
      local parsed = commands.build_parsed_intent('skill', vim.list_extend({ skill.name }, args or {}))
      if not run_skill then
        return commands.execute_parsed_intent(parsed)
      end
      return commands.execute_parsed_intent(parsed, function(actual)
        return run_skill(actual[1] == skill.name and skill or actual[1], table.concat(actual, ' ', 2), invocation)
      end)
    end,
  }
end

M.get_commands = Promise.async(function()
  ---@type OpencodeSlashCommand[]
  local result = {}

  for slash_cmd, def in pairs(M.get_builtin_command_definitions()) do
    local runtime_def = to_runtime_slash_command(slash_cmd, def)
    if runtime_def then
      table.insert(result, runtime_def)
    end
  end

  local state = require('opencode.state')
  local directory = state.current_cwd or vim.fn.getcwd()
  local connection = state.opencode_server
  local user_commands = config_file.get_user_commands(directory):await()
  local custom_commands = slash_registry.list()
  for name, def in pairs(custom_commands) do
    table.insert(result, custom_command('/' .. name, def))
  end
  if user_commands then
    for name, def in pairs(user_commands) do
      if not custom_commands[name] then
        table.insert(result, user_command(name, def))
      end
    end
  end

  for _, skill in ipairs(list_skills(connection or state.opencode_server, { directory = directory })) do
    if not custom_commands[skill.name] then
      table.insert(result, skill_command(skill))
    end
  end
  return result
end)

---@param command string
function M.execute_input(command, run_skill, restore_unsent, run_command)
  local key = config.get_key_for_function('input_window', 'slash_commands') or '/'

  local cmd = command:sub(2):match('^%s*(.-)%s*$')
  if cmd == '' then
    return
  end
  local parts = vim.split(cmd, ' ')
  local args = #parts > 1 and vim.list_slice(parts, 2) or nil
  local name = parts[1]
  local slash_name = key .. name
  if builtin_slash_command_definitions[slash_name] or slash_registry.list()[name] then
    return M.execute_builtin(slash_name, args)
  end
  local state = require('opencode.state')
  return require('opencode.services.messaging').with_submission(nil, function(invocation)
    local target = invocation.target
    local ok, user_commands = pcall(function()
      return config_file.get_user_commands(target.location.directory, target.connection, target.mapping):await()
    end)
    if not ok then
      restore_unsent()
      error(user_commands, 0)
    end
    if user_commands and user_commands[name] then
      return dispatch_parsed('command', vim.list_extend({ name }, args or {}), function(actual)
        return run_command(actual[1], vim.list_slice(actual, 2), invocation, user_commands):and_then(function(result)
          if result == false then
            restore_unsent(invocation.bound and invocation.bound.session.id)
          end
          return result
        end)
      end)
    end
    for _, skill in ipairs(list_skills(target.connection or state.opencode_server, target.location, target.mapping)) do
      if skill.name == name then
        return Promise.wrap(skill_command(skill, invocation, run_skill).fn(args)):await()
      end
    end
    vim.notify('Unknown command: ' .. cmd, vim.log.levels.WARN)
  end)
end

return M
