local assert = require('luassert')
local stub = require('luassert.stub')
local Promise = require('opencode.promise')
local state = require('opencode.state')
local runtime = require('opencode.services.session_runtime')
local commands = require('opencode.commands.handlers.workflow').command_defs

describe('git_diff command destinations', function()
  local cwd, root, connection, previous_connection, open, a, b

  before_each(function()
    cwd, root = vim.fn.getcwd(), vim.fn.tempname()
    previous_connection = state.opencode_server
    connection = require('tests.unit.services_spec_support').mock_connection()
    connection.protocol = 'v2'
    local tabs = state.session_tabs
    local function create(name)
      local dir = root .. '/' .. name
      vim.fn.mkdir(dir, 'p')
      dir = vim.fn.resolve(dir)
      assert.equals(0, vim.system({ 'git', 'init', '-q', dir }):wait().code)
      vim.fn.writefile({ 'staged in ' .. name }, dir .. '/note')
      assert.equals(0, vim.system({ 'git', 'add', 'note' }, { cwd = dir }):wait().code)
      vim.fn.writefile({ 'unstaged edit' }, dir .. '/note')
      return tabs.create({ id = name, location = { directory = dir } })
    end
    a, b = create('bound'), create('editor')
    a.bound_directory, a.session_locked = a.active_session.location.directory, true
    tabs.activate(a)
    vim.fn.chdir(b.active_session.location.directory)
    runtime.check_cwd()
    require('opencode.context.derived_recipe').setup(require('opencode'))
    -- Panel opening is the only destination transition; the command captures context before it.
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
    open:revert()
    state.session_tabs.reset()
    state.session.clear_active()
    state.jobs.set_server(previous_connection)
    state.context.set_current_cwd(cwd)
    vim.fn.chdir(cwd)
    vim.fn.delete(root, 'rf')
  end)

  it('submits the bound index for run and editor index for run_new without prewarming', function()
    local received = {}
    local sessions = { a.active_session, b.active_session }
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
    for _, session in ipairs(sessions) do
      local staged = vim
        .system(
          { 'git', 'diff', '--cached', '--minimal' },
          { cwd = session.location.directory, clear_env = true, env = { PATH = vim.env.PATH } }
        )
        :wait()
      assert.equals(0, staged.code)
      assert.matches('+staged in ' .. session.id, staged.stdout, 1, true)
      assert.same(
        { { text = '```\n' .. staged.stdout .. '\n```', source = { kind = 'provider', file_name = 'git_diff' } } },
        received[session.id]
      )
    end
  end)
end)
