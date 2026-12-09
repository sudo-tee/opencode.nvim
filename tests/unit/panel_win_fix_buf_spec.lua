local state = require('opencode.state')
local config = require('opencode.config')
local ui = require('opencode.ui.ui')
local autocmds = require('opencode.ui.autocmds')

describe('split panel buffer pinning', function()
  local original_config
  local windows
  local foreign_buf
  local code_win

  before_each(function()
    original_config = vim.deepcopy(config.values)
    code_win = vim.api.nvim_get_current_win()
    state.ui.set_windows(nil)
    state.ui.clear_hidden_window_state()
    config.setup({ ui = { position = 'right', hide_single_tab = false } })
    autocmds.setup_subscriptions()
    windows = ui.create_windows()
    state.ui.set_windows(windows)
    assert.is_true(vim.wait(1000, function()
      local ok, handlers = pcall(vim.api.nvim_get_autocmds, { group = 'OpencodeWindows', event = 'WinClosed' })
      return ok and #handlers > 0
    end))
  end)

  after_each(function()
    if vim.api.nvim_win_is_valid(code_win) then
      vim.wo[code_win].winfixbuf = false
    end
    if state.windows then
      ui.close_windows(state.windows, false)
      state.ui.set_windows(nil)
    end
    autocmds.setup_subscriptions(false)
    pcall(vim.cmd, 'silent! only!')
    if foreign_buf and vim.api.nvim_buf_is_valid(foreign_buf) then
      vim.api.nvim_buf_delete(foreign_buf, { force = true })
    end
    foreign_buf = nil
    config.values = original_config
  end)

  it('keeps both chat panes open when switching to the other pane buffer', function()
    vim.api.nvim_set_current_win(windows.output_win)
    vim.cmd.buffer(windows.input_buf)

    assert.is_true(vim.wait(1000, function()
      return vim.api.nvim_get_current_win() == windows.input_win
    end))
    assert.equal(windows.output_buf, vim.api.nvim_win_get_buf(windows.output_win))
    assert.equal(windows.input_buf, vim.api.nvim_win_get_buf(windows.input_win))
  end)

  it('opens a code split instead of replacing the tab strip when the code window is locked', function()
    vim.wo[code_win].winfixbuf = true
    foreign_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_set_current_win(windows.output_win)
    vim.cmd.buffer(foreign_buf)

    assert.is_true(vim.wait(1000, function()
      return vim.api.nvim_get_current_buf() == foreign_buf and vim.api.nvim_get_current_win() ~= windows.output_win
    end))
    assert.equal(windows.tab_strip_buf, vim.api.nvim_win_get_buf(windows.tab_strip_win))
    assert.equal(windows.output_buf, vim.api.nvim_win_get_buf(windows.output_win))
    assert.is_not.equal(code_win, vim.api.nvim_get_current_win())
  end)

  it('hides the panel after :q closes the last code split', function()
    local original_highlight = vim.wo[code_win].winhighlight
    local output_win, output_buf = windows.output_win, windows.output_buf
    vim.api.nvim_set_current_win(code_win)
    vim.cmd.quit()
    assert.is_false(vim.api.nvim_win_is_valid(code_win))
    assert.equal(vim.o.columns, vim.api.nvim_win_get_width(output_win))

    ui.close_windows(windows, true)
    ui.close_windows(windows, true)

    local editor_buf = vim.api.nvim_win_get_buf(output_win)
    assert.is_not.equal(output_buf, editor_buf)
    assert.equal('', vim.bo[editor_buf].buftype)
    assert.equal(original_highlight, vim.wo[output_win].winhighlight)
    assert.is_true(vim.api.nvim_buf_is_valid(output_buf))
    assert.equal(output_buf, state.ui.inspect_hidden_buffers().output_buf)
  end)
end)
