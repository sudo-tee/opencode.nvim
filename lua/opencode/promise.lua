---@generic T
---@class Promise<T>
---@field __index Promise<T>
---@field _resolved boolean
---@field _rejected boolean
---@field _value T
---@field _error any
---@field _then_callbacks fun(value: T)[]
---@field _catch_callbacks fun(err: any)[]
---@field _coroutines thread[]
local Promise = {}
Promise.__index = Promise

---Resume waiting coroutines with result
---@param coroutines thread[]
local function resume_coroutines(coroutines)
  for _, co in ipairs(coroutines) do
    vim.schedule(function()
      if coroutine.status(co) == 'suspended' then
        coroutine.resume(co)
      end
    end)
  end
end

---Create a waitable promise that can be resolved or rejected later
---@return Promise<T>
function Promise.new()
  local self = setmetatable({
    _resolved = false,
    _rejected = false,
    _value = nil,
    _error = nil,
    _then_callbacks = {},
    _catch_callbacks = {},
    _coroutines = {},
  }, Promise)
  return self
end

---@param value T
---@return Promise<T>
function Promise:resolve(value)
  if self._resolved then
    return self
  end
  self._value = value
  self._resolved = true

  local schedule_then = vim.schedule_wrap(function(cb, v)
    cb(v)
  end)
  for _, callback in ipairs(self._then_callbacks) do
    schedule_then(callback, value)
  end

  resume_coroutines(self._coroutines)
  self._then_callbacks = {}
  self._catch_callbacks = {}
  self._coroutines = {}

  return self
end

---@param err any
---@return Promise<T>
function Promise:reject(err)
  if self._resolved then
    return self
  end
  self._error = err
  self._rejected = true
  self._resolved = true

  local schedule_catch = vim.schedule_wrap(function(cb, e)
    cb(e)
  end)
  for _, callback in ipairs(self._catch_callbacks) do
    schedule_catch(callback, err)
  end

  resume_coroutines(self._coroutines)
  self._then_callbacks = {}
  self._catch_callbacks = {}
  self._coroutines = {}

  return self
end

---@generic U
---@param callback fun(value: T): U
---@return Promise<U>
function Promise:and_then(callback)
  if not callback then
    error('callback is required')
  end

  local new_promise = Promise.new()

  local handle_callback = function(value)
    local ok, result = pcall(callback, value)
    if not ok then
      new_promise:reject(result)
      return
    end

    if Promise.is_promise(result) then
      result
        :and_then(function(val)
          new_promise:resolve(val)
        end)
        :catch(function(err)
          new_promise:reject(err)
        end)
    else
      new_promise:resolve(result)
    end
  end

  if self._resolved and not self._rejected then
    local schedule_then = vim.schedule_wrap(handle_callback)
    schedule_then(self._value)
  elseif self._resolved and self._rejected then
    new_promise:reject(self._error)
  else
    table.insert(self._then_callbacks, handle_callback)
    table.insert(self._catch_callbacks, function(err)
      new_promise:reject(err)
    end)
  end

  return new_promise
end

---@param error_callback fun(err: any): any | Promise<any> | nil
---@return Promise<T>
function Promise:catch(error_callback)
  local new_promise = Promise.new()

  local handle_error = function(err)
    local ok, result = pcall(error_callback, err)
    if not ok then
      new_promise:reject(result)
      return
    end

    if Promise.is_promise(result) then
      result
        :and_then(function(val)
          new_promise:resolve(val)
        end)
        :catch(function(e)
          new_promise:reject(e)
        end)
    else
      new_promise:resolve(result)
    end
  end

  local handle_success = function(value)
    new_promise:resolve(value)
  end

  if self._resolved and self._rejected then
    local schedule_catch = vim.schedule_wrap(handle_error)
    schedule_catch(self._error)
  elseif self._resolved and not self._rejected then
    new_promise:resolve(self._value)
  else
    table.insert(self._catch_callbacks, handle_error)
    table.insert(self._then_callbacks, handle_success)
  end

  return new_promise
end

---Execute a callback regardless of whether the promise resolves or rejects
---The callback is called without any arguments and its return value is ignored
---@param callback fun(): nil
---@return Promise<T>
function Promise:finally(callback)
  local new_promise = Promise.new()

  local handle_finally = function()
    local ok, err = pcall(callback)
    -- Ignore callback errors and result, finally doesn't change the promise chain
    if not ok then
      -- Log error but don't propagate it
      vim.notify('Error in finally callback: ' .. tostring(err), vim.log.levels.WARN)
    end
  end

  local handle_success = function(value)
    handle_finally()
    new_promise:resolve(value)
  end

  local handle_error = function(err)
    handle_finally()
    new_promise:reject(err)
  end

  if self._resolved and not self._rejected then
    -- Promise already resolved successfully
    local schedule_finally = vim.schedule_wrap(handle_success)
    schedule_finally(self._value)
  elseif self._resolved and self._rejected then
    -- Promise already rejected
    local schedule_finally = vim.schedule_wrap(handle_error)
    schedule_finally(self._error)
  else
    -- Promise still pending, add callbacks
    table.insert(self._then_callbacks, handle_success)
    table.insert(self._catch_callbacks, handle_error)
  end

  return new_promise
end

local function result_of(promise)
  if promise._rejected then
    error(promise._error, 0)
  end
  return promise._value
end

