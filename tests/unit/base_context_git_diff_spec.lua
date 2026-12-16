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

  for _, driver in ipairs({ 'external', 'textconv' }) do
    it('reads staged content without invoking ' .. driver, function()
      local function git(...)
        assert.equals(0, vim.system({ 'git', ... }, { cwd = directory }):wait().code)
      end
      git('init', '-q')
      if driver == 'textconv' then
        vim.fn.writefile({ 'note diff=probe' }, directory .. '/.gitattributes')
        git('config', 'diff.probe.textconv', 'missing-opencode-textconv')
      else
        git('config', 'diff.external', 'missing-opencode-external-diff')
      end
      vim.fn.writefile({ 'raw staged content' }, directory .. '/note')
      git('add', 'note')
      local diff = Promise.spawn(function()
        return base_context.staged_diff(directory)
      end):wait()
      assert.matches('+raw staged content', diff or '', 1, true)
    end)
  end
end)
