local config = require('opencode.config')
local state = require('opencode.state')
local log = require('opencode.log')
local util = require('opencode.util')
local Promise = require('opencode.promise')

local M = {}

---@class OpencodeProviderContext
---@field session_id? string
---@field cwd string
---@field buf? integer
---@field win? integer
---@field ranges OpencodeSelectionRange[] Active visual range or pending ranges in the captured buffer.

---@class OpencodeContextProviderItem
---@field source? string
---@field text? string
---@field comment? string

---@class OpencodeContextProvider
---@field name string
---@field empty_message? string Sent once when a previously nonempty source reports an empty list.
---@field collect fun(ctx:OpencodeProviderContext, opts:table):OpencodeContextProviderItem[]|nil|Promise<OpencodeContextProviderItem[]|nil>

---@type OpencodeContextProvider[]
local registered = {}

---@param provider OpencodeContextProvider
function M.register(provider)
  assert(type(provider.name) == 'string' and provider.name ~= '', 'Context provider needs a name')
  assert(type(provider.collect) == 'function', 'Context provider collect must be a function')
  assert(
    provider.empty_message == nil or (type(provider.empty_message) == 'string' and provider.empty_message ~= ''),
    'Expected a nonempty empty_message'
  )
  for _, entry in ipairs(registered) do
    assert(entry.name ~= provider.name, 'Context provider already registered: ' .. provider.name)
  end
  registered[#registered + 1] =
    { name = provider.name, collect = provider.collect, empty_message = provider.empty_message }
end

function M.options(name, context_config)
  local explicit = vim.tbl_get(context_config or {}, 'providers', name)
  local tab = vim.tbl_get(state.current_context_config or {}, 'providers', name)
  local global = vim.tbl_get(config.context, 'providers', name)
  for _, options in pairs({ explicit, tab, global }) do
    if type(options) ~= 'table' then
      return nil, 'expected a provider settings table'
    end
    if options.enabled ~= nil and type(options.enabled) ~= 'boolean' then
      return nil, 'expected enabled to be boolean'
    end
  end
  if not config.context.enabled and not (explicit and explicit.enabled) then
    return nil
  end
  local options = vim.tbl_deep_extend('force', {}, global or {}, tab or {}, explicit or {})
  if options.enabled == false then
    return nil
  end
  options.enabled = nil
  return options
end

function M.toggle(name)
  local enabled = not M.options(name)
  state.context.update_current_context_config({ providers = { [name] = { enabled = enabled } } })
end

function M.names()
  return vim.tbl_map(function(provider)
    return provider.name
  end, registered)
end

local function validate(items, resolved)
  assert(type(items) == 'table' and vim.islist(items), 'expected a list of context items')
  for index, item in ipairs(items) do
    assert(type(item) == 'table', 'invalid item ' .. index)
    for _, key in ipairs({ 'source', 'text', 'comment' }) do
      assert(item[key] == nil or type(item[key]) == 'string', ('item %d: invalid %s'):format(index, key))
    end
    assert(not item.source or not item.source:find('\0', 1, true), 'item ' .. index .. ': invalid source')
    local path = item.source and resolved[item.source]
    assert(item.text ~= nil or path, 'item ' .. index .. ': expected text or an absolute file path')
    assert(
      item.text ~= '' or (item.source and item.source ~= ''),
      'item ' .. index .. ': empty snapshot without source'
    )
  end
  return vim.deepcopy(items)
end

-- A shared producer needs only one callback, however many submissions time out before it settles.
local observers = setmetatable({}, { __mode = 'k' })

local function observe(promise)
  local readers = observers[promise]
  if not readers then
    readers = {}
    observers[promise] = readers
    promise:finally(function()
      observers[promise] = nil
      local ok, items = pcall(promise.await, promise)
      for slot, finish in pairs(readers) do
        finish(slot, ok, items)
      end
    end)
  end
  return readers
end

---Collectors must return immediately; only returned Promises may outlive the call.
function M.collect(ctx, explicit)
  ---@type table<string, string|false>
  local resolved = vim.defaulttable(function(source)
    return util.is_absolute_path(source) and vim.fn.resolve(vim.fn.fnamemodify(source, ':p'))
  end)
  -- The launch loop holds one count so an immediate result cannot close the round.
  local slots, waiting = {}, 1
  local ready, waiters = Promise.new(), {}
  local timer = vim.defer_fn(function()
    for slot, readers in pairs(waiters) do
      readers[slot] = nil
      waiters[slot] = nil
    end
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
  for _, provider in ipairs(registered) do
    local ok, options = pcall(function()
      local values, err = M.options(provider.name, explicit)
      assert(not err, err)
      return vim.deepcopy(values)
    end)
    local slot = { provider = provider }
    slots[#slots + 1] = slot
    if not ok then
      slot.error = tostring(options)
    elseif options then
      slot.options = options
      slot.error = 'timed out'
    end
  end
  local function finish(slot, ok, items)
    waiters[slot] = nil
    if ready:is_resolved() then
      return
    end
    if ok and items ~= nil then
      ok, items = pcall(validate, items, resolved)
    end
    if ok then
      slot.items = items
      slot.error = nil
    else
      local reason = type(items) == 'table' and items.stderr or items
      slot.error = type(reason) == 'string' and reason or vim.inspect(reason)
    end
    complete()
  end
  -- Vim invokes the callback on the main Lua thread even when the sender is a coroutine.
  vim.fn.call(function()
    for _, slot in ipairs(slots) do
      if slot.options then
        waiting = waiting + 1
        local ok, result = pcall(slot.provider.collect, vim.deepcopy(ctx), slot.options)
        if ready:is_resolved() then
          break
        end
        if ok and getmetatable(result) == Promise then
          ---@cast result Promise<OpencodeContextProviderItem[]|nil>
          if result:is_resolved() then
            finish(slot, pcall(result.await, result))
          else
            local readers = observe(result)
            readers[slot], waiters[slot] = finish, readers
          end
        else
          finish(slot, ok, result)
        end
      end
    end
  end, {})
  complete()
  return function()
    ready:await()
    return slots, resolved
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
function M.plan(slots, resolved, previous, files, fingerprints)
  previous = previous or {}
  local plan = { parts = {}, fingerprints = fingerprints }
  for _, slot in ipairs(slots) do
    local provider = slot.provider
    local clear_key = 'clear:' .. provider.name
    if slot.error then
      log.notify(('Context provider %s omitted: %s'):format(provider.name, slot.error), vim.log.levels.WARN)
    end
    -- A skipped or failed collection says nothing about the last accepted contents.
    local notice = previous[clear_key]
    if slot.items and #slot.items == 0 and notice then
      plan.parts[#plan.parts + 1] = { text = notice, source = { kind = 'provider', file_name = provider.name } }
      notice = nil
    end
    for _, item in ipairs(slot.items or {}) do
      local path = item.source and resolved[item.source]
      local file = path and files[path]
      local text = body(item)
      if text or (file and file.available) then
        notice = provider.empty_message
      end
      if text then
        local key = 'item:'
          .. vim.fn.sha256(
            vim.json.encode({ path or item.source or vim.NIL, item.text or vim.NIL, item.comment or vim.NIL })
          )
        if not plan.fingerprints[key] and (not previous[key] or (item.text and file and file.mentions)) then
          plan.parts[#plan.parts + 1] =
            { text = text, source = { kind = 'provider', file_name = item.source or provider.name } }
        end
        plan.fingerprints[key] = key
      end
    end
    plan.fingerprints[clear_key] = notice
  end
  return plan
end

return M
