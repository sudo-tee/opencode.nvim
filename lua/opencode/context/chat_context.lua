local base_context = require('opencode.context.base_context')
local util = require('opencode.util')
local state = require('opencode.state')
local Promise = require('opencode.promise')

local M = {}

---@type OpencodeContext
M.context = {
  mentioned_files = {},
  selections = {},
  review_comments = {},
  mentioned_subagents = {},
  current_file = nil,
  cursor_data = nil,
  linter_errors = nil,
}

local cleared_selections = {}
local cleared_selections_context = nil
local set_file_sent_timestamps
local next_review_id = 0
local review_comments_intro = 'Review comments on a session diff snapshot. '
  .. 'Locate the code by content, not by line number, and check code that changed since before acting.'

---@param comment OpencodeContextReviewComment
---@return OpencodeContextReviewComment
function M.add_review_comment(comment)
  next_review_id = next_review_id + 1
  comment.id = next_review_id
  local comments = M.context.review_comments or {}
  for _, existing in ipairs(comments) do
    if
      existing.file == comment.file
      and existing.side == comment.side
      and existing.start_line == comment.start_line
      and existing.end_line == comment.end_line
      and existing.session_id == comment.session_id
      and existing.from == comment.from
      and existing.to == comment.to
    then
      existing.comment = comment.comment
      state.context.set_context_updated_at(vim.uv.now())
      return existing
    end
  end
  comments[#comments + 1] = comment
  M.context.review_comments = comments
  state.context.set_context_updated_at(vim.uv.now())
  -- Resolve file drift after the editor has returned to its event loop.
  vim.defer_fn(function()
    for _, stored in ipairs(M.get_review_comments()) do
      if stored == comment then
        comment.resolution = require('opencode.review_anchor').current(comment)
        state.context.set_context_updated_at(vim.uv.now())
        return
      end
    end
  end, 25)
  return comment
end

function M.get_review_comments(file)
  local comments = M.context.review_comments or {}
  if not file then
    return comments
  end
  return vim.tbl_filter(function(comment)
    return comment.file == file
  end, comments)
end

---@param path string
---@return boolean
function M.has_review_comment_for_file(path)
  local current_session_id = state.active_session and state.active_session.id
  local current_path = vim.fn.resolve(vim.fn.fnamemodify(path, ':p'))
  for _, comment in ipairs(M.get_review_comments()) do
    if
      (not current_session_id or comment.session_id == current_session_id)
      and vim.fn.resolve(vim.fn.fnamemodify(comment.file, ':p')) == current_path
    then
      return true
    end
  end
  return false
end

function M.update_review_comment(id, text)
  for _, comment in ipairs(M.get_review_comments()) do
    if comment.id == id then
      comment.comment = text
      state.context.set_context_updated_at(vim.uv.now())
      return
    end
  end
end

function M.remove_review_comment(id)
  for index, comment in ipairs(M.get_review_comments()) do
    if comment.id == id then
      table.remove(M.context.review_comments, index)
      state.context.set_context_updated_at(vim.uv.now())
      return
    end
  end
end

function M.clear_review_comments()
  M.context.review_comments = {}
  state.context.set_context_updated_at(vim.uv.now())
end

---@param comment_id integer
---@return string
function M.review_comment_reference(comment_id)
  return ('@review-comment-%d'):format(comment_id)
end

---@param prompt string
---@param reference string
---@return boolean
local function prompt_has_reference(prompt, reference)
  local search_from = 1
  while true do
    local start_pos, end_pos = prompt:find(reference, search_from, true)
    if not start_pos then
      return false
    end
    ---@cast end_pos integer

    local preceding = start_pos > 1 and prompt:sub(start_pos - 1, start_pos - 1) or ''
    local following = prompt:sub(end_pos + 1, end_pos + 1)
    if not preceding:match('[%w_%-]') and not following:match('[%w_%-]') then
      return true
    end
    search_from = start_pos + 1
  end
end

---@param comment OpencodeContextReviewComment
---@param resolution OpencodeReviewCommentResolution
---@param file_label string
---@return string
local function format_review_comment(comment, resolution, file_label)
  local language = util.get_markdown_language(comment.file)
  local sections = {
    ('**%s** `%s` lines %d-%d (%s)'):format(
      M.review_comment_reference(comment.id),
      file_label,
      comment.start_line,
      comment.end_line,
      comment.side
    ),
    comment.comment,
    util.fence_code(comment.code, language),
  }
  local first, last, current_code = resolution.start_line, resolution.end_line, resolution.current_code
  if resolution.status == 'missing_file' then
    sections[#sections + 1] = 'The file could not be read.'
  elseif resolution.status == 'moved' then
    sections[#sections + 1] = ('This code is now at lines %d-%d.'):format(first, last)
  elseif resolution.status == 'modified' and current_code ~= '' then
    sections[#sections + 1] = ('The file now has this instead, at lines %d-%d:'):format(first, last)
    sections[#sections + 1] = util.fence_code(assert(current_code), language)
  elseif resolution.status == 'modified' then
    sections[#sections + 1] = ('This code is no longer in the file. It was before line %d.'):format(first)
  elseif resolution.status == 'removed' then
    sections[#sections + 1] = 'This code is no longer in the file.'
  end
  return table.concat(sections, '\n\n')
end

---@param path string
---@return table
local function capture_file(path)
  local rel_path = vim.fn.fnamemodify(path, ':~:.')
  local filename = vim.fn.fnamemodify(path, ':t')
  if filename:match('^pasted_image_') then
    rel_path = filename
  end
  local ext = vim.fn.fnamemodify(path, ':e'):lower()
  local mime_type = 'text/plain'
  if ext == 'png' then
    mime_type = 'image/png'
  elseif ext == 'jpg' or ext == 'jpeg' then
    mime_type = 'image/jpeg'
  elseif ext == 'gif' then
    mime_type = 'image/gif'
  elseif ext == 'webp' then
    mime_type = 'image/webp'
  elseif ext == 'mp4' then
    mime_type = 'video/mp4'
  end

  return {
    name = rel_path,
    media_type = mime_type,
    server_uri = vim.uri_from_fname(util.apply_path_map(path)),
  }
end

---@param selection OpencodeContextSelection
---@return table
local function capture_selection(selection)
  local lang = util.get_markdown_language(selection.file and selection.file.name or '')

  return {
    text = vim.json.encode({
      context_type = 'selection',
      file = selection.file,
      content = string.format('`````%s\n%s\n`````', lang, selection.content),
      lines = selection.lines,
    }),
    source = { kind = 'selection', file_name = selection.file and selection.file.name, range = selection.lines },
  }
end

---@param diagnostics OpencodeDiagnostic[]
---@param range? { start_line: integer, end_line: integer }|nil
---@return table
local function capture_diagnostics(diagnostics, range)
  local diag_list = {}
  for _, diag in ipairs(diagnostics) do
    if not range or (diag.lnum >= range.start_line and diag.lnum <= range.end_line) then
      local short_msg = diag.message:gsub('%s+', ' '):gsub('^%s', ''):gsub('%s$', '')
      table.insert(
        diag_list,
        { msg = short_msg, severity = diag.severity, pos = 'l' .. diag.lnum + 1 .. ':c' .. diag.col + 1 }
      )
    end
  end
  return {
    text = vim.json.encode({ context_type = 'diagnostics', content = diag_list }),
    source = { kind = 'diagnostics' },
  }
end

---@param cursor_data table
---@param buf integer
---@return table
local function capture_cursor_data(cursor_data, buf)
  local lang = util.get_markdown_language(vim.api.nvim_buf_get_name(buf))
  return {
    text = vim.json.encode({
      context_type = 'cursor-data',
      line = cursor_data.line,
      column = cursor_data.column,
      line_content = string.format('`````%s\n%s\n`````', lang, cursor_data.line_content),
      lines_before = cursor_data.lines_before,
      lines_after = cursor_data.lines_after,
    }),
    source = { kind = 'cursor' },
  }
end

---@param item table
---@param prompt string
local function attach_mention(item, prompt)
  local mention = '@' .. item.name
  local pos = prompt:find(mention, 1, true)
  if pos then
    item.mention = { start_byte = pos - 1, end_byte = pos - 1 + #mention }
  end
end

---@param buf integer
---@return table
local function capture_buffer(buf)
  local file = vim.api.nvim_buf_get_name(buf)
  local rel_path = vim.fn.fnamemodify(file, ':~:.')
  return {
    text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n'),
    source = { kind = 'buffer', file_name = rel_path },
  }
end

---@param diff_text string
---@return table
local function capture_git_diff(diff_text)
  return {
    text = diff_text,
    source = { kind = 'git_diff' },
  }
end

-- Global context management functions

function M.add_selection(selection)
  cleared_selections = {}
  cleared_selections_context = nil

  -- Ensure selections is always a table
  if not M.context.selections then
    M.context.selections = {}
  end

  -- prevent duplicate selection (same exact line range) from being added
  for _, sel in ipairs(M.context.selections) do
    if sel.file.path == selection.file.path and sel.lines == selection.lines then
      return
    end
  end

  table.insert(M.context.selections, selection)
  state.context.set_context_updated_at(vim.uv.now())
end

function M.remove_selection(selection)
  if not M.context.selections then
    M.context.selections = {}
    return
  end

  for i, sel in ipairs(M.context.selections) do
    if sel.file.path == selection.file.path and sel.lines == selection.lines then
      table.remove(M.context.selections, i)
      break
    end
  end
  state.context.set_context_updated_at(vim.uv.now())
end

function M.clear_selections()
  M.context.selections = {}
  M.context.review_comments = {}
  state.context.set_context_updated_at(vim.uv.now())
end

function M.add_file(file)
  file = vim.fn.fnamemodify(file, ':p')

  if not M.context.mentioned_files then
    M.context.mentioned_files = {}
  end

  if not vim.tbl_contains(M.context.mentioned_files, file) then
    table.insert(M.context.mentioned_files, file)
  end
  state.context.set_context_updated_at(vim.uv.now())
end

function M.remove_file(file)
  if not M.context.mentioned_files then
    M.context.mentioned_files = {}
    return
  end

  file = vim.fn.fnamemodify(file, ':p')
  for i, f in ipairs(M.context.mentioned_files) do
    if f == file then
      table.remove(M.context.mentioned_files, i)
      break
    end
  end
  state.context.set_context_updated_at(vim.uv.now())
end

function M.clear_files()
  M.context.mentioned_files = {}
  state.context.set_context_updated_at(vim.uv.now())
end

function M.add_subagent(subagent)
  -- Ensure mentioned_subagents is always a table
  if not M.context.mentioned_subagents then
    M.context.mentioned_subagents = {}
  end

  if not vim.tbl_contains(M.context.mentioned_subagents, subagent) then
    table.insert(M.context.mentioned_subagents, subagent)
  end
  state.context.set_context_updated_at(vim.uv.now())
end

function M.remove_subagent(subagent)
  if not M.context.mentioned_subagents then
    M.context.mentioned_subagents = {}
    return
  end

  for i, a in ipairs(M.context.mentioned_subagents) do
    if a == subagent then
      table.remove(M.context.mentioned_subagents, i)
      break
    end
  end
  state.context.set_context_updated_at(vim.uv.now())
end

function M.clear_subagents()
  M.context.mentioned_subagents = {}
  state.context.set_context_updated_at(vim.uv.now())
end

---@param selections? OpencodeContextSelection[]
function M.unload_attachments(selections)
  cleared_selections = vim.deepcopy(M.context.selections or {})
  for _, selection in ipairs(selections or {}) do
    local already_cleared = false
    for _, cleared_selection in ipairs(cleared_selections) do
      if vim.deep_equal(selection, cleared_selection) then
        already_cleared = true
        break
      end
    end
    if not already_cleared then
      table.insert(cleared_selections, vim.deepcopy(selection))
    end
  end
  cleared_selections_context = M.context
  M.context.mentioned_files = {}
  M.context.selections = {}
  state.context.set_context_updated_at(vim.uv.now())
end

---@param sent OpencodeContext
---@param target? OpencodeContext
function M.consume_attachments(sent, target)
  target = target or M.context

  local function remove_values(current, consumed)
    local result = {}
    for _, value in ipairs(current or {}) do
      if not vim.tbl_contains(consumed or {}, value) then
        result[#result + 1] = value
      end
    end
    return result
  end

  if target == M.context then
    cleared_selections = vim.deepcopy(sent.selections or {})
    cleared_selections_context = M.context
  end
  target.mentioned_files = remove_values(target.mentioned_files, sent.mentioned_files)
  target.mentioned_subagents = remove_values(target.mentioned_subagents, sent.mentioned_subagents)
  local remaining = {}
  for _, selection in ipairs(target.selections or {}) do
    local consumed = false
    for _, sent_selection in ipairs(sent.selections or {}) do
      consumed = consumed or vim.deep_equal(selection, sent_selection)
    end
    if not consumed then
      remaining[#remaining + 1] = selection
    end
  end
  target.selections = remaining
  target.review_comments = vim.tbl_filter(function(comment)
    for _, sent_comment in ipairs(sent.review_comments or {}) do
      if comment.id == sent_comment.id and comment.comment == sent_comment.comment then
        return false
      end
    end
    return true
  end, target.review_comments or {})
  if target.current_file and sent.current_file and target.current_file.path == sent.current_file.path then
    set_file_sent_timestamps(target.current_file)
  end
  if target == M.context then
    state.context.set_context_updated_at(vim.uv.now())
  end
end

function M.get_mentioned_files()
  return M.context.mentioned_files or {}
end

function M.get_selections()
  return M.context.selections or {}
end

function M.get_mentioned_subagents()
  return M.context.mentioned_subagents or {}
end

-- Chat-context-aware get_diagnostics that considers stored selections
---@param buf integer
---@param context_config? OpencodeContextConfig
---@param range? { start_line: integer, end_line: integer }
---@return OpencodeDiagnostic[]|nil
function M.get_diagnostics(buf, context_config, range)
  -- Use explicit range if provided
  if range then
    return base_context.get_diagnostics(buf, context_config, range)
  end

  if M.context.selections and #M.context.selections > 0 then
    local selection_ranges = {}

    for _, sel in ipairs(M.context.selections) do
      if sel.lines then
        -- Handle both formats: "1, 5" and "1-5"
        local start_line, end_line = sel.lines:match('(%d+)[,%-]%s*(%d+)')
        if not start_line then
          -- Single line case like "5, 5" or just "5"
          start_line = sel.lines:match('(%d+)')
          end_line = start_line
        end

        if start_line then
          local start_num = tonumber(start_line)
          local end_num = tonumber(end_line)

          if start_num and end_num then
            -- Convert to 0-based
            local selection_range = {
              start_line = start_num - 1,
              end_line = end_num - 1,
            }
            table.insert(selection_ranges, selection_range)
          end
        end
      end
    end

    if #selection_ranges > 0 then
      return base_context.get_diagnostics(buf, context_config, selection_ranges)
    end
  end

  return base_context.get_diagnostics(buf, context_config, nil)
end

---@param current_file table|nil
---@return boolean, boolean -- should_update, is_different_file
function M.should_update_current_file(current_file)
  if not M.context.current_file then
    return current_file ~= nil, false
  end

  if not current_file then
    return true, false
  end

  -- Basenames can repeat across directories; the path identifies the active file.
  if M.context.current_file.path ~= current_file.path then
    return true, true
  end

  -- Same file, check modification time
  local file_path = current_file.path
  if not file_path or vim.fn.filereadable(file_path) ~= 1 then
    return false, false
  end

  local stat = vim.uv.fs_stat(file_path)
  if not (stat and stat.mtime and stat.mtime.sec) then
    return false, false
  end

  local file_mtime_sec = stat.mtime.sec --[[@as number]]
  local last_sent_mtime = M.context.current_file.sent_at_mtime or 0
  return file_mtime_sec > last_sent_mtime, false
end

-- Load function that populates the global context state
-- This is the core loading logic that was originally in the main context module
function M.load()
  local changed = false
  for _, comment in ipairs(M.get_review_comments()) do
    local resolution = require('opencode.review_anchor').current(comment)
    changed = changed or not vim.deep_equal(comment.resolution, resolution)
    comment.resolution = resolution
  end
  if changed then
    state.context.set_context_updated_at(vim.uv.now())
  end
  local selections_cleared_by_send = {}
  if cleared_selections_context == M.context then
    selections_cleared_by_send = cleared_selections
  else
    cleared_selections = {}
    cleared_selections_context = nil
  end
  cleared_selections = {}
  cleared_selections_context = nil

  if not state.active_session and not state.is_opening and not state.ui.is_visible() then
    return
  end

  local buf, win = base_context.get_current_buf()

  if not buf or not win then
    return
  end

  local prev_current_file = vim.deepcopy(M.context.current_file)
  local prev_cursor_data = vim.deepcopy(M.context.cursor_data)
  local prev_linter_errors = vim.deepcopy(M.context.linter_errors)

  local current_file = base_context.get_current_file(buf)
  local cursor_data = base_context.get_current_cursor_data(buf, win)

  local should_update_file = M.should_update_current_file(current_file)

  if should_update_file then
    M.context.current_file = current_file
    if M.context.current_file then
      M.context.current_file.sent_at = nil
      M.context.current_file.sent_at_mtime = nil
    end
  end

  M.context.cursor_data = cursor_data
  M.context.linter_errors = M.get_diagnostics(buf, nil, nil)

  if
    not vim.deep_equal(prev_current_file, M.context.current_file)
    or not vim.deep_equal(prev_cursor_data, M.context.cursor_data)
    or not vim.deep_equal(prev_linter_errors, M.context.linter_errors)
  then
    state.context.set_context_updated_at(vim.uv.now())
  end

  -- Handle current selection
  if base_context.is_context_enabled('selection') then
    local current_selection = base_context.get_current_selection()
    if current_selection then
      local selection_file = base_context.get_current_file_for_selection(buf)
      if selection_file then
        local selection = base_context.new_selection(selection_file, current_selection.text, current_selection.lines)
        local was_cleared = false
        for _, cleared_selection in ipairs(selections_cleared_by_send) do
          if vim.deep_equal(selection, cleared_selection) then
            was_cleared = true
            break
          end
        end
        if not was_cleared then
          M.add_selection(selection)
        end
      end
    end
  end
end

---@param current_file table
set_file_sent_timestamps = function(current_file)
  if not current_file then
    return
  end
  current_file.sent_at = vim.uv.now()
  local stat = vim.uv.fs_stat(current_file.path)
  if stat and stat.mtime and stat.mtime.sec then
    current_file.sent_at_mtime = stat.mtime.sec
  end
end

---@class OpencodeAutomaticContextPayload
---@field key string
---@field part table
---@field present boolean
---@field cleared table

---Return automatic payload parts changed since the previous accepted submission.
---@param payloads OpencodeAutomaticContextPayload[]
---@param previous_context? OpencodeContext
---@param submission_context? OpencodeContext
---@return table[]
function M.delta_context(payloads, previous_context, submission_context)
  local delta = {}
  if not submission_context then
    for _, payload in ipairs(payloads) do
      if payload.present then
        delta[#delta + 1] = payload.part
      end
    end
    return delta
  end

  local previous = previous_context and previous_context.automatic_context or {}
  submission_context.automatic_context = {}
  for _, payload in ipairs(payloads) do
    local fingerprint = vim.fn.sha256(payload.part.text)
    local previous_fingerprint = previous[payload.key]
    submission_context.automatic_context[payload.key] = fingerprint
    if previous_fingerprint ~= fingerprint then
      if payload.present then
        delta[#delta + 1] = payload.part
      elseif previous_fingerprint ~= nil then
        delta[#delta + 1] = payload.cleared
      end
    end
  end
  return delta
end

---@param data OpencodeContext
---@param context_config? OpencodeContextConfig
---@return {path:string, explicit:boolean, normalized?:string, part?:table}[]
function M.file_candidates(data, context_config)
  local candidates, seen = {}, {}
  local function add(path, explicit)
    if not seen[path] then
      seen[path] = true
      candidates[#candidates + 1] = { path = path, explicit = explicit }
    end
  end
  for _, path in ipairs(data.mentioned_files or {}) do
    add(path, true)
  end
  if data.current_file and base_context.is_context_enabled('current_file', context_config) then
    add(data.current_file.path, false)
  end
  return candidates
end

---@param context_config? OpencodeContextConfig
---@return OpencodeContext
function M.submission_snapshot(context_config)
  local snapshot = vim.deepcopy(M.context)
  local buf = base_context.get_current_buf()
  if buf then
    local current_file = base_context.get_current_file(buf, context_config)
    if M.should_update_current_file(current_file) then
      snapshot.current_file = current_file
    end
  end
  return snapshot
end

---@param context_data OpencodeContext
---@param context_config? OpencodeContextConfig
---@param range? {start:integer,stop:integer}
function M.capture_message(context_data, context_config, range)
  local buf, win = base_context.get_current_buf()
  local captured = {
    files = M.file_candidates(context_data, context_config),
    agents = context_data.mentioned_subagents or {},
    selections = {},
    automatic = {},
    review_comments = context_data.review_comments or {},
    comment_files = {},
    auto_review = base_context.is_context_enabled('review_comments', context_config),
    session_id = state.active_session and state.active_session.id,
    connection = state.opencode_server,
  }
  -- Guards see every attached spelling; the request needs only one part per resolved file.
  local attached = {}
  for _, file in ipairs(captured.files) do
    if file.explicit or (buf and not context_data.current_file.sent_at) then
      local path = vim.fn.resolve(vim.fn.fnamemodify(file.path, ':p'))
      if not attached[path] then
        file.normalized, file.part = path, capture_file(file.path)
        attached[path] = true
      end
    end
  end
  for _, comment in ipairs(captured.review_comments) do
    if not captured.comment_files[comment.file] then
      captured.comment_files[comment.file] = {
        label = vim.fn.fnamemodify(comment.file, ':~:.'),
        normalized = vim.fn.resolve(vim.fn.fnamemodify(comment.file, ':p')),
        lines = require('opencode.review_anchor').read_lines(comment.file),
      }
    end
  end
  if not buf then
    return captured
  end
  local selections = {}
  if base_context.is_context_enabled('selection', context_config) then
    local file = base_context.get_current_file_for_selection(buf)
    if file then
      if range then
        local first, last = math.floor(range.start), math.floor(range.stop)
        selections[#selections + 1] = base_context.new_selection(
          file,
          table.concat(vim.api.nvim_buf_get_lines(buf, first - 1, last, false), '\n'),
          ('%d-%d'):format(first, last)
        )
      end
      local visual = base_context.get_current_selection(context_config)
      if visual then
        selections[#selections + 1] = base_context.new_selection(file, visual.text, visual.lines)
      end
    end
    vim.list_extend(selections, context_data.selections or {})
  end
  for _, selection in ipairs(selections) do
    captured.selections[#captured.selections + 1] = {
      part = capture_selection(selection),
      path = selection.file and vim.fn.resolve(vim.fn.fnamemodify(selection.file.path, ':p')),
    }
  end
  local automatic_context = captured.automatic
  if base_context.is_context_enabled('buffer', context_config) then
    local buffer = capture_buffer(buf)
    automatic_context[#automatic_context + 1] = { key = 'buffer', part = buffer, present = true, cleared = buffer }
  end
  local diag_range = range and { start_line = math.floor(range.start) - 1, end_line = math.floor(range.stop) - 1 }
  local diagnostics = M.get_diagnostics(buf, context_config, diag_range)
  if diagnostics then
    local part = capture_diagnostics(diagnostics, diag_range)
    automatic_context[#automatic_context + 1] =
      { key = 'diagnostics', part = part, present = #diagnostics > 0, cleared = part }
  end
  local cursor = base_context.get_current_cursor_data(buf, win, context_config)
  if cursor then
    local part = capture_cursor_data(cursor, buf)
    automatic_context[#automatic_context + 1] = { key = 'cursor_data', part = part, present = true, cleared = part }
  end
  if base_context.is_context_enabled('git_diff', context_config) then
    captured.git_directory = vim.fn.getcwd()
  end
  return captured
end

function M.assemble_message(prompt, captured, previous_context, submission_context)
  local request = { text = prompt, context = {}, files = {}, agents = {} }
  local covered_paths = {}
  local connection, session_id = captured.connection, captured.session_id
  ---@type string[]
  local review_comments = {}
  local diffs_by_range = {}
  for _, comment in ipairs(captured.review_comments) do
    local reference = M.review_comment_reference(comment.id)
    local is_current_session = submission_context ~= nil or not session_id or comment.session_id == session_id
    if is_current_session and (captured.auto_review or prompt_has_reference(prompt, reference)) then
      local hint
      local end_message = comment.to or comment.from
      if end_message and connection and connection.protocol == 'v2' and session_id == comment.session_id then
        if diffs_by_range[end_message] == nil then
          local ok, files = pcall(function()
            return connection.operations
              .diff_session(connection, comment.session_id, end_message, nil, util.apply_reverse_path_map)
              :await()
          end)
          diffs_by_range[end_message] = ok and files or false
        end
        for _, file in ipairs(diffs_by_range[end_message] or {}) do
          if file.file == comment.file then
            hint = require('opencode.review_anchor').translate(comment.anchor_side_line, file.patch)
            break
          end
        end
      end
      local file = captured.comment_files[comment.file]
      local resolution = file.lines and require('opencode.review_anchor').resolve(comment, file.lines, hint)
        or { status = 'missing_file' }
      review_comments[#review_comments + 1] = format_review_comment(comment, resolution, file.label)
      covered_paths[file.normalized] = true
    end
  end
  -- Comments are instructions, so they belong in the prompt: OpenCode reduces
  -- attachments to their names when it compacts a session. Appending them keeps
  -- the mention offsets into the prompt valid.
  if #review_comments > 0 then
    table.insert(review_comments, 1, review_comments_intro)
    if prompt ~= '' then
      table.insert(review_comments, 1, prompt)
    end
    request.text = table.concat(review_comments, '\n\n')
  end
  for _, selection in ipairs(captured.selections) do
    if selection.path then
      covered_paths[selection.path] = true
    end
    request.context[#request.context + 1] = selection.part
  end
  for _, file in ipairs(captured.files) do
    if file.part and (file.explicit or not covered_paths[file.normalized]) then
      local part = vim.tbl_extend('force', {}, file.part)
      if file.explicit then
        attach_mention(part, prompt)
      end
      request.files[#request.files + 1] = part
    end
  end
  for _, name in ipairs(captured.agents) do
    local agent = { name = name }
    attach_mention(agent, prompt)
    request.agents[#request.agents + 1] = agent
  end
  local automatic_context = vim.list_slice(captured.automatic)
  if captured.git_directory then
    local diff_text = base_context.staged_diff(captured.git_directory)
    local git_diff = capture_git_diff(diff_text or '')
    automatic_context[#automatic_context + 1] = {
      key = 'git_diff',
      part = git_diff,
      present = diff_text ~= nil and diff_text ~= '',
      cleared = capture_git_diff('No staged changes.'),
    }
  end

  vim.list_extend(request.context, M.delta_context(automatic_context, previous_context, submission_context))
  return request
end

M.format_message = Promise.async(function(prompt, opts)
  opts = opts or {}
  local captured = M.capture_message(opts.submission_context or M.context, opts.context_config, opts.range)
  return M.assemble_message(prompt, captured, opts.previous_context, opts.submission_context)
end)

return M
