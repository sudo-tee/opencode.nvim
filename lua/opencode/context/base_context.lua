local util = require('opencode.util')
local config = require('opencode.config')
local state = require('opencode.state')
local Promise = require('opencode.promise')

local M = {}

---@return integer|nil, integer|nil
function M.get_current_buf()
  ---@type number?
  local curr_buf = vim.api.nvim_get_current_buf()
  local windows = state.windows
  if windows and (curr_buf == windows.input_buf or curr_buf == windows.output_buf) then
    curr_buf = state.current_code_buf
  end
  ---@cast curr_buf integer?
  if curr_buf and util.is_buf_a_file(curr_buf) then
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(win) == curr_buf then
      return curr_buf, win
    end
    local last_win = state.last_code_win_before_opencode
    if last_win and vim.api.nvim_win_is_valid(last_win) and vim.api.nvim_win_get_buf(last_win) == curr_buf then
      return curr_buf, last_win
    end
    return curr_buf, vim.fn.win_findbuf(curr_buf)[1]
  end
end

-- Checks if a context feature is enabled in config or state
---@param context_key string
---@param context_config? OpencodeContextConfig
---@return boolean
function M.is_context_enabled(context_key, context_config)
  if context_config then
    local override_enabled = vim.tbl_get(context_config, context_key, 'enabled')
    if override_enabled ~= nil then
      return override_enabled
    end
  end

  local is_globally_enabled = vim.tbl_get(config --[[@as table]], 'context', 'enabled')
  if is_globally_enabled == false then
    return false
  end

  local is_enabled = vim.tbl_get(config --[[@as table]], 'context', context_key, 'enabled')
  local is_state_enabled = vim.tbl_get(state, 'current_context_config', context_key, 'enabled')

  if is_state_enabled ~= nil then
    return is_state_enabled
  else
    return is_enabled
  end
end

