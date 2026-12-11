local config = require('opencode.config')
local state = require('opencode.state')
local log = require('opencode.log')
local util = require('opencode.util')

local M = {}

-- Neovim 0.10 and 0.11 expose fs_stat at runtime but omit it from their Lua declarations.
---@type {fs_stat: fun(path: string): {type:string, mtime:{sec:integer,nsec:integer}}?}
local uv = vim.uv

---@class OpencodeProviderContext
---@field session_id? string
---@field cwd string
---@field buf? integer
---@field win? integer
---@field range? {start:integer, stop:integer}

---@class OpencodeContextProviderItem
---@field source? string
---@field text? string
---@field comment? string

---@class OpencodeContextProvider
---@field name string
---@field collect? fun(ctx:OpencodeProviderContext, opts:table):OpencodeContextProviderItem[]

---@type OpencodeContextProvider[]
local registered = {}

---@param provider OpencodeContextProvider
function M.register(provider)
  assert(type(provider.name) == 'string' and provider.name ~= '', 'Context provider needs a name')
  assert(provider.collect == nil or type(provider.collect) == 'function', 'Context provider collect must be a function')
  for _, entry in ipairs(registered) do
    assert(entry.name ~= provider.name, 'Context provider already registered: ' .. provider.name)
  end
  registered[#registered + 1] = { name = provider.name, collect = provider.collect }
end

function M.is_enabled(name, context_config)
  local explicit = vim.tbl_get(context_config or {}, 'providers', name, 'enabled')
  if explicit ~= nil then
    return explicit
  end
  if not config.context.enabled then
    return false
  end
  local toggle = vim.tbl_get(state.current_context_config or {}, 'providers', name, 'enabled')
  if toggle ~= nil then
    return toggle
  end
  return vim.tbl_get(config.context.providers, name, 'enabled') ~= false
end

function M.toggle(name)
  local enabled = not M.is_enabled(name)
  state.context.update_current_context_config(function(overrides)
    overrides.providers = overrides.providers or {}
    overrides.providers[name] = vim.tbl_extend('force', overrides.providers[name] or {}, { enabled = enabled })
  end)
end

---@param source? string
---@return string?
local function file_path(source)
  if source and util.is_absolute_path(source) then
    return vim.fn.resolve(vim.fn.fnamemodify(source, ':p'))
  end
end

---@param provider OpencodeContextProvider
---@param ctx OpencodeProviderContext
---@param explicit? OpencodeContextConfig
---@return OpencodeContextProviderItem[]
local function collect(provider, ctx, explicit)
  if not provider.collect then
    return {}
  end
  local options = vim.tbl_deep_extend(
    'force',
    {},
    config.context.providers[provider.name] or {},
    vim.tbl_get(state.current_context_config or {}, 'providers', provider.name) or {},
    vim.tbl_get(explicit or {}, 'providers', provider.name) or {}
  )
  options.enabled = nil
  local items = provider.collect(vim.deepcopy(ctx), vim.deepcopy(options --[[@as table]]))
  assert(type(items) == 'table' and vim.islist(items), 'expected a list of context items')
  for index, item in ipairs(items) do
    assert(type(item) == 'table', 'invalid item ' .. index)
    for _, key in ipairs({ 'source', 'text', 'comment' }) do
      assert(item[key] == nil or type(item[key]) == 'string', ('item %d: invalid %s'):format(index, key))
    end
    assert(item.text ~= nil or (item.source and item.source ~= ''), 'item ' .. index .. ': missing source or text')
    assert(
      not item.comment or item.text or file_path(item.source),
      'item ' .. index .. ': comment needs a file or text'
    )
  end
  return items
end

local function body(item)
  if not item.text then
    return item.comment
  end
  local width = 3
  for run in item.text:gmatch('`+') do
    width = math.max(width, #run + 1)
  end
  local fence = string.rep('`', width)
  return fence .. '\n' .. item.text .. '\n' .. fence .. (item.comment and '\n\nComment:\n' .. item.comment or '')
end

---Collect once, then decide against the same accepted snapshot for preview and submission.
---@param ctx OpencodeProviderContext
---@param context_config? OpencodeContextConfig
---@param previous? table<string,string>
function M.plan(ctx, context_config, previous)
  previous = previous or {}
  local plan = { groups = {}, parts = {}, files = {}, references = {}, covered = {}, fingerprints = {} }
  local seen = {}
  for _, provider in ipairs(registered) do
    local name = provider.name
    local group = { name = name, enabled = M.is_enabled(name, context_config), rows = {} }
    plan.groups[#plan.groups + 1] = group
    if group.enabled then
      local ok, items = pcall(collect, provider, ctx, context_config)
      if not ok then
        group.error = tostring(items)
        log.error('Context provider %s: %s', name, group.error)
      else
        ---@cast items OpencodeContextProviderItem[]
        for _, item in ipairs(items) do
          local label = item.source or name
          local row = { label = label, body = body(item) }
          group.rows[#group.rows + 1] = row
          local key = 'item:'
            .. vim.fn.sha256(vim.json.encode({ item.source or vim.NIL, item.text or vim.NIL, item.comment or vim.NIL }))
          local path = file_path(item.source)
          if item.text and path then
            plan.covered[path] = true
          elseif not item.text and path then
            plan.references[#plan.references + 1] = item.source
          end
          if seen[key] then
            row.status = 'duplicate: ' .. seen[key]
          else
            seen[key] = name
            if row.body then
              plan.fingerprints[key] = key
              row.status = previous[key] and 'unchanged' or 'send'
              if not previous[key] then
                plan.parts[#plan.parts + 1] = { text = row.body, source = { kind = 'provider', file_name = label } }
              end
            end
            if not item.text then
              row.path = path
              row.file_status = 'unavailable'
            end
          end
        end
      end
    end
  end
  local files = {}
  for _, group in ipairs(plan.groups) do
    for _, row in ipairs(group.rows) do
      local path = row.path
      if path then
        if plan.covered[path] then
          row.file_status = 'covered by snapshot'
        elseif files[path] then
          row.file_status = 'duplicate: ' .. files[path]
        else
          files[path] = group.name
          local stat = uv.fs_stat(path)
          if stat and (vim.fn.filereadable(path) == 1 or stat.type == 'directory') then
            local key = 'file:' .. path
            local version = ('%d:%d'):format(stat.mtime.sec, stat.mtime.nsec)
            plan.fingerprints[key] = version
            row.file_status = previous[key] == version and 'unchanged' or 'send'
            if previous[key] ~= version then
              plan.files[path] = true
            end
          end
        end
      end
      row.description = row.file_status and (row.file_status .. (row.status and ', comment: ' .. row.status or ''))
        or row.status
    end
  end
  return plan
end

return M
