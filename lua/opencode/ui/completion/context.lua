local config = require('opencode.config')
local context = require('opencode.context')
local providers = require('opencode.context.providers')
local icons = require('opencode.ui.icons')
local Promise = require('opencode.promise')

local M = {}
local kind_priority = {
  selection_item = 3,
  review_comment_item = 3,
  mentioned_file = 4,
  subagent = 5,
}

local function format_selection(selection)
  local lang = (selection.file and selection.file.extension) or ''
  return string.format('```%s\n%s\n```', lang, selection.content or '')
end

---@param ctx OpencodeContext
---@return CompletionItem[]
local function context_items(ctx)
  local items = {}
  ---@generic T
  ---@param name string
  ---@param type string
  ---@param available boolean
  ---@param documentation string|nil
  ---@param icon? string
  ---@param additional_data? T
  local function add(name, type, available, documentation, icon, additional_data)
    items[#items + 1] = {
      label = name,
      kind = 'context',
      kind_icon = icon or (available and icons.get('status_on') or icons.get('status_off')),
      kind_hl = not icon and available and 'OpencodeContextSwitchOn' or nil,
      detail = name,
      documentation = documentation or (available and name or 'Enable ' .. name .. ' for this message'),
      insert_text = '',
      source_name = 'context',
      priority = kind_priority[type] or (available and 100 or 200),
      data = { type = type, name = name, available = available, additional_data = additional_data },
    }
  end

  add(
    'Current File',
    'current_file',
    context.is_context_enabled('current_file'),
    string.format('Current file: %s', ctx.current_file and vim.fn.fnamemodify(ctx.current_file.path, ':~:.'))
  )
  for _, name in ipairs(providers.names()) do
    local enabled = providers.is_enabled(name)
    add(name, 'providers:' .. name, enabled, enabled and 'Enabled' or 'Disabled')
  end
  local selections = ctx.selections or {}
  add(
    'Selection' .. (#selections > 0 and string.format(' (%d)', #selections) or ''),
    'selection',
    context.is_context_enabled('selection'),
    #selections > 0 and 'Manage your current selections individually' or 'No selections available.'
  )
  for i, selection in ipairs(selections) do
    local label =
      string.format('Selection %d %s (%s)', i, selection.file and selection.file.name or 'Untitled', selection.lines)
    add(label, 'selection_item', true, format_selection(selection), icons.get('selection'), selection)
  end
  local comments = ctx.review_comments or {}
  add(
    'Review comments' .. (#comments > 0 and (' (' .. #comments .. ')') or ''),
    'review_comments',
    context.is_context_enabled('review_comments'),
    'Manage review comments'
  )
  for index, comment in ipairs(comments) do
    local status = comment.resolution and comment.resolution.status or 'exact'
    add(
      ('Comment %d %s:%d-%d (%s)'):format(
        index,
        vim.fn.fnamemodify(comment.file, ':~:.'),
        comment.start_line,
        comment.end_line,
        status
      ),
      'review_comment_item',
      true,
      comment.comment .. '\n\n' .. comment.code,
      icons.get('review_comment'),
      comment.id
    )
  end
  if context.is_context_enabled('files') then
    for _, file in ipairs(ctx.mentioned_files or {}) do
      local name = vim.fn.fnamemodify(file, ':~:.')
      add(name, 'mentioned_file', true, 'Select to remove file ' .. name, icons.get('file'), { file_path = file })
    end
  end
  for _, agent in ipairs(ctx.mentioned_subagents or {}) do
    add(agent .. ' (agent)', 'subagent', true, 'Select to remove agent ' .. agent, icons.get('agent'))
  end
  return items
end

--- Remove the inserted completion text from the input buffer
---@param item CompletionItem
local function remove_inserted_text(item)
  local input_win = require('opencode.ui.input_window')
  vim.fn.feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'n')

  local _, col = unpack(vim.api.nvim_win_get_cursor(0))
  local line = vim.api.nvim_get_current_line()
  local key = config.get_key_for_function('input_window', 'context_items')

  local completion_text = key .. (item.label or item.insert_text or '')
  local text_start = col - #completion_text

  if text_start >= 0 and line:sub(text_start + 1, col) == completion_text then
    line = line:sub(1, text_start) .. line:sub(col + 1)
    input_win.set_current_line(line)
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_win_get_cursor(0)[1], text_start })
  elseif col > 0 and line:sub(col, col) == key then
    line = line:sub(1, col - 1) .. line:sub(col + 1)
    input_win.set_current_line(line)
  end

  vim.fn.feedkeys(vim.api.nvim_replace_termcodes('a', true, false, true), 'n')
end

local custom_kind = require('opencode.ui.completion.kind')

---@type CompletionSource
local context_source = {
  name = 'context',
  priority = 1,
  custom_kind = custom_kind.register('context', icons.get('status_on')),
  complete = Promise.async(function(completion_context)
    local input = completion_context.input or ''

    local expected_trigger = config.get_key_for_function('input_window', 'context_items')
    if completion_context.trigger_char ~= expected_trigger then
      return {}
    end

    local items = context_items(context.get_context())

    if #input > 0 then
      items = vim.tbl_filter(function(item)
        return item.label:lower():find(input:lower(), 1, true) ~= nil
      end, items)
    end

    return items
  end),
  on_complete = function(item)
    local input_win = require('opencode.ui.input_window')
    if not item or not item.data then
      return
    end

    local type = item.data.type
    local provider = type:match('^providers:(.+)$')
    if provider then
      providers.toggle(provider)
    elseif type ~= 'review_comment_item' then
      context.toggle_context(type)
    end

    if type == 'mentioned_file' then
      local file_path = item.data.additional_data and item.data.additional_data.file_path or item.data.name
      context.remove_file(file_path)
    elseif type == 'subagent' then
      local subagent_name = item.data.name:gsub(' %(agent%)$', '')
      context.remove_subagent(subagent_name)
      input_win.remove_mention(subagent_name)
    elseif type == 'selection_item' then
      context.remove_selection(item.data.additional_data --[[@as OpencodeContextSelection]])
    elseif type == 'review_comment_item' then
      context.remove_review_comment(item.data.additional_data)
    end

    vim.schedule(function()
      remove_inserted_text(item)
    end)
  end,
  get_trigger_character = function()
    return config.get_key_for_function('input_window', 'context_items') or '#'
  end,
}

---Get the context completion source
---@return CompletionSource
function M.get_source()
  return context_source
end

return M
