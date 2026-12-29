local util = require('opencode.util')
local config = require('opencode.config')
local state = require('opencode.state')
local Promise = require('opencode.promise')

local ChatContext = require('opencode.context.chat_context')
local QuickChatContext = require('opencode.context.quick_chat_context')
local BaseContext = require('opencode.context.base_context')

local M = {}

---@type table<OpencodeToggleableContextKey, boolean>
local toggleable_context_keys = {
  current_file = true,
  selection = true,
  review_comments = true,
  diagnostics = true,
  cursor_data = true,
  buffer = true,
  git_diff = true,
}

---@param context_key OpencodeToggleableContextKey
---@return table
local function ensure_context_state(context_key)
  local defaults = vim.tbl_get(config, 'context', context_key) or {}
  return state.context.update_current_context_config(function(current_config)
    current_config[context_key] = vim.tbl_deep_extend('force', {}, defaults, current_config[context_key] or {})
  end)[context_key]
end

M.ChatContext = ChatContext
M.QuickChatContext = QuickChatContext

-- Provide access to the context state
function M.get_context()
  return ChatContext.context
end

---Submissions pass their frozen candidates; panel checks use the displayed context.
---@param candidates? {path:string}[]
---@return boolean allowed
---@return string? reason
function M.check_prompt_guard(candidates)
  if not config.prompt_guard then
    return true
  end
  local files = candidates or ChatContext.file_candidates(M.get_context())
  return util.check_prompt_allowed(
    config.prompt_guard,
    vim.tbl_map(function(file)
      return file.path
    end, files)
  )
end

---@return OpencodeContext
function M.snapshot()
  return vim.deepcopy(ChatContext.context)
end

---@param snapshot OpencodeContext|nil
function M.restore(snapshot)
  ChatContext.context = vim.deepcopy(snapshot or {
    mentioned_files = {},
    selections = {},
    review_comments = {},
    mentioned_subagents = {},
    current_file = nil,
    cursor_data = nil,
    linter_errors = nil,
  })
  state.context.set_context_updated_at(vim.uv.now())
end

--- Formats context for main chat interface (new simplified API)
---@param prompt string The user's instruction/prompt
---@param context_config? OpencodeContextConfig Optional context config
---@param opts? { range?: { start: integer, stop: integer } }
---@return table result { parts: table[] }
M.format_chat_message = function(prompt, context_config, opts)
  opts = opts or {}
  opts.context_config = context_config
  return ChatContext.format_message(prompt, opts)
end

--- Formats context for quick chat interface (new simplified API)
---@param prompt string The user's instruction/prompt
---@param context_config? OpencodeContextConfig Optional context config
---@param opts? { range?: { start: integer, stop: integer } }
---@return table result { text: string, parts: table[] }
M.format_quick_chat_message = function(prompt, context_config, opts)
  opts = opts or {}
  opts.context_config = context_config
  return QuickChatContext.format_message(prompt, opts)
end

function M.get_current_buf()
  return BaseContext.get_current_buf()
end

function M.is_context_enabled(context_key, context_config)
  return BaseContext.is_context_enabled(context_key, context_config)
end

---@param context_key OpencodeToggleableContextKey
---@param enabled boolean
---@return boolean|nil enabled
function M.set_context(context_key, enabled)
  if not toggleable_context_keys[context_key] then
    return nil
  end

  local context_state = ensure_context_state(context_key)
  context_state.enabled = enabled

  M.load()

  return enabled
end

---@param context_key OpencodeToggleableContextKey
---@return boolean|nil enabled
function M.toggle_context(context_key)
  if not toggleable_context_keys[context_key] then
    return nil
  end

  local enabled = not M.is_context_enabled(context_key)
  return M.set_context(context_key, enabled)
end

function M.get_diagnostics(buf, context_config, range)
  return BaseContext.get_diagnostics(buf, context_config, range)
end

function M.get_current_file(buf, context_config)
  return BaseContext.get_current_file(buf, context_config)
end

function M.get_current_cursor_data(buf, win, context_config)
  return BaseContext.get_current_cursor_data(buf, win, context_config)
end

function M.get_current_selection(context_config)
  return BaseContext.get_current_selection(context_config)
end

function M.new_selection(file, content, lines)
  return BaseContext.new_selection(file, content, lines)
end

