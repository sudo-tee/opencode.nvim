local M = {}

local state = require('opencode.state')
local config = require('opencode.config')
local window_options = require('opencode.ui.window_options')
local float_layout = require('opencode.ui.float_layout')

-- Track hidden state
M._hidden = false
-- Flag to prevent WinClosed autocmd from closing all windows during toggle
M._toggling = false
M._resize_scheduled = false

-- Cache namespace ID to avoid repeated creation
local placeholder_ns = vim.api.nvim_create_namespace('input_placeholder')

local function get_content_height(windows)
  local line_count = vim.api.nvim_buf_line_count(windows.input_buf)
  if line_count <= 0 then
    return 1
  end
  if config.ui.input.text.wrap then
    local ok, result = pcall(vim.api.nvim_win_text_height, windows.input_win, {
      start_row = 0,
      end_row = math.max(0, line_count - 1),
    })
    if ok and result and result.all then
      return result.all
    end
  end

  return line_count
end

local function get_winbar_height(windows)
  local ok, winbar = pcall(vim.api.nvim_get_option_value, 'winbar', { win = windows.input_win })
  if ok and type(winbar) == 'string' and winbar ~= '' then
    return 1
  end

  return 0
end

local dynamic_height_enabled = config.ui.input.min_height ~= config.ui.input.max_height

---@return integer
local function calculate_height(windows)
  local total_height = vim.api.nvim_get_option_value('lines', {})
  if not dynamic_height_enabled then
    return math.floor(total_height * config.ui.input.min_height)
  end
  local min_height = math.max(1, math.floor(total_height * config.ui.input.min_height))
  local max_height = math.max(min_height, math.floor(total_height * config.ui.input.max_height))
  local content_height = get_content_height(windows) + get_winbar_height(windows)
  return math.min(max_height, math.max(min_height, content_height))
end

local function apply_dimensions(windows, height)
  if windows.position == 'current' then
    pcall(vim.api.nvim_win_set_height, windows.input_win, height)
    return
  end

  pcall(vim.api.nvim_win_set_config, windows.input_win, { height = height })
end

function M.create_buf()
  local input_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value('filetype', 'opencode', { buf = input_buf })

  local buffixwin = require('opencode.ui.buf_fix_win')
  buffixwin.fix_to_win(input_buf, function()
    return state.windows and state.windows.input_win
  end)

  return input_buf
end

function M._build_input_win_config()
  return {
    relative = 'editor',
    width = config.ui.window_width or 80,
    height = 3,
    col = 2,
    style = 'minimal',
    zindex = 41,
  } --[[@as vim.api.keyset.win_config]]
end

function M.create_window(windows)
  if windows.position == 'float' then
    local _, input_config = float_layout.window_configs(windows, true)
    windows.input_win = float_layout.open_win(windows.input_buf, true, input_config)
    return
  end

  windows.input_win = vim.api.nvim_open_win(windows.input_buf, true, M._build_input_win_config())
end

---@return_cast windows { input_win: integer, input_buf: integer }
function M.mounted(windows)
  windows = windows or state.windows
  if
    not windows
    or not windows.input_buf
    or not windows.input_win
    or not vim.api.nvim_win_is_valid(windows.input_win)
  then
    return false
  end

  return true
end

function M.close()
  if not M.mounted() then
    return
  end
  ---@cast state.windows { input_win: integer, input_buf: integer }

  require('opencode.ui.output_window').restore_winfix_options(state.windows.input_win)
  pcall(vim.api.nvim_win_close, state.windows.input_win, true)
  pcall(vim.api.nvim_buf_delete, state.windows.input_buf, { force = true })
end

