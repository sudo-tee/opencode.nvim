local base = require('opencode.context.base_context')
local providers = require('opencode.context.providers')
local icons = require('opencode.ui.icons')

local M = {}
local severities = { 'Error', 'Warning', 'Info' }

---@param ctx OpencodeContext
---@param surface 'menu'|'bar'
function M.items(ctx, surface)
  local buf, win = base.get_current_buf()
  local items = {}
  local names = providers.names()
  for _, name in ipairs(names) do
    ---@cast name string
    local options = providers.options(name)
    local enabled = options ~= nil
    local index, label = #items + 1, name
    ---@type string[][]
    local segments = {}
    local documentation = enabled and 'Enabled' or 'Disabled'
    if name == 'cursor_data' then
      label = 'Cursor Data'
      documentation = enabled and 'No cursor data available.' or 'Enable cursor data context.'
      if enabled and buf and win then
        local row, col = unpack(vim.api.nvim_win_get_cursor(win))
        segments[1] = { icons.get('cursor_data') .. 'L:' .. row, 'Selection' }
        if surface == 'menu' then
          local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
          documentation = ('Line: %d\nColumn: %d\n```%s\n%s\n```'):format(row, col + 1, vim.bo[buf].filetype, line)
        end
      end
    elseif name == 'diagnostics' then
      label = 'Diagnostics'
      if surface == 'menu' then
        index = 1
      end
      documentation = enabled and 'No diagnostics available.' or 'Enable diagnostics context.'
      if options and buf then
        ---@type table<integer, integer?>
        local counts = {}
        local summary = {}
        local selections = base.is_context_enabled('selection') and ctx.selections or nil
        for _, diag in ipairs(base.diagnostics(buf, win, base.selection_ranges(buf, selections), options) or {}) do
          local severity = diag.severity --[[@as integer]]
          counts[severity] = (counts[severity] or 0) + 1
        end
        local filter = options.only_closest and icons.get('filter') or ''
        for severity, title in ipairs(severities) do
          local count = counts[severity]
          if count then
            local icon = icons.get(title:lower())
            segments[#segments + 1] = { icon .. '(' .. count .. filter .. ')', title, vim.trim(icon) .. count }
            summary[#summary + 1] = ('%d %s%s'):format(count, title, count > 1 and 's' or '')
          end
        end
        if #summary > 0 then
          documentation = table.concat(summary, ', ')
        end
      end
    elseif name == 'git_diff' then
      label = 'Git Diff'
      documentation = documentation .. ': include staged Git changes when sending.'
    elseif enabled then
      local icon = vim.trim(icons.get('provider:' .. name))
      segments[1] = { icon ~= '' and icon or name, 'Selection' }
    end
    if surface == 'menu' and label ~= name and vim.tbl_contains(names, label) then
      label = label .. ' (' .. name .. ')'
    end
    table.insert(
      items,
      index,
      { name = name, label = label, enabled = enabled, documentation = documentation, segments = segments }
    )
  end
  return items
end

return M