-- Delegate global state management to ChatContext
function M.add_selection(selection)
  ChatContext.add_selection(selection)
end

function M.remove_selection(selection)
  ChatContext.remove_selection(selection)
end

function M.clear_selections()
  ChatContext.clear_selections()
end

M.add_review_comment = ChatContext.add_review_comment
M.update_review_comment = ChatContext.update_review_comment
M.remove_review_comment = ChatContext.remove_review_comment
M.clear_review_comments = ChatContext.clear_review_comments
M.get_review_comments = ChatContext.get_review_comments
M.has_review_comment_for_file = ChatContext.has_review_comment_for_file
M.review_comment_reference = ChatContext.review_comment_reference

--- Captures the current visual selection and adds it to the context.
--- This can be called from any buffer at any time, even when the panel is already open.
--- Selections persist across file switches and accumulate across buffers.
---@param range? OpencodeSelectionRange
---@return boolean success Whether a selection was successfully added
function M.add_visual_selection(range)
  if not M.is_context_enabled('selection') then
    vim.notify('Selection context is disabled. Enable it to add visual selections.', vim.log.levels.WARN)
    return false
  end

  local buf = vim.api.nvim_get_current_buf()

  if not util.is_buf_a_file(buf) then
    vim.notify('Cannot add selection: not a file buffer', vim.log.levels.WARN)
    return false
  end

  local current_selection = BaseContext.get_current_selection(nil, range, true)
  if not current_selection then
    vim.notify('No visual selection found', vim.log.levels.WARN)
    return false
  end

  local file = BaseContext.get_current_file_for_selection(buf)
  if not file then
    vim.notify('Cannot determine file for selection', vim.log.levels.WARN)
    return false
  end

  local selection = BaseContext.new_selection(file, current_selection.text, current_selection.lines)
  M.add_selection(selection)

  vim.notify(
    string.format('Selection added from %s (lines %s)', file.name, current_selection.lines),
    vim.log.levels.INFO
  )

  return true
end

