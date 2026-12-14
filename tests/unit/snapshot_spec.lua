local snapshot = require('opencode.snapshot')
local state = require('opencode.state')
local Promise = require('opencode.promise')
local config_file = require('opencode.config_file')

describe('asynchronous snapshot operations', function()
  local original_system, original_notify, original_getcwd, original_path, original_session, original_delete
  local original_schedule
  local calls, notify, cwd, git_dir
  local callbacks, scheduled

  local function drain_scheduled()
    while #scheduled > 0 do
      local batch = scheduled
      scheduled = {}
      for _, resume in ipairs(batch) do
        resume()
      end
    end
  end

  local function control_git()
    callbacks, scheduled = {}, {}
    vim.schedule = function(resume)
      scheduled[#scheduled + 1] = resume
    end
    vim.system = function(cmd, opts, on_exit)
      calls[#calls + 1] = { cmd = cmd, opts = opts }
      callbacks[#calls] = on_exit
      return {}
    end
  end

  local function finish_git(index, result)
    local on_exit = assert(callbacks[index], 'No pending Git call at index ' .. index)
    callbacks[index] = nil
    on_exit(result)
    drain_scheduled()
  end

  before_each(function()
    original_system, original_notify = vim.system, vim.notify
    original_schedule = vim.schedule
    original_getcwd, original_path = vim.fn.getcwd, config_file.get_workspace_snapshot_path
    original_session, original_delete = state.active_session, vim.fn.delete
    cwd, calls = '/mock/project/root', {}
    git_dir = vim.fn.tempname()
    vim.fn.getcwd = function()
      return cwd
    end
    vim.notify = function(message)
      notify = message
    end
    config_file.get_workspace_snapshot_path = function()
      return Promise.new():resolve(git_dir)
    end
    state.session.set_active({ id = 'origin' })
    vim.system = function(cmd, opts, on_exit)
      calls[#calls + 1] = { cmd = cmd, opts = opts }
      on_exit({ code = 0, stdout = '', stderr = '' })
      return {
        wait = function()
          error('must not block on a system process')
        end,
      }
    end
  end)
  after_each(function()
    if callbacks then
      -- Settle mocked processes even if an assertion stops the test, so the index lock is released.
      drain_scheduled()
      while next(callbacks) do
        finish_git(next(callbacks), { code = 1, stderr = 'Test ended before Git completed' })
      end
      callbacks, scheduled = nil, nil
    end
    vim.schedule = original_schedule
    vim.system, vim.notify = original_system, original_notify
    vim.fn.getcwd, config_file.get_workspace_snapshot_path = original_getcwd, original_path
    vim.fn.delete = original_delete
    state.session.set_active(original_session)
  end)
  it('runs read-tree and checkout-index in order', function()
    assert.is_true(snapshot.restore('abc123'):wait())
    assert.equals(2, #calls)
    assert.same({ 'git', '--git-dir', git_dir, '--work-tree', cwd, 'read-tree', 'abc123' }, calls[1].cmd)
    assert.same({ 'git', '--git-dir', git_dir, '--work-tree', cwd, 'checkout-index', '-a', '-f' }, calls[2].cmd)
    assert.matches('Restored snapshot', notify)
  end)
  it('rejects without an active session', function()
    state.session.clear_active()
    local result = snapshot.restore('abc123')
    assert.is_true(result:is_rejected())
    assert.equals(0, #calls)
  end)
  it('stops after read-tree failure', function()
    vim.system = function(_, _, cb)
      cb({ code = 1, stderr = 'read-tree failed' })
    end
    assert.is_nil(snapshot.restore('abc123'):wait())
    assert.matches('Failed to read%-tree', notify)
  end)
  it('reports checkout-index failure', function()
    local count = 0
    vim.system = function(_, _, cb)
      count = count + 1
      cb({ code = count == 1 and 0 or 1, stdout = '', stderr = 'checkout failed' })
    end
    assert.is_nil(snapshot.restore('abc123'):wait())
    assert.matches('Failed to checkout%-index', notify)
  end)
  it('yields and keeps the originating directory across startup and Git waits', function()
    local path = Promise.new()
    config_file.get_workspace_snapshot_path = function(directory)
      assert.equals('/mock/project/root', directory)
      return path
    end
    control_git()
    local result = snapshot.restore('abc123')
    assert.is_false(result:is_resolved())
    cwd = '/another/project'
    state.session.set_active({ id = 'another' })
    path:resolve(git_dir)
    drain_scheduled()
    assert.equals(1, #calls)
    finish_git(1, { code = 0, stdout = '' })
    assert.equals(2, #calls)
    finish_git(2, { code = 0, stdout = '' })
    assert.is_true(result:is_resolved())
    assert.is_true(result:wait())
    for _, call in ipairs(calls) do
      assert.equals('/mock/project/root', call.opts.cwd)
      assert.equals('/mock/project/root', call.cmd[5])
    end
  end)
  it('serializes operations sharing a snapshot index', function()
    control_git()
    local first, second = snapshot.restore('first'), snapshot.restore('second')
    assert.equals(1, #calls)
    finish_git(1, { code = 0, stdout = '' })
    assert.equals(2, #calls)
    assert.equals('checkout-index', calls[2].cmd[6])
    assert.is_false(second:is_resolved())
    finish_git(2, { code = 0, stdout = '' })
    assert.equals(3, #calls)
    assert.equals('second', calls[3].cmd[7])
    finish_git(3, { code = 0, stdout = '' })
    assert.equals(4, #calls)
    finish_git(4, { code = 0, stdout = '' })
    assert.is_true(first:is_resolved())
    assert.is_true(second:is_resolved())
    assert.is_true(first:wait())
    assert.is_true(second:wait())
  end)
  it('never deletes a file when checkout fails for a present snapshot path', function()
    local deleted = false
    vim.fn.delete = function()
      deleted = true
    end
    vim.system = function(cmd, _, cb)
      local command = cmd[6]
      cb({
        code = command == 'checkout' and 1 or 0,
        stdout = command == 'write-tree' and 'backup\n' or command == 'ls-tree' and 'file.lua\n' or '',
        stderr = 'index locked',
      })
    end
    local result = snapshot.revert_file('abc123', cwd .. '/file.lua')
    local ok = pcall(function()
      result:wait()
    end)
    assert.is_false(ok)
    assert.is_false(deleted)
  end)
  it('accepts file paths through symlink aliases', function()
    local real = vim.fn.tempname()
    local alias = real .. '-alias'
    vim.fn.mkdir(real, 'p')
    assert.is_true(vim.uv.fs_symlink(real, alias))
    vim.fn.writefile({ 'content' }, real .. '/file.lua')
    cwd = real

    local result = snapshot.diff_file('abc123', alias .. '/file.lua'):wait()

    assert.equals(alias .. '/file.lua', result.left)
    assert.equals('abc123:file.lua', calls[1].cmd[#calls[1].cmd])
    vim.fn.delete(alias, 'rf')
    vim.fn.delete(real, 'rf')
  end)
end)

describe('snapshot Git integration', function()
  local root, cwd, original_path, original_session, original_stdpath
  before_each(function()
    root, cwd = vim.fn.tempname(), vim.fn.getcwd()
    vim.fn.mkdir(root .. '/work', 'p')
    vim.fn.mkdir(root .. '/cache', 'p')
    root = vim.fn.resolve(root)
    assert.equals(0, vim.system({ 'git', 'init', '--bare', root .. '/snapshot' }):wait().code)
    vim.cmd.cd(vim.fn.fnameescape(root .. '/work'))
    original_path = config_file.get_workspace_snapshot_path
    original_session = state.active_session
    original_stdpath = vim.fn.stdpath
    vim.fn.stdpath = function(kind)
      assert.equals('cache', kind)
      return root .. '/cache'
    end
    config_file.get_workspace_snapshot_path = function()
      return Promise.new():resolve(root .. '/snapshot')
    end
    state.session.set_active({ id = 'integration' })
  end)
  after_each(function()
    vim.cmd.cd(vim.fn.fnameescape(cwd))
    config_file.get_workspace_snapshot_path = original_path
    vim.fn.stdpath = original_stdpath
    state.session.set_active(original_session)
    vim.fn.delete(root, 'rf')
  end)
  it('preserves diff bytes and restores an edited file with a recovery snapshot', function()
    local file = root .. '/work/file with spaces.lua'
    vim.fn.writefile({ '  original', '' }, file)
    local hash = snapshot.create():wait()
    assert.is_string(hash)
    vim.fn.writefile({ 'edited' }, file)
    local diff = snapshot.diff_file(hash, file):wait()
    assert.same({ '  original', '' }, vim.fn.readfile(diff.right))
    vim.fn.delete(diff.right)
    local recovery = snapshot.revert_file(hash, file):wait()
    assert.same({ '  original', '' }, vim.fn.readfile(file))
    assert.is_string(recovery.id)
    assert.is_true(snapshot.restore_file(recovery.id, file):wait())
    assert.same({ 'edited' }, vim.fn.readfile(file))
  end)
  it('deletes only files absent from the target and captures them for recovery', function()
    vim.fn.writefile({ 'original' }, root .. '/work/tracked')
    local hash = snapshot.create():wait()
    local added = root .. '/work/new file'
    vim.fn.writefile({ 'new' }, added)
    local recovery = snapshot.revert(hash):wait()
    assert.same({ added }, recovery.deleted_files)
    assert.equals(0, vim.fn.filereadable(added))
    assert.is_true(snapshot.restore(recovery.id):wait())
    assert.same({ 'new' }, vim.fn.readfile(added))
  end)
end)
