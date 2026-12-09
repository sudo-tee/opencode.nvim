local win_fix_buf = require('opencode.ui.win_fix_buf')

describe('win_fix_buf module', function()
  local test_bufs = {}
  local test_wins = {}
  local original_hidden

  before_each(function()
    original_hidden = vim.o.hidden
  end)

  local function create_test_buffer(lines, listed)
    local buf = vim.api.nvim_create_buf(listed ~= false, listed == false)
    if lines then
      vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    end
    table.insert(test_bufs, buf)
    return buf
  end

  local function create_split_window(buf)
    vim.cmd('vsplit')
    local win = vim.api.nvim_get_current_win()
    if buf then
      vim.api.nvim_win_set_buf(win, buf)
    end
    table.insert(test_wins, win)
    return win
  end

  after_each(function()
    vim.o.hidden = original_hidden
    for _, win in ipairs(test_wins) do
      win_fix_buf.unfix(win)
      if vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_win_close, win, true)
      end
    end
    test_wins = {}

    for _, win in ipairs(vim.api.nvim_list_wins()) do
      win_fix_buf.unfix(win)
      if vim.api.nvim_win_is_valid(win) then
        pcall(vim.api.nvim_set_option_value, 'winfixbuf', false, { win = win })
      end
    end

    pcall(vim.cmd, 'tabonly')
    pcall(vim.cmd, 'only')

    for _, buf in ipairs(test_bufs) do
      if vim.api.nvim_buf_is_valid(buf) then
        pcall(vim.api.nvim_buf_delete, buf, { force = true })
      end
    end
    test_bufs = {}
  end)

  it('redirects a foreign buffer to get_target_win and restores the pinned buffer without winfixbuf', function()
    local code_buf = create_test_buffer({ 'code 1' })
    local code_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(code_win, code_buf)

    local pinned_buf = create_test_buffer({ 'pinned 1', 'pinned 2' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign 1', 'foreign 2' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      get_target_win = function()
        return code_win
      end,
    })

    assert.is_false(vim.wo[pinned_win].winfixbuf)
    assert.is_true(win_fix_buf.is_fixed(pinned_win))

    vim.api.nvim_set_current_win(pinned_win)
    vim.cmd('buffer ' .. foreign_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end)

    assert.equal(pinned_buf, vim.api.nvim_win_get_buf(pinned_win))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equal(code_win, vim.api.nvim_get_current_win())
  end)

  for _, scenario in ipairs({ 'wipe', 'nohidden' }) do
    it('keeps the foreign buffer displayed while redirecting with ' .. scenario, function()
      local code_win = vim.api.nvim_get_current_win()
      local pinned_buf = create_test_buffer({ 'pinned' }, false)
      local pinned_win = create_split_window(pinned_buf)
      local foreign_buf = create_test_buffer({ 'foreign' }, scenario ~= 'wipe')
      if scenario == 'wipe' then
        vim.bo[foreign_buf].bufhidden = 'wipe'
      else
        vim.o.hidden = false
        assert.is_true(vim.bo[foreign_buf].modified)
      end
      win_fix_buf.fix_to_buf(pinned_win, pinned_buf)

      vim.api.nvim_win_set_buf(pinned_win, foreign_buf)
      assert.is_true(vim.wait(1000, function()
        return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
      end))
      assert.equal(foreign_buf, vim.api.nvim_win_get_buf(code_win))
      assert.same({ 'foreign' }, vim.api.nvim_buf_get_lines(foreign_buf, 0, -1, false))
    end)
  end

  it('recovers on window entry after a non-nested autocmd switches buffers', function()
    local code_win = vim.api.nvim_get_current_win()
    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })
    win_fix_buf.fix_to_buf(pinned_win, pinned_buf)
    vim.api.nvim_create_autocmd('User', {
      pattern = 'WinFixBufTest',
      once = true,
      callback = function()
        vim.api.nvim_win_set_buf(pinned_win, foreign_buf)
      end,
    })

    vim.api.nvim_exec_autocmds('User', { pattern = 'WinFixBufTest' })
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(pinned_win))
    vim.api.nvim_set_current_win(code_win)
    vim.api.nvim_set_current_win(pinned_win)

    assert.is_true(vim.wait(1000, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(code_win))
  end)

  it('preserves views for both the pinned buffer and a picker-style foreign jump', function()
    local code_win = vim.api.nvim_get_current_win()
    local pinned_buf = create_test_buffer({ 'p1', 'p2', 'p3', 'p4', 'p5' }, false)
    local pinned_win = create_split_window(pinned_buf)
    vim.api.nvim_win_set_cursor(pinned_win, { 4, 0 })

    local foreign_buf = create_test_buffer({ 'f1', 'f2', 'f3', 'f4', 'f5' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      get_target_win = function()
        return code_win
      end,
    })

    vim.api.nvim_set_current_win(pinned_win)
    vim.api.nvim_win_set_buf(pinned_win, foreign_buf)
    vim.api.nvim_win_set_cursor(pinned_win, { 3, 1 })

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end)

    assert.equal(pinned_buf, vim.api.nvim_win_get_buf(pinned_win))
    assert.same({ 4, 0 }, vim.api.nvim_win_get_cursor(pinned_win))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(code_win))
    assert.same({ 3, 1 }, vim.api.nvim_win_get_cursor(code_win))
    assert.equal(code_win, vim.api.nvim_get_current_win())
  end)

  it('does not steal focus when a foreign buffer is set on an unfocused pinned window', function()
    local code_win = vim.api.nvim_get_current_win()
    local other_win = create_split_window(create_test_buffer({ 'other' }))
    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      get_target_win = function()
        return code_win
      end,
    })

    vim.api.nvim_set_current_win(other_win)
    vim.api.nvim_win_set_buf(pinned_win, foreign_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end)

    assert.equal(pinned_buf, vim.api.nvim_win_get_buf(pinned_win))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equal(other_win, vim.api.nvim_get_current_win())
  end)

  it('falls back to a usable normal window when get_target_win is invalid or has winfixbuf', function()
    local locked_win = vim.api.nvim_get_current_win()
    vim.api.nvim_set_option_value('winfixbuf', true, { win = locked_win })

    local special_buf = create_test_buffer({ 'special' }, false)
    vim.bo[special_buf].buftype = 'nofile'
    local _ = create_split_window(special_buf)

    local normal_buf = create_test_buffer({ 'normal' })
    local normal_win = create_split_window(normal_buf)

    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      get_target_win = function()
        return locked_win
      end,
    })

    vim.api.nvim_set_current_win(pinned_win)
    vim.cmd('buffer ' .. foreign_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end)

    assert.equal(pinned_buf, vim.api.nvim_win_get_buf(pinned_win))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(normal_win))
    assert.equal(normal_win, vim.api.nvim_get_current_win())
  end)

  it('opens a new split on split_side when all windows in the tab are pinned', function()
    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(pinned_win, pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      split_side = 'left',
    })

    vim.cmd('buffer ' .. foreign_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf and #vim.api.nvim_tabpage_list_wins(0) == 2
    end)

    local wins = vim.api.nvim_tabpage_list_wins(0)
    assert.equal(2, #wins)
    assert.equal(pinned_buf, vim.api.nvim_win_get_buf(pinned_win))

    local new_win = wins[1] == pinned_win and wins[2] or wins[1]
    table.insert(test_wins, new_win)
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(new_win))
    assert.equal(new_win, vim.api.nvim_get_current_win())
    assert.is_true(vim.api.nvim_win_get_position(new_win)[2] < vim.api.nvim_win_get_position(pinned_win)[2])
  end)

  it('focuses the owner window instead of duplicating when another pinned buffer enters', function()
    local code_buf = create_test_buffer({ 'code' })
    local code_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(code_win, code_buf)

    local output_buf = create_test_buffer({ 'output' }, false)
    local output_win = create_split_window(output_buf)
    local input_buf = create_test_buffer({ 'input' }, false)
    local input_win = create_split_window(input_buf)

    win_fix_buf.fix_to_buf(output_win, output_buf, {
      get_target_win = function()
        return code_win
      end,
    })
    win_fix_buf.fix_to_buf(input_win, input_buf, {
      get_target_win = function()
        return code_win
      end,
    })

    vim.api.nvim_set_current_win(output_win)
    vim.cmd('buffer ' .. input_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(output_win) == output_buf
    end)

    assert.equal(output_buf, vim.api.nvim_win_get_buf(output_win))
    assert.equal(input_buf, vim.api.nvim_win_get_buf(input_win))
    assert.equal(code_buf, vim.api.nvim_win_get_buf(code_win))
    assert.equal(input_win, vim.api.nvim_get_current_win())
  end)

  it('invokes on_leave and on_restore so callers can preserve window options', function()
    local code_win = vim.api.nvim_get_current_win()
    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })
    vim.wo[pinned_win].number = false

    local events = {}
    win_fix_buf.fix_to_buf(pinned_win, pinned_buf, {
      get_target_win = function()
        return code_win
      end,
      on_leave = function(win, buf)
        table.insert(events, { 'leave', win, buf })
      end,
      on_restore = function(win, buf)
        vim.wo[win].number = false
        table.insert(events, { 'restore', win, buf })
      end,
    })

    vim.api.nvim_set_current_win(pinned_win)
    vim.api.nvim_win_set_buf(pinned_win, foreign_buf)
    vim.wo[pinned_win].number = true

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(pinned_win) == pinned_buf
    end)

    assert.is_false(vim.wo[pinned_win].number)
    assert.same({
      { 'leave', pinned_win, pinned_buf },
      { 'restore', pinned_win, pinned_buf },
    }, events)
  end)

  it('stops intercepting after unfix or when the pinned buffer is deleted', function()
    local pinned_buf = create_test_buffer({ 'pinned' }, false)
    local pinned_win = create_split_window(pinned_buf)
    local foreign_buf = create_test_buffer({ 'foreign' })

    win_fix_buf.fix_to_buf(pinned_win, pinned_buf)
    win_fix_buf.unfix(pinned_win)
    assert.is_false(win_fix_buf.is_fixed(pinned_win))

    vim.api.nvim_win_set_buf(pinned_win, foreign_buf)
    vim.wait(50, function()
      return false
    end)
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(pinned_win))

    local pinned_buf2 = create_test_buffer({ 'pinned2' }, false)
    vim.api.nvim_win_set_buf(pinned_win, pinned_buf2)
    win_fix_buf.fix_to_buf(pinned_win, pinned_buf2)
    vim.api.nvim_buf_delete(pinned_buf2, { force = true })

    assert.is_false(win_fix_buf.is_fixed(pinned_win))
  end)

  it('redirects foreign buffers out of a floating pinned window into the normal window beneath', function()
    local normal_win = vim.api.nvim_get_current_win()
    local float_buf = create_test_buffer({ 'float' }, false)
    local float_win = vim.api.nvim_open_win(float_buf, true, {
      relative = 'editor',
      width = 20,
      height = 5,
      row = 1,
      col = 1,
    })
    table.insert(test_wins, float_win)

    local foreign_buf = create_test_buffer({ 'foreign' })
    win_fix_buf.fix_to_buf(float_win, float_buf)

    vim.cmd('buffer ' .. foreign_buf)

    vim.wait(100, function()
      return vim.api.nvim_win_get_buf(float_win) == float_buf
    end)

    assert.equal(float_buf, vim.api.nvim_win_get_buf(float_win))
    assert.equal(foreign_buf, vim.api.nvim_win_get_buf(normal_win))
    assert.equal(normal_win, vim.api.nvim_get_current_win())
  end)
end)
