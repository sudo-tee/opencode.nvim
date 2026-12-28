local state = require('opencode.state')
local store = require('opencode.state.store')
local Promise = require('opencode.promise')
local M = {}

function M.successful_submission(message)
  local result = { kind = 'reply', input_id = 'msg-user', message = message or { id = 'msg-reply' } }
  result.completion = Promise.new():resolve(vim.tbl_extend('force', {}, result))
  return Promise.new():resolve(result)
end

function M.mock_connection()
  local connection = { protocol = 'v1', operations = {}, observations = {}, session_facts = {} }
  connection.url = 'http://127.0.0.1:4000'
  function connection:is_ready()
    return true
  end
  function connection:can_release_process()
    return false
  end
  function connection:check_health()
    return Promise.new():resolve(true)
  end
  connection.operations.create_session = function(_, _, input)
    return Promise.new():resolve({
      id = input and input.title or 'new-session',
      title = input and input.title or 'new-session',
      time = { updated = 2 },
    })
  end
  connection.operations.delete_session = function()
    return Promise.new():resolve(true)
  end
  connection.operations.list_sessions_project = function()
    return Promise.new():resolve({ { id = 'test-session', title = 'test-session', time = { updated = 2 } } })
  end
  connection.operations.list_sessions_global = connection.operations.list_sessions_project
  connection.operations.get_session = function(_, id)
    return Promise.new():resolve({ id = id, title = id, time = { updated = 2 } })
  end
  connection.operations.get_config = function()
    return Promise.new():resolve({ model = 'gpt-4' })
  end
  connection.operations.list_primary_agents = function()
    return Promise.new():resolve({ 'build' })
  end
  function connection:observe(ref)
    local existing = self.observations[ref.id]
    if existing then
      return existing
    end
    local fact =
      vim.tbl_deep_extend('force', { id = ref.id, location = ref.location }, self.session_facts[ref.id] or {})
    ---@cast fact table
    local observed = require('opencode.protocols.observation').new_state(fact)
    observed.sync.session.state = 'current'
    local observation = {
      _state = observed,
      submit = function(self, _, _, _, dispatch)
        if self._connection.protocol == 'v2' and dispatch and not dispatch() then
          return Promise.new():resolve(false)
        end
        return M.successful_submission()
      end,
      interrupt = function()
        return Promise.new():resolve(true)
      end,
      watch = function()
        return function() end
      end,
    }
    function observation:validate_message_options(opts, default_system)
      if self._connection.protocol == 'v2' then
        require('opencode.protocols.v2.observation.actions').validate_message_options(opts, default_system)
      end
    end
    function observation:prepare_message(opts, selected)
      if self._connection.protocol == 'v2' then
        return { skills = opts.skills }, {}
      end
      return require('opencode.protocols.v1.observation').prepare_message(opts, selected)
    end
    observation._connection = self
    -- Specs flip connection.protocol after observing, so the flag follows it.
    setmetatable(observation, {
      __index = function(current, key)
        if key == 'needs_message_defaults' then
          return current._connection.protocol == 'v1'
        end
      end,
    })
    function observation:read()
      return self._state
    end
    self.observations[ref.id] = observation
    return observation
  end
  state.jobs.set_server(connection)
  return connection
end

function M.review_comment(file, session_id, code)
  return {
    id = 17,
    file = file,
    session_id = session_id,
    side = 'after',
    start_line = 1,
    end_line = 1,
    anchor_side_line = 1,
    context_before = {},
    context_after = {},
    code = code,
    comment = 'version-one',
  }
end

function M.record_submissions(observation, first_admission)
  local requests, submit = {}, observation.submit
  observation.submit = function(self, request, selected, bind, dispatch)
    requests[#requests + 1] = request
    if #requests == 1 and first_admission then
      if self._connection.protocol == 'v2' and dispatch then
        assert(dispatch())
      end
      return first_admission
    end
    return submit(self, request, selected, bind, dispatch)
  end
  return requests
end

function M.snapshot_state()
  return {
    state = vim.deepcopy(state),
    system = vim.system,
    executable = vim.fn.executable,
    schedule = vim.schedule,
  }
end

function M.restore_state(snapshot)
  for k, v in pairs(snapshot.state) do
    store.set(k, v)
  end

  vim.system = snapshot.system
  vim.fn.executable = snapshot.executable
  vim.schedule = snapshot.schedule
end

return M
