local M = {}

function M.uid()
  return tostring(os.time()) .. '-' .. tostring(math.random(1000, 9999))
end

function M.is_buf_a_file(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return false
  end

  local buftype = vim.bo[bufnr].buftype
  local filepath = vim.api.nvim_buf_get_name(bufnr)

  -- Valid files have empty buftype
  -- This excludes special buffers like help, terminal, nofile, etc.
  return buftype == '' and filepath ~= ''
end

function M.indent_code_block(text)
  if not text then
    return nil
  end
  local lines = vim.split(text, '\n', { plain = true })

  local first, last = nil, nil
  for i, line in ipairs(lines) do
    if line:match('[^%s]') then
      first = first or i
      last = i
    end
  end

  if not first then
    return ''
  end

  local content = {}
  for i = first, last do
    table.insert(content, lines[i])
  end

  local min_indent = math.huge
  for _, line in ipairs(content) do
    if line:match('[^%s]') then
      min_indent = math.min(min_indent, line:match('^%s*'):len())
    end
  end

  if min_indent < math.huge and min_indent > 0 then
    for i, line in ipairs(content) do
      if line:match('[^%s]') then
        content[i] = line:sub(min_indent + 1)
      end
    end
  end

  return vim.trim(table.concat(content, '\n'))
end

-- Reset all ANSI styling
function M.ansi_reset()
  return '\27[0m'
end

---Remove ANSI escape sequences
---@param str string: Input string containing ANSI escape codes
---@return string stripped_str
function M.strip_ansi(str)
  return (str:gsub('\27%[[%d;]*m', ''))
end

---Strip ANSI escape sequences from all lines
---@param lines table
---@return table stripped_lines
function M.sanitize_lines(lines)
  local stripped_lines = {}
  for _, line in pairs(lines) do
    table.insert(stripped_lines, M.strip_ansi(line))
  end

  return stripped_lines
end

--- Normalize a URL by prepending http:// if no protocol is specified
--- @param url string The URL to normalize
--- @return string normalized_url The normalized URL
function M.normalize_url_protocol(url)
  if not url:match('^https?://') then
    return 'http://' .. url
  end
  return url
end

--- URL encode a string for use in query parameters
--- @param str string The string to encode
--- @return string encoded_string The URL-encoded string
function M.url_encode(str)
  if not str then
    return ''
  end
  str = tostring(str)
  str = string.gsub(str, '\n', '\r\n')
  str = string.gsub(str, '([^%w%-%.%_%~])', function(c)
    return string.format('%%%02X', string.byte(c))
  end)
  return str
end

--- Apply path mapping transformation if configured
--- @param path string The path to transform
--- @return string transformed_path The transformed path (or original if no mapping)
local function map_path(path, path_map, host_cwd)
  if not path then
    return path
  end

  if type(path_map) == 'function' then
    local ok, result = pcall(path_map, path)
    if ok and result then
      return result
    end
    return path
  elseif type(path_map) == 'string' then
    local root = host_cwd:gsub('/+$', '')
    if path == host_cwd then
      return path_map
    end
    if vim.startswith(path, root .. '/') then
      return path_map:gsub('/+$', '') .. path:sub(#root + 1)
    end
  end

  return path
end

function M.same_directory(a, b)
  return a == b or vim.fs.normalize(a) == vim.fs.normalize(b)
end

-- A one-way mapping can confirm a known local directory, but cannot recover it.
---@param mapping OpencodePathMapping
---@param native OpencodeLocation
---@param known? OpencodeLocation
---@return OpencodeLocation
function M.host_location(mapping, native, known)
  if known and M.same_directory(mapping.to_server(known.directory), native.directory) then
    return known
  end
  return { directory = mapping.to_host(native.directory) }
end

---@class OpencodePathMapping
---@field to_server OpencodePathMap
---@field to_host OpencodePathMap
---@param cwd? string
---@return OpencodePathMapping
function M.capture_path_map(cwd)
  local server = require('opencode.config').server
  local map = server.path_map
  cwd = cwd or vim.fn.getcwd()
  local reverse = server.reverse_path_map or (type(map) == 'string' and cwd)
  return {
    to_server = function(path)
      return map_path(path, map, cwd)
    end,
    to_host = function(path)
      return map_path(path, reverse, map)
    end,
  }
end

function M.apply_path_map(path)
  return map_path(path, require('opencode.config').server.path_map, vim.fn.getcwd())
end

function M.apply_reverse_path_map(path)
  local reverse = require('opencode.config').server.reverse_path_map
  return type(reverse) == 'function' and map_path(path, reverse) or path
end

function M.reverse_transform_paths_recursive(data)
  local config = require('opencode.config')
  local reverse_path_map = config.server.reverse_path_map
  if not reverse_path_map or type(reverse_path_map) ~= 'function' then
    return data
  end

  if type(data) ~= 'table' then
    return data
  end

  local result = {}
  for key, value in pairs(data) do
    if
      type(value) == 'string'
      and (key == 'filePath' or key == 'path' or key == 'file' or key == 'directory' or key == 'cwd' or key == 'root')
    then
      result[key] = M.apply_reverse_path_map(value)
    elseif type(value) == 'table' and (key == 'files' or key == 'deleted_files') then
      result[key] = vim.tbl_map(M.apply_reverse_path_map, value)
    elseif type(value) == 'table' then
      result[key] = M.reverse_transform_paths_recursive(value)
    else
      result[key] = value
    end
  end
  return result
end

--- Transform file paths in API payloads using configured path_map
--- @param data any The data to transform (table, string, or other)
--- @return any transformed_data The data with paths transformed
function M.transform_paths_recursive(data)
  local config = require('opencode.config')
  local path_map = config.server.path_map
  if not path_map or type(path_map) ~= 'function' then
    return data
  end

  if type(data) ~= 'table' then
    return data
  end

  local result = {}
  for key, value in pairs(data) do
    if type(value) == 'string' and (key == 'filePath' or key == 'path' or key == 'directory') then
      result[key] = M.apply_path_map(value)
    elseif type(value) == 'table' then
      result[key] = M.transform_paths_recursive(value)
    else
      result[key] = value
    end
  end
  return result
end

--- Format a timestamp as time (e.g., "10:23 AM",  "13 Oct 03:32 PM"  "13 Oct 2025 03:32 PM")
--- @param timestamp number
--- @return string: Formatted time string
function M.format_time(timestamp)
  timestamp = M.normalize_timestamp(timestamp)
  if not timestamp then
    return ''
  end

  local config = require('opencode.config')
  local time_format = config.ui.output.time_format

  if time_format then
    return os.date(time_format, timestamp)
  end

  local saved = os.setlocale('C', 'time')
  local same_day = os.date('%Y-%m-%d') == os.date('%Y-%m-%d', timestamp)
  local same_year = os.date('%Y') == os.date('%Y', timestamp)
  local locale_time = vim.trim(os.date('%X', timestamp) or '')
  os.setlocale(saved, 'time')

  locale_time = locale_time:gsub('^(%d?%d:%d%d):%d%d(.*)$', '%1%2')
  if locale_time == '' then
    locale_time = vim.trim(os.date('%H:%M', timestamp) or '')
  end

  if same_day then
    return locale_time
  end

  saved = os.setlocale('C', 'time')
  local date_part
  if same_year then
    date_part = os.date('%d %b', timestamp)
  else
    date_part = os.date('%d %b %Y', timestamp)
  end
  os.setlocale(saved, 'time')

  return string.format('%s %s', date_part, locale_time)
end

---@param timestamp number
---@return number
function M.normalize_timestamp(timestamp)
  if not timestamp then
    return nil
  end

  if timestamp > 1e12 then
    return math.floor(timestamp / 1000)
  end

  return timestamp
end

---@param start_time number
---@param end_time number|nil
---@return string|nil
function M.format_duration_seconds(start_time, end_time)
  if not start_time or not end_time then
    return nil
  end

  local elapsed_seconds = math.max(0, M.normalize_timestamp(end_time) - M.normalize_timestamp(start_time))

  if elapsed_seconds < 1 then
    return nil
  end

  return string.format('%ds', elapsed_seconds)
end

function M.index_of(tbl, value)
  for i, v in ipairs(tbl) do
    if v == value then
      return i
    end
  end
  return nil
end

---@generic T
---@param tbl T[]
---@param predicate function(item: T): boolean
function M.find_index_of(tbl, predicate)
  for i, v in ipairs(tbl) do
    if predicate(v) then
      return i
    end
  end
  return nil
end

function M.some(tbl, predicate)
  for _, v in ipairs(tbl) do
    if predicate(v) then
      return true
    end
  end
  return false
end

local _is_git_project = nil
function M.is_git_project()
  if _is_git_project ~= nil then
    return _is_git_project
  end
  local cwd = vim.fn.getcwd()
  if not cwd then
    _is_git_project = false
    return _is_git_project
  end
  _is_git_project = vim.fn.isdirectory(cwd .. '/.git') == 1
  return _is_git_project
end

function M.format_number(n)
  if not n or n <= 0 then
    return nil
  end

  if n >= 1e6 then
    return string.format('%.1fM', n / 1e6)
  elseif n >= 1e3 then
    return string.format('%.1fK', n / 1e3)
  else
    return tostring(n)
  end
end

function M.format_percentage(n)
  return n and n > 0 and string.format('%.1f%%', n * 100) or nil
end

function M.format_cost(c)
  return c and c > 0 and string.format('$%.2f', c) or nil
end

function M.debounce(func, delay)
  local timer ---@type uv.uv_timer_t?
  return function(...)
    if timer and not timer:is_closing() then
      timer:close()
    end
    local args = { ... }
    timer = vim.defer_fn(function()
      func(unpack(args))
    end, delay or 100)
  end
end

---@param dir string Directory path to read JSON files from
---@param max_items? number Maximum number of items to read
---@return table[]|nil Array of decoded JSON objects
function M.read_json_dir(dir, max_items)
  if not dir or vim.fn.isdirectory(dir) == 0 then
    return nil
  end

  local count = 0
  local decoded_items = {}
  for file, file_type in vim.fs.dir(dir) do
    if file_type == 'file' and file:match('%.json$') then
      local file_ok, content = pcall(vim.fn.readfile, dir .. '/' .. file)
      if file_ok then
        local lines = table.concat(content, '\n')
        local ok, data = pcall(vim.json.decode, lines)
        if ok and data then
          table.insert(decoded_items, data)
        end
      end
    end
    count = count + 1
    if max_items and count >= max_items then
      break
    end
  end

  if #decoded_items == 0 then
    return nil
  end
  return decoded_items
end

--- Safely call a function if it exists.
--- @param fn function|nil
--- @param ... any
function M.safe_call(fn, ...)
  local arg = { ... }
  return fn and vim.schedule(function()
    fn(unpack(arg))
  end)
end

--- Call fn(...), notifying the user if it throws. Useful for protecting
--- callbacks where a thrown error would be silently swallowed.
--- @param fn function
--- @param ... any
function M.safe_pcall(fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    vim.schedule(function()
      vim.notify('[opencode.nvim] Unexpected error: ' .. vim.inspect(err))
    end)
  end
end

---@param version string
---@return number|nil, number|nil, number|nil
function M.parse_semver(version)
  if not version or version == '' then
    return nil
  end
  local major, minor, patch = version:match('(%d+)%.(%d+)%.?(%d*)')
  if not major then
    return nil
  end
  return tonumber(major) or 0, tonumber(minor) or 0, tonumber(patch) or 0
end

---@param version string
---@param required_version string
---@return boolean
function M.is_version_greater_or_equal(version, required_version)
  local major, minor, patch = M.parse_semver(version)
  local req_major, req_minor, req_patch = M.parse_semver(required_version)
  if not major or not req_major then
    return false
  end
  if major ~= req_major then
    return major > req_major
  end
  if minor ~= req_minor then
    return minor > req_minor
  end
  return patch >= req_patch
end

--- Parse arguments in the form of key=value, supporting dot notation for nested tables.
--- Example: "context.selection.enabled=false options
--- @param args_str string
--- @return table
function M.parse_dot_args(args_str)
  local result = {}
  for arg in string.gmatch(args_str, '[^%s]+') do
    local key, value = arg:match('([^=]+)=([^=]+)')
    if key and value then
      local parts = vim.split(key, '.', { plain = true })
      local t = result
      for i = 1, #parts - 1 do
        t[parts[i]] = t[parts[i]] or {}
        t = t[parts[i]]
      end
      -- Convert string values to appropriate types
      local parsed_value = value
      if value == 'true' then
        parsed_value = true
      elseif value == 'false' then
        parsed_value = false
      elseif tonumber(value) then
        parsed_value = tonumber(value)
      end
      t[parts[#parts]] = parsed_value
    end
  end
  return result
end

--- Check if prompt is allowed via guard callback
--- @param guard_callback? function
--- @param mentioned_files? string[] List of mentioned files in the context
--- @return boolean allowed
--- @return string|nil error_message
function M.check_prompt_allowed(guard_callback, mentioned_files)
  if not guard_callback then
    return true, nil -- No guard = always allowed
  end

  if type(guard_callback) ~= 'function' then
    return false, 'prompt_guard must be a function'
  end

  mentioned_files = mentioned_files or {}
  local success, result = pcall(guard_callback, mentioned_files)

  if not success then
    return false, 'prompt_guard error: ' .. tostring(result)
  end

  if type(result) ~= 'boolean' then
    return false, 'prompt_guard must return a boolean'
  end

  ---@cast result boolean
  return result, nil
end

--- Filetypes whose treesitter language differs from the filetype name. Neovim
--- core resolves only a few of these, so keep the common ones here to stay
--- independent of nvim-treesitter's filetype registrations.
local _filetype_languages = {
  bib = 'bibtex',
  bzl = 'starlark',
  confini = 'ini',
  cs = 'c_sharp',
  dosini = 'ini',
  gitconfig = 'git_config',
  handlebars = 'glimmer',
  javascriptreact = 'javascript',
  jsonc = 'json',
  pandoc = 'markdown',
  ps1 = 'powershell',
  qml = 'qmljs',
  sbt = 'scala',
  sh = 'bash',
  sshconfig = 'ssh_config',
  svg = 'xml',
  tex = 'latex',
  -- No text/txt parser exists; Neovim nightly reports the `text` filetype for
  -- .txt while older versions fall back to the `txt` extension, so normalize
  -- both to one label.
  text = 'txt',
  typescriptreact = 'tsx',
  verilog = 'systemverilog',
  xsd = 'xml',
  xslt = 'xml',
}
local _language_cache = {}

--- Resolve a filename to the treesitter language for its markdown code fence.
--- Treesitter wants a language name, not a file extension (`rs` is not a
--- language, `rust` is), so map the path to a filetype and then to its language
--- instead of using the extension directly.
--- @param filename string filename, possibly including path
--- @return string treesitter language; '' for an empty filename, else the
--- extension when no filetype matches
function M.get_markdown_language(filename)
  if not filename or filename == '' then
    return ''
  end

  local cached = _language_cache[filename]
  if cached ~= nil then
    return cached
  end

  local filetype = vim.filetype.match({ filename = filename })
  local name = filetype or vim.fn.fnamemodify(filename, ':e')
  local language = name ~= '' and (_filetype_languages[name] or vim.treesitter.language.get_lang(name) or name) or ''

  _language_cache[filename] = language
  return language
end

function M.strdisplaywidth(str)
  local str = str:gsub('%%#.-#', ''):gsub('%%[%*]', '')
  return vim.fn.strdisplaywidth(str)
end

--- Parse run command arguments with optional agent, model, variant, and context prefixes.
--- Returns opts table and remaining prompt string.
--- Format: [agent=<name>] [model=<model>] [variant=<variant>] [context=<key=value,...>] <prompt>
--- Also supports quick context syntax like "#buffer #git_diff" in the prompt
--- @param args string[]
--- @return table opts, string prompt
function M.parse_run_args(args)
  local opts = {}
  local prompt_start_idx = 1

  for i, token in ipairs(args) do
    local agent = token:match('^agent=(.+)$')
    local model = token:match('^model=(.+)$')
    local variant = token:match('^variant=(.+)$')
    local context = token:match('^context=(.+)$')

    if agent then
      opts.agent = agent
      prompt_start_idx = i + 1
    elseif model then
      opts.model = model
      prompt_start_idx = i + 1
    elseif variant then
      opts.variant = variant
      prompt_start_idx = i + 1
    elseif context then
      opts.context = M.parse_dot_args(context:gsub(',', ' '))
      prompt_start_idx = i + 1
    else
      break
    end
  end

  local prompt_tokens = vim.list_slice(args, prompt_start_idx)
  local prompt = table.concat(prompt_tokens, ' ')

  if prompt:find('#') then
    local cleaned_prompt, quick_context = M.parse_quick_context_args(prompt)
    prompt = cleaned_prompt

    opts.context = vim.tbl_deep_extend('force', opts.context or {}, quick_context) --[[@as OpencodeContextConfig]]
  end

  return opts, prompt
end

---pcall but returns a full stacktrace on error
function M.pcall_trace(fn, ...)
  return xpcall(fn, function(err)
    return debug.traceback(err, 2)
  end, ...)
end

---@param path string
---@return boolean
function M.is_absolute_path(path)
  if vim.fn.has('win32') == 1 then
    return path:match('^%a:[/\\]') ~= nil or path:match('^[/\\][/\\]') ~= nil
  end
  return path:sub(1, 1) == '/'
end

function M.is_path_in_cwd(path)
  local cwd = vim.fn.simplify(vim.fn.getcwd())
  local cwd_prefix = cwd == '/' and cwd or (cwd .. '/')

  local logical_path
  if path:sub(1, 1) == '/' then
    logical_path = vim.fn.simplify(path)
  else
    logical_path = vim.fn.simplify(cwd .. '/' .. path)
  end

  return logical_path == cwd or logical_path:sub(1, #cwd_prefix) == cwd_prefix
end

--- Check if a given path is in the system temporary directory.
--- Optionally match the filename against a pattern.
--- @param path string File path to check
--- @param pattern string|nil Optional Lua pattern to match the filename
--- @return boolean is_temp
function M.is_temp_path(path, pattern)
  local temp_dir = vim.fn.tempname()
  temp_dir = vim.fn.fnamemodify(temp_dir, ':h')

  local abs_path = vim.fn.fnamemodify(path, ':p')
  if abs_path:sub(1, #temp_dir) ~= temp_dir then
    return false
  end

  if pattern then
    local filename = vim.fn.fnamemodify(path, ':t')
    return filename:match(pattern) ~= nil
  end

  return true
end

--- Parse quick context arguments and extract prompt.
--- Transforms quick context items like "generate a conventional commit #git_diff #buffer"
--- into a partial ContextConfig object with only enabled fields and returns the remaining text as prompt.
--- @param prompt string Context arguments string (e.g., "generate a conventional commit #buffer #git_diff")
--- @return string prompt, OpencodeContextConfig config
function M.parse_quick_context_args(prompt)
  ---@type OpencodeContextConfig
  local config = { enabled = true }

  if not prompt or prompt == '' then
    return '', config
  end

  local function extract(items)
    local found = false
    for _, item in ipairs(items) do
      local pattern = '#' .. item
      local start_pos = prompt:lower():find(pattern:lower(), 1, true)
      if start_pos then
        found = true
        local end_pos = start_pos + #pattern - 1
        prompt = prompt:sub(1, start_pos - 1) .. prompt:sub(end_pos + 1)
      end
    end
    return found
  end

  local cursor_enabled = extract({ 'cursor_data', 'cursor' })
  if cursor_enabled then
    config.cursor_data = { enabled = true, context_lines = 5 }
  end

  local info_enabled = extract({ 'info' })
  local warning_enabled = extract({ 'warnings', 'warning', 'warn' })
  local error_enabled = extract({ 'errors' })

  if info_enabled or warning_enabled or error_enabled then
    config.diagnostics = { enabled = true, only_closest = true }
    if info_enabled then
      config.diagnostics.info = true
    end
    if warning_enabled then
      config.diagnostics.warning = true
    end
    if error_enabled then
      config.diagnostics.error = true
    end
  end

  local current_file_enabled = extract({ 'current_file', 'file' })
  if current_file_enabled then
    config.current_file = { enabled = true }
  end

  local selection_enabled = extract({ 'selection' })
  if selection_enabled then
    config.selection = { enabled = true }
  end

  local agents_enabled = extract({ 'agents' })
  if agents_enabled then
    config.agents = { enabled = true }
  end

  local buffer_enabled = extract({ 'buffer' })
  if buffer_enabled then
    config.buffer = { enabled = true }
  end

  local git_diff_enabled = extract({ 'git_diff', 'diff' })
  if git_diff_enabled then
    config.git_diff = { enabled = true }
  end

  return vim.trim(prompt:gsub('%s+', ' ')), config
end

function M.get_visual_range()
  if not vim.fn.mode():match('[vV\022]') then
    return nil
  end
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes('<Esc>', true, false, true), 'nx', true)

  local bufnr = vim.api.nvim_get_current_buf()
  local start_pos = vim.fn.getpos("'<")
  local end_pos = vim.fn.getpos("'>")

  local start_line = start_pos[2]
  local start_col = start_pos[3]
  local end_line = end_pos[2]
  local end_col = end_pos[3]

  return {
    bufnr = bufnr,
    start_line = start_line,
    start_col = start_col,
    end_line = end_line,
    end_col = end_col,
  }
end

--- Sort items by priority level (low, medium, high) and then alphabetically by a key.
--- @param items table[] Array of items to sort
--- @param key_fn fun(item: table): string Function to extract the key from each item
--- @param priority_map? table<string, number> Optional custom priority map (defaults to {low=1, medium=2, high=3})
--- @return table[] sorted_items The sorted array (sorts in-place and returns the same array)
function M.sort_by_priority(items, key_fn, priority_map)
  local default_priority = 99

  table.sort(items, function(a, b)
    local a_key = key_fn(a)
    local b_key = key_fn(b)
    local a_priority = priority_map[a_key] or default_priority
    local b_priority = priority_map[b_key] or default_priority
    if a_priority ~= b_priority then
      return a_priority < b_priority
    end
    return a_key < b_key
  end)

  return items
end

--- Decode the UTF-8 sequence starting at `text:byte(byte)`.
--- Returns nil when the lead byte is invalid or the sequence is truncated.
--- @param text string
--- @param byte number 1-based position of a lead byte
--- @param len number #text, passed to avoid recomputation
--- @return number|nil sequence byte length
local function utf8_sequence_at(text, byte, len)
  local b = text:byte(byte)
  local sequence
  if b < 0x80 then
    sequence = 1
  elseif b >= 0xC2 and b <= 0xDF then
    sequence = 2
  elseif b >= 0xE0 and b <= 0xEF then
    sequence = 3
  elseif b >= 0xF0 and b <= 0xF4 then
    sequence = 4
  else
    return nil
  end
  if byte + sequence - 1 > len then
    return nil
  end
  return sequence
end

--- Length of `text` in UTF-16 code units.
--- Version-independent: `vim.str_utfindex(text, 'utf-16')` only accepts the
--- encoding argument on nvim 0.11+, so we count code units ourselves.
--- @param text string
--- @return number|nil unit count, nil when `text` contains invalid UTF-8
function M.utf16_length(text)
  local units = 0
  local byte = 1
  local len = #text
  while byte <= len do
    local sequence = utf8_sequence_at(text, byte, len)
    if not sequence then
      return nil
    end
    -- a code point above the BMP is one surrogate pair = two code units
    units = units + (sequence == 4 and 2 or 1)
    byte = byte + sequence
  end
  return units
end

--- Byte index (0-based) of the `utf16_index`-th UTF-16 code unit, matching
--- `vim.str_byteindex(text, 'utf-16', index, true)` on nvim 0.11+: an index
--- inside a surrogate pair resolves to the byte offset after that pair.
--- Invalid UTF-8 returns nil.
--- @param text string
--- @param utf16_index number
--- @return number|nil byte index
function M.byte_index_from_utf16(text, utf16_index)
  if utf16_index % 1 ~= 0 or utf16_index < 0 then
    return nil
  end
  local units = 0
  local byte = 1
  local len = #text
  while byte <= len do
    if units == utf16_index then
      return byte - 1
    end
    local sequence = utf8_sequence_at(text, byte, len)
    if not sequence then
      return nil
    end
    if units + (sequence == 4 and 2 or 1) > utf16_index then
      -- index starts inside a surrogate pair: resolve past it
      return byte + sequence - 1
    end
    units = units + (sequence == 4 and 2 or 1)
    byte = byte + sequence
  end
  if units == utf16_index then
    return byte - 1
  end
  return nil
end

--- True when `utf16_index` lands exactly on a UTF-16 code unit boundary of
--- `text`: on a unit start, not inside a surrogate pair.
--- @param text string
--- @param utf16_index number
--- @return boolean
function M.is_utf16_boundary(text, utf16_index)
  if utf16_index % 1 ~= 0 or utf16_index < 0 then
    return false
  end
  local units = 0
  local byte = 1
  local len = #text
  while byte <= len do
    if units == utf16_index then
      return true
    end
    local sequence = utf8_sequence_at(text, byte, len)
    if not sequence then
      return false
    end
    units = units + (sequence == 4 and 2 or 1)
    byte = byte + sequence
  end
  return units == utf16_index
end

--- UTF-16 code unit count of the prefix of `text` ending at or inside the
--- byte sequence containing `byte_index` — equivalent to
--- `vim.str_utfindex(text, 'utf-16', byte_index, true)` on nvim 0.11+,
--- including its behavior of resolving an offset inside a multi-byte
--- sequence to the end of that sequence. Invalid UTF-8 returns nil.
--- @param text string
--- @param byte_index number zero-based byte offset
--- @return number|nil utf16 code unit count
function M.utf16_index_from_byte(text, byte_index)
  if byte_index % 1 ~= 0 or byte_index < 0 or byte_index > #text then
    return nil
  end
  local units = 0
  local byte = 1
  local len = #text
  while byte <= len do
    local sequence = utf8_sequence_at(text, byte, len)
    if not sequence then
      return nil
    end
    if byte - 1 < byte_index and byte - 1 + sequence - 1 >= byte_index then
      -- offset falls inside this sequence: count the whole sequence
      return units + (sequence == 4 and 2 or 1)
    end
    if byte - 1 == byte_index then
      return units
    end
    units = units + (sequence == 4 and 2 or 1)
    byte = byte + sequence
  end
  return units
end

--- Kill a process tree by PID (children first, then parent).
--- SIGTERM is sent first, then SIGKILL immediately after as a backup.
--- Recursion is required: the running server spawns MCP/tool processes that
--- spawn children of their own (measured: serve -> node MCP -> node worker),
--- so a flat one-level walk leaks grandchildren as orphans.
--- @param pid number
function M.kill_pid(pid)
  local ok, children = pcall(vim.api.nvim_get_proc_children, pid)
  if ok and children and #children > 0 then
    for _, cid in ipairs(children) do
      M.kill_pid(cid)
    end
  end

  pcall(vim.uv.kill, pid, 15)
  pcall(vim.uv.kill, pid, 9)
end

return M
