local M = {}

local context = require('opencode.context')
local icons = require('opencode.ui.icons')
local state = require('opencode.state')
local prompt_guard_indicator = require('opencode.ui.prompt_guard_indicator')
local winbar = require('opencode.ui.winbar')

local function get_current_file_info(ctx)
  local current_file = ctx.current_file
  if not current_file then
    return nil
  end

  return {
    name = current_file.name,
    path = current_file.path,
  }
end

local function get_attached_files_count(ctx)
  local mentioned_files = ctx.mentioned_files
  return mentioned_files and #mentioned_files or 0
end

local function has_selection(ctx)
  local selections = ctx.selections
  return selections and #selections > 0
end

local function create_winbar_segments(plan)
  local ctx = context.get_context()
  local segments = {}

  local current_file = get_current_file_info(ctx)
  local current_file_has_review_comment = current_file
    and context.is_context_enabled('review_comments')
    and context.has_review_comment_for_file(current_file.path)
  if context.is_context_enabled('current_file') and current_file and not current_file_has_review_comment then
    local highlight = 'OpencodeContextCurrentFile'
    if ctx.current_file and ctx.current_file.sent_at then
      highlight = 'OpencodeContextCurrentFileNotUpdated'
    end

    table.insert(segments, {
      icon = icons.get('attached_file'),
      text = current_file.name,
      highlight = highlight,
    })
  end

  local agents = ctx.mentioned_subagents or {}
  if context.is_context_enabled('agents') and #agents > 0 then
    table.insert(segments, {
      icon = icons.get('agent'),
      text = '(' .. #agents .. ')',
      highlight = 'OpencodeContextAgent',
    })
  end

  local attached_count = get_attached_files_count(ctx)
  if context.is_context_enabled('files') and attached_count > 0 then
    table.insert(segments, {
      icon = icons.get('file'),
      text = '(' .. attached_count .. ')',
      highlight = 'OpencodeContextFile',
    })
  end

  if context.is_context_enabled('selection') and has_selection(ctx) then
    table.insert(segments, {
      icon = icons.get('selection'),
      text = '(' .. #ctx.selections .. ')',
      highlight = 'OpencodeContextSelection',
    })
  end

  if context.is_context_enabled('review_comments') and #(ctx.review_comments or {}) > 0 then
    local stale = false
    for _, comment in ipairs(ctx.review_comments) do
      local status = comment.resolution and comment.resolution.status
      stale = stale or status == 'modified' or status == 'removed' or status == 'missing_file'
    end
    table.insert(segments, {
      icon = icons.get('review_comment'),
      text = '(' .. #ctx.review_comments .. ')',
      highlight = stale and 'OpencodeContextWarning' or 'OpencodeContextReviewComment',
    })
  end

  for _, group in ipairs(plan.groups) do
    if group.enabled then
      local labels = {}
      for _, row in ipairs(group.rows) do
        labels[#labels + 1] = row.label .. ' (' .. row.description .. ')'
      end
      segments[#segments + 1] = {
        icon = '',
        text = group.name
          .. ': '
          .. (group.error and 'error' or #labels == 0 and 'empty' or table.concat(labels, ', ')),
        highlight = group.error and 'OpencodeContextWarning' or 'OpencodeContextSelection',
      }
    end
  end
  return segments
end

local function format_winbar_text(segments, candidates)
  local right_align = '%='
  if #segments == 0 then
    return right_align
  end

  local parts = {}

  for i, segment in ipairs(segments) do
    local segment_text = (segment.icon .. segment.text):gsub('%%', '%%%%'):gsub('[%c]', ' ')
    local highlight = segment.highlight and ('%#' .. segment.highlight .. '#') or ''

    table.insert(parts, highlight .. segment_text .. '%*')

    if i < #segments then
      table.insert(parts, ' %#OpencodeContextBar#|%* ')
    end
  end

  local left = prompt_guard_indicator.get_formatted(candidates)
  return left .. right_align .. table.concat(parts, '')
end

function M.setup()
  state.store.subscribe(
    { 'current_context_config', 'current_code_buf', 'is_opencode_focused', 'context_updated_at', 'user_message_count' },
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
    local plan = context.ChatContext.preview_providers()
    local segments = create_winbar_segments(plan)

    vim.wo[win].winbar =
      format_winbar_text(segments, context.ChatContext.file_candidates(context.get_context(), nil, plan))
    winbar.update_highlights(win, 'OpencodeContextBar')
  end)
end

return M
