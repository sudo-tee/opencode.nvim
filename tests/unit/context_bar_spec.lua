local context_bar = require('opencode.ui.context_bar')
local context = require('opencode.context')
local state = require('opencode.state')
local icons = require('opencode.ui.icons')
local assert = require('luassert')

describe('opencode.ui.context_bar', function()
  local win, ctx
  context_bar.setup()
  local function render()
    context_bar.render({ input_win = win })
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar ~= ''
    end))
    return vim.wo[win].winbar
  end

  before_each(function()
    vim.cmd('vnew')
    win = vim.api.nvim_get_current_win()
    state.ui.set_windows({ input_win = win })
    context.restore(nil)
    ctx = context.get_context()
  end)

  after_each(function()
    state.context.set_current_context_config(nil)
    state.ui.set_windows(nil)
    vim.api.nvim_win_close(win, true)
  end)

  describe('render', function()
    it('renders an empty bar when there is no context', function()
      assert.equals('%=', render())
    end)

    it('renders winbar with current file when present', function()
      ctx.current_file = {
        name = 'test.lua',
        path = '/tmp/test.lua',
      }

      assert.matches(icons.get('attached_file') .. 'test.lua', render(), 1, true)
    end)

    it('hides current file when a review comment already represents it', function()
      ctx.current_file = { name = 'test.lua', path = '/tmp/test.lua' }
      ctx.review_comments = { { file = '/tmp/test.lua' } }
      local bar = render()
      assert.is_nil(bar:find('test.lua', 1, true))
      assert.matches(icons.get('review_comment'), bar, 1, true)
    end)

    it('shows pending review count and highlights stale comments', function()
      ctx.review_comments = { { resolution = { status = 'exact' } }, { resolution = { status = 'modified' } } }
      assert.matches('OpencodeContextWarning#' .. icons.get('review_comment') .. '(2)', render(), 1, true)
    end)

    it('dims the current file only after admission and only while its version matches', function()
      local support = require('tests.unit.services_spec_support')
      local promise = require('opencode.promise')
      local messaging = require('opencode.services.messaging')
      local server, connection = state.opencode_server, support.mock_connection()
      local path = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'test' }, path)
      vim.cmd.edit(vim.fn.fnameescape(path))
      state.session.set_active({ id = 'bar-file' })
      state.context.set_current_context_config({ current_file = { enabled = true } })
      local observation = connection:observe(state.active_session)
      support.record_submissions(observation, promise.new():reject('not admitted'))
      messaging.send_message('reject'):wait()
      local fresh, accepted = 'OpencodeContextCurrentFile#', 'OpencodeContextCurrentFileNotUpdated#'
      assert.matches(fresh, render(), 1, true)
      messaging.send_message('retry'):wait()
      assert.is_true(vim.wait(500, function()
        return vim.wo[win].winbar:find(accepted, 1, true) ~= nil
      end))
      assert(vim.uv.fs_utime(path, 123450, 123450))
      context.load()
      assert.is_true(vim.wait(500, function()
        return vim.wo[win].winbar:find(fresh, 1, true) ~= nil
      end))
      state.session.clear_active()
      state.jobs.set_server(server)
      vim.fn.delete(path)
    end)

    it('renders winbar with multiple context elements', function()
      ctx.selections = { { content = 'code' } }
      assert.matches(icons.get('selection') .. '(1)', render(), 1, true)
      context.add_file(vim.fn.getcwd() .. '/Makefile')
      context.add_file(vim.fn.getcwd() .. '/README.md')
      context.add_subagent('agent1')
      assert.is_true(vim.wait(500, function()
        return vim.wo[win].winbar:find(icons.get('file') .. '(2)', 1, true) ~= nil
      end))
      local bar = vim.wo[win].winbar
      assert.matches(icons.get('agent') .. '(1)', bar, 1, true)
      assert.matches('WinBar:OpencodeContextBar', vim.wo[win].winhighlight, 1, true)

      vim.cmd('tabnew')
      context.clear_files()
      context_bar.render({ input_win = win })
      local frame = require('opencode.promise').new()
      vim.schedule(function()
        frame:resolve(vim.wo[win].winbar)
      end)
      local parked = frame:wait()
      vim.cmd('tabclose')
      assert.equals(bar, parked)
    end)

    it('keeps explicit files and agents visible regardless of context switches', function()
      state.context.set_current_context_config({
        files = { enabled = false },
        agents = { enabled = false },
        selection = { enabled = false },
        current_file = { enabled = false },
      })
      ctx.current_file = { name = 'hidden.lua', path = '/tmp/hidden.lua' }
      ctx.mentioned_files, ctx.mentioned_subagents, ctx.selections =
        { '/file1.lua' }, { 'agent1' }, { { content = 'code' } }
      local bar = render()
      assert.matches(icons.get('file') .. '(1)', bar, 1, true)
      assert.matches(icons.get('agent') .. '(1)', bar, 1, true)
      assert.is_nil(bar:find(icons.get('selection'), 1, true))
      assert.is_nil(bar:find('hidden.lua', 1, true))
    end)
  end)

  it('restores omitted providers when the input split widens without a VimResized event', function()
    local name = 'provider requiring a wider input'
    require('opencode.context.providers').register({
      name = name,
      collect = function()
        error('unexpected collection')
      end,
    })
    local output = vim.fn.win_getid(vim.fn.winnr('#'))
    local windows = { input_win = win, output_win = output, output_buf = vim.api.nvim_win_get_buf(output) }
    state.ui.set_windows(windows)
    require('opencode.ui.autocmds').setup_resize_handler(windows)
    vim.api.nvim_win_set_width(win, 14)
    assert.is_nil(render():find(name, 1, true))
    vim.api.nvim_win_set_width(win, 60)
    vim.api.nvim_exec_autocmds('WinResized', { pattern = tostring(win) })
    assert.is_true(vim.wait(500, function()
      return vim.wo[win].winbar:find(name, 1, true) ~= nil
    end))
  end)
end)
