local state = require('opencode.state')
local config = require('opencode.config')
local window_options = require('opencode.ui.window_options')
local float_layout = require('opencode.ui.float_layout')
local output_spinner = require('opencode.ui.output_spinner')

---@class OutputWindowWithWin: OpencodeWindowState
---@field output_win integer
---@field saved_width_ratio? number

---@class MountedOutputWindowState: OutputWindowWithWin
---@field output_buf integer
---@field output_win integer

local M = {}
M.namespace = vim.api.nvim_create_namespace('opencode_output')
M.debug_namespace = vim.api.nvim_create_namespace('opencode_output_debug')
M.markdown_namespace = vim.api.nvim_create_namespace('opencode_output_markdown')
M.fold_namespace = vim.api.nvim_create_namespace('opencode_output_folds')
M._last_visible_bottom_by_win = {}
M._was_at_bottom_by_win = {}
M._prev_line_count_by_win = {}
M._manual_scroll_by_win = {}
M._last_visible_top_by_win = {}
M._last_skipcol_by_win = {}
---@type table<integer, integer[]>
M._last_cursor_by_win = {}

local OUTPUT_FOLD_FILLCHARS = {
  fold = '-',
  foldclose = '+',
  foldopen = '-',
  foldsep = '│',
}

local function build_fold_state(folds)
  local fold_state = {
    ranges = {},
  }

  for _, range in ipairs(folds or {}) do
    if range.from and range.to then
      fold_state.ranges[#fold_state.ranges + 1] = {
        from = range.from,
        to = range.to,
      }
    end
  end

  table.sort(fold_state.ranges, function(a, b)
    return a.from < b.from
  end)

  return fold_state
end

---Clear native folds without running Normal commands or consuming typeahead.
---@param win integer
function M.clear_manual_folds(win)
  vim.api.nvim_win_call(win, function()
    -- Keep OptionSet local so Tree-sitter doesn't refresh folds in other buffers.
    local opts = vim.wo[win][0]
    local nestmax = opts.foldnestmax
    -- Indent folds update during Insert; expr/marker folds defer until it ends.
    -- Recompute with depth zero, then retain the empty fold tree in manual mode.
    opts.foldnestmax = 0
    opts.foldmethod = 'indent'
    vim.fn.foldlevel(1)
    opts.foldmethod = 'manual'
    opts.foldnestmax = nestmax
  end)
end

---@type integer
local _update_depth = 0
---@type integer?
local _update_buf = nil

---@param windows OpencodeWindowState?
---@return TypeGuard<OutputWindowWithWin>
local function has_output_win(windows)
  return windows ~= nil and windows.output_win ~= nil
end

---Begin a batch of buffer writes — toggle modifiable once for the whole batch.
---Returns true if the batch was opened (buffer is valid). Must be paired with end_update().
---@return boolean
function M.begin_update()
  local windows = state.windows
  if not windows or not windows.output_buf then
    return false
  end
  if _update_depth == 0 then
    _update_buf = windows.output_buf
    vim.api.nvim_set_option_value('modifiable', true, { buf = _update_buf })
  end
  _update_depth = _update_depth + 1
  return true
end

---End a batch started by begin_update().
function M.end_update()
  if _update_depth == 0 then
    return
  end
  _update_depth = _update_depth - 1
  if _update_depth == 0 and _update_buf then
    pcall(vim.api.nvim_set_option_value, 'modifiable', false, { buf = _update_buf })
    _update_buf = nil
  end
end

---@return integer
function M.create_buf()
  local output_buf = vim.api.nvim_create_buf(false, true)
  local filetype = config.ui.output.filetype or 'opencode_output'
  vim.api.nvim_set_option_value('filetype', filetype, { buf = output_buf })

  state.ui.set_output_folds(build_fold_state({}))

  local buffixwin = require('opencode.ui.buf_fix_win')
  buffixwin.fix_to_win(output_buf, function()
    return state.windows and state.windows.output_win
  end)

  return output_buf
end

