local config = require('opencode.config')
local state = require('opencode.state')
local log = require('opencode.log')
local util = require('opencode.util')
local Promise = require('opencode.promise')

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
---@field collect? fun(ctx:OpencodeProviderContext, opts:table):OpencodeContextProviderItem[]|Promise<OpencodeContextProviderItem[]>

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

function M.names()
  return vim.tbl_map(function(provider)
    return provider.name
  end, registered)
end

---@param source? string
---@return string?
local function file_path(source)
  if source and util.is_absolute_path(source) then
    return vim.fn.resolve(vim.fn.fnamemodify(source, ':p'))
  end
end

local function validate(items)
  assert(type(items) == 'table' and vim.islist(items), 'expected a list of context items')
  for index, item in ipairs(items) do
    assert(type(item) == 'table', 'invalid item ' .. index)
    for _, key in ipairs({ 'source', 'text', 'comment' }) do
      assert(item[key] == nil or type(item[key]) == 'string', ('item %d: invalid %s'):format(index, key))
    end
    assert(item.text ~= nil or file_path(item.source), 'item ' .. index .. ': expected text or an absolute file path')
    assert(
      item.text ~= '' or (item.source and item.source ~= ''),
      'item ' .. index .. ': empty snapshot without source'
    )
  end
  return vim.deepcopy(items)
end

---Start each recipe in its own coroutine; a yielding or late recipe owns only its slot.
function M.collect(ctx, explicit)
  -- The launch loop holds one count so an immediate result cannot close the round.
  local slots, waiting = {}, 1
  local ready, waiters = Promise.new(), {}
  local timer = vim.defer_fn(function()
    Promise.detach(waiters)
    ready:resolve(true)
  end, 1000)
  local function complete()
    waiting = waiting - 1
    if waiting == 0 then
      timer:stop()
      timer:close()
      ready:resolve(true)
    end
  end
  for index = 1, #registered do
    local provider = registered[index]
    local collect, name = provider.collect, provider.name
    if collect and M.is_enabled(name, explicit) then
      local slot = { name = name }
      slots[#slots + 1] = slot
      waiting = waiting + 1
      local options = vim.tbl_deep_extend(
        'force',
        {},
        config.context.providers[name] or {},
        vim.tbl_get(state.current_context_config or {}, 'providers', name) or {},
        vim.tbl_get(explicit or {}, 'providers', name) or {}
      )
      options.enabled = nil
      local recipe_ctx = vim.deepcopy(ctx)
      Promise.spawn(function()
        local ok, items = pcall(function()
          local result = collect(recipe_ctx, vim.deepcopy(options --[[@as table]]))
          if not ready:is_resolved() then
            return validate(Promise.wrap(result):await(waiters))
          end
        end)
        if ready:is_resolved() then
          return
        end
        if ok then
          slot.items = items
        else
          local reason = type(items) == 'table' and items.stderr or items
          slot.error = type(reason) == 'string' and reason or vim.inspect(reason)
        end
        complete()
      end)
    end
  end
  complete()
  return function()
    ready:await()
    return slots
  end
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

---Only submission compares collected values with the last accepted snapshot.
---@param previous? table<string,string>
function M.plan(slots, previous)
  previous = previous or {}
  local plan = { parts = {}, files = {}, references = {}, covered = {}, fingerprints = {} }
  for _, slot in ipairs(slots) do
    if not slot.items then
      log.notify(('Context provider %s omitted: %s'):format(slot.name, slot.error or 'timed out'), vim.log.levels.WARN)
    end
    for _, item in ipairs(slot.items or {}) do
      local path = file_path(item.source)
      if path and item.text then
        plan.covered[path] = true
      elseif path then
        plan.references[#plan.references + 1] = item.source
      end
      local text = body(item)
      if text then
        local key = 'item:'
          .. vim.fn.sha256(vim.json.encode({ item.source or vim.NIL, item.text or vim.NIL, item.comment or vim.NIL }))
        if not previous[key] and not plan.fingerprints[key] then
          plan.parts[#plan.parts + 1] =
            { text = text, source = { kind = 'provider', file_name = item.source or slot.name } }
        end
        plan.fingerprints[key] = key
      end
    end
  end
  for _, source in ipairs(plan.references) do
    local path = file_path(source) --[[@as string]]
    local stat = uv.fs_stat(path)
    if not plan.covered[path] and stat and (stat.type == 'directory' or vim.fn.filereadable(path) == 1) then
      local key, version = 'file:' .. path, ('%d:%d'):format(stat.mtime.sec, stat.mtime.nsec)
      plan.fingerprints[key] = version
      plan.files[path] = previous[key] ~= version
    end
  end
  return plan
end

return M
