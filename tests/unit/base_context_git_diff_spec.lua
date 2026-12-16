local assert = require('luassert')
local base_context = require('opencode.context.base_context')

describe('Git diff context on disk', function()
  local directory

  before_each(function()
    directory = vim.fn.tempname()
    vim.fn.mkdir(directory, 'p')
  end)

  after_each(function()
    vim.fn.delete(directory, 'rf')
  end)

  it('rejects a failed Git query with its diagnostic', function()
    local ok, err = pcall(function()
      return base_context.staged_diff(directory):wait()
    end)
    assert.is_false(ok)
    assert.not_equals('', err.stderr)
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
      local index, git_dir, tree = vim.env.GIT_INDEX_FILE, vim.env.GIT_DIR, vim.env.GIT_WORK_TREE
      vim.env.GIT_INDEX_FILE, vim.env.GIT_DIR, vim.env.GIT_WORK_TREE =
        directory .. '/wrong-index', vim.fn.getcwd() .. '/.git', vim.fn.getcwd()
      local ok, diff = pcall(function()
        return base_context.staged_diff(directory):wait().stdout
      end)
      vim.env.GIT_INDEX_FILE, vim.env.GIT_DIR, vim.env.GIT_WORK_TREE = index, git_dir, tree
      assert.is_true(ok)
      assert.matches('+raw staged content', diff, 1, true)
    end)
  end
end)
