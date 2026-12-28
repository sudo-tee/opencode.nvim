local M = {}

local icons = require('opencode.ui.icons')
local tabs = require('opencode.state.session_tabs')

---Get formatted indicator string with highlight (empty if allowed)
---@return string formatted_indicator
function M.get_formatted()
  local tab = tabs.current()
  if not tab or not tab.prompt_denied then
    return ''
  end

  local icon = icons.get('guard_on')
  return string.format('%%#OpencodeGuardDenied#%s%%*', icon)
end

return M
