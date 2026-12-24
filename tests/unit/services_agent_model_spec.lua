local loaded = rawget(_G, '__opencode_service_spec_loaded') or {}
_G.__opencode_service_spec_loaded = loaded
if loaded.services_agent_model_spec then
  return
end
loaded.services_agent_model_spec = true

local agent_model = require('opencode.services.agent_model')
local config_file = require('opencode.config_file')
local state = require('opencode.state')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local assert = require('luassert')

describe('opencode.services.agent_model', function()
  local original_server

  local function set_observation(session, entries)
    local observed = {
      session = vim.deepcopy(session),
      entry_order = {},
      entries_by_id = {},
    }
    for _, entry in ipairs(entries or {}) do
      observed.entry_order[#observed.entry_order + 1] = entry.id
      observed.entries_by_id[entry.id] = entry
    end
    local observation = {
      read = function()
        return observed
      end,
    }
    state.jobs.set_server({
      is_ready = function()
        return true
      end,
      observe = function()
        return observation
      end,
    })
    state.session.set_active(session)
  end

  before_each(function()
    original_server = state.opencode_server
  end)

  after_each(function()
    state.session.clear_active()
    state.jobs.set_server(original_server)
  end)

  it('sets current model from config file when mode has a model configured', function()
    local agents_promise = Promise.new()
    agents_promise:resolve({ 'plan', 'build', 'custom' })
    local config_promise = Promise.new()
    config_promise:resolve({
      agent = {
        custom = {
          model = 'anthropic/claude-3-opus',
        },
      },
      model = 'gpt-4',
    })

    stub(config_file, 'get_opencode_agents').returns(agents_promise)
    stub(config_file, 'get_opencode_config').returns(config_promise)

    state.store.set('current_mode', nil)
    state.store.set('current_model', nil)
    state.store.set('user_mode_model_map', {})

    local original_server = state.opencode_server
    state.jobs.set_server({ protocol = 'v1' })
    local promise = agent_model.switch_to_mode('custom')
    local success = promise:wait()
    state.jobs.set_server(original_server)

    assert.is_true(success)
    assert.equal('custom', state.current_mode)
    assert.equal('anthropic/claude-3-opus', state.current_model)

    config_file.get_opencode_agents:revert()
    config_file.get_opencode_config:revert()
  end)

  it('returns false when mode is invalid', function()
    local agents_promise = Promise.new()
    agents_promise:resolve({ 'plan', 'build' })

    stub(config_file, 'get_opencode_agents').returns(agents_promise)

    local promise = agent_model.switch_to_mode('nonexistent')
    local success = promise:wait()

    assert.is_false(success)

    config_file.get_opencode_agents:revert()
  end)

  it('returns false when mode is empty', function()
    local promise = agent_model.switch_to_mode('')
    local success = promise:wait()
    assert.is_false(success)

    promise = agent_model.switch_to_mode(nil)
    success = promise:wait()
    assert.is_false(success)
  end)

  it('respects user_mode_model_map priority: uses model stored in mode_model_map for mode', function()
    local agents_promise = Promise.new()
    agents_promise:resolve({ 'plan', 'build' })
    local config_promise = Promise.new()
    config_promise:resolve({
      agent = {
        plan = { model = 'gpt-4' },
      },
      model = 'gpt-3',
    })
    stub(config_file, 'get_opencode_agents').returns(agents_promise)
    stub(config_file, 'get_opencode_config').returns(config_promise)

    state.store.set('current_mode', nil)
    state.store.set('current_model', 'should-be-overridden')
    state.store.set('user_mode_model_map', { plan = 'anthropic/claude-3-haiku' })

    local promise = agent_model.switch_to_mode('plan')
    local success = promise:wait()
    assert.is_true(success)
    assert.equal('plan', state.current_mode)
    assert.equal('anthropic/claude-3-haiku', state.current_model)

    config_file.get_opencode_agents:revert()
    config_file.get_opencode_config:revert()
  end)

  it('falls back to config model if nothing else matches', function()
    local agents_promise = Promise.new()
    agents_promise:resolve({ 'plan', 'build' })
    local config_promise = Promise.new()
    config_promise:resolve({
      agent = {
        plan = {},
      },
      model = 'default-model',
    })
    stub(config_file, 'get_opencode_agents').returns(agents_promise)
    stub(config_file, 'get_opencode_config').returns(config_promise)
    state.store.set('current_mode', nil)
    state.store.set('current_model', 'old-model')
    state.store.set('user_mode_model_map', {})

    local promise = agent_model.switch_to_mode('plan')
    local success = promise:wait()
    assert.is_true(success)
    assert.equal('plan', state.current_mode)
    assert.equal('default-model', state.current_model)
    config_file.get_opencode_agents:revert()
    config_file.get_opencode_config:revert()
  end)

  it('keeps the current user-selected model and mode by default', function()
    state.model.set_model('openai/gpt-4.1')
    state.model.set_mode('plan')

    local model = agent_model.initialize_current_model():wait()

    assert.equal('openai/gpt-4.1', model)
    assert.equal('openai/gpt-4.1', state.current_model)
    assert.equal('plan', state.current_mode)
  end)

  it('uses the protocol model catalog default when config has no model', function()
    state.model.clear()
    stub(config_file, 'get_opencode_config').returns(Promise.new():resolve({}))
    stub(config_file, 'get_opencode_providers').returns(Promise.new():resolve({
      providers = {},
      default = { anthropic = 'claude-sonnet' },
    }))

    assert.equal('anthropic/claude-sonnet', agent_model.initialize_current_model():wait())

    config_file.get_opencode_config:revert()
    config_file.get_opencode_providers:revert()
  end)

  it('initializes the current agent model before the global default', function()
    state.model.clear()
    state.model.set_mode('orchestrator')
    stub(config_file, 'get_opencode_config').returns(Promise.new():resolve({
      model = 'opencode/gemini-4-argon',
      agent = { orchestrator = { model = 'opencode-go/glm-5.3-flash' } },
    }))

    assert.equal('opencode-go/glm-5.3-flash', agent_model.initialize_current_model():wait())

    config_file.get_opencode_config:revert()
  end)

  it('restores the latest session model and mode when explicitly requested', function()
    state.model.set_model('openai/gpt-4.1')
    state.model.set_mode('plan')
    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))
    set_observation({ id = 'primary' }, {
      {
        id = 'm1',
        kind = 'assistant',
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'build',
      },
    })

    local model = agent_model.initialize_current_model({ restore_from_messages = true }):wait()

    assert.equal('anthropic/claude-3-opus', model)
    assert.equal('anthropic/claude-3-opus', state.current_model)
    assert.equal('build', state.current_mode)

    config_file.get_opencode_agents:revert()
  end)

  it('adopts the session fact agent and model without any message history', function()
    state.model.set_model('openai/gpt-4.1')
    state.model.set_mode('orchestrator')
    set_observation({
      id = 'primary',
      agent = 'study',
      model = { providerID = 'anthropic', modelID = 'claude-3-opus', variant = 'low' },
    })

    local model = agent_model.initialize_current_model({ restore_from_messages = true }):wait()

    assert.equal('anthropic/claude-3-opus', model)
    assert.equal('study', state.current_mode)
    assert.equal('low', state.current_variant)
  end)

  it('prefers the session fact agent over the latest message agent', function()
    state.model.set_mode('build')
    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))
    set_observation({ id = 'primary', agent = 'plan' }, {
      {
        id = 'm1',
        kind = 'assistant',
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'build',
      },
    })

    agent_model.initialize_current_model({ restore_from_messages = true }):wait()

    assert.equal('plan', state.current_mode)
    config_file.get_opencode_agents:revert()
  end)

  it('resolves a neutral session selection while preserving explicit choices', function()
    state.model.set_mode('plan')
    state.model.set_model('custom/chosen')
    state.model.set_variant('high')
    local connection = {
      operations = {
        list_primary_agents = function()
          return Promise.new():resolve({ 'plan' })
        end,
      },
    }
    local selected = agent_model
      .resolve_session_selection(connection, { directory = '/A' }, agent_model.capture_selection(state))
      :wait()

    assert.same({ mode = 'plan', model = 'custom/chosen', variant = 'high' }, selected)
  end)

  it('rejects session selection when no primary agent is available', function()
    local connection = {
      operations = {
        list_primary_agents = function()
          return Promise.new():resolve({})
        end,
      },
    }

    local ok, err = pcall(function()
      agent_model.resolve_session_selection(connection, { directory = '/A' }, { mode_models = {} }):wait()
    end)

    assert.is_false(ok)
    assert.matches('Cannot resolve session agent', tostring(err))
  end)

  it('restores hidden mode from messages for child sessions', function()
    state.model.set_model('openai/gpt-4.1')
    state.model.set_mode('build')
    set_observation({ id = 'child', parentID = 'parent' }, {
      {
        id = 'm1',
        kind = 'assistant',
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'hidden-xyz',
      },
    })

    local model = agent_model.initialize_current_model({ restore_from_messages = true }):wait()

    assert.equal('anthropic/claude-3-opus', model)
    assert.equal('anthropic/claude-3-opus', state.current_model)
    assert.equal('hidden-xyz', state.current_mode)
  end)

  it('does not restore hidden mode from messages for primary sessions', function()
    state.model.set_model('openai/gpt-4.1')
    state.model.set_mode('build')
    set_observation({ id = 'primary' }, {
      {
        id = 'm1',
        kind = 'assistant',
        model = { providerID = 'anthropic', modelID = 'claude-3-opus' },
        agent = 'hidden-xyz',
      },
    })
    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))

    local model = agent_model.initialize_current_model({ restore_from_messages = true }):wait()

    assert.equal('anthropic/claude-3-opus', model)
    assert.equal('anthropic/claude-3-opus', state.current_model)
    assert.equal('build', state.current_mode)

    config_file.get_opencode_agents:revert()
  end)

  it('rejects switch_to_mode in child session', function()
    set_observation({ id = 'child1', parentID = 'parent1' })
    state.model.set_mode('build')

    local success = agent_model.switch_to_mode('plan'):wait()

    assert.is_false(success)
    assert.equal('build', state.current_mode)
  end)

  it('does not consult or switch the foreground child for a background command', function()
    set_observation({ id = 'foreground-child', parentID = 'other' })
    state.model.set_mode('build')
    local notify = stub(require('opencode.log'), 'notify')
    local changed =
      agent_model.switch_to_mode('plan', { session = { id = 'background' }, connection = state.opencode_server }):wait()
    notify:revert()
    assert.is_false(changed)
    assert.equals('build', state.current_mode)
    assert.stub(notify).was_not_called()
  end)

  it('allows switch_to_mode in parent session', function()
    set_observation({ id = 'parent1' })
    state.store.set('current_mode', nil)
    state.store.set('current_model', nil)
    state.store.set('user_mode_model_map', {})

    stub(config_file, 'get_opencode_agents').returns(Promise.new():resolve({ 'plan', 'build' }))
    stub(config_file, 'get_opencode_config').returns(Promise.new():resolve({}))

    local success = agent_model.switch_to_mode('plan'):wait()

    assert.is_true(success)
    assert.equal('plan', state.current_mode)

    config_file.get_opencode_agents:revert()
    config_file.get_opencode_config:revert()
  end)

  describe('apply_server_selection', function()
    it('applies a server model ref to state', function()
      state.store.set('current_model', 'openai/gpt-4.1')
      agent_model.apply_server_selection({ id = 'gemini-4-argon', providerID = 'opencode' })
      assert.equal('opencode/gemini-4-argon', state.current_model)
    end)

    it('accepts the V1 modelID shape', function()
      state.store.set('current_model', nil)
      agent_model.apply_server_selection({ modelID = 'claude-3-opus', providerID = 'anthropic' })
      assert.equal('anthropic/claude-3-opus', state.current_model)
    end)

    it('updates the variant only when the server provides one', function()
      state.store.set('current_model', 'anthropic/claude-3-opus')
      state.model.set_variant('high')
      agent_model.apply_server_selection({ id = 'claude-3-opus', providerID = 'anthropic' })
      assert.equal('high', state.current_variant)
      agent_model.apply_server_selection({ id = 'claude-3-opus', providerID = 'anthropic', variant = 'low' })
      assert.equal('low', state.current_variant)
    end)

    it('keeps the local selection when the model ref matches', function()
      state.store.set('current_model', 'anthropic/claude-3-opus')
      state.store.set('current_variant', 'high')
      agent_model.apply_server_selection({ id = 'claude-3-opus', providerID = 'anthropic', variant = 'high' })
      assert.equal('anthropic/claude-3-opus', state.current_model)
      assert.equal('high', state.current_variant)
    end)

    it('ignores incomplete model refs', function()
      state.store.set('current_model', 'anthropic/claude-3-opus')
      agent_model.apply_server_selection(nil)
      agent_model.apply_server_selection({ id = 'claude-3-opus' })
      agent_model.apply_server_selection({ providerID = 'anthropic' })
      assert.equal('anthropic/claude-3-opus', state.current_model)
    end)
  end)

  describe('apply_server_agent', function()
    it('applies a server agent selection to the current mode', function()
      state.store.set('current_mode', 'build')
      agent_model.apply_server_agent('plan')
      assert.equal('plan', state.current_mode)
    end)

    it('keeps the local mode when the server selection matches', function()
      state.store.set('current_mode', 'build')
      agent_model.apply_server_agent('build')
      assert.equal('build', state.current_mode)
    end)

    it('ignores invalid agent refs', function()
      state.store.set('current_mode', 'build')
      agent_model.apply_server_agent(nil)
      agent_model.apply_server_agent('')
      assert.equal('build', state.current_mode)
    end)
  end)
end)
