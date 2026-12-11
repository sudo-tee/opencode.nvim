local base_context = require('opencode.context.base_context')
local config = require('opencode.config')
local state = require('opencode.state')
local util = require('opencode.util')
local Promise = require('opencode.promise')

local M = {}

---@param selection table
---@return string
local function format_selection(selection)
  local lang = util.get_markdown_language(selection.file and selection.file.name or '')
  local file_info = selection.file and selection.file.name or 'unknown'
  local lines_info = selection.lines and (' (lines ' .. selection.lines .. ')') or ''

  local parts = {
    '[SELECTED CODE] from ' .. file_info .. lines_info .. ':',
    '```' .. lang,
    selection.content,
    '```',
  }
  return table.concat(parts, '\n')
end

---@param diff_text string
---@return string
local function format_git_diff(diff_text)
  return '[GIT DIFF] (staged changes):\n```diff\n' .. diff_text .. '\n```'
end

---@param buf integer
---@param lang string|nil
---@return string
local function format_buffer(buf, lang)
  lang = lang or ''
  local file = vim.api.nvim_buf_get_name(buf)
  local rel_path = vim.fn.fnamemodify(file, ':~:.')
  local content = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')

  return string.format('[FILE]: %s\n\n```%s\n%s\n```', rel_path, lang, content)
end

---@return integer|nil, integer|nil
function M.get_current_buf()
  local buf = vim.api.nvim_get_current_buf()
  local win = vim.api.nvim_get_current_win()
  return buf, win
end

--- Formats context as plain text for LLM consumption (used by quick chat)
--- Unlike ChatContext, this outputs human-readable text instead of structured JSON
---@param prompt string The user's instruction/prompt
---@param opts? { range?: { start: integer, stop: integer }, context_config?: OpencodeContextConfig }
---@return table result { text: string, parts: table[] }
M.format_message = Promise.async(function(prompt, opts)
  opts = opts or {}
  local context_config = opts.context_config
  local buf, win = M.get_current_buf()

  if not buf or not win then
    return {
      text = '[USER PROMPT]: ' .. prompt,
      parts = { { type = 'text', text = '[USER PROMPT]: ' .. prompt } },
    }
  end

  local range = opts.range
  local file_name = vim.api.nvim_buf_get_name(buf)
  local lang = util.get_markdown_language(file_name)

  local text_parts = {}

  if base_context.is_context_enabled('selection', context_config) then
    local selections = {}

    if range and range.start and range.stop then
      local file = vim.fn.fnamemodify(vim.api.nvim_buf_get_name(buf), ':~:.')
      if file then
        local selection = base_context.new_selection(
          {
            name = file,
            path = vim.api.nvim_buf_get_name(buf),
            extension = vim.fn.fnamemodify(file, ':e'),
          },
          table.concat(vim.api.nvim_buf_get_lines(buf, range.start - 1, range.stop, false), '\n'),
          string.format('%d-%d', range.start, range.stop),
          true
        )
        table.insert(selections, selection)
      end
    end

    for _, sel in ipairs(selections) do
      table.insert(text_parts, '')
      table.insert(text_parts, format_selection(sel))
    end
  end

  if base_context.is_context_enabled('buffer', context_config) then
    table.insert(text_parts, format_buffer(buf, lang))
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
    local diff_text = base_context.staged_diff(vim.fn.getcwd())
    if diff_text then
      table.insert(text_parts, '')
      table.insert(text_parts, format_git_diff(diff_text))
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
