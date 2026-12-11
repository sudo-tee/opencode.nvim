local assert = require('luassert')
local stub = require('luassert.stub')
local base_context = require('opencode.context.base_context')
local Promise = require('opencode.promise')

describe('Git diff context', function()
  local system
  local function staged_diff()
    return Promise.spawn(function()
      return base_context.staged_diff(vim.fn.getcwd())
    end):wait()
  end

  before_each(function()
    system = stub(Promise, 'system')
  end)

  after_each(function()
    system:revert()
  end)

  it('returns staged changes', function()
    system.returns(Promise.new():resolve({ stdout = 'staged diff' }))
    assert.equals('staged diff', staged_diff())
    assert.stub(system).was_called_with({ 'git', 'diff', '--cached', '--minimal' }, { cwd = vim.fn.getcwd() })
  end)

  it('returns nil for an empty diff', function()
    system.returns(Promise.new():resolve({ stdout = '' }))
    assert.is_nil(staged_diff())
  end)

  it('returns nil when Git rejects', function()
    system.returns(Promise.new():reject({ code = 129, stderr = 'not a git repository' }))
    assert.is_nil(staged_diff())
  end)

  it('returns nil when Git cannot start', function()
    system.invokes(function()
      error('Git executable not found')
    end)
    assert.is_nil(staged_diff())
  end)
end)

describe('Git diff context on disk', function()
  local directory

  before_each(function()
    directory = vim.fn.tempname()
    vim.fn.mkdir(directory, 'p')
  end)

  after_each(function()
    vim.fn.delete(directory, 'rf')
  end)

  it('resolves nil outside a repository', function()
    assert.is_nil(Promise.spawn(function()
      return base_context.staged_diff(directory)
    end):wait())
  end)

  it('captures only the index even when the working copy differs', function()
    assert.equals(0, vim.system({ 'git', 'init', '-q', directory }):wait().code)
    local file = directory .. '/example.txt'
    vim.fn.writefile({ 'staged example' }, file)
    assert.equals(0, vim.system({ 'git', '-C', directory, 'add', 'example.txt' }):wait().code)
    vim.fn.writefile({ 'unstaged example' }, file)
    local diff = Promise.spawn(function()
      return base_context.staged_diff(directory)
    end):wait()
    assert.matches('+staged example', diff, 1, true)
    assert.is_nil(diff:find('unstaged example', 1, true))
  end)
end)