---@return vim.api.keyset.win_config
function M._build_output_win_config()
  return {
    relative = 'editor',
    width = math.floor(config.ui.window_width or 80),
    row = 2,
    col = 2,
    style = 'minimal',
    border = 'rounded',
    zindex = 40,
  }
end

---@param windows OpencodeWindowState?
---@return TypeGuard<MountedOutputWindowState>
function M.mounted(windows)
  if windows == nil then
    windows = state.windows
  end
  if not windows or not windows.output_buf or not windows.output_win then
    return false
  end
  return vim.api.nvim_win_is_valid(windows.output_win)
    and vim.api.nvim_buf_is_valid(windows.output_buf)
    and vim.api.nvim_win_get_buf(windows.output_win) == windows.output_buf
end

---Check if the cursor in the output window is at (or was at) the bottom of
---the buffer, using the same logic as the original implementation.
---Returns true if the window should continue auto-scrolling.
---@param win? integer Window ID, defaults to state.windows.output_win
---@return boolean
function M.is_at_bottom(win)
  win = win or (state.windows and state.windows.output_win)

  if win and M._manual_scroll_by_win[win] then
    return false
  end
  if config.ui.output.always_scroll_to_bottom then
    return true
  end

  if not win or not vim.api.nvim_win_is_valid(win) then
    return true
  end

  if not state.windows or not state.windows.output_buf then
    return true
  end

  local output_buf = state.windows.output_buf
  local ok, line_count = pcall(vim.api.nvim_buf_line_count, output_buf)
  if not ok or not line_count or line_count == 0 then
    return true
  end

  local effective_bottom = M.get_scroll_bottom_line(output_buf, line_count)

  local ok2, cursor = pcall(vim.api.nvim_win_get_cursor, win)
  if not ok2 then
    return true
  end

  local prev_line_count = M._prev_line_count_by_win[win] or line_count
  local prev_effective_bottom = M.get_scroll_bottom_line(output_buf, prev_line_count)
  local previous_cursor = M._last_cursor_by_win[win]
  if previous_cursor and cursor[1] == previous_cursor[1] and cursor[2] < previous_cursor[2] then
    M._manual_scroll_by_win[win] = true
    return false
  end
  -- buffer writes are suppressing WinScrolled autocmds.
  local visible_bottom = M.get_visible_bottom_line(win)
  M._last_visible_bottom_by_win[win] = visible_bottom
  if visible_bottom and visible_bottom < prev_effective_bottom then
    return false
  end
  return cursor[1] >= prev_effective_bottom or cursor[1] >= effective_bottom
end

---@param win integer
function M.on_user_navigation(win)
  local windows = state.windows
  if not M.mounted(windows) or windows.output_win ~= win then
    return
  end

  local top = M.get_visible_top_line(win)
  local previous_top = M._last_visible_top_by_win[win]
  M._last_visible_top_by_win[win] = top
  local skipcol = vim.api.nvim_win_call(win, function()
    return vim.fn.winsaveview().skipcol
  end)
  local previous_skipcol = M._last_skipcol_by_win[win]
  M._last_skipcol_by_win[win] = skipcol
  local bottom = M.get_visible_bottom_line(win)
  local effective_bottom = M.get_scroll_bottom_line(windows.output_buf)
  local cursor = vim.api.nvim_win_get_cursor(win)
  local cursor_line = cursor[1]
  local previous_cursor = M._last_cursor_by_win[win]
  M._last_cursor_by_win[win] = cursor
  local bottom_text = vim.api.nvim_buf_get_lines(windows.output_buf, effective_bottom - 1, effective_bottom, false)[1] --[[@as string]]
  -- Avoid Blob conversion at the Vimscript boundary without shifting byte offsets.
  bottom_text = bottom_text:gsub('%z', '\n')
  local cursor_at_end = cursor_line >= effective_bottom and cursor[2] >= math.max(0, vim.fn.match(bottom_text, '.$'))
  local moved_toward_end = (previous_cursor and (cursor_line > previous_cursor[1] or cursor[2] > previous_cursor[2]))
    or (top and previous_top and top > previous_top)
    or (top == previous_top and previous_skipcol and skipcol > previous_skipcol)

  if
    (top and previous_top and top < previous_top)
    or (top == previous_top and previous_skipcol and skipcol < previous_skipcol)
    or (bottom and bottom < effective_bottom)
    or cursor_line < effective_bottom
    or (previous_cursor and cursor_line == previous_cursor[1] and cursor[2] < previous_cursor[2])
  then
    M._manual_scroll_by_win[win] = true
  elseif bottom and bottom >= effective_bottom and cursor_at_end and moved_toward_end then
    M._manual_scroll_by_win[win] = nil
  end
