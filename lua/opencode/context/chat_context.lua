local base_context = require('opencode.context.base_context')
local providers = require('opencode.context.providers')
local util = require('opencode.util')
local state = require('opencode.state')

local M = {}

---@type OpencodeContext
M.context = {
  mentioned_files = {},
  selections = {},
  review_comments = {},
  mentioned_subagents = {},
  current_file = nil,
}

local cleared_selections = {}
local cleared_selections_context = nil
local next_review_id = 0

local function remove(keys, matches)
  local function drop(ctx)
    for _, key in ipairs(keys) do
      -- Removing an excerpt could expose its entire file. Keep the revocation on
      -- the captured item until we know whether the prompt actually uses it.
      local revoke = ctx ~= M.context and (key == 'selections' or key == 'review_comments')
      ctx[key] = vim.tbl_filter(function(item)
        if matches and not matches(item) then
          return true
        end
        if revoke then
          item.revoked = true
        end
        return revoke
      end, ctx[key] or {})
    end
  end
  drop(M.context)
  state.session_tabs.edit_captures(drop, state.active_session_tab)
  state.context.set_context_updated_at()
end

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
      state.context.set_context_updated_at()
      return existing
    end
  end
  comments[#comments + 1] = comment
  M.context.review_comments = comments
  state.context.set_context_updated_at()
  -- Resolve file drift after the editor has returned to its event loop.
  vim.defer_fn(function()
    for _, stored in ipairs(M.get_review_comments()) do
      if stored == comment then
        comment.resolution = require('opencode.review_anchor').current(comment)
        state.context.set_context_updated_at()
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
      state.context.set_context_updated_at()
      return
    end
  end
end

function M.remove_review_comment(id)
  remove({ 'review_comments' }, function(comment)
    return comment.id == id
  end)
end

function M.clear_review_comments()
  remove({ 'review_comments' })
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
local function capture_review_comment(comment, resolution)
  local current = resolution.status ~= 'exact'
      and {
        status = resolution.status,
        lines = resolution.start_line and (resolution.start_line .. '-' .. resolution.end_line) or nil,
        code = resolution.current_code,
      }
    or nil
  return {
    reference = M.review_comment_reference(comment.id),
    comment = comment.comment,
    side = comment.side,
    lines = comment.start_line .. '-' .. comment.end_line,
    code = comment.code,
    current = current,
  }
end

local media_types = {
  png = 'image/png',
  jpg = 'image/jpeg',
  jpeg = 'image/jpeg',
  gif = 'image/gif',
  webp = 'image/webp',
  mp4 = 'video/mp4',
}

local function attachment_name(path, cwd)
  local filename = vim.fn.fnamemodify(path, ':t')
  if filename:match('^pasted_image_') then
    return filename
  end
  return vim.startswith(path, cwd .. '/') and path:sub(#cwd + 2) or vim.fn.fnamemodify(path, ':~')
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
  state.context.set_context_updated_at()
end

function M.remove_selection(selection)
  remove({ 'selections' }, function(sel)
    return sel.file.path == selection.file.path and sel.lines == selection.lines
  end)
end

function M.clear_selections()
  remove({ 'selections', 'review_comments' })
end

function M.add_file(file)
  file = vim.fn.fnamemodify(file, ':p')

  if not M.context.mentioned_files then
    M.context.mentioned_files = {}
  end

  if not vim.tbl_contains(M.context.mentioned_files, file) then
    table.insert(M.context.mentioned_files, file)
  end
  state.context.set_context_updated_at()
end

function M.remove_file(file)
  file = vim.fn.fnamemodify(file, ':p')
  remove({ 'mentioned_files' }, function(path)
    return path == file
  end)
end

function M.clear_files()
  remove({ 'mentioned_files' })
end

function M.add_subagent(subagent)
  -- Ensure mentioned_subagents is always a table
  if not M.context.mentioned_subagents then
    M.context.mentioned_subagents = {}
  end

  if not vim.tbl_contains(M.context.mentioned_subagents, subagent) then
    table.insert(M.context.mentioned_subagents, subagent)
  end
  state.context.set_context_updated_at()
end

function M.remove_subagent(subagent)
  remove({ 'mentioned_subagents' }, function(name)
    return name == subagent
  end)
end

function M.clear_subagents()
  remove({ 'mentioned_subagents' })
end

function M.unload_attachments()
  cleared_selections = vim.deepcopy(M.context.selections or {})
  cleared_selections_context = M.context
  remove({ 'mentioned_files', 'selections' })
end

local function same_selection(a, b)
  return a.file.path == b.file.path and a.lines == b.lines and a.content == b.content
end

local function subtract_attachments(target, spent, queued)
  for _, key in ipairs({ 'mentioned_files', 'mentioned_subagents', 'selections', 'review_comments' }) do
    target[key] = vim.tbl_filter(function(item)
      for _, other in ipairs(spent[key] or {}) do
        local matches = key == 'review_comments' and item.id == other.id and item.comment == other.comment
          or (key == 'selections' and same_selection(item, other))
          or item == other
        if matches and not other.spent then
          if queued and (key == 'selections' or key == 'review_comments') then
            -- Still part of this request and revocable, but no longer owns a draft entry.
            item.spent = true
            return true
          end
          return false
        end
      end
      return true
    end, target[key] or {})
  end
end

function M.consume_captures(tab_id, spent)
  state.session_tabs.edit_captures(function(later)
    subtract_attachments(later, spent, true)
  end, tab_id)
end

---@param sent OpencodeContext
---@param target? OpencodeContext
function M.consume_attachments(sent, target)
  target = target or M.context
  if target == M.context then
    cleared_selections = vim.deepcopy(sent.selections or {})
    cleared_selections_context = M.context
  end
  subtract_attachments(target, sent)
  if target == M.context then
    state.context.set_context_updated_at()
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

-- A submission already captured Visual mode. Refreshing its UI must not add a draft item.
function M.load(submitting)
  local changed = false
  for _, comment in ipairs(M.get_review_comments()) do
    local resolution = require('opencode.review_anchor').current(comment)
    changed = changed or not vim.deep_equal(comment.resolution, resolution)
    comment.resolution = resolution
  end
  if changed then
    state.context.set_context_updated_at()
  end
  local selections_cleared_by_send = cleared_selections_context == M.context and cleared_selections or {}
  cleared_selections = {}
  cleared_selections_context = nil

  if not state.active_session and not state.is_opening and not state.ui.is_visible() then
    return
  end

  local buf = base_context.get_current_buf()

  if not buf then
    return
  end

  local current_file = base_context.get_current_file(buf)
  if current_file or M.context.current_file then
    -- Reload even the same path: the on-disk version that the bar compares may have changed.
    M.context.current_file = current_file
    state.context.set_context_updated_at()
  end

  local visual = not submitting and base_context.get_current_selection()
  local file = visual and (current_file or base_context.get_current_file_for_selection(buf))
  if visual and file then
    local selection = base_context.new_selection(file, visual.text, visual.lines)
    for _, cleared in ipairs(selections_cleared_by_send) do
      if same_selection(selection, cleared) then
        return
      end
    end
    M.add_selection(selection)
  end
end

---@param path string Resolved host path
---@param previous? table<string,string>
---@return boolean unchanged
---@return string? version
function M.file_unchanged(path, previous)
  local stat = vim.uv.fs_stat(path)
  local version = stat and ('%d:%d'):format(stat.mtime.sec, stat.mtime.nsec)
  return version ~= nil and previous ~= nil and previous['file:' .. path] == version, version
end

---@param data OpencodeContext
local function plan_files(data, slots, resolved, cwd, map, captured)
  local candidates, files, by_path = {}, {}, {}
  local function add(path, name)
    local normalized = resolved[path] or path
    candidates[#candidates + 1] = { path = path, normalized = normalized }
    local file = by_path[normalized]
    if not file then
      file = { normalized = normalized, name = name or attachment_name(path, cwd) }
      files[#files + 1], by_path[normalized] = file, file
    end
    return file
  end
  for _, path in ipairs(data.mentioned_files or {}) do
    local name = attachment_name(path, cwd)
    local file = add(path, name)
    file.mentions = file.mentions or {}
    file.mentions[#file.mentions + 1] = name
  end
  -- Excerpts replace only an implicit current file. A provider snapshot replaces all references.
  if data.current_file then
    local current = add(data.current_file.path)
    current.implicit = not vim.tbl_contains(captured.selections, function(sel)
      return sel.file and resolved[sel.file.path] == current.normalized
    end, { predicate = true }) and not vim.tbl_contains(captured.review_comments, function(comment)
      return captured.comment_files[comment.file].normalized == current.normalized
    end, { predicate = true })
  end
  for _, slot in ipairs(slots) do
    for _, item in ipairs(slot.items or {}) do
      if item.source and resolved[item.source] then
        local file = add(item.source)
        file.provider = true
        file.covered = file.covered or item.text ~= nil
      end
    end
  end
  local attachments, fingerprints = {}, {}
  for _, file in ipairs(files) do
    if not file.covered then
      local path = file.normalized
      local unchanged, version = M.file_unchanged(path, captured.previous)
      file.available = file.provider and version and (vim.fn.filereadable(path) == 1 or vim.fn.isdirectory(path) == 1)
      if file.mentions or file.available or file.implicit then
        fingerprints['file:' .. path] = version
        if file.mentions or not unchanged then
          file.part = {
            name = file.name,
            media_type = media_types[vim.fn.fnamemodify(path, ':e'):lower()] or 'text/plain',
            server_uri = vim.uri_from_fname(map(path)),
          }
          attachments[#attachments + 1] = file
        end
      end
    end
  end
  captured.files, captured.attachments = candidates, attachments
  captured.providers = providers.plan(slots, resolved, captured.previous, by_path, fingerprints)
end

---@param context_data OpencodeContext
---@param context_config OpencodeContextConfig
function M.capture_editor(context_data, context_config)
  local buf, win = base_context.get_current_buf()
  local file = buf and base_context.get_current_file_for_selection(buf)
  context_data.current_file = base_context.is_context_enabled('current_file', context_config) and file or nil
  local selection
  if not base_context.is_context_enabled('selection', context_config) then
    context_data.selections = nil
  elseif file then
    local visual = base_context.get_current_selection(context_config)
    selection = visual and base_context.new_selection(file, visual.text, visual.lines)
  end
  return {
    buf = buf,
    win = win,
    ranges = buf and base_context.selection_ranges(buf, context_data.selections) or {},
    cwd = vim.fn.getcwd(),
    selection = selection,
    buffer = buf and base_context.is_context_enabled('buffer', context_config) and capture_buffer(buf) or nil,
  }
end

---@param context_data OpencodeContext
---@param context_config OpencodeContextConfig
function M.capture_message(context_data, context_config, target, editor)
  local map = target.mapping.to_server
  local captured = {
    comment_files = {},
    buffer = editor.buffer,
    auto_review = base_context.is_context_enabled('review_comments', context_config),
    to_host = target.mapping.to_host,
    connection = target.connection,
  }
  context_data.review_comments = vim.tbl_filter(function(comment)
    return target.session ~= nil and comment.session_id == target.session.id
  end, context_data.review_comments or {})
  for _, comment in ipairs(context_data.review_comments) do
    if not captured.comment_files[comment.file] then
      captured.comment_files[comment.file] = {
        label = vim.fn.fnamemodify(comment.file, ':~:.'),
        normalized = vim.fn.resolve(vim.fn.fnamemodify(comment.file, ':p')),
        lines = require('opencode.review_anchor').read_lines(comment.file),
      }
    end
  end
  captured.selections = context_data.selections or {}
  if editor.selection then
    -- A live selection is request content, not an additional claim on the draft.
    captured.selections = { editor.selection }
    for _, stored in ipairs(context_data.selections or {}) do
      if same_selection(stored, editor.selection) then
        captured.selections[1] = stored
      else
        table.insert(captured.selections, stored)
      end
    end
  end
  local collect = providers.collect({
    session_id = target.session and target.session.id,
    cwd = target.location.directory,
    buf = editor.buf,
    win = editor.win,
    ranges = editor.ranges,
  }, context_config)
  return function(session_id, prompt)
    local slots, resolved = collect()
    local sent = session_id and state.context.accepted(session_id)
    captured.previous = sent
    captured.agents = context_data.mentioned_subagents or {}
    captured.file_count = #(context_data.mentioned_files or {})
    if not captured.auto_review then
      context_data.review_comments = vim.tbl_filter(function(comment)
        return prompt_has_reference(prompt, M.review_comment_reference(comment.id))
      end, context_data.review_comments)
    end
    captured.review_comments = context_data.review_comments
    plan_files(context_data, slots, resolved, editor.cwd, map, captured)
    return captured
  end
end

function M.assemble_message(prompt, captured)
  local request = { text = prompt, context = {}, files = {}, agents = {} }
  local connection = captured.connection
  ---@type table<string, { context_type: string, file: string, comments: table[], note: string }>
  local by_file = {}
  ---@type string[]
  local order = {}
  local diffs_by_range = {}
  for _, comment in ipairs(captured.review_comments) do
    local hint
    local end_message = comment.to or comment.from
    if end_message and connection and connection.protocol == 'v2' then
      if diffs_by_range[end_message] == nil then
        local ok, files = pcall(function()
          return connection.operations
            .diff_session(connection, comment.session_id, end_message, nil, captured.to_host)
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
    local rel_path = file.label
    local group = by_file[rel_path]
    if not group then
      group = {
        context_type = 'review-comment',
        file = rel_path,
        comments = {},
        note = 'Session diff snapshot: locate code by content, not line number. '
          .. 'Prompt references map to the matching comment reference. Check changed code before acting.',
      }
      by_file[rel_path] = group
      order[#order + 1] = rel_path
    end
    local resolution = file.lines and require('opencode.review_anchor').resolve(comment, file.lines, hint)
      or { status = 'missing_file' }
    group.comments[#group.comments + 1] = capture_review_comment(comment, resolution)
  end
  for _, file in ipairs(order) do
    request.context[#request.context + 1] = {
      text = vim.json.encode(by_file[file]),
      source = { kind = 'review_comment', file_name = file },
    }
  end
  vim.list_extend(request.context, vim.tbl_map(capture_selection, captured.selections))
  for _, file in ipairs(captured.attachments) do
    local part = file.part
    for _, name in ipairs(file.mentions or {}) do
      local spelling = { name = name }
      attach_mention(spelling, prompt)
      if spelling.mention then
        part.name, part.mention = name, spelling.mention
        break
      end
    end
    request.files[#request.files + 1] = part
  end
  for _, name in ipairs(captured.agents) do
    local agent = { name = name }
    attach_mention(agent, prompt)
    request.agents[#request.agents + 1] = agent
  end
  if captured.buffer then
    local hash = vim.fn.sha256(captured.buffer.text)
    captured.providers.fingerprints.buffer = hash
    if not captured.previous or hash ~= captured.previous.buffer then
      request.context[#request.context + 1] = captured.buffer
    end
  end
  vim.list_extend(request.context, captured.providers.parts)
  return request
end

return M
