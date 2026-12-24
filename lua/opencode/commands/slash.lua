local config = require('opencode.config')
local config_file = require('opencode.config_file')
local commands = require('opencode.commands')
local slash_commands = require('opencode.slash_commands')
local slash_registry = require('opencode.services.slash_registry')

local M = {}

---@param command_name string
---@param args string[]|nil
---@return any
local function dispatch_parsed(command_name, args, execute)
  local parsed = commands.build_parsed_intent(command_name, args or {})
  return commands.execute_parsed_intent(parsed, execute)
end

function M.execute_builtin(slash_cmd, args)
  local custom = slash_registry.list()[slash_cmd:sub(2)]
  if custom then
    return dispatch_parsed(slash_cmd, args, custom.fn)
  end
  local def = slash_commands.get_definitions()[slash_cmd]
  if def then
    return dispatch_parsed(def.command_name, vim.list_extend(vim.list_slice(def.preset_args or {}), args or {}))
  end
end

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
  if slash_commands.get_definitions()[slash_name] or slash_registry.list()[name] then
    return M.execute_builtin(slash_name, args)
  end
  return require('opencode.services.messaging').with_submission(nil, function(invocation)
    local target = invocation.target
    local argv = vim.list_extend({ name }, args or {})
    local catalog = config_file.get_user_commands(target)
    local user_commands = catalog:await()
    if user_commands and user_commands[name] then
      return dispatch_parsed('command', argv, function(actual)
        return run_command(actual[1], vim.list_slice(actual, 2), invocation, function(bound)
          if bound.server_directory == target.server_directory then
            return catalog
          end
          return config_file.get_user_commands(bound)
        end)
      end)
    end
    for _, skill in ipairs(config_file.get_skills(target):await()) do
      if skill.name == name then
        return dispatch_parsed('skill', argv, run_skill and function(actual)
          local selected = actual[1] == skill.name and skill or actual[1]
          return run_skill(selected, table.concat(actual, ' ', 2), invocation)
        end)
      end
    end
    vim.notify('Unknown command: ' .. cmd, vim.log.levels.WARN)
  end, restore_unsent)
end

return M
