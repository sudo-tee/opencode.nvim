local config_file = require('opencode.config_file')
local Promise = require('opencode.promise')
local state = require('opencode.state')
local stub = require('luassert.stub')

describe('config_file.setup', function()
  local original_schedule
  local original_server

  local function set_operations(operations)
    state.jobs.set_server({
      operations = operations,
      is_ready = function()
        return true
      end,
      check_health = function()
        return Promise.new():resolve(true)
      end,
    })
  end

  before_each(function()
    original_schedule = vim.schedule
    vim.schedule = function(fn)
      fn()
    end
    original_server = state.opencode_server
    config_file.config_promise = nil
    config_file.project_promise = nil
    config_file.providers_promise = nil
  end)

  after_each(function()
    vim.schedule = original_schedule
    state.jobs.set_server(original_server)
  end)

  it('lazily loads config when accessed', function()
    Promise.spawn(function()
      local get_config_called, get_project_called = false, false
      local cfg = { agent = { ['a1'] = { mode = 'primary' } } }
      set_operations({
        get_config = function()
          get_config_called = true
          return Promise.new():resolve(cfg)
        end,
        get_current_project = function()
          get_project_called = true
          return Promise.new():resolve({ id = 'p1', name = 'P', path = '/tmp' })
        end,
      })

      -- Promises should not be set up during setup (lazy loading)
      assert.falsy(config_file.config_promise)
      assert.falsy(config_file.project_promise)

      -- Accessing config should trigger lazy loading
      local resolved_cfg = config_file.get_opencode_config():await()
      assert.same(cfg, resolved_cfg)
      assert.True(get_config_called)

      -- Project should be loaded when accessed
      local project = config_file.get_opencode_project():await()
      assert.True(get_project_called)
    end):wait()
  end)

  it('gets primary agents from the selected protocol', function()
    Promise.spawn(function()
      set_operations({
        list_primary_agents = function()
          return Promise.new():resolve({
            'orchestrator',
            'study',
          })
        end,
      })

      assert.same({ 'orchestrator', 'study' }, config_file.get_opencode_agents():await())
    end):wait()
  end)

  for _, case in ipairs({
    { 'get_config', config_file.get_opencode_config, { model = 'p/build' } },
    { 'list_primary_agents', config_file.get_opencode_agents, { 'build' } },
  }) do
    it('retries ' .. case[1] .. ' on the captured connection and directory', function()
      local locations = {}
      local target = { location = { directory = '/original' } }
      set_operations({
        [case[1]] = function(connection, location)
          assert.equals(target.connection, connection)
          locations[#locations + 1] = location.directory
          if #locations == 1 then
            set_operations({})
            return Promise.new():reject('temporarily unavailable')
          end
          return Promise.new():resolve(case[3])
        end,
      })
      target.connection = state.opencode_server
      assert.same(case[3], case[2](target):wait())
      assert.same({ '/original', '/original' }, locations)
    end)
  end

  it('retries an empty primary-agent response while the server initializes', function()
    local original_defer_fn = vim.defer_fn
    local attempts = 0
    vim.defer_fn = function(callback)
      callback()
    end

    set_operations({
      list_primary_agents = function()
        attempts = attempts + 1
        return Promise.new():resolve(attempts < 3 and {} or { 'build' })
      end,
    })

    local agents = config_file.get_opencode_agents():wait()

    vim.defer_fn = original_defer_fn
    assert.same({ 'build' }, agents)
    assert.equals(3, attempts)
  end)

  local function catalog_with(id)
    return { providers = { { id = 'provider', models = { [id] = { id = id } } } }, default = {} }
  end

  it('asks the server again when the model catalog is refreshed', function()
    Promise.spawn(function()
      local calls = 0
      set_operations({
        get_model_catalog = function()
          calls = calls + 1
          return Promise.new():resolve(catalog_with('model-' .. calls))
        end,
      })

      config_file.get_opencode_providers():await()
      assert.is_not_nil(config_file.get_model_info('provider', 'model-1'))

      config_file.get_opencode_providers():await()
      assert.equals(1, calls)

      config_file.get_opencode_providers({ refresh = true }):await()
      assert.equals(2, calls)
      assert.is_nil(config_file.get_model_info('provider', 'model-1'))
      assert.is_not_nil(config_file.get_model_info('provider', 'model-2'))
    end):wait()
  end)

  it('reuses the catalog read already in flight when refreshed', function()
    Promise.spawn(function()
      local calls = 0
      local pending = Promise.new()
      set_operations({
        get_model_catalog = function()
          calls = calls + 1
          return pending
        end,
      })

      local first = config_file.get_opencode_providers()
      local refreshed = config_file.get_opencode_providers({ refresh = true })

      pending:resolve(catalog_with('model'))
      assert.is_not_nil(first:await())
      assert.is_not_nil(refreshed:await())
      assert.is_not_nil(config_file.get_model_info('provider', 'model'))
      assert.equals(1, calls)
    end):wait()
  end)

  it('keeps the refreshed catalog when the read it replaced fails', function()
    local queued = {}
    vim.schedule = function(fn)
      queued[#queued + 1] = fn
    end

    local calls = 0
    set_operations({
      get_model_catalog = function()
        calls = calls + 1
        if calls == 1 then
          return Promise.new():reject('server went away')
        end
        return Promise.new():resolve(catalog_with('model'))
      end,
    })

    config_file.get_opencode_providers()
    local stale = config_file.providers_promise
    -- Deliver the failure up to the point where its handler is queued, not run.
    local steps = 0
    while #queued > 0 and not stale:is_rejected() and steps < 50 do
      steps = steps + 1
      table.remove(queued, 1)()
    end
    assert.is_true(stale:is_rejected())

    local refreshed = config_file.get_opencode_providers({ refresh = true })
    local kept = config_file.providers_promise

    -- The failed read's handler runs only now, after the refresh replaced it.
    while #queued > 0 do
      local batch = queued
      queued = {}
      for _, fn in ipairs(batch) do
        fn()
      end
    end
    vim.schedule = function(fn)
      fn()
    end

    assert.is_not_nil(kept)
    assert.equals(kept, config_file.providers_promise)
    assert.is_not_nil(config_file.get_model_info('provider', 'model'))
    assert.equals(2, calls)
    refreshed:wait()
  end)

  it('gets subagents from the selected protocol', function()
    Promise.spawn(function()
      set_operations({
        list_subagents = function()
          return Promise.new():resolve({ 'explore', 'coder' })
        end,
      })
      assert.same({ 'explore', 'coder' }, config_file.get_subagents():await())
    end):wait()
  end)

  it('normalizes V2 model variants by id', function()
    Promise.spawn(function()
      set_operations({
        get_model_catalog = function()
          return Promise.new():resolve({
            providers = {
              {
                id = 'provider',
                models = {
                  model = {
                    variants = {
                      { id = 'low', settings = { effort = 'low' } },
                      { id = 'high', settings = { effort = 'high' } },
                    },
                  },
                },
              },
            },
            default = {},
          })
        end,
      })

      config_file.get_opencode_providers():await()
      local model = config_file.get_model_info('provider', 'model')
      assert.same({ effort = 'low' }, model.variants.low.settings)
      assert.same({ effort = 'high' }, model.variants.high.settings)
      assert.is_nil(model.variants[1])
    end):wait()
  end)

  it('starts the server before fetching a resource', function()
    local server_job = require('opencode.server_job')
    local original_server = state.opencode_server
    local connection = {
      operations = {
        list_primary_agents = function()
          return Promise.new():resolve({ 'build' })
        end,
      },
    }
    local ensure_server = stub(server_job, 'ensure_server').returns(Promise.new():resolve(connection))
    state.jobs.clear_server()

    local agents = config_file.get_opencode_agents():wait()

    assert.same({ 'build' }, agents)
    assert.stub(ensure_server).was_called()

    ensure_server:revert()
    state.jobs.set_server(original_server)
  end)

  it('get_opencode_project returns project', function()
    Promise.spawn(function()
      local project = { id = 'p1', name = 'X' }
      set_operations({
        get_config = function()
          return Promise.new():resolve({ agent = {} })
        end,
        get_current_project = function()
          return Promise.new():resolve(project)
        end,
      })
      local proj = config_file.get_opencode_project():await()
      assert.same(project, proj)
    end):wait()
  end)
end)