---@return string|nil # Input content, or nil when the input window is not mounted
---@return fun(bound_id?:string)? restore_unsent
function M.take_input()
  local windows = state.windows
  if not windows or not M.mounted(windows) then
    return nil
  end
  ---@cast windows { input_buf: integer }

  local buf = windows.input_buf
  local tab_id = state.active_session_tab
  local session_id = state.active_session and state.active_session.id
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  vim.api.nvim_exec_autocmds('TextChanged', {
    buffer = buf,
    modeline = false,
  })
  local function restore_unsent(bound_id)
    local active = tab_id == state.active_session_tab
    local owner = active and state or (tab_id and state.session_tabs.get(tab_id))
    local buffers = owner and (owner.windows or owner._hidden_buffers)
    if
      not owner
      or not buffers
      or buffers.input_buf ~= buf
      or (owner.active_session and owner.active_session.id) ~= (session_id or bound_id)
      or state.ui.get_buffer_changedtick(buf) ~= tick
    then
      require('opencode.log').notify('Input not sent; could not restore the original draft.', vim.log.levels.WARN)
      return
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    if active then
      state.ui.set_input_content(lines)
    else
      owner.input_content = lines
    end
  end
  return table.concat(lines, '\n'), restore_unsent
end

M._append_to_input = function(text)
  if M.is_hidden() then
    M._show()
  end

  if not M.mounted() then
    return
  end
  ---@cast state.windows -nil

  local current_lines = vim.api.nvim_buf_get_lines(state.windows.input_buf, 0, -1, false)
  local new_lines = vim.split(text, '\n')

  if #current_lines == 1 and current_lines[1] == '' then
    vim.api.nvim_buf_set_lines(state.windows.input_buf, 0, -1, false, new_lines)
  else
    vim.api.nvim_buf_set_lines(state.windows.input_buf, -1, -1, false, { '', '---', '' })
    vim.api.nvim_buf_set_lines(state.windows.input_buf, -1, -1, false, new_lines)
  end

  M.refresh_placeholder(state.windows)
  require('opencode.ui.mention').highlight_all_mentions(state.windows.input_buf)

  local line_count = vim.api.nvim_buf_line_count(state.windows.input_buf)
  vim.api.nvim_win_set_cursor(state.windows.input_win, { line_count, 0 })
end