---@param buf integer
---@param selections? OpencodeContextSelection[]
---@return OpencodeSelectionRange[]
function M.selection_ranges(buf, selections)
  if buf == vim.api.nvim_get_current_buf() and vim.fn.mode():match('[vV\022]') then
    local anchor, cursor = vim.fn.line('v'), vim.fn.line('.')
    return { { start = math.min(anchor, cursor), stop = math.max(anchor, cursor) } }
  end
  local ranges = {}
  local path = vim.fn.resolve(vim.api.nvim_buf_get_name(buf))
  for _, selection in ipairs(selections or {}) do
    if selection.lines and vim.fn.resolve(selection.file.path) == path then
      local first, last = selection.lines:match('^(%d+)[,%-]%s*(%d+)$')
      first = first or selection.lines:match('^(%d+)$')
      if first then
        ranges[#ranges + 1] = { start = tonumber(first), stop = tonumber(last or first) }
      end
    end
  end
  return ranges
end

---@param buf integer
---@param win integer?
---@param ranges OpencodeSelectionRange[]
---@param diagnostic_conf {error:boolean,warning:boolean,info:boolean,only_closest:boolean}
---@return vim.Diagnostic[]? diagnostics Nil when there is no cursor to inspect.
function M.diagnostics(buf, win, ranges, diagnostic_conf)
  ---@type vim.diagnostic.Severity[]
  local severity_levels = {}
  if diagnostic_conf.error then
    table.insert(severity_levels, vim.diagnostic.severity.ERROR)
  end
  if diagnostic_conf.warning then
    table.insert(severity_levels, vim.diagnostic.severity.WARN)
  end
  if diagnostic_conf.info then
    table.insert(severity_levels, vim.diagnostic.severity.INFO)
  end

  local filter = { severity = severity_levels }
  if not diagnostic_conf.only_closest then
    return vim.diagnostic.get(buf, filter)
  end
  if #ranges == 0 then
    if not win then
      return nil
    end
    local cursor = vim.api.nvim_win_get_cursor(win)
    ---@cast cursor [integer, integer]
    filter.lnum = cursor[1] - 1
    return vim.diagnostic.get(buf, filter)
  end
  return vim.tbl_filter(function(diag)
    local line = diag.lnum + 1
    for _, r in ipairs(ranges) do
      if line >= r.start and line <= r.stop then
        return true
      end
    end
    return false
  end, vim.diagnostic.get(buf, filter))
end

---@param diagnostics vim.Diagnostic[]
function M.diagnostic_text(diagnostics)
  local lines = {}
  ---@type table<integer,string>
  local names = { 'ERROR', 'WARNING', 'INFO', 'HINT' }
  for _, diag in ipairs(diagnostics) do
    local msg = vim.trim((diag.message:gsub('%s+', ' ')))
    local severity = diag.severity --[[@as integer]]
    lines[#lines + 1] = ('  Line %d, Col %d [%s]: %s'):format(diag.lnum + 1, diag.col + 1, names[severity], msg)
  end
  return '[DIAGNOSTICS]:\n' .. table.concat(lines, '\n')
end

---@param buf integer
---@param context_config? OpencodeContextConfig
---@return table|nil
function M.get_current_file(buf, context_config)
  if not M.is_context_enabled('current_file', context_config) then
    return nil
  end
  return M.get_current_file_for_selection(buf)
end

---@param buf integer
---@return table|nil
function M.get_current_file_for_selection(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  if not file or file == '' or vim.fn.filereadable(file) ~= 1 then
    return nil
  end
  return {
    path = file,
    name = vim.fn.fnamemodify(file, ':t'),
    extension = vim.fn.fnamemodify(file, ':e'),
  }
end

---@param buf integer
---@param win integer
---@param num_lines integer
---@return string
function M.cursor_text(buf, win, num_lines)
  local file = vim.api.nvim_buf_get_name(buf)
  local lang = util.get_markdown_language(file)
  local cursor = vim.api.nvim_win_get_cursor(win)
  ---@cast cursor [integer, integer]
  local row, col = cursor[1], cursor[2]
  local parts = { ('[CURSOR POSITION]: File %s ,Line %d, Column %d'):format(file, row, col + 1) }
  local function section(label, first, last)
    local lines = vim.api.nvim_buf_get_lines(buf, first, last, false)
    if #lines > 0 then
      vim.list_extend(parts, { label, '```' .. lang, table.concat(lines, '\n'), '```' })
    end
  end
  section('[BEFORE CURSOR]:', math.max(0, row - num_lines - 1), row - 1)
  section('[CURRENT LINE]:', row - 1, row)
  section('[AFTER CURSOR]:', row, row + num_lines)
  return table.concat(parts, '\n')
end

---@param context_config? OpencodeContextConfig
---@param range? OpencodeSelectionRange
---@return table|nil
function M.get_current_selection(context_config, range)
  if not M.is_context_enabled('selection', context_config) then
    return nil
  end

  if range and range.start and range.stop then
    local buf = vim.api.nvim_get_current_buf()
    local start_line = math.floor(range.start)
    local end_line = math.floor(range.stop)
    local lines = vim.api.nvim_buf_get_lines(buf, start_line - 1, end_line, false)
    local text = table.concat(lines, '\n')

    if not text or text == '' then
      return nil
    end

    if vim.fn.mode() == 'V' then
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', true)
    end

    return {
      text = text:match('[^%s]') and text or nil,
      lines = start_line .. ', ' .. end_line,
    }
  end

  -- Return nil if not in a visual mode
  if not vim.fn.mode():match('[vV\022]') then
    return nil
  end

  local buf = vim.api.nvim_get_current_buf()
  if not util.is_buf_a_file(buf) or (state.current_code_buf and state.current_code_buf ~= buf) then
    return nil
  end

  local anchor, cursor = vim.fn.getpos('v'), vim.fn.getpos('.')
  local mode = vim.fn.mode()
  local text = table.concat(vim.fn.getregion(anchor, cursor, { type = mode }), '\n')
  if mode == 'V' then
    text = text .. '\n'
  end
  local start_line, end_line = math.min(anchor[2], cursor[2]), math.max(anchor[2], cursor[2])

  if not text or text == '' then
    return nil
  end

  return {
    text = text and text:match('[^%s]') and text or nil,
    lines = start_line .. ', ' .. end_line,
  }
end

---@param directory string
---@return Promise<vim.SystemCompleted>
function M.staged_diff(directory)
  return Promise.system({ 'git', 'diff', '--cached', '--minimal', '--no-ext-diff', '--no-textconv' }, {
    cwd = directory,
    clear_env = true,
    env = { PATH = vim.env.PATH },
  })
end

---@param file table
---@param content string
---@param lines string
---@param raw_indent? boolean
---@return table
function M.new_selection(file, content, lines, raw_indent)
  return {
    file = file,
    content = raw_indent and content or util.indent_code_block(content),
    lines = lines,
  }
end

return M
