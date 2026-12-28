local M = {}

local context = require('opencode.context')
local icons = require('opencode.ui.icons')
local state = require('opencode.state')
local prompt_guard_indicator = require('opencode.ui.prompt_guard_indicator')
local winbar = require('opencode.ui.winbar')
local provider_display = require('opencode.ui.context_provider_display')

local function format_winbar_text(ctx, win)
  local segments = {}
  local width = 0
  local compact = false
  local function add(label, highlight, limit, short)
    label = label:gsub('[%c]', ' ')
    local needed = vim.fn.strdisplaywidth(label) + (#segments == 0 and 0 or 3)
    if limit and width + needed > limit and short then
      label = short
      needed = vim.fn.strdisplaywidth(label) + (#segments == 0 and 0 or 3)
    end
    if limit and width + needed > limit then
      if width + needed - 2 * #segments > limit then
        return
      end
      compact = true
    end
    width = width + needed
    label = label:gsub('%%', '%%%%')
    segments[#segments + 1] = '%#OpencodeContext' .. highlight .. '#' .. label .. '%*'
  end
  local function count(items, icon, highlight)
    if items and #items > 0 then
      add(icons.get(icon) .. '(' .. #items .. ')', highlight)
    end
  end

  local current_file = ctx.current_file
  local current_file_has_review_comment = current_file
    and context.is_context_enabled('review_comments')
    and context.has_review_comment_for_file(current_file.path)
  if context.is_context_enabled('current_file') and current_file and not current_file_has_review_comment then
    local previous = state.active_session and state.context.accepted(state.active_session.id)
    local unchanged = context.ChatContext.file_unchanged(vim.fn.resolve(current_file.path), previous)
    add(icons.get('attached_file') .. current_file.name, unchanged and 'CurrentFileNotUpdated' or 'CurrentFile')
  end
  count(ctx.mentioned_subagents, 'agent', 'Agent')
  count(ctx.mentioned_files, 'file', 'File')
  if context.is_context_enabled('selection') then
    count(ctx.selections, 'selection', 'Selection')
  end

  if context.is_context_enabled('review_comments') and #(ctx.review_comments or {}) > 0 then
    local stale = false
    for _, comment in ipairs(ctx.review_comments) do
      local status = comment.resolution and comment.resolution.status
      stale = stale or status == 'modified' or status == 'removed' or status == 'missing_file'
    end
    add(icons.get('review_comment') .. '(' .. #ctx.review_comments .. ')', stale and 'Warning' or 'ReviewComment')
  end

  local guard = prompt_guard_indicator.get_formatted()
  local limit = vim.api.nvim_win_get_width(win) - (guard ~= '' and vim.fn.strdisplaywidth(icons.get('guard_on')) or 0)
  for _, item in ipairs(provider_display.items(ctx, 'bar')) do
    for _, segment in ipairs(item.segments) do
      add(segment[1], segment[2], limit, segment[3])
    end
  end
  return guard .. '%=' .. table.concat(segments, compact and ' ' or ' %#OpencodeContextBar#|%* ')
end

function M.setup()
  vim.api.nvim_create_autocmd('DiagnosticChanged', {
    group = vim.api.nvim_create_augroup('OpencodeContextBar', { clear = true }),
    callback = function(event)
      if state.windows and event.buf == state.current_code_buf then
        M.render()
      end
    end,
  })
  state.store.subscribe({
    'current_context_config',
    'current_code_buf',
    'is_opencode_focused',
    'context_updated_at',
    'active_session',
    'opencode_server',
  }, function()
    M.render()
  end)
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