---@param mention string
function M.append_mention(mention)
  -- Review lives in another tab; update the draft without opening or focusing the panel.
  local windows = state.windows
  local input_buf = windows and windows.input_buf
  local lines = vim.deepcopy(state.input_content)
  ---@cast lines string[]
  if input_buf and vim.api.nvim_buf_is_valid(input_buf) then
    lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)
  end
  if #lines == 0 then
    lines[1] = ''
  end

  if table.concat(lines, '\n'):find(mention, 1, true) then
    return
  end

  local row = #lines
  local line = lines[row]
  ---@cast line string
  local separator = line ~= '' and not line:match('%s$') and ' ' or ''
  lines[row] = line .. separator .. mention .. ' '

  if input_buf and vim.api.nvim_buf_is_valid(input_buf) then
    vim.api.nvim_buf_set_lines(input_buf, row - 1, row, false, { lines[row] })
    M.refresh_placeholder(windows, lines)
    M.schedule_resize(windows)
    require('opencode.ui.mention').highlight_all_mentions(input_buf)
  end

  state.ui.set_input_content(lines)
  local cursor = { row, #lines[row] }
  state.ui.set_cursor_position('input', cursor)
  if windows and windows.input_win and vim.api.nvim_win_is_valid(windows.input_win) then
    pcall(vim.api.nvim_win_set_cursor, windows.input_win, cursor)
  end
end

---@param input_win integer
function M.apply_win_options(input_win)
  if config.ui.input.text.wrap then
    window_options.set_window_option('wrap', true, input_win)
    window_options.set_window_option('linebreak', true, input_win)
  end

  window_options.set_window_option('winhighlight', config.ui.window_highlight, input_win)
  window_options.set_window_option('statuscolumn', '', input_win)
  window_options.set_window_option('colorcolumn', '', input_win)

  -- Apply user-configurable window options
  local win_opts = config.ui.input.win_options or {}
  for opt, value in pairs(win_opts) do
    pcall(window_options.set_window_option, opt, value, input_win)
  end

  window_options.set_window_option('winfixwidth', true, input_win)
end

function M.setup(windows)
  window_options.set_buffer_option('filetype', 'opencode', windows.input_buf)
  window_options.set_buffer_option('buftype', 'nofile', windows.input_buf)
  window_options.set_buffer_option('bufhidden', 'hide', windows.input_buf)
  window_options.set_buffer_option('buflisted', false, windows.input_buf)
  window_options.set_buffer_option('swapfile', false, windows.input_buf)

  M.apply_win_options(windows.input_win)

  if windows.position ~= 'current' then
    require('opencode.ui.win_fix_buf').fix_to_buf(windows.input_win, windows.input_buf, {
      get_target_win = function()
        return state.last_code_win_before_opencode
      end,
      can_target_win = function(win)
        return win ~= windows.tab_strip_win and win ~= windows.footer_win
      end,
      split_side = windows.position == 'left' and 'right' or 'left',
      on_restore = function(win)
        M.apply_win_options(win)
      end,
    })
  end

  M.update_dimensions(windows)
  M.refresh_placeholder(windows)
  M.recover_input(windows)

  require('opencode.ui.context_bar').render(windows)
end

function M.update_dimensions(windows)
  if not M.mounted(windows) then
    return
  end

  if windows.position == 'float' then
    float_layout.update(windows, true)
    return
  end

  local height = calculate_height(windows)
  apply_dimensions(windows, height)
end

function M.schedule_resize(windows)
  if not dynamic_height_enabled then
    return
  end
  windows = windows or state.windows
  if not M.mounted(windows) or M._resize_scheduled then
    return
  end

  M._resize_scheduled = true
  vim.defer_fn(function()
    M._resize_scheduled = false
    if M.mounted(windows) then
      M.update_dimensions(windows)
    end
  end, math.floor(1000 / 60)) -- throttle to 60 FPS
end

function M.refresh_placeholder(windows, input_lines)
  if not M.mounted(windows) then
    return
  end

  if not input_lines then
    input_lines = vim.api.nvim_buf_get_lines(windows.input_buf, 0, -1, false)
  end
  if #input_lines == 1 and input_lines[1] == '' then
    local ns_id = placeholder_ns
    local win_width = vim.api.nvim_win_get_width(windows.input_win)
    local padding = string.rep(' ', win_width)
    local slash_key = config.get_key_for_function('input_window', 'slash_commands')
    local mention_key = config.get_key_for_function('input_window', 'mention')
    local mention_file_key = config.get_key_for_function('input_window', 'mention_file')
    local context_key = config.get_key_for_function('input_window', 'context_items')

    local virt_text = {
      { 'Type your prompt here... ', 'OpencodeHint' },
      { '!', 'OpencodeInputLegend' },
      { ' shell ', 'OpencodeHint' },
    }
    if slash_key then
      table.insert(virt_text, { slash_key, 'OpencodeInputLegend' })
      table.insert(virt_text, { ' commands ', 'OpencodeHint' })
    end
    if mention_key then
      table.insert(virt_text, { mention_key, 'OpencodeInputLegend' })
      table.insert(virt_text, { ' mentions ', 'OpencodeHint' })
    end
    if mention_file_key then
      table.insert(virt_text, { mention_file_key, 'OpencodeInputLegend' })
      table.insert(virt_text, { ' files ', 'OpencodeHint' })
    end
    if context_key then
      table.insert(virt_text, { context_key, 'OpencodeInputLegend' })
      table.insert(virt_text, { ' context', 'OpencodeHint' })
    end
    table.insert(virt_text, { padding, 'OpencodeHint' })
    vim.api.nvim_buf_set_extmark(windows.input_buf, ns_id, 0, 0, {
      virt_text = virt_text,
      virt_text_pos = 'overlay',
    })
  else
    vim.api.nvim_buf_clear_namespace(windows.input_buf, placeholder_ns, 0, -1)
  end
end

function M.clear_placeholder(windows)
  if not windows or not windows.input_buf then
    return
  end
  vim.api.nvim_buf_clear_namespace(windows.input_buf, placeholder_ns, 0, -1)
end

function M.recover_input(windows)
  M.set_content(state.input_content, windows)
  require('opencode.ui.mention').highlight_all_mentions(windows.input_buf)
  M.update_dimensions(windows)
end

function M.focus_input()
  if M.is_hidden() then
    M._show()
    return
  end

  if not M.mounted() then
    return
  end
  ---@cast state.windows { input_win: integer, input_buf: integer }

  vim.api.nvim_set_current_win(state.windows.input_win)

  local lines = vim.api.nvim_buf_get_lines(state.windows.input_buf, 0, -1, false)
  if #lines == 1 and lines[1] == '' then
    require('opencode.ui.input_window').refresh_placeholder(state.windows)
  else
    require('opencode.ui.input_window').clear_placeholder(state.windows)
  end
end

function M.set_content(text, windows)
  windows = windows or state.windows
  if not windows or not windows.input_buf then
    return
  end

  local lines = type(text) == 'table' and text or vim.split(tostring(text), '\n')
  local has_content = #lines > 1 or (lines[1] and lines[1] ~= '')

  if has_content and M.is_hidden() then
    M._show()
    windows = state.windows
  end

  if not M.mounted(windows) then
    return
  end
  ---@cast windows { input_win: integer, input_buf: integer }

  vim.api.nvim_buf_set_lines(windows.input_buf, 0, -1, false, lines)
end

---@param entry table|nil
---@return { lines: string[], mention_paths: string[] }|nil
function M.build_prompt_from_message(entry)
  if not entry or type(entry.content) ~= 'table' then
    return nil
  end

  local lines = {}
  local mention_paths = {}

  for _, part in ipairs(entry.content) do
    if type(part) == 'table' then
      if part.kind == 'text' then
        if not part.synthetic and not part.ignored and type(part.text) == 'string' and part.text ~= '' then
          for _, sub in ipairs(vim.split(part.text, '\n', { plain = true })) do
            lines[#lines + 1] = sub
          end
        end
      elseif part.kind == 'file' then
        local name = part.name or (part.source and part.source.path)
        if type(name) == 'string' and name ~= '' then
          lines[#lines + 1] = '@' .. name .. ' '
          table.insert(mention_paths, name)
        end
      elseif part.kind == 'agent' then
        local name = part.name
        if type(name) == 'string' and name ~= '' then
          lines[#lines + 1] = '@' .. name .. ' '
          table.insert(mention_paths, name)
        end
      end
    end
  end

  if #lines == 0 then
    return nil
  end

  return { lines = lines, mention_paths = mention_paths }
end

---@param entry table|nil
---@return boolean
function M.refill_prompt_from_message(entry)
  local prompt = M.build_prompt_from_message(entry)
  if not prompt then
    return false
  end
  if not M.mounted() then
    return false
  end
  ---@cast state.windows { input_win: integer, input_buf: integer }

  M.set_content(prompt.lines)
  require('opencode.ui.mention').restore_mentions(state.windows.input_buf)

  -- nvim_win_set_cursor clamps col to the line's last byte, which is the
  -- canonical end-of-line position both for 'a' (append) and 'i' (insert).
  pcall(vim.api.nvim_win_set_cursor, state.windows.input_win, {
    math.max(#prompt.lines, 1),
    #(prompt.lines[#prompt.lines] or ''),
  })

  return true
end

function M.set_current_line(text, windows)
  windows = windows or state.windows
  if not M.mounted(windows) then
    return
  end

  vim.api.nvim_set_current_line(text)
end

function M.remove_mention(mention_name, windows)
  windows = windows or state.windows
  if not M.mounted(windows) then
    return
  end
  ---@cast windows { input_buf: integer }

  local lines = vim.api.nvim_buf_get_lines(windows.input_buf, 0, -1, false)
  for i, line in ipairs(lines) do
    local mention_key = config.get_key_for_function('input_window', 'mention')
    local pattern = vim.pesc(mention_key .. mention_name)
    local updated_line = line:gsub(pattern, '')
    if updated_line ~= line then
      lines[i] = updated_line
    end
  end

  vim.api.nvim_buf_set_lines(windows.input_buf, 0, -1, false, lines)
  require('opencode.ui.mention').highlight_all_mentions(windows.input_buf)
end

function M.is_empty()
  if not M.mounted() then
    return true
  end
  ---@cast state.windows { input_buf: integer }

  local lines = vim.api.nvim_buf_get_lines(state.windows.input_buf, 0, -1, false)
  return #lines == 0 or (#lines == 1 and lines[1] == '')
end

---Toggle the input window visibility (hide/show)
---When hidden, the input window is closed entirely
---When shown, the input window is recreated
function M.toggle()
  local windows = state.windows
  if not windows then
    return
  end

  if M.is_hidden() then
    M._show()
  else
    M._hide()
  end
end

---Hide the input window by closing it
function M._hide()
  local windows = state.windows
  if not M.mounted(windows) then
    return
  end

  local output_window = require('opencode.ui.output_window')
  local output_win = windows.output_win
  local was_at_bottom = output_window.is_at_bottom(output_win)
  local current_win = vim.api.nvim_get_current_win()
  local was_focused = current_win == windows.input_win or current_win == output_win

  M._hidden = true
  M._toggling = true

  local pos = state.ui.get_window_cursor(windows.input_win)
  if pos then
    state.ui.set_cursor_position('input', pos)
  end

  output_window.restore_winfix_options(windows.input_win)
  pcall(vim.api.nvim_win_close, windows.input_win, false)
  windows.input_win = nil

  require('opencode.ui.footer').set_visible(false)

  if windows.position == 'float' then
    float_layout.update(windows, false)
  end

  vim.schedule(function()
    M._toggling = false
  end)

  if was_focused then
    output_window.focus_output(true)
  end

  if was_at_bottom and output_win then
    -- The output window grew and Neovim may have lowered its topline; that is
    -- not user navigation, so rebaseline before the next flush inspects it.
    output_window.record_view_baseline(output_win)
    vim.schedule(function()
      require('opencode.ui.renderer').scroll_to_bottom(true)
    end)
  end
end

---Show the input window by recreating it
function M._show()
  if state.active_session and state.active_session.parentID and config.child_readonly then
    return
  end

  local windows = state.windows
  if not windows or not windows.input_buf or not windows.output_win then
    return
  end

  -- Don't recreate if already visible
  if windows.input_win and vim.api.nvim_win_is_valid(windows.input_win) then
    M._hidden = false
    return
  end

  local output_window = require('opencode.ui.output_window')
  local was_at_bottom = output_window.is_at_bottom(windows.output_win)

  local output_win = windows.output_win
  if not vim.api.nvim_win_is_valid(output_win) then
    return
  end

  if windows.position == 'float' then
    local output_config, input_config = float_layout.window_configs(windows, true)
    pcall(vim.api.nvim_win_set_config, output_win, output_config)
    windows.input_win = float_layout.open_win(windows.input_buf, true, input_config)
    M.setup(windows)
    M._hidden = false
    M.focus_input()
    require('opencode.ui.footer').set_visible(true)

    if was_at_bottom then
      vim.schedule(function()
        require('opencode.ui.renderer').scroll_to_bottom(true)
      end)
    end
    return
  end

  vim.api.nvim_set_current_win(output_win)

  local input_position = config.ui.input_position or 'bottom'
  vim.cmd((input_position == 'top' and 'aboveleft' or 'belowright') .. ' split')
  local input_win = vim.api.nvim_get_current_win()

  vim.api.nvim_win_set_buf(input_win, windows.input_buf)
  windows.input_win = input_win

  -- Re-apply window settings
  M.setup(windows)

  M._hidden = false

  -- Focus the input window
  M.focus_input()
  require('opencode.ui.footer').set_visible(true)

  if was_at_bottom then
    vim.schedule(function()
      require('opencode.ui.renderer').scroll_to_bottom(true)
    end)
  end
end

---Check if the input window is currently hidden
---@return boolean
function M.is_hidden()
  local windows = state.windows
  if windows and windows.input_buf then
    return not windows.input_win or not vim.api.nvim_win_is_valid(windows.input_win)
  end
  return M._hidden
end

return M