end

---Record the current view as the navigation baseline so later diffs in
---on_user_navigation only reflect user movement, not programmatic changes.
---@param win integer
function M.record_view_baseline(win)
  M._last_visible_top_by_win[win] = M.get_visible_top_line(win)
  M._last_skipcol_by_win[win] = vim.api.nvim_win_call(win, function()
    return vim.fn.winsaveview().skipcol
  end)
  M._last_cursor_by_win[win] = vim.api.nvim_win_get_cursor(win)
end

---@param buf integer
---@param line_count? integer
---@return integer
function M.get_effective_bottom_line(buf, line_count)
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return 0
  end

  line_count = line_count or vim.api.nvim_buf_line_count(buf)
  if not line_count or line_count <= 0 then
    return 0
  end

  local last_line = vim.api.nvim_buf_get_lines(buf, line_count - 1, line_count, false)[1]
  if line_count > 1 and last_line == '' then
    return line_count - 1
  end

  return line_count
end

---@param buf integer
---@param line_count? integer
---@return integer
function M.get_scroll_bottom_line(buf, line_count)
  local bottom = M.get_effective_bottom_line(buf, line_count)
  line_count = line_count or vim.api.nvim_buf_line_count(buf)

  if bottom >= line_count then
    return bottom
  end

  local bottom_text = vim.api.nvim_buf_get_lines(buf, bottom - 1, bottom, false)[1]
  if bottom_text ~= '' then
    return bottom
  end

  -- Bulk rendering leaves an extra padding line after a terminal fold.
  for _, range in ipairs(state.ui.get_output_folds().ranges) do
    if range.to == bottom - 1 then
      return range.to
    end
  end

  return bottom
end

