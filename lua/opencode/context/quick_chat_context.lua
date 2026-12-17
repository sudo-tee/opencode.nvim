local base_context = require('opencode.context.base_context')
local config = require('opencode.config')
local state = require('opencode.state')
local util = require('opencode.util')
local Promise = require('opencode.promise')

local M = {}

--- Formats context as plain text for LLM consumption (used by quick chat)
--- Unlike ChatContext, this outputs human-readable text instead of structured JSON
---@param prompt string The user's instruction/prompt
---@param opts? { range?: { start: integer, stop: integer }, context_config?: OpencodeContextConfig }
---@return table result { text: string, parts: table[] }
M.format_message = Promise.async(function(prompt, opts)
  opts = opts or {}
  local context_config = opts.context_config
  local buf, win = vim.api.nvim_get_current_buf(), vim.api.nvim_get_current_win()
  local range = opts.range
  local file_name = vim.api.nvim_buf_get_name(buf)
  local lang = util.get_markdown_language(file_name)

  local text_parts, file = {}, vim.fn.fnamemodify(file_name, ':~:.')
  if range and base_context.is_context_enabled('selection', context_config) then
    local content = table.concat(vim.api.nvim_buf_get_lines(buf, range.start - 1, range.stop, false), '\n')
    text_parts[#text_parts + 1] = ('\n[SELECTED CODE] from %s (lines %d-%d):\n```%s\n%s\n```'):format(
      file,
      range.start,
      range.stop,
      lang,
      content
    )
  end

  if base_context.is_context_enabled('buffer', context_config) then
    local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
    table.insert(text_parts, ('[FILE]: %s\n\n```%s\n%s\n```'):format(file, lang, content))
  end

  -- Quick chat still accepts its inline per-call settings under the original names.
  local tab = vim.tbl_get(state, 'current_context_config', 'providers') or {}
  local function settings(name)
    local override = (context_config and context_config[name]) or {}
    local merged = vim.tbl_extend('force', {}, config.context.providers[name], tab[name] or {}, override)
    if override.enabled == nil and not config.context.enabled then
      merged.enabled = false
    end
    return merged
  end

  local diagnostics = settings('diagnostics')
  if diagnostics.enabled and vim.tbl_get(tab, 'diagnostics', 'enabled') ~= false then
    local formatted_diag =
      base_context.diagnostic_text(buf, win, diagnostics.only_closest and range or nil, diagnostics)
    if formatted_diag then
      table.insert(text_parts, '')
      table.insert(text_parts, formatted_diag)
    end
  end

  if settings('cursor_data').enabled then
    table.insert(text_parts, '')
    table.insert(text_parts, base_context.cursor_text(buf, win, config.context.providers.cursor_data.context_lines))
  end

  if settings('git_diff').enabled then
    local ok, diff = pcall(function()
      return base_context.staged_diff(vim.fn.getcwd()):await()
    end)
    if ok and diff.stdout ~= '' then
      table.insert(text_parts, '')
      table.insert(text_parts, '[GIT DIFF] (staged changes):\n```diff\n' .. diff.stdout .. '\n```')
    end
  end

  table.insert(text_parts, '')
  table.insert(text_parts, '[USER PROMPT]: ' .. prompt)

  local full_text = table.concat(text_parts, '\n')

  return {
    text = full_text,
    parts = { { type = 'text', text = full_text } },
  }
end)

return M
