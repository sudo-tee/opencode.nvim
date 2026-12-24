local context_completion = require('opencode.ui.completion.context')
local context = require('opencode.context')
local state = require('opencode.state')

local function find_item_by_label(items, label)
  for _, item in ipairs(items) do
    if item.label == label then
      return item
    end
  end
  return nil
end

local function find_item_by_pattern(items, pattern)
  for _, item in ipairs(items) do
    if item.label:find(pattern, 1, true) then
      return item
    end
  end
  return nil
end

describe('context completion', function()
  local source = context_completion.get_source()
  local function complete(input)
    return source.complete({ trigger_char = '#', input = input or '' }):wait()
  end

  before_each(function()
    context.restore({
      current_file = { extension = 'lua', name = 'test.lua', path = '/test/test.lua' },
      selections = {
        {
          content = 'local x = 1',
          file = { extension = 'lua', name = 'test.lua', path = '/test/test.lua' },
          lines = '1-1',
        },
      },
      mentioned_files = { vim.fn.getcwd() .. '/Makefile' },
      mentioned_subagents = { 'review', 'analyze' },
    })
  end)

  after_each(function()
    context.restore(nil)
    state.context.set_current_context_config(nil)
  end)

  describe('complete function', function()
    it('should return empty table when trigger char does not match', function()
      local completion_context = {
        trigger_char = '/', -- Different from expected '#'
        input = '',
      }

      local promise = source.complete(completion_context)
      local items = promise:wait()
      assert.are.same({}, items)
    end)

    it('should return context items when trigger char matches', function()
      local current_file_item = find_item_by_label(complete(), 'Current File')
      assert.is_not_nil(current_file_item)
      assert.are.equal('context', current_file_item.kind)
      assert.are.equal('current_file', current_file_item.data.type)
    end)

    it('should include selection items when selections exist', function()
      local items = complete()

      local selection_item = find_item_by_label(items, 'Selection (1)')
      assert.is_not_nil(selection_item)
      assert.are.equal('selection', selection_item.data.type)

      local selection_detail = find_item_by_pattern(items, 'Selection 1')
      assert.is_not_nil(selection_detail)
      assert.are.equal('selection_item', selection_detail.data.type)
      assert.matches('```lua\nlocal x = 1\n```', selection_detail.documentation, 1, true)
    end)

    it('lists individual review comments with status and preview', function()
      context.get_context().review_comments = {
        {
          id = 7,
          file = '/project/main.lua',
          start_line = 2,
          end_line = 3,
          comment = 'Please revise',
          code = 'code',
          resolution = { status = 'modified' },
        },
      }
      local items = complete()
      local item = find_item_by_pattern(items, 'Comment 1')
      assert.equals('review_comment_item', item.data.type)
      assert.equals(7, item.data.additional_data)
      assert.is_true(item.label:find('modified', 1, true) ~= nil)
      assert.is_true(item.documentation:find('Please revise', 1, true) ~= nil)
    end)

    it('should filter items based on input', function()
      local items = complete('file')
      assert.is_not_nil(find_item_by_label(items, 'Current File'))

      for _, item in ipairs(items) do
        assert.is_true(item.label:lower():find('file', 1, true) ~= nil)
      end
    end)
  end)

  describe('on_complete function', function()
    before_each(function()
      vim.cmd('new')
      state.ui.set_windows({ input_win = vim.api.nvim_get_current_win(), input_buf = vim.api.nvim_get_current_buf() })
    end)

    after_each(function()
      state.ui.set_windows(nil)
      vim.cmd('close!')
    end)

    it('should toggle context enabled state for toggleable items', function()
      vim.api.nvim_set_current_line('test #content')
      vim.api.nvim_win_set_cursor(0, { 1, 6 })
      source.on_complete(find_item_by_label(complete(), 'Current File'))
      assert.is_false(context.is_context_enabled('current_file'))
      assert.is_true(vim.wait(500, function()
        return vim.api.nvim_get_current_line() == 'test content'
      end))
    end)

    it('removes explicit files and agents even when context switches are disabled', function()
      assert.equals('context', source.name)
      assert.equals(1, source.priority)
      state.context.set_current_context_config({ files = { enabled = false }, agents = { enabled = false } })
      context.add_file(vim.fn.getcwd() .. '/README.md')
      vim.api.nvim_set_current_line('@review @analyze')
      local items = complete()
      assert.is_not_nil(find_item_by_label(items, 'Makefile'))
      assert.is_not_nil(find_item_by_label(items, 'review (agent)'))
      source.on_complete(assert(find_item_by_label(items, 'README.md')))
      source.on_complete(assert(find_item_by_label(items, 'analyze (agent)')))
      assert.same({ vim.fn.getcwd() .. '/Makefile' }, context.get_context().mentioned_files)
      assert.same({ 'review' }, context.get_context().mentioned_subagents)
      assert.equals('@review ', vim.api.nvim_get_current_line())
    end)

    it('should remove selection when selection item selected', function()
      source.on_complete(find_item_by_pattern(complete(), 'Selection 1'))
      assert.same({}, context.get_context().selections)
      assert.is_true(context.is_context_enabled('selection'))
    end)
  end)

  describe('edge cases', function()
    it('should handle empty context gracefully', function()
      context.restore(nil)
      assert.is_not_nil(find_item_by_label(complete(), 'Selection'))
    end)

    it('should handle disabled contexts correctly', function()
      state.context.set_current_context_config({ current_file = { enabled = false }, selection = { enabled = false } })
      local items = complete()
      assert.is_false(find_item_by_label(items, 'Current File').data.available)
      assert.is_false(find_item_by_label(items, 'Selection (1)').data.available)
    end)
  end)
end)
