local M = {}

local context = require('opencode.context')
local icons = require('opencode.ui.icons')
local state = require('opencode.state')
local prompt_guard_indicator = require('opencode.ui.prompt_guard_indicator')
local winbar = require('opencode.ui.winbar')
local providers = require('opencode.context.providers')

local function format_winbar_text(ctx, win)
  local segments = {}
  local width = 0
  local function add(icon, text, highlight, limit)
    local label = (icons.get(icon) .. text):gsub('[%c]', ' ')
    local needed = vim.fn.strdisplaywidth(label) + (#segments == 0 and 0 or 3)
    if limit and width + needed > limit then
      return
    end
    width = width + needed
    label = label:gsub('%%', '%%%%')
    segments[#segments + 1] = '%#OpencodeContext' .. highlight .. '#' .. label .. '%*'
  end
  local function count(key, items, icon, highlight)
    if items and #items > 0 and context.is_context_enabled(key) then
      add(icon, '(' .. #items .. ')', highlight)
    end
  end

  local current_file = ctx.current_file
  local current_file_has_review_comment = current_file
    and context.is_context_enabled('review_comments')
    and context.has_review_comment_for_file(current_file.path)
  if context.is_context_enabled('current_file') and current_file and not current_file_has_review_comment then
    add('attached_file', current_file.name, current_file.sent_at and 'CurrentFileNotUpdated' or 'CurrentFile')
  end
  count('agents', ctx.mentioned_subagents, 'agent', 'Agent')
  count('files', ctx.mentioned_files, 'file', 'File')
  count('selection', ctx.selections, 'selection', 'Selection')

  if context.is_context_enabled('review_comments') and #(ctx.review_comments or {}) > 0 then
    local stale = false
    for _, comment in ipairs(ctx.review_comments) do
      local status = comment.resolution and comment.resolution.status
      stale = stale or status == 'modified' or status == 'removed' or status == 'missing_file'
    end
    add('review_comment', '(' .. #ctx.review_comments .. ')', stale and 'Warning' or 'ReviewComment')
  end

  for _, name in ipairs(providers.names()) do
    add(
      providers.is_enabled(name) and 'status_on' or 'status_off',
      name,
      'Selection',
      vim.api.nvim_win_get_width(win) - vim.fn.strdisplaywidth(icons.get('guard_on'))
    )
  end
  return prompt_guard_indicator.get_formatted() .. '%=' .. table.concat(segments, ' %#OpencodeContextBar#|%* ')
end

function M.setup()
  state.store.subscribe(
    { 'current_context_config', 'current_code_buf', 'is_opencode_focused', 'context_updated_at', 'last_sent_context' },
    function()
      M.render()
    end
  )
end

local scheduled = false
local pending_windows
function M.render(windows)
  pending_windows = windows
  if scheduled then
    return
  end
  scheduled = true
  vim.schedule(function()
    scheduled = false
    local target = pending_windows or state.windows
    pending_windows = nil
    local win = target and target.input_win
    if not state.ui.is_window_in_current_tab(win) then
      return
    end
    vim.wo[win].winbar = format_winbar_text(context.get_context(), win)
    winbar.update_highlights(win, 'OpencodeContextBar')
  end)
end

return M