--- Synchronously wait for the promise to resolve or reject
--- This will block the main thread, so use with caution
--- But is useful for synchronous code paths that need the result
---@generic T
---@param timeout integer|nil Timeout in milliseconds (default: 5000)
---@param interval integer|nil Interval in milliseconds to check (default: 20)
---@return T
function Promise:wait(timeout, interval)
  if not self._resolved then
    timeout = timeout or 5000
    if not vim.wait(timeout, function()
      return self._resolved
    end, interval or 20) then
      error('Promise timed out after ' .. timeout .. 'ms')
    end
  end
  return result_of(self)
end

-- Tries to get the value without waiting
-- Useful for status checks where you don't want to block
---@generic T
---@return T
function Promise:peek()
  return self._value
end

function Promise:is_resolved()
  return self._resolved
end

function Promise:is_rejected()
  return self._rejected
end

---Await the promise from within a coroutine
---This function can only be called from within `coroutine.create` or `Promise.spawn` or `Promise.async`
---This will yield the coroutine until the promise resolves or rejects
---@generic T
---@param waiters? table<thread, Promise<any>> Owner of a bounded group of waits
---@return T
function Promise:await(waiters)
  if self._resolved then
    return result_of(self)
  end
  local co = assert(coroutine.running(), 'await() can only be called from within a coroutine')
  table.insert(self._coroutines, co)
  if waiters then
    waiters[co] = self
  end

  ---@diagnostic disable-next-line: await-in-sync
  coroutine.yield()
  if waiters then
    waiters[co] = nil
  end

  return result_of(self)
end

---Release only this group's suspended readers. The producer and other readers keep running.
---@param waiters table<thread, Promise<any>>
function Promise.detach(waiters)
  for co, promise in pairs(waiters) do
    waiters[co] = nil
    for i, reader in ipairs(promise._coroutines) do
      if reader == co then
        table.remove(promise._coroutines, i)
        break
      end
    end
  end
end

---@param obj any
---@return_cast obj Promise<T>
function Promise.is_promise(obj)
  return type(obj) == 'table' and type(obj.and_then) == 'function' and type(obj.catch) == 'function'
end

---@param obj T | Promise<T>
---@return Promise<T>
---@return_cast T Promise<T>
function Promise.wrap(obj)
  if Promise.is_promise(obj) then
    return obj --[[@as Promise<T>]]
  else
    return Promise.new():resolve(obj)
  end
end

---Run an async function in a coroutine
---The function can use promise:await() to wait for promises
---@generic T
---@param fn fun(): T
---@return Promise<T>
---@return_cast T Promise<T>
function Promise.spawn(fn)
  local promise = Promise.new()

  local co = coroutine.create(function()
    local ok, result = pcall(fn)
    if not ok then
      promise:reject(result)
    else
      if Promise.is_promise(result) then
        result
          :and_then(function(val)
            promise:resolve(val)
          end)
          :catch(function(err)
            promise:reject(err)
          end)
      else
        promise:resolve(result)
      end
    end
  end)

  local ok, err = coroutine.resume(co)
  if not ok then
    promise:reject(err)
  end

  return promise
end

---Wrap a function to run asynchronously
---Takes a function and returns a wrapped version that returns a Promise
---@generic T
---@param fn fun(...): T
---@return fun(...): Promise<T>
function Promise.async(fn)
  return function(...)
    -- Capture both args and count to handle nil values correctly
    local n = select('#', ...)
    local args = { ... }
    return Promise.spawn(function()
      return fn(unpack(args, 1, n))
    end)
  end
end

---Wrap vim.system in a promise
---@generic T
---@param cmd table vim.system cmd options
---@param opts table|nil vim.system opts
---@return Promise<T>
function Promise.system(cmd, opts)
  local p = Promise.new()

  vim.system(cmd, opts or {}, function(result)
    if result.code == 0 then
      p:resolve(result)
    else
      p:reject(result)
    end
  end)

  return p
end

---Wait for all promises to resolve
---Returns a promise that resolves with a table of all results
---If any promise rejects, the returned promise rejects with that error
---@generic T
---@param promises Promise<T>[]
---@return Promise<T[]>
function Promise.all(promises)
  return Promise.spawn(function()
    local results = {}
    for i, promise in ipairs(promises) do
      results[i] = promise:await()
    end
    return results
  end)
end

---Create a promise that resolves after a delay.
---@param ms number Delay in milliseconds
---@return Promise<boolean>
function Promise.delay(ms)
  local delay = Promise.new()
  vim.defer_fn(function()
    pcall(delay.resolve, delay, true)
  end, ms)
  return delay
end

---Retry a promise-returning operation on failure.
---@generic T
---@param factory fun(): Promise<T> Creates a fresh promise per attempt
---@param max_retries number Total attempts (1 = no retry)
---@param delay_ms number Delay between retries in milliseconds
---@param should_retry? fun(err: any): boolean Stop immediately for errors this predicate rejects.
---@return Promise<T>
function Promise.retry(factory, max_retries, delay_ms, should_retry)
  return Promise.spawn(function()
    local last_err
    for i = 1, max_retries do
      local ok, result = pcall(function()
        return factory():await()
      end)
      if ok then
        return result
      end
      last_err = result
      if should_retry and not should_retry(result) then
        break
      end
      if i < max_retries then
        Promise.delay(delay_ms):await()
      end
    end
    return Promise.new():reject(last_err)
  end)
end

return Promise
