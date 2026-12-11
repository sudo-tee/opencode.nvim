local M = {}

local icons = require('opencode.ui.icons')
local context = require('opencode.context')

M.get_status = context.check_prompt_guard

---Check if guard will deny prompts
---@return boolean denied
function M.is_denied(candidates)
  local allowed, _ = M.get_status(candidates)
  return not allowed
end

---Get formatted indicator string with highlight (empty if allowed)
---@return string formatted_indicator
function M.get_formatted(candidates)
  if not M.is_denied(candidates) then
    -- Prompts are allowed - don't show anything
    return ''
  end

  -- Prompts will be denied - show red indicator
  local icon = icons.get('guard_on')
  return string.format('%%#OpencodeGuardDenied#%s%%*', icon)
end

return M
