local assert = require('luassert')
local stub = require('luassert.stub')
local Promise = require('opencode.promise')
local state = require('opencode.state')
local runtime = require('opencode.services.session_runtime')
local commands = require('opencode.commands.handlers.workflow').command_defs

describe('Git diff context on disk', function()
  it('rejects a failed Git query with its diagnostic', function()
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, 'p')
    local ok, err = pcall(function()
      return require('opencode.context.base_context').staged_diff(dir):wait()
    end)
    vim.fn.delete(dir, 'rf')
    assert.is_false(ok)
    assert.not_equals('', err.stderr)
  end)
end)

describe('git_diff command destinations', function()
  local cwd, root, connection, previous_connection, open, a, b
  local expected, git_env

  before_each(function()
    cwd, root = vim.fn.getcwd(), vim.fn.tempname()
    expected = {}
    git_env = { vim.env.GIT_DIR, vim.env.GIT_WORK_TREE, vim.env.GIT_INDEX_FILE }
    previous_connection = state.opencode_server
    connection = require('tests.unit.services_spec_support').mock_connection()
    connection.protocol = 'v2'
    local tabs = state.session_tabs
    local function create(name, driver)
      local dir = root .. '/' .. name
      vim.fn.mkdir(dir, 'p')
      dir = vim.fn.resolve(dir)
      local function git(...)
        local result = vim.system({ 'git', ... }, { cwd = dir, clear_env = true, env = { PATH = vim.env.PATH } }):wait()
        assert.equals(0, result.code, result.stderr)
        return result.stdout
      end
      git('init', '-q')
      vim.fn.writefile({ 'staged in ' .. name }, dir .. '/note')
      git('add', 'note')
      expected[name] = git('diff', '--cached', '--minimal', '--no-ext-diff', '--no-textconv')
      assert.matches('+staged in ' .. name, expected[name], 1, true)
      vim.fn.writefile({ 'unstaged edit' }, dir .. '/note')
      if driver == 'diff.probe.textconv' then
        vim.fn.writefile({ 'note diff=probe' }, dir .. '/.gitattributes')
      end
      git('config', driver, 'missing-opencode-driver')
      return tabs.create({ id = name, location = { directory = dir } })
    end
    a, b = create('bound', 'diff.external'), create('editor', 'diff.probe.textconv')
    a.bound_directory, a.session_locked = a.active_session.location.directory, true
    tabs.activate(a)
    vim.fn.chdir(b.active_session.location.directory)
    runtime.check_cwd()
    require('opencode.context.derived_recipe').setup(require('opencode'))
    -- Keep real collection and submission, substituting only the panel transition.
    open = stub(runtime, 'open_target', function(opts, invocation)
      if opts.new_session then
        tabs.remove(b)
        state.session.clear_active()
        connection.operations.create_session = function()
          return Promise.new():resolve(b.active_session)
        end
      end
      local target = state.session.submission_target(opts.new_session)
      target.location = invocation.location
      return Promise.new():resolve(target)
    end)
  end)

  after_each(function()
    vim.env.GIT_DIR, vim.env.GIT_WORK_TREE, vim.env.GIT_INDEX_FILE = unpack(git_env, 1, 3)
    open:revert()
    state.session_tabs.reset()
    state.session.clear_active()
    state.jobs.set_server(previous_connection)
    state.context.set_current_cwd(cwd)
    vim.fn.chdir(cwd)
    vim.fn.delete(root, 'rf')
  end)

  it('reads each target index without using inherited Git paths, external diff or textconv', function()
    vim.env.GIT_DIR, vim.env.GIT_WORK_TREE, vim.env.GIT_INDEX_FILE = cwd .. '/.git', cwd, root .. '/wrong-index'
    local received = {}
    for _, tab in ipairs({ a, b }) do
      local observation = connection:observe(tab.active_session)
      local submit = observation.submit
      observation.submit = function(self, request)
        received[self:read().session.id] = request.context
        return submit(self, request)
      end
    end
    commands.run.execute({ 'inspect', '#git_diff' }):wait()
    commands.run_new.execute({ 'inspect', '#git_diff' }):wait()
    for name, staged in pairs(expected) do
      assert.same(
        { { text = '```\n' .. staged .. '\n```', source = { kind = 'provider', file_name = 'git_diff' } } },
        received[name]
      )
    end
  end)
end)
