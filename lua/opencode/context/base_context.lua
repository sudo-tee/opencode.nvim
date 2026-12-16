local util = require('opencode.util')
local config = require('opencode.config')
local state = require('opencode.state')
local Promise = require('opencode.promise')

local M = {}

---@return integer|nil, integer|nil
function M.get_current_buf()
  local curr_buf = state.current_code_buf or vim.api.nvim_get_current_buf()
  ---@cast curr_buf integer
  if util.is_buf_a_file(curr_buf) then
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
---@param win integer?
---@param range OpencodeSelectionRange?
---@param diagnostic_conf {error:boolean,warning:boolean,info:boolean,only_closest:boolean}
---@return string?
function M.diagnostic_text(buf, win, range, diagnostic_conf)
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

  local lnum
  if not range and diagnostic_conf.only_closest then
    if not win then
      return nil
    end
    local cursor = vim.api.nvim_win_get_cursor(win)
    ---@cast cursor [integer, integer]
    lnum = cursor[1] - 1
  end

  local lines = {}
  ---@type table<integer,string>
  local names = { 'ERROR', 'WARNING', 'INFO', 'HINT' }
  for _, diag in ipairs(vim.diagnostic.get(buf, { severity = severity_levels, lnum = lnum })) do
    local line = diag.lnum + 1
    if not range or (line >= range.start and line <= range.stop) then
      local msg = vim.trim((diag.message:gsub('%s+', ' ')))
      local severity = diag.severity --[[@as integer]]
      lines[#lines + 1] = ('  Line %d, Col %d [%s]: %s'):format(line, diag.col + 1, names[severity], msg)
    end
  end
  if #lines > 0 then
    return '[DIAGNOSTICS]:\n' .. table.concat(lines, '\n')
  end
end

---@param buf integer
---@param context_config? OpencodeContextConfig
---@return table|nil
function M.get_current_file(buf, context_config)
  if not M.is_context_enabled('current_file', context_config) then
    return nil
  end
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
---@return string?
function M.staged_diff(directory)
  -- Optional context must not prevent sending from non-repositories or after Git failures.
  local ok, output = pcall(function()
    local command = { 'git', 'diff', '--cached', '--minimal', '--no-ext-diff', '--no-textconv' }
    return Promise.system(command, { cwd = directory }):await()
  end)
  if not ok or output.stdout == '' then
    return nil
  end
  return output.stdout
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
