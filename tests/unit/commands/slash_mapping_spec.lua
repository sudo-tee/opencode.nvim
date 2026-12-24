local assert = require('luassert')
local Promise = require('opencode.promise')
local stub = require('luassert.stub')
local slash = require('opencode.commands.slash')

describe('slash command mapping', function()
  it('maps builtin preset /agent to ParsedIntent and dispatches', function()
    local dispatch = stub(require('opencode.commands'), 'execute_parsed_intent')
    slash.execute_input('/agent build')
    local intent = dispatch.calls[1].vals[1].intent
    dispatch:revert()
    assert.same('agent', intent.name)
    assert.same({ 'select', 'build' }, intent.args)
  end)

  it('maps user slash command to command intent and dispatches', function()
    local catalog =
      stub(require('opencode.config_file'), 'get_user_commands').returns(Promise.new():resolve({ build = {} }))
    local result = slash
      .execute_input('/build --fast', nil, nil, function(name, args)
        return { name, args }
      end)
      :wait()
    catalog:revert()
    assert.same({ 'build', { '--fast' } }, result)
  end)

  it('maps skill slash commands onto the shared skill command axis', function()
    local cfg = require('opencode.config_file')
    local commands = stub(cfg, 'get_user_commands').returns(Promise.new():resolve({}))
    local skills = stub(cfg, 'get_skills').returns(Promise.new():resolve({ { id = 'native-id', name = 'test-skill' } }))
    local result = slash
      .execute_input('/test-skill fix bug', function(skill, prompt)
        return { skill.id, prompt }
      end)
      :wait()
    skills:revert()
    commands:revert()
    assert.same({ 'native-id', 'fix bug' }, result)
  end)
end)