--- Captures the current visual selection and returns the text to be inserted inline
--- into the opencode input buffer, in the form:
---
---   **`path/to/file`**
---
---   ```<filetype>
---   <selected text>
---   ```
---
---@param range? OpencodeSelectionRange
---@return string|nil text The formatted text to insert, or nil on failure
function M.build_inline_selection_text(range)
  local buf = vim.api.nvim_get_current_buf()

  local current_selection = BaseContext.get_current_selection(nil, range, true)
  if not current_selection then
    vim.notify('No visual selection found', vim.log.levels.WARN)
    return nil
  end

  local file = BaseContext.get_current_file_for_selection(buf)

  local n = 3
  current_selection.text:gsub('(`+)', function(run)
    n = math.max(n, #run + 1)
  end)

  local fence = string.rep('`', n)
  local filetype = vim.bo[buf].filetype or ''
  local code = current_selection.text:gsub('^%s+\r?\n', ''):gsub('%s+$', '')
  local text ---@type string
  if file then
    text = string.format('**`%s`**\n\n%s%s\n%s\n%s', file.path, fence, filetype, code, fence)
  else
    text = string.format('%s%s\n%s\n%s', fence, filetype, code, fence)
  end

  return text
end

function M.add_file(file)
  local is_file = vim.fn.filereadable(file) == 1
  local is_dir = vim.fn.isdirectory(file) == 1
  if not is_file and not is_dir then
    vim.notify('File not added to context. Could not read.')
    return
  end

  if not util.is_path_in_cwd(file) and not util.is_temp_path(file, 'pasted_image') then
    vim.notify('File not added to context. Must be inside current working directory.')
    return
  end

  file = vim.fn.fnamemodify(file, ':p')
  ChatContext.add_file(file)
end

function M.remove_file(file)
  file = vim.fn.fnamemodify(file, ':p')
  ChatContext.remove_file(file)
end

function M.clear_files()
  ChatContext.clear_files()
end

function M.add_subagent(subagent)
  ChatContext.add_subagent(subagent)
end

function M.remove_subagent(subagent)
  ChatContext.remove_subagent(subagent)
end

function M.clear_subagents()
  ChatContext.clear_subagents()
end

function M.unload_attachments()
  ChatContext.unload_attachments()
end

---@param sent OpencodeContext
---@param target? OpencodeContext
function M.consume_attachments(sent, target)
  ChatContext.consume_attachments(sent, target)
end

function M.load()
  ChatContext.load()
end

-- Context creation with delta logic (delegates to ChatContext)
---@param payloads OpencodeAutomaticContextPayload[]
---@param previous_context? OpencodeContext
---@param submission_context? OpencodeContext
---@return table[]
function M.delta_context(payloads, previous_context, submission_context)
  return ChatContext.delta_context(payloads, previous_context, submission_context)
end

---@param prompt string
---@param opts? OpencodeContextConfig|nil
---@param tracking? { previous_context?: OpencodeContext, submission_context?: OpencodeContext }
---@return table
M.format_message = Promise.async(function(prompt, opts, tracking)
  tracking = tracking or {}
  return ChatContext.format_message(prompt, {
    context_config = opts,
    previous_context = tracking.previous_context,
    submission_context = tracking.submission_context,
  }):await()
end)

---@param text string
---@param context_type string|nil
function M.decode_json_context(text, context_type)
  local ok, result = pcall(vim.json.decode, text)
  if not ok or (context_type and result.context_type ~= context_type) then
    return nil
  end
  return result
end

---Extract context from a user Entry.
---@param message { content: table[] }
---@return { prompt: string|nil, selected_text: string|nil, current_file: string|nil, mentioned_files: string[]|nil}
function M.extract_from_opencode_message(message)
  local ctx = { prompt = nil, selected_text = nil, current_file = nil }

  local handlers = {
    text = function(part)
      if not part.synthetic then
        ctx.prompt = ctx.prompt or part.text or ''
      end
    end,
    editor_context = function(part)
      if part.source and part.source.kind == 'selection' then
        ctx.selected_text = ctx.selected_text or part.text
      end
    end,
    file = function(part)
      ctx.current_file = ctx.current_file or (part.source and part.source.path) or part.name
    end,
  }

  for _, part in ipairs(message and message.content or {}) do
    local handler = handlers[part.kind]
    if handler then
      handler(part)
    end

    if ctx.prompt and ctx.selected_text and ctx.current_file then
      break
    end
  end

  return ctx
end

function M.extract_from_message_legacy(text)
  local current_file = M.extract_legacy_tag('current-file', text)
  local context = {
    prompt = M.extract_legacy_tag('user-query', text) or text,
    selected_text = M.extract_legacy_tag('manually-added-selection', text),
    current_file = current_file and current_file:match('Path: (.+)') or nil,
  }
  return context
end

function M.extract_legacy_tag(tag, text)
  local start_tag = '<' .. tag .. '>'
  local end_tag = '</' .. tag .. '>'

  local pattern = vim.pesc(start_tag) .. '(.-)' .. vim.pesc(end_tag)
  local content = text:match(pattern)

  if content then
    return vim.trim(content)
  end

  -- Fallback to the original method if pattern matching fails
  local query_start = text:find(start_tag)
  local query_end = text:find(end_tag)

  if query_start and query_end then
    local query_content = text:sub(query_start + #start_tag, query_end - 1)
    return vim.trim(query_content)
  end

  return nil
end

function M.setup()
  local debounced_load = util.debounce(function()
    M.load()
  end, 200)

  state.store.subscribe({ 'current_code_buf', 'current_context_config' }, function()
    debounced_load()
  end)
  state.store.subscribe('is_opencode_focused', function(_, focused)
    if focused then
      return
    end
    debounced_load()
  end)

  local augroup = vim.api.nvim_create_augroup('OpenCodeContext', { clear = true })
  vim.api.nvim_create_autocmd('BufWritePost', {
    pattern = '*',
    group = augroup,
    callback = function(args)
      local buf = args.buf
      local curr_buf = state.current_code_buf or vim.api.nvim_get_current_buf()
      if buf == curr_buf and util.is_buf_a_file(buf) then
        debounced_load()
      end
    end,
  })

  vim.api.nvim_create_autocmd('DiagnosticChanged', {
    pattern = '*',
    group = augroup,
    callback = function(args)
      local buf = args.buf
      local curr_buf = state.current_code_buf or vim.api.nvim_get_current_buf()
      if buf == curr_buf and util.is_buf_a_file(buf) and M.is_context_enabled('diagnostics') then
        debounced_load()
      end
    end,
  })
end

return M