---@param win? integer
---@return integer|nil
function M.get_visible_bottom_line(win)
  win = win or (state.windows and state.windows.output_win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local ok, line = pcall(vim.fn.line, 'w$', win)
  return (ok and line and line > 0) and line or nil
end

---@param win? integer
---@return integer|nil
function M.get_visible_top_line(win)
  win = win or (state.windows and state.windows.output_win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return nil
  end
  local ok, line = pcall(vim.fn.line, 'w0', win)
  return (ok and line and line > 0) and line or nil
end

---@param win integer
---@param topline integer
function M.restore_view_topline(win, topline)
  vim.api.nvim_win_call(win, function()
    local cursor = vim.api.nvim_win_get_cursor(0)
    local view = vim.fn.winsaveview()
    view.topline = math.max(1, topline)
    view.skipcol = 0
    vim.fn.winrestview(view)
    -- Reapplying cursor through the API resolves wrapped-line skipcol without
    -- synchronously redrawing while Tree-sitter may still hold stale ranges.
    vim.api.nvim_win_set_cursor(0, cursor)
  end)
end

---@param win? integer
function M.reset_scroll_tracking(win)
  if win then
    M._last_visible_bottom_by_win[win] = nil
    M._was_at_bottom_by_win[win] = nil
    M._prev_line_count_by_win[win] = nil
    M._manual_scroll_by_win[win] = nil
    M._last_visible_top_by_win[win] = nil
    M._last_skipcol_by_win[win] = nil
    M._last_cursor_by_win[win] = nil
    return
  end

  M._last_visible_bottom_by_win = {}
  M._was_at_bottom_by_win = {}
  M._prev_line_count_by_win = {}
  M._manual_scroll_by_win = {}
  M._last_visible_top_by_win = {}
  M._last_skipcol_by_win = {}
  M._last_cursor_by_win = {}
end

---@param win? integer
function M.sync_cursor_with_viewport(win)
  win = win or (state.windows and state.windows.output_win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end

  local windows = state.windows
  local buf = windows and windows.output_buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) or vim.api.nvim_win_get_buf(win) ~= buf then
    M.reset_scroll_tracking(win)
    return
  end

  local ok, line_count = pcall(vim.api.nvim_buf_line_count, buf)
  local visible_bottom = M.get_visible_bottom_line(win)
  if not ok or not line_count or line_count == 0 or not visible_bottom then
    return
  end

  M._last_visible_bottom_by_win[win] = visible_bottom
  M.on_user_navigation(win)
end

---@param output_win integer
---@param save_original? boolean
function M.apply_win_options(output_win, save_original)
  local opts = save_original and { save_original = true } or nil
  window_options.set_window_option('winhighlight', config.ui.window_highlight, output_win, opts)
  window_options.set_window_option('wrap', true, output_win, opts)
  window_options.set_window_option('linebreak', true, output_win, opts)
  pcall(window_options.set_window_option, 'smoothscroll', true, output_win, opts)
  window_options.set_window_option('cursorline', false, output_win, opts)
  window_options.set_window_option('number', false, output_win, opts)
  window_options.set_window_option('relativenumber', false, output_win, opts)
  window_options.set_window_option('foldmethod', 'manual', output_win)
  window_options.set_window_option('foldenable', true, output_win)
  window_options.set_window_option('foldlevel', 0, output_win)
  window_options.set_window_option('foldcolumn', '1', output_win)
  window_options.set_window_option(
    'fillchars',
    vim.api.nvim_get_option_value('fillchars', { win = output_win }),
    output_win,
    opts
  )
  vim.api.nvim_win_call(output_win, function()
    vim.opt_local.fillchars:append(OUTPUT_FOLD_FILLCHARS)
  end)
  window_options.set_window_option('foldtext', 'v:lua.opencode_fold_text()', output_win)
  window_options.set_window_option('winfixheight', true, output_win, opts)
  window_options.set_window_option('winfixwidth', true, output_win, opts)
  window_options.set_window_option('signcolumn', 'yes', output_win, opts)
  window_options.set_window_option('list', false, output_win, opts)
  window_options.set_window_option('statuscolumn', '', output_win, opts)
  window_options.set_window_option('colorcolumn', '', output_win, opts)
end

---@param windows OpencodeWindowState
function M.setup(windows)
  assert(M.mounted(windows), 'output window setup requires a mounted window')
  local output_win = windows.output_win
  local output_buf = windows.output_buf

  window_options.set_buffer_option('modifiable', false, output_buf)
  window_options.set_buffer_option('buftype', 'nofile', output_buf)
  window_options.set_buffer_option('bufhidden', 'hide', output_buf)
  window_options.set_buffer_option('buflisted', false, output_buf)
  window_options.set_buffer_option('swapfile', false, output_buf)
  window_options.set_buffer_option('undofile', false, output_buf)
  window_options.set_buffer_option('undolevels', -1, output_buf)

  M.apply_win_options(output_win, true)

  if windows.position ~= 'current' then
    local open_folds = nil
    require('opencode.ui.win_fix_buf').fix_to_buf(output_win, output_buf, {
      get_target_win = function()
        return state.last_code_win_before_opencode
      end,
      can_target_win = function(win)
        return win ~= windows.tab_strip_win and win ~= windows.footer_win
      end,
      split_side = windows.position == 'left' and 'right' or 'left',
      on_leave = function(win, buf)
        open_folds = M.get_open_fold_starts(win, buf)
      end,
      on_restore = function(win)
        M.apply_win_options(win)
        local ranges = state.ui.get_output_folds().ranges
        if #ranges > 0 then
          M.set_folds(ranges, true, open_folds)
        end
        open_folds = nil
      end,
    })
  end

  M.update_dimensions(windows)
  M.reset_scroll_tracking(output_win)
  M._last_visible_bottom_by_win[output_win] = M.get_visible_bottom_line(output_win)
  M._last_visible_top_by_win[output_win] = M.get_visible_top_line(output_win)
  M._last_skipcol_by_win[output_win] = vim.api.nvim_win_call(output_win, function()
    return vim.fn.winsaveview().skipcol
  end)
end

---@param windows OpencodeWindowState?
function M.update_dimensions(windows)
  if windows and windows.position == 'current' then
    return
  end

  if not has_output_win(windows) then
    return
  end
  local output_win = windows.output_win
  if not vim.api.nvim_win_is_valid(output_win) then
    return
  end

  if windows.position == 'float' then
    float_layout.update(windows, windows.input_win ~= nil and vim.api.nvim_win_is_valid(windows.input_win))
    return
  end

  local total_width = vim.api.nvim_get_option_value('columns', {})

  ---@type number
  local width_ratio
  if windows.saved_width_ratio then
    width_ratio = windows.saved_width_ratio
    windows.saved_width_ratio = nil
  elseif state.pre_zoom_width then
    width_ratio = config.ui.zoom_width
  else
    width_ratio = config.ui.window_width
  end

  local width = math.floor(total_width * width_ratio)
  pcall(vim.api.nvim_win_set_width, output_win, width)
end

---@param line_count integer
---@param width integer
---@return string
local function fold_summary(line_count, width)
  local text = string.format('▶ %d lines hidden (zo open, zc close) ◀', line_count)
  local remaining = math.max(0, width - vim.fn.strdisplaywidth(text))
  local padding = math.floor(remaining / 2)
  return string.rep('-', padding) .. text .. string.rep('-', remaining - padding)
end

---Native fold bounds remain authoritative while cached ranges are being shifted.
---@return string
function M.fold_text()
  return fold_summary(vim.v.foldend - vim.v.foldstart + 1, vim.api.nvim_win_get_width(0))
end

_G.opencode_fold_text = M.fold_text

---@type table<integer, string>
local visible_fold_summaries = {}
vim.api.nvim_set_decoration_provider(M.fold_namespace, {
  on_win = function(_, win, buf, top, bottom)
    local windows = state.windows
    if not windows or win ~= windows.output_win or buf ~= windows.output_buf then
      return false
    end
    local info = vim.fn.getwininfo(win)[1] --[[@as {textoff: integer}]]
    local width = vim.api.nvim_win_get_width(win) - info.textoff
    visible_fold_summaries = {}
    -- Query the target window once; provider callbacks need not run in it.
    -- Jump over closed bodies so work is bounded by visible rows, not history.
    vim.api.nvim_win_call(win, function()
      local line = top + 1
      local last = math.min(bottom + 1, vim.api.nvim_buf_line_count(buf))
      while line <= last do
        local from = vim.fn.foldclosed(line)
        if from == -1 then
          line = line + 1
        else
          local to = vim.fn.foldclosedend(line)
          visible_fold_summaries[from - 1] = fold_summary(to - from + 1, width)
          line = to + 1
        end
      end
    end)
    return true
  end,
  on_line = function(_, _, buf, row)
    local summary = visible_fold_summaries[row]
    if not summary then
      return
    end
    -- Closed folds inherit source-line virtual text from Markdown plugins. Mask
    -- only the summary row, without deleting decorations needed when it opens.
    vim.api.nvim_buf_set_extmark(buf, M.fold_namespace, row, 0, {
      ephemeral = true,
      virt_text = { { summary, 'Folded' } },
      virt_text_win_col = 0,
      priority = 65535,
    })
  end,
})

---@param win integer|nil
---@param buf integer|nil
---@param ranges? {from: number, to: number}[]
---@return table<number, boolean>
function M.get_open_fold_starts(win, buf, ranges)
  if not win or not buf then
    return {}
  end

  local prev_folds = ranges or state.ui.get_output_folds().ranges

  local was_open = {}
  vim.api.nvim_win_call(win, function()
    for _, range in ipairs(prev_folds) do
      -- foldclosed == -1 also covers "fold does not exist"; only keep the open
      -- state of folds that actually exist, or rebuilt folds get opened by mistake.
      if vim.fn.foldlevel(range.from) > 0 and vim.fn.foldclosed(range.from) == -1 then
        was_open[range.from] = true
      end
    end
  end)

  return was_open
end

---Repair native folds against the recorded ranges after a buffer rewrite.
---Existing open folds stay open; a pre-write snapshot restores deleted open folds.
---@param ranges {from: integer, to: integer}[]
---@param was_open? table<number, boolean>
function M.repair_folds(ranges, was_open)
  local windows = state.windows
  if not M.mounted(windows) or #ranges == 0 then
    return
  end
  vim.api.nvim_win_call(windows.output_win, function()
    local line_count = vim.api.nvim_buf_line_count(windows.output_buf)
    ---@type vim.fn.winrestview.dict?
    local view
    for _, range in ipairs(ranges) do
      if range.to <= line_count then
        local exists = vim.fn.foldlevel(range.from) > 0
        local closed_start = vim.fn.foldclosed(range.from)
        local closed_end = vim.fn.foldclosedend(range.from)
        if not exists or (closed_start ~= -1 and (closed_start ~= range.from or closed_end ~= range.to)) then
          view = view or vim.fn.winsaveview()
          if exists then
            -- Neovim has no Ex command for deleting one manual fold. Rebuild
            -- only when a surviving fold has wrong bounds; missing folds below
            -- still use the incremental path.
            M.set_folds(state.ui.get_output_folds().ranges, true, was_open)
            vim.fn.winrestview(view)
            return
          end
          vim.cmd(range.from .. ',' .. range.to .. 'fold')
          if was_open and was_open[range.from] then
            vim.cmd(range.from .. 'foldopen!')
          end
        end
      end
    end
    if view then
      vim.fn.winrestview(view)
    end
  end)
end

---Set the folds for the output buffer
---@param fold_ranges {from: number, to: number}[]
---@param force? boolean
---@param open_starts? table<number, boolean>
function M.set_folds(fold_ranges, force, open_starts)
  local windows = state.windows
  if not M.mounted(windows) then
    return
  end

  local buf = windows.output_buf
  local win = windows.output_win
  local folds = build_fold_state(fold_ranges or {})
  local prev_folds = state.ui.get_output_folds()

  if not force and vim.deep_equal(prev_folds.ranges, folds.ranges) then
    return
  end

  local was_open = M.get_open_fold_starts(win, buf)
  for start in pairs(open_starts or {}) do
    was_open[start] = true
  end
  local preserve_view = not M.is_at_bottom(win)
  state.ui.set_output_folds(folds)

  vim.api.nvim_win_call(win, function()
    local view = preserve_view and vim.fn.winsaveview() or nil
    M.clear_manual_folds(win)

    local line_count = vim.api.nvim_buf_line_count(buf)
    local fold_commands = {}
    for _, range in ipairs(folds.ranges) do
      if range.from <= line_count and range.to <= line_count then
        fold_commands[#fold_commands + 1] = range.from .. ',' .. range.to .. 'fold'
      end
    end
    if #fold_commands > 0 then
      vim.api.nvim_exec2(table.concat(fold_commands, ' | '), { output = false })
    end

    local open_commands = {}
    for _, range in ipairs(folds.ranges) do
      if was_open[range.from] and range.from <= line_count and range.to <= line_count then
        open_commands[#open_commands + 1] = range.from .. ',' .. range.to .. 'foldopen!'
      end
    end
    if #open_commands > 0 then
      vim.api.nvim_exec2(table.concat(open_commands, ' | '), { output = false })
    end

    if view then
      vim.fn.winrestview(view)
    end
  end)
end

---Shift fold ranges
---@param start_line integer
---@param delta integer
function M.shift_folds(start_line, delta)
  local windows = state.windows
  if not windows or not windows.output_buf then
    return
  end
  local fold_state = state.ui.get_output_folds()
  local folds = fold_state.ranges

  for _, range in ipairs(folds) do
    if range.from > start_line then
      range.from = range.from + delta
      if delta < 0 then
        range.from = math.max(start_line, range.from)
      end
    end
    if range.to > start_line then
      range.to = range.to + delta
      if delta < 0 then
        range.to = math.max(start_line, range.to)
      end
    end
    if range.to < range.from then
      range.to = range.from
    end
  end

  table.sort(folds, function(a, b)
    return a.from < b.from
  end)
end

---@return integer
function M.get_buf_line_count()
  local windows = state.windows
  if not windows or not windows.output_buf or not vim.api.nvim_buf_is_valid(windows.output_buf) then
    return 0
  end
  return vim.api.nvim_buf_line_count(windows.output_buf)
end

---Set the output buffer contents
---@param lines string[] The lines to set
---@param start_line? integer The starting line to set, defaults to 0
---@param end_line? integer The last line to set, defaults to -1
function M.set_lines(lines, start_line, end_line)
  local windows = state.windows
  if not windows or not windows.output_buf or not vim.api.nvim_buf_is_valid(windows.output_buf) then
    return
  end

  local buf = windows.output_buf
  start_line = start_line or 0
  end_line = end_line or -1

  -- Skip identical content outside of batch mode to avoid unnecessary writes
  -- that cause flicker (e.g. when a markdown plugin re-renders an unchanged part).
  -- Inside begin_update/end_update the caller controls exactly what is written,
  -- so the check would be redundant and expensive.
  if _update_depth == 0 then
    local ok, existing = pcall(vim.api.nvim_buf_get_lines, buf, start_line, end_line, false)
    if ok and existing and #existing == #lines then
      local same = true
      for i = 1, #lines do
        if existing[i] ~= lines[i] then
          same = false
          break
        end
      end
      if same then
        return
      end
    end
  end

  if _update_depth == 0 then
    vim.api.nvim_set_option_value('modifiable', true, { buf = buf })
    vim.api.nvim_buf_set_lines(buf, start_line, end_line, false, lines)
    vim.api.nvim_set_option_value('modifiable', false, { buf = buf })
  else
    vim.api.nvim_buf_set_lines(buf, start_line, end_line, false, lines)
  end
end

---Clear output buf extmarks
---@param start_line? integer Line to start clearing, defaults 0
---@param end_line? integer Line to clear until, defaults to -1
---@param clear_all? boolean If true, clears all extmarks in the buffer
function M.clear_extmarks(start_line, end_line, clear_all)
  local windows = state.windows
  if not windows or not windows.output_buf or not vim.api.nvim_buf_is_valid(windows.output_buf) then
    return
  end

  start_line = start_line or 0
  end_line = end_line or -1

  pcall(vim.api.nvim_buf_clear_namespace, windows.output_buf, clear_all and -1 or M.namespace, start_line, end_line)
  if not clear_all then
    pcall(vim.api.nvim_buf_clear_namespace, windows.output_buf, output_spinner.namespace, start_line, end_line)
  end
end

---Apply extmarks to any buffer (reusable for preview buffers)
---@param bufnr integer Target buffer
---@param extmarks table<number, OutputExtmark[]> Extmarks indexed by line
---@param line_offset? integer Line offset to apply to extmarks, defaults to 0
function M.apply_extmarks(bufnr, extmarks, line_offset)
  if not extmarks or type(extmarks) ~= 'table' then
    return
  end
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end

  line_offset = line_offset or 0

  local line_indices = vim.tbl_keys(extmarks)
  table.sort(line_indices)

  for _, line_idx in ipairs(line_indices) do
    local marks = extmarks[line_idx]
    table.sort(marks, function(a, b)
      local ma = type(a) == 'function' and a() or a
      local mb = type(b) == 'function' and b() or b
      return (ma.priority or 0) > (mb.priority or 0)
    end)

    for _, mark in ipairs(marks) do
      local m = type(mark) == 'function' and mark() or mark
      local target_line = line_offset + line_idx --[[@as integer]]
      local start_col = m.start_col
      local spinner_chunk = m.spinner_chunk
      -- Only deepcopy when we need to mutate: start_col/spinner_chunk must be removed
      -- from the opts table, and end_row must be offset when line_offset is non-zero.
      -- The vast majority of extmarks (border virt_text) have none of these, so
      -- we avoid 100k+ deepcopy calls during a full session render.
      if start_col ~= nil or spinner_chunk ~= nil or (m.end_row ~= nil and line_offset ~= 0) then
        m = vim.deepcopy(m)
        m.start_col = nil
        m.spinner_chunk = nil
        if m.end_row then
          m.end_row = m.end_row + line_offset
        end
      end
      ---@cast m vim.api.keyset.set_extmark
      if spinner_chunk then
        output_spinner.place(bufnr, target_line, start_col or 0, m, spinner_chunk)
      else
        pcall(vim.api.nvim_buf_set_extmark, bufnr, M.namespace, target_line, start_col or 0, m)
      end
    end
  end
end

---Apply extmarks to the output buffer
---@param extmarks table<number, OutputExtmark[]> Extmarks indexed by line
---@param line_offset? integer Line offset to apply to extmarks, defaults to 0
function M.set_extmarks(extmarks, line_offset)
  if not extmarks or type(extmarks) ~= 'table' then
    return
  end
  local windows = state.windows
  if not windows or not windows.output_buf or not vim.api.nvim_buf_is_valid(windows.output_buf) then
    return
  end

  M.apply_extmarks(windows.output_buf, extmarks, line_offset)
end

---@param start_line integer
---@param end_line integer
function M.highlight_changed_lines(start_line, end_line)
  if not config.debug.highlight_changed_lines then
    return
  end

  local windows = state.windows
  if not windows or not windows.output_buf or not vim.api.nvim_buf_is_valid(windows.output_buf) then
    return
  end

  local buf = windows.output_buf
  local first = math.max(0, start_line)
  if end_line < start_line then
    return
  end
  local last = math.max(first, end_line)

  vim.api.nvim_buf_clear_namespace(buf, M.debug_namespace, first, last + 1)
  vim.api.nvim_buf_set_extmark(buf, M.debug_namespace, first, 0, {
    end_row = last,
    line_hl_group = 'OpencodeChangedLines',
    hl_eol = true,
    priority = 250,
  })

  vim.defer_fn(function()
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_clear_namespace(buf, M.debug_namespace, first, last + 1)
    end
  end, config.debug.highlight_changed_lines_timeout_ms or 120)
end

---@param should_stop_insert? boolean
function M.focus_output(should_stop_insert)
  local windows = state.windows
  if not M.mounted(windows) then
    return
  end

  if should_stop_insert then
    vim.cmd('stopinsert')
  end
  vim.api.nvim_set_current_win(windows.output_win)
end

---Restore winfix options on a window so they don't linger if the window
---survives (e.g. after buffer deletion or when Neovim reuses the window).
---@param win integer
function M.restore_winfix_options(win)
  require('opencode.ui.win_fix_buf').unfix(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  pcall(vim.api.nvim_set_option_value, 'winfixbuf', false, { win = win })
  pcall(vim.api.nvim_set_option_value, 'winfixheight', false, { win = win })
  pcall(vim.api.nvim_set_option_value, 'winfixwidth', false, { win = win })
end

---Close and delete the output window and buffer.
function M.close()
  local windows = state.windows
  if not M.mounted(windows) then
    return
  end

  M.reset_scroll_tracking(windows.output_win)
  M.restore_winfix_options(windows.output_win)
  pcall(vim.api.nvim_win_close, windows.output_win, true)
  pcall(vim.api.nvim_buf_delete, windows.output_buf, { force = true })
end

---Clear the output buffer and all namespaces.
function M.clear()
  local windows = state.windows
  if M.mounted(windows) then
    M.clear_manual_folds(windows.output_win)
  end
  state.ui.clear_output_folds()
  M.set_lines({})
  -- clear extmarks in all namespaces as I've seen RenderMarkdown leave some
  -- extmarks behind
  M.clear_extmarks(0, -1, true)
end

---Get the output buffer
---@return integer|nil Buffer ID
function M.get_buf()
  return state.windows and state.windows.output_buf
end

return M
