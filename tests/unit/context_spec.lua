local context = require('opencode.context')
local state = require('opencode.state')
local assert = require('luassert')

describe('review comment context', function()
  local saved
  local saved_active_session
  before_each(function()
    saved = context.snapshot()
    saved_active_session = state.active_session
    context.clear_review_comments()
  end)
  after_each(function()
    context.restore(saved)
    state.session.set_active(saved_active_session)
  end)

  it('deduplicates snapshot anchors, consumes sent comments, and restores failed sends', function()
    local item = {
      id = 0,
      file = '/nonexistent/review.lua',
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'old',
      comment = 'Fix this',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    }
    local first = context.add_review_comment(item)
    assert.equals(first.id, context.add_review_comment(vim.tbl_extend('force', {}, item, { comment = 'Better' })).id)
    assert.equals('Better', first.comment)
    local frozen = context.snapshot()
    context.consume_attachments(frozen)
    assert.equals(0, #context.get_review_comments())
    context.restore(frozen)
    assert.equals(1, #context.get_review_comments())
    context.remove_review_comment(first.id)
    assert.equals(0, #context.get_review_comments())
  end)

  it('stores comment immediately and resolves its current-file status asynchronously', function()
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'unchanged' }, path)
    local added = context.add_review_comment({
      id = 0,
      file = path,
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'unchanged',
      comment = 'Check',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    })
    assert.same(added, context.get_review_comments(path)[1])
    assert.is_true(vim.wait(1000, function()
      return added.resolution ~= nil
    end))
    assert.equals('exact', added.resolution.status)
    vim.fn.delete(path)
  end)

  it('sends only the reviewed snippet when no code buffer exists', function()
    local base = require('opencode.context.base_context')
    local original = base.get_current_buf
    local comment = context.add_review_comment({
      id = 0,
      file = '/nonexistent/review.lua',
      side = 'before',
      start_line = 3,
      end_line = 3,
      code = 'removed',
      comment = 'Restore this',
      session_id = 'session',
      from = 'turn',
      context_before = {},
      context_after = {},
      anchor_side_line = 3,
    })
    base.get_current_buf = function()
      return nil, nil
    end
    local captured = context.format_message('Please review'):wait()
    base.get_current_buf = original
    assert.same({}, captured.context)
    assert.equals(
      table.concat({
        'Please review',
        'Review comments on a session diff snapshot. '
          .. 'Locate the code by content, not by line number, and check code that changed since before acting.',
        ('**%s** `/nonexistent/review.lua` lines 3-3 (before)'):format(context.review_comment_reference(comment.id)),
        'Restore this',
        '```lua\nremoved\n```',
        'The file could not be read.',
      }, '\n\n'),
      captured.text
    )
    assert.equals('turn', context.get_review_comments()[1].from)
  end)

  it('includes only explicitly mentioned comments when automatic review context is disabled', function()
    state.session.set_active({ id = 'session' })
    local first = context.add_review_comment({
      id = 0,
      file = '/nonexistent/review.lua',
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'first line',
      comment = 'First comment',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    })
    context.add_review_comment({
      id = 0,
      file = '/nonexistent/review.lua',
      side = 'after',
      start_line = 2,
      end_line = 2,
      code = 'second line',
      comment = 'Second comment',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 2,
    })

    local base = require('opencode.context.base_context')
    local original = base.get_current_buf
    base.get_current_buf = function()
      return nil, nil
    end
    local config = { review_comments = { enabled = false } }
    local reference = context.review_comment_reference(first.id)
    local mentioned = context.format_message(reference, config):wait()
    local partial = context.format_message(reference .. '0', config):wait()
    base.get_current_buf = original

    assert.is_truthy(mentioned.text:find('**' .. reference .. '**', 1, true))
    assert.is_truthy(mentioned.text:find('First comment', 1, true))
    assert.is_nil(mentioned.text:find('Second comment', 1, true))
    assert.equals(reference .. '0', partial.text)
  end)

  it('includes the current code when the reviewed code changed', function()
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'before', 'changed ``` code', 'after' }, path)
    local item = {
      id = 0,
      file = path,
      side = 'after',
      start_line = 2,
      end_line = 2,
      code = 'reviewed ``` code',
      comment = 'Check',
      session_id = 'session',
      context_before = { 'before' },
      context_after = { 'after' },
      anchor_side_line = 2,
    }
    state.session.set_active({ id = 'session' })
    context.add_review_comment(item)
    local base = require('opencode.context.base_context')
    local original = base.get_current_buf
    base.get_current_buf = function()
      return nil, nil
    end
    local modified = context.format_message('Review'):wait()
    vim.fn.writefile({ 'before', 'after' }, path)
    local deleted = context.format_message('Review'):wait()
    vim.fn.writefile({ 'new', 'before', item.code, 'after' }, path)
    local moved = context.format_message('Review'):wait()
    vim.fn.writefile({ 'unrelated' }, path)
    local removed = context.format_message('Review'):wait()
    base.get_current_buf = original
    vim.fn.delete(path)

    local reviewed = '````lua\nreviewed ``` code\n````'
    local function assert_ends_with(expected, text)
      assert.equals(expected, text:sub(-#expected))
    end
    assert_ends_with(
      reviewed .. '\n\nThe file now has this instead, at lines 2-2:\n\n````lua\nchanged ``` code\n````',
      modified.text
    )
    assert_ends_with(reviewed .. '\n\nThis code is no longer in the file. It was before line 2.', deleted.text)
    assert_ends_with(reviewed .. '\n\nThis code is now at lines 3-3.', moved.text)
    assert_ends_with(reviewed .. '\n\nThis code is no longer in the file.', removed.text)
  end)

  it('omits redundant current code and status when reviewed code is unchanged', function()
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'stable' }, path)
    context.add_review_comment({
      id = 0,
      file = path,
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'stable',
      comment = 'Good',
      session_id = 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    })
    local base = require('opencode.context.base_context')
    local original = base.get_current_buf
    base.get_current_buf = function()
      return nil, nil
    end
    local captured = context.format_message('Review'):wait()
    base.get_current_buf = original
    vim.fn.delete(path)
    local expected = 'Good\n\n```lua\nstable\n```'
    assert.equals(expected, captured.text:sub(-#expected))
  end)

  it('sends multiple comments in the prompt with one instruction', function()
    local path = '/nonexistent/review.lua'
    state.session.set_active({ id = 'session' })
    for index = 1, 2 do
      context.add_review_comment({
        id = 0,
        file = path,
        side = 'after',
        start_line = index,
        end_line = index,
        code = 'line ' .. index,
        comment = 'Comment ' .. index,
        session_id = 'session',
        context_before = {},
        context_after = {},
        anchor_side_line = index,
      })
    end
    local base = require('opencode.context.base_context')
    local original = base.get_current_buf
    base.get_current_buf = function()
      return nil, nil
    end
    local captured = context.format_message('Review'):wait()
    base.get_current_buf = original
    assert.same({}, captured.context)
    local first = assert(captured.text:find('Comment 1\n\n```lua\nline 1\n```', 1, true))
    local second = assert(captured.text:find('Comment 2\n\n```lua\nline 2\n```', 1, true))
    assert.is_true(first < second)
    local _, occurrences = captured.text:gsub('session diff snapshot', '')
    assert.equals(1, occurrences)
  end)

  it('skips automatic current file only when a review comment on that file is sent', function()
    local chat = require('opencode.context.chat_context')
    local base = require('opencode.context.base_context')
    local original_get_current_buf = base.get_current_buf
    local original_get_current_selection = base.get_current_selection
    local original_get_diagnostics = chat.get_diagnostics
    local path = vim.fn.tempname() .. '.lua'
    vim.fn.writefile({ 'reviewed' }, path)
    chat.context.current_file =
      { path = path:gsub('^/', '/./'), name = vim.fn.fnamemodify(path, ':t'), extension = 'lua' }
    local comment = context.add_review_comment({
      id = 0,
      file = path,
      side = 'after',
      start_line = 1,
      end_line = 1,
      code = 'reviewed',
      comment = 'Check this',
      session_id = state.active_session and state.active_session.id or 'session',
      context_before = {},
      context_after = {},
      anchor_side_line = 1,
    })
    base.get_current_buf = function()
      return 1, 1
    end
    base.get_current_selection = function()
      return nil
    end
    chat.get_diagnostics = function()
      return nil
    end
    local opts = {
      current_file = { enabled = true },
      selection = { enabled = false },
      review_comments = { enabled = true },
      diagnostics = { enabled = false },
      cursor_data = { enabled = false },
      buffer = { enabled = false },
      git_diff = { enabled = false },
    }
    local with_comment = context.format_message('Review', opts):wait()
    opts.review_comments.enabled = false
    local without_comment = context.format_message('Review', opts):wait()
    opts.review_comments.enabled = true
    comment.file = path .. '.other'
    local other_file = context.format_message('Review', opts):wait()
    base.get_current_buf = original_get_current_buf
    base.get_current_selection = original_get_current_selection
    chat.get_diagnostics = original_get_diagnostics
    vim.fn.delete(path)

    assert.same({}, with_comment.files)
    assert.is_truthy(with_comment.text:find('Check this', 1, true))
    assert.equals(1, #without_comment.files)
    assert.equals('Review', without_comment.text)
    assert.equals(1, #other_file.files)
    assert.is_truthy(other_file.text:find('Check this', 1, true))
  end)
end)

describe('extract_from_opencode_message', function()
  it('extracts prompt, selected_text, and current_file from Entry content', function()
    local message = {
      content = {
        { id = 'text', kind = 'text', text = 'What does this code do?' },
        {
          id = 'selection',
          kind = 'editor_context',
          synthetic = true,
          source = { kind = 'selection', file_name = '/tmp/foo.lua', range = '1-1' },
          text = 'print(42)',
        },
        { id = 'file', kind = 'file', name = '/tmp/foo.lua' },
      },
    }
    local result = context.extract_from_opencode_message(message)
    assert.equal('What does this code do?', result.prompt)
    assert.equal('print(42)', result.selected_text)
    assert.equal('/tmp/foo.lua', result.current_file)
  end)

  it('returns nils if message or parts missing', function()
    assert.same({ prompt = nil, selected_text = nil, current_file = nil }, context.extract_from_opencode_message(nil))
    assert.same({ prompt = nil, selected_text = nil, current_file = nil }, context.extract_from_opencode_message({}))
  end)
end)

describe('extract_from_message_legacy', function()
  it('extracts legacy tags from text', function()
    local text =
      '<user-query>foo</user-query> <manually-added-selection>bar</manually-added-selection> <current-file>Path: /tmp/x.lua</current-file>'
    local result = context.extract_from_message_legacy(text)
    assert.equal('foo', result.prompt)
    assert.equal('bar', result.selected_text)
    assert.equal('/tmp/x.lua', result.current_file)
  end)
end)

describe('extract_legacy_tag', function()
  it('extracts content between tags', function()
    local text = '<foo>bar</foo>'
    assert.equal('bar', context.extract_legacy_tag('foo', text))
  end)
  it('returns nil if tag not found', function()
    assert.is_nil(context.extract_legacy_tag('baz', 'no tags here'))
  end)
end)

describe('format_message', function()
  local original_get_context
  local mock_context

  before_each(function()
    mock_context = {
      current_file = nil,
      mentioned_files = nil,
      mentioned_subagents = nil,
      selections = nil,
      linter_errors = nil,
      cursor_data = nil,
    }

    original_get_context = context.get_context

    context.get_context = function()
      return mock_context
    end
  end)

  after_each(function()
    context.get_context = original_get_context
  end)

  it('returns the frozen submission content shape', function()
    local input = context.format_message('hello world'):wait()
    assert.same({ text = 'hello world', context = {}, files = {}, agents = {} }, input)
  end)
  it('includes mentioned_files and subagents', function()
    local ChatContext = require('opencode.context.chat_context')
    ChatContext.context.mentioned_files = { '/tmp/foo.lua' }
    ChatContext.context.mentioned_subagents = { 'agent1' }
    local input = context.format_message('prompt @foo.lua @agent1'):wait()
    assert.equals('file:///tmp/foo.lua', input.files[1].server_uri)
    assert.is_nil(input.files[1].mention)
    assert.equals('agent1', input.agents[1].name)
    assert.same({ start_byte = 16, end_byte = 23 }, input.agents[1].mention)
  end)

  it('checks each distinct attached path spelling and the current file', function()
    mock_context.mentioned_files = { '/tmp/foo.lua', '/tmp/foo.lua', '/tmp/./foo.lua' }
    mock_context.current_file = {
      path = '/tmp/current.lua',
      name = 'current.lua',
      extension = 'lua',
    }

    local config = require('opencode.config')
    local previous = config.values.prompt_guard
    local received
    config.values.prompt_guard = function(paths)
      received = paths
      return false
    end
    local allowed = require('opencode.ui.prompt_guard_indicator').get_status()
    config.values.prompt_guard = previous
    assert.is_false(allowed)
    assert.same({ '/tmp/foo.lua', '/tmp/./foo.lua', '/tmp/current.lua' }, received)
  end)

  it('captures the video MIME type for mentioned MP4 files', function()
    local submission = context.snapshot()
    submission.mentioned_files = { '/tmp/demo.MP4' }

    local input = context.format_message('inspect the clip', nil, { submission_context = submission }):wait()

    assert.equals('video/mp4', input.files[1].media_type)
  end)

  it('encodes mentioned file paths as absolute file URIs', function()
    local ChatContext = require('opencode.context.chat_context')
    local path = '/tmp/a file#1%.lua'
    ChatContext.context.mentioned_files = { path }

    local input = context.format_message('attach file'):wait()

    assert.equals(vim.uri_from_fname(require('opencode.util').apply_path_map(path)), input.files[1].server_uri)
    assert.equals('file:///tmp/a%20file%231%25.lua', input.files[1].server_uri)
  end)

  it('converts Windows attachment paths to drive-letter file URIs', function()
    local ChatContext = require('opencode.context.chat_context')
    ChatContext.context.mentioned_files = { 'C:\\Users\\test\\a file#1.lua' }

    local input = context.format_message('attach file'):wait()

    assert.equals('file:///C:/Users/test/a%20file%231.lua', input.files[1].server_uri)
  end)

  it('captures pasted image mentions by basename', function()
    local ChatContext = require('opencode.context.chat_context')
    local original_context = ChatContext.context
    local image_name = 'pasted_image_20260921_131341.png'
    local image_path = '/tmp/' .. image_name
    local mention = '@' .. image_name
    local prompt = 'inspect ' .. mention

    ChatContext.context = {
      mentioned_files = { image_path },
      mentioned_subagents = {},
      selections = {},
      current_file = nil,
      cursor_data = nil,
      linter_errors = nil,
    }
    local input = context.format_message(prompt):wait()
    ChatContext.context = original_context

    assert.same({ start_byte = #'inspect ', end_byte = #'inspect ' + #mention }, input.files[1].mention)
  end)

  it('includes selection even when current_file context is disabled', function()
    local ChatContext = require('opencode.context.chat_context')
    local BaseContext = require('opencode.context.base_context')
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection

    ChatContext.context.current_file = nil
    ChatContext.context.mentioned_files = {}
    ChatContext.context.mentioned_subagents = {}
    ChatContext.context.selections = {}

    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_current_selection = function()
      return { text = 'print("hello")', lines = '3, 4' }
    end
    BaseContext.get_current_file_for_selection = function()
      return { path = '/tmp/foo.lua', name = 'foo.lua', extension = 'lua' }
    end

    local input = context
      .format_message('test prompt', {
        current_file = { enabled = false },
        selection = { enabled = true },
      })
      :wait()

    local selection_json = context.decode_json_context(input.context[1].text, 'selection')
    assert.same({}, input.files)
    assert.is_not_nil(selection_json)
    assert.same({ kind = 'selection', file_name = 'foo.lua', range = '3, 4' }, input.context[1].source)
    assert.same({ path = '/tmp/foo.lua', name = 'foo.lua', extension = 'lua' }, selection_json.file)

    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
  end)

  it('does not include current_file when disabled even if stale current_file exists', function()
    local ChatContext = require('opencode.context.chat_context')
    local BaseContext = require('opencode.context.base_context')

    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_diagnostics = BaseContext.get_diagnostics

    ChatContext.context.current_file = {
      path = '/tmp/foo.lua',
      name = 'foo.lua',
      extension = 'lua',
      sent_at = nil,
      sent_at_mtime = nil,
    }

    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_diagnostics = function()
      return {}
    end

    local input = context
      .format_message('follow-up prompt', {
        current_file = { enabled = false },
        selection = { enabled = false },
        diagnostics = { enabled = false },
        cursor_data = { enabled = false },
        buffer = { enabled = false },
        git_diff = { enabled = false },
      })
      :wait()

    assert.same({}, input.files)
    assert.is_nil(ChatContext.context.current_file.sent_at)

    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('sends automatic diagnostics only when they change', function()
    local ChatContext = require('opencode.context.chat_context')
    local BaseContext = require('opencode.context.base_context')
    local original_context = ChatContext.context
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_diagnostics = ChatContext.get_diagnostics
    local diagnostics = {
      { message = 'unused value', severity = 2, lnum = 3, col = 4 },
    }

    ChatContext.context = {
      mentioned_files = {},
      mentioned_subagents = {},
      selections = {},
      current_file = nil,
      cursor_data = nil,
      linter_errors = diagnostics,
    }
    BaseContext.get_current_buf = function()
      return 1, 1
    end
    ChatContext.get_diagnostics = function()
      return diagnostics
    end

    local first_sent = vim.deepcopy(ChatContext.context)
    first_sent.automatic_context = {}
    local first = context
      .format_message('first', { current_file = { enabled = false } }, { submission_context = first_sent })
      :wait()
    assert.equals(1, #first.context)
    assert.equals('diagnostics', first.context[1].source.kind)
    assert.is_string(first_sent.automatic_context.diagnostics)

    local unchanged_sent = vim.deepcopy(ChatContext.context)
    unchanged_sent.automatic_context = {}
    local unchanged = context
      .format_message(
        'unchanged',
        { current_file = { enabled = false } },
        { previous_context = first_sent, submission_context = unchanged_sent }
      )
      :wait()
    assert.same({}, unchanged.context)

    diagnostics = {}
    local cleared_sent = vim.deepcopy(ChatContext.context)
    cleared_sent.automatic_context = {}
    local cleared = context
      .format_message(
        'cleared',
        { current_file = { enabled = false } },
        { previous_context = unchanged_sent, submission_context = cleared_sent }
      )
      :wait()
    assert.equals(1, #cleared.context)
    assert.same({}, context.decode_json_context(cleared.context[1].text, 'diagnostics').content)

    ChatContext.context = original_context
    BaseContext.get_current_buf = original_get_current_buf
    ChatContext.get_diagnostics = original_get_diagnostics
  end)

  it('skips the automatic current file when a selection targets it', function()
    local ChatContext = require('opencode.context.chat_context')
    local BaseContext = require('opencode.context.base_context')
    local original_context = ChatContext.context
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_diagnostics = ChatContext.get_diagnostics
    local file = { path = '/tmp/current.lua', name = 'current.lua', extension = 'lua' }

    ChatContext.context = {
      mentioned_files = {},
      mentioned_subagents = {},
      selections = { { file = file, content = 'selected()', lines = '4, 4' } },
      current_file = file,
      cursor_data = nil,
      linter_errors = {},
    }
    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_current_selection = function()
      return nil
    end
    ChatContext.get_diagnostics = function()
      return {}
    end

    local input = context
      .format_message('inspect selection', {
        current_file = { enabled = true },
        selection = { enabled = true },
        diagnostics = { enabled = false },
        cursor_data = { enabled = false },
        buffer = { enabled = false },
        git_diff = { enabled = false },
      })
      :wait()

    assert.same({}, input.files)
    assert.equals('selection', input.context[1].source.kind)

    ChatContext.context = original_context
    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_selection = original_get_current_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)

  it('keeps the automatic current file when selections target another file', function()
    local ChatContext = require('opencode.context.chat_context')
    local BaseContext = require('opencode.context.base_context')
    local original_context = ChatContext.context
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_diagnostics = ChatContext.get_diagnostics
    local current_file = { path = '/tmp/current.lua', name = 'current.lua', extension = 'lua' }

    ChatContext.context = {
      mentioned_files = {},
      mentioned_subagents = {},
      selections = {
        {
          file = { path = '/tmp/other.lua', name = 'other.lua', extension = 'lua' },
          content = 'selected()',
          lines = '4, 4',
        },
      },
      current_file = current_file,
      cursor_data = nil,
      linter_errors = {},
    }
    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_current_selection = function()
      return nil
    end
    ChatContext.get_diagnostics = function()
      return {}
    end

    local input = context
      .format_message('inspect selection', {
        current_file = { enabled = true },
        selection = { enabled = true },
        diagnostics = { enabled = false },
        cursor_data = { enabled = false },
        buffer = { enabled = false },
        git_diff = { enabled = false },
      })
      :wait()

    assert.equals('file:///tmp/current.lua', input.files[1].server_uri)
    assert.equals('selection', input.context[1].source.kind)

    ChatContext.context = original_context
    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_selection = original_get_current_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)
end)

describe('context update notifications', function()
  local ChatContext
  local original_now

  before_each(function()
    ChatContext = require('opencode.context.chat_context')
    ChatContext.context.mentioned_files = { '/tmp/a.lua' }
    ChatContext.context.selections = { { file = { path = '/tmp/a.lua' }, lines = '1, 1', content = 'x' } }
    ChatContext.context.mentioned_subagents = { 'agent1' }

    state.context.set_context_updated_at(0)
    local tick = 0
    original_now = vim.uv.now
    vim.uv.now = function()
      tick = tick + 1
      return tick
    end
  end)

  after_each(function()
    vim.uv.now = original_now
  end)

  it('updates context_updated_at for clear operations and unload_attachments', function()
    ChatContext.clear_files()
    assert.equal(1, state.context_updated_at)

    ChatContext.clear_selections()
    assert.equal(2, state.context_updated_at)

    ChatContext.clear_subagents()
    assert.equal(3, state.context_updated_at)

    context.unload_attachments()
    assert.equal(4, state.context_updated_at)
  end)
end)

describe('delta_context', function()
  it('returns changed automatic payloads and records their fingerprints', function()
    local buffer = { text = 'local value = 1', source = { kind = 'buffer' } }
    local diagnostics = { text = '{"content":[]}', source = { kind = 'diagnostics' } }
    local submission_context = {}
    local payloads = {
      { key = 'buffer', part = buffer, present = true, cleared = buffer },
      { key = 'diagnostics', part = diagnostics, present = false, cleared = diagnostics },
    }

    local first = context.delta_context(payloads, nil, submission_context)
    assert.same({ buffer }, first)
    assert.is_string(submission_context.automatic_context.buffer)
    assert.is_string(submission_context.automatic_context.diagnostics)

    local unchanged = context.delta_context(payloads, submission_context, {})
    assert.same({}, unchanged)
  end)

  it('emits a clearing payload when previously sent automatic context disappears', function()
    local populated = { text = '{"content":["error"]}', source = { kind = 'diagnostics' } }
    local cleared = { text = '{"content":[]}', source = { kind = 'diagnostics' } }
    local previous = {}
    context.delta_context(
      { { key = 'diagnostics', part = populated, present = true, cleared = populated } },
      nil,
      previous
    )

    local delta = context.delta_context(
      { { key = 'diagnostics', part = cleared, present = false, cleared = cleared } },
      previous,
      {}
    )
    assert.same({ cleared }, delta)
  end)
end)

describe('add_file/add_selection/add_subagent', function()
  local ChatContext = require('opencode.context.chat_context')
  local original_context

  before_each(function()
    -- Store original context
    original_context = vim.deepcopy(ChatContext.context)

    -- Reset to clean state
    ChatContext.context.mentioned_files = {}
    ChatContext.context.selections = {}
    ChatContext.context.mentioned_subagents = {}
  end)

  after_each(function()
    -- Restore original context
    for k, v in pairs(original_context) do
      ChatContext.context[k] = v
    end
  end)
  it('adds a file if filereadable', function()
    vim.fn.filereadable = function()
      return 1
    end
    local util = require('opencode.util')
    local original_is_path_in_cwd = util.is_path_in_cwd
    util.is_path_in_cwd = function()
      return true
    end

    context.add_file('/tmp/foo.lua')
    assert.same({ '/tmp/foo.lua' }, context.get_context().mentioned_files)

    util.is_path_in_cwd = original_is_path_in_cwd
  end)
  it('does not add file if not filereadable', function()
    vim.fn.filereadable = function()
      return 0
    end
    context.add_file('/tmp/bar.lua')
    assert.same({}, context.get_context().mentioned_files)
  end)
  it('adds a selection', function()
    context.add_selection({ foo = 'bar' })
    assert.same({ { foo = 'bar' } }, context.get_context().selections)
  end)
  it('does not add duplicate selections with same range', function()
    local selection1 = { file = { path = '/tmp/foo.lua' }, lines = '1-2', content = 'one' }
    local selection2 = { file = { path = '/tmp/foo.lua' }, lines = '1-2', content = 'two' }

    context.add_selection(selection1)
    context.add_selection(selection2)

    assert.same({ selection1 }, context.get_context().selections)
  end)
  it('allows non-overlapping selections in same file', function()
    local selection1 = { file = { path = '/tmp/foo.lua' }, lines = '1-2', content = 'one' }
    local selection2 = { file = { path = '/tmp/foo.lua' }, lines = '4-6', content = 'two' }

    context.add_selection(selection1)
    context.add_selection(selection2)

    assert.same({ selection1, selection2 }, context.get_context().selections)
  end)
  it('allows overlapping selections in same file', function()
    local selection1 = { file = { path = '/tmp/foo.lua' }, lines = '1-4', content = 'one' }
    local selection2 = { file = { path = '/tmp/foo.lua' }, lines = '3-6', content = 'two' }

    context.add_selection(selection1)
    context.add_selection(selection2)

    assert.same({ selection1, selection2 }, context.get_context().selections)
  end)
  it('allows same line range in different files', function()
    local selection1 = { file = { path = '/tmp/foo.lua' }, lines = '1-2', content = 'one' }
    local selection2 = { file = { path = '/tmp/bar.lua' }, lines = '1-2', content = 'two' }

    context.add_selection(selection1)
    context.add_selection(selection2)

    assert.same({ selection1, selection2 }, context.get_context().selections)
  end)
  it('adds a subagent', function()
    context.add_subagent('agentX')
    assert.same({ 'agentX' }, context.get_context().mentioned_subagents)
  end)
end)

describe('context static API with config override', function()
  it('should use override config for context enabled checks', function()
    local override_config = {
      current_file = { enabled = false },
      diagnostics = { enabled = false },
      selection = { enabled = true },
      agents = { enabled = true },
    }

    -- Test using static API with config parameter
    assert.is_false(context.is_context_enabled('current_file', override_config))
    assert.is_false(context.is_context_enabled('diagnostics', override_config))
    assert.is_true(context.is_context_enabled('selection', override_config))
    assert.is_true(context.is_context_enabled('agents', override_config))
  end)

  it('should fall back to global config when override not provided', function()
    local override_config = {
      current_file = { enabled = false },
      -- other context types not specified
    }

    -- Test using static API with partial config
    assert.is_false(context.is_context_enabled('current_file', override_config))

    -- other context types should fall back to normal behavior
    -- (these will use global config + state, tested elsewhere)
  end)

  it('should work without any override config', function()
    -- Should behave exactly like global context using static API
    assert.is_not_nil(context.is_context_enabled('current_file'))
    assert.is_not_nil(context.is_context_enabled('diagnostics'))
  end)
end)

describe('context focus updates', function()
  it('does not reload context when focus returns to the panel', function()
    local original_subscribe = state.store.subscribe
    local original_load = context.load
    local focus_callback
    local load_called = false

    state.store.subscribe = function(keys, callback)
      if keys == 'is_opencode_focused' then
        focus_callback = callback
      end
    end
    context.load = function()
      load_called = true
    end

    context.setup()
    focus_callback('is_opencode_focused', true, false)

    assert.is_false(load_called)

    context.load = original_load
    state.store.subscribe = original_subscribe
  end)
end)

describe('context toggle API', function()
  local original_context_config
  local original_load

  before_each(function()
    original_context_config = vim.deepcopy(state.current_context_config)
    original_load = context.load
  end)

  after_each(function()
    state.context.set_current_context_config(original_context_config)
    context.load = original_load
  end)

  it('set_context updates state config for a supported key', function()
    local load_called = false
    context.load = function()
      load_called = true
    end

    local enabled = context.set_context('current_file', false)

    assert.is_false(enabled)
    assert.is_false(state.current_context_config.current_file.enabled)
    assert.is_true(load_called)
  end)

  it('toggle_context inverts the current value', function()
    context.load = function() end
    state.context.set_current_context_config({
      current_file = { enabled = false },
    })

    local enabled = context.toggle_context('current_file')

    assert.is_true(enabled)
    assert.is_true(state.current_context_config.current_file.enabled)
  end)

  it('set_context supports buffer and git_diff keys', function()
    context.load = function() end

    local enabled_buffer = context.set_context('buffer', true)
    local enabled_git_diff = context.set_context('git_diff', true)

    assert.is_true(enabled_buffer)
    assert.is_true(enabled_git_diff)
    assert.is_true(state.current_context_config.buffer.enabled)
    assert.is_true(state.current_context_config.git_diff.enabled)
  end)

  it('returns error for unsupported keys', function()
    context.load = function() end

    local enabled = context.toggle_context('files')

    assert.is_nil(enabled)
  end)
end)

describe('get_diagnostics with chat context selections', function()
  local ChatContext

  before_each(function()
    ChatContext = require('opencode.context.chat_context')
    -- Reset chat context
    ChatContext.context = {
      mentioned_files = {},
      selections = {},
      mentioned_subagents = {},
      current_file = nil,
      cursor_data = nil,
      linter_errors = nil,
    }
  end)

  it('should use chat context selection range when no explicit range provided', function()
    -- Add a mock selection to chat context
    local mock_selection = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("hello")',
      lines = '5, 8', -- Lines 5 to 8 (1-based)
    }
    ChatContext.add_selection(mock_selection)

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      return {}
    end

    -- Call get_diagnostics without an explicit range
    ChatContext.get_diagnostics(1, nil, nil)

    -- Verify that a list of ranges was passed to base_context
    assert.is_not_nil(captured_range)
    assert.equal('table', type(captured_range))
    assert.equal(1, #captured_range) -- Should have one range in the list
    assert.equal(4, captured_range[1].start_line) -- 5 - 1 (0-based)
    assert.equal(7, captured_range[1].end_line) -- 8 - 1 (0-based)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('should prioritize explicit range over chat context selections', function()
    -- Add a mock selection to chat context
    local mock_selection = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("hello")',
      lines = '5, 8',
    }
    ChatContext.add_selection(mock_selection)

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      return {}
    end

    -- Call get_diagnostics with an explicit range
    local explicit_range = { start_line = 10, end_line = 15 }
    ChatContext.get_diagnostics(1, nil, explicit_range)

    -- Verify that the explicit range was used, not the selection range
    assert.is_not_nil(captured_range)
    assert.equal(10, captured_range.start_line)
    assert.equal(15, captured_range.end_line)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('should handle dash-separated line format in selections', function()
    -- Add a mock selection with dash format (used by range-based selections)
    local mock_selection = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("hello")',
      lines = '3-7', -- Lines 3 to 7 with dash separator
    }
    ChatContext.add_selection(mock_selection)

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      return {}
    end

    -- Call get_diagnostics without an explicit range
    ChatContext.get_diagnostics(1, nil, nil)

    -- Verify that a list of ranges was passed and parsed correctly from dash format
    assert.is_not_nil(captured_range)
    assert.equal('table', type(captured_range))
    assert.equal(1, #captured_range) -- Should have one range in the list
    assert.equal(2, captured_range[1].start_line) -- 3 - 1 (0-based)
    assert.equal(6, captured_range[1].end_line) -- 7 - 1 (0-based)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('should fallback to cursor behavior when no selections exist', function()
    -- Ensure no selections in chat context
    ChatContext.clear_selections()

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      return {}
    end

    -- Call get_diagnostics without an explicit range
    ChatContext.get_diagnostics(1, nil, nil)

    -- Verify that no range was passed (should fallback to cursor behavior)
    assert.is_nil(captured_range)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('should collect diagnostics from all selection ranges individually', function()
    -- Add multiple selections to chat context
    local selection1 = {
      file = { path = '/tmp/test1.lua', name = 'test1.lua', extension = 'lua' },
      content = 'print("first")',
      lines = '3, 5',
    }
    local selection2 = {
      file = { path = '/tmp/test2.lua', name = 'test2.lua', extension = 'lua' },
      content = 'print("second")',
      lines = '10, 12',
    }
    local selection3 = {
      file = { path = '/tmp/test3.lua', name = 'test3.lua', extension = 'lua' },
      content = 'print("third")',
      lines = '7, 8',
    }
    ChatContext.add_selection(selection1)
    ChatContext.add_selection(selection2)
    ChatContext.add_selection(selection3)

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      -- Return mock diagnostics for all ranges
      if range and type(range) == 'table' and range[1] then
        local result = {}
        for i, r in ipairs(range) do
          table.insert(result, {
            lnum = r.start_line,
            col = 0,
            message = 'Mock diagnostic for range ' .. r.start_line .. '-' .. r.end_line,
            severity = 1,
          })
        end
        return result
      end
      return {}
    end

    -- Call get_diagnostics without an explicit range
    local result = ChatContext.get_diagnostics(1, nil, nil)

    -- Verify that a single range list was passed containing all selections
    assert.is_not_nil(captured_range)
    assert.equal('table', type(captured_range))
    assert.equal(3, #captured_range) -- Should have three ranges in the list

    -- Check each range matches the selections
    assert.equal(2, captured_range[1].start_line) -- 3 - 1 (0-based)
    assert.equal(4, captured_range[1].end_line) -- 5 - 1 (0-based)

    assert.equal(9, captured_range[2].start_line) -- 10 - 1 (0-based)
    assert.equal(11, captured_range[2].end_line) -- 12 - 1 (0-based)

    assert.equal(6, captured_range[3].start_line) -- 7 - 1 (0-based)
    assert.equal(7, captured_range[3].end_line) -- 8 - 1 (0-based)

    -- Verify that all diagnostics from all ranges are combined in the result
    assert.equal(3, #result)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)

  it('should handle mixed line formats in multiple selection ranges', function()
    -- Add selections with different line formats
    local selection1 = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("first")',
      lines = '15-17', -- Dash format
    }
    local selection2 = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("second")',
      lines = '2, 4', -- Comma format
    }
    local selection3 = {
      file = { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' },
      content = 'print("third")',
      lines = '20', -- Single line
    }

    ChatContext.add_selection(selection1)
    ChatContext.add_selection(selection2)
    ChatContext.add_selection(selection3)

    -- Mock the BaseContext.get_diagnostics to capture the range parameter
    local BaseContext = require('opencode.context.base_context')
    local captured_range = nil
    local original_get_diagnostics = BaseContext.get_diagnostics
    BaseContext.get_diagnostics = function(buf, context_config, range)
      captured_range = range
      -- Return mock diagnostics for all ranges
      if range and type(range) == 'table' and range[1] then
        local result = {}
        for i, r in ipairs(range) do
          table.insert(result, {
            lnum = r.start_line,
            col = 0,
            message = 'Mock diagnostic',
            severity = 1,
          })
        end
        return result
      end
      return {}
    end

    -- Call get_diagnostics without an explicit range
    local result = ChatContext.get_diagnostics(1, nil, nil)

    -- Verify that a single range list was passed containing all selections
    assert.is_not_nil(captured_range)
    assert.equal('table', type(captured_range))
    assert.equal(3, #captured_range) -- Should have three ranges in the list

    -- Check ranges for different line formats
    assert.equal(14, captured_range[1].start_line) -- 15 - 1 (0-based)
    assert.equal(16, captured_range[1].end_line) -- 17 - 1 (0-based)

    assert.equal(1, captured_range[2].start_line) -- 2 - 1 (0-based)
    assert.equal(3, captured_range[2].end_line) -- 4 - 1 (0-based)

    assert.equal(19, captured_range[3].start_line) -- 20 - 1 (0-based, single line)
    assert.equal(19, captured_range[3].end_line) -- 20 - 1 (0-based, single line)

    -- Verify that all diagnostics from all ranges are combined in the result
    assert.equal(3, #result)

    -- Restore original function
    BaseContext.get_diagnostics = original_get_diagnostics
  end)
end)

describe('ChatContext.load() preserves selections on file switch', function()
  local ChatContext
  local BaseContext
  local state

  before_each(function()
    ChatContext = require('opencode.context.chat_context')
    BaseContext = require('opencode.context.base_context')
    state = require('opencode.state')

    -- Reset chat context
    ChatContext.context = {
      mentioned_files = {},
      selections = {},
      mentioned_subagents = {},
      current_file = nil,
      cursor_data = nil,
      linter_errors = nil,
    }

    -- Mock state to indicate active session
    state.session.set_active({ id = 'test-session' })
    state.ui.set_opening(false)
  end)

  it('should not clear selections when switching to a different file', function()
    -- Add selections from a previous file
    local selection1 = {
      file = { path = '/tmp/foo.lua', name = 'foo.lua', extension = 'lua' },
      content = 'print("hello")',
      lines = '1, 3',
    }
    local selection2 = {
      file = { path = '/tmp/bar.lua', name = 'bar.lua', extension = 'lua' },
      content = 'print("world")',
      lines = '5, 8',
    }
    ChatContext.add_selection(selection1)
    ChatContext.add_selection(selection2)

    -- Mock BaseContext to simulate switching to a new file
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_file = BaseContext.get_current_file
    local original_get_current_cursor_data = BaseContext.get_current_cursor_data
    local original_is_context_enabled = BaseContext.is_context_enabled
    local original_get_current_selection = BaseContext.get_current_selection

    BaseContext.get_current_buf = function()
      return 1, 1 -- Return mock buffer and window
    end
    BaseContext.get_current_file = function()
      return { path = '/tmp/baz.lua', name = 'baz.lua', extension = 'lua' }
    end
    BaseContext.get_current_cursor_data = function()
      return { line = 1, column = 0, line_content = '', lines_before = 0, lines_after = 0 }
    end
    BaseContext.is_context_enabled = function(context_type)
      return context_type == 'selection'
    end
    BaseContext.get_current_selection = function()
      return nil -- No active visual selection
    end

    -- Mock get_diagnostics to return empty
    local original_get_diagnostics = ChatContext.get_diagnostics
    ChatContext.get_diagnostics = function()
      return {}
    end

    -- Call load() which should update current_file but NOT clear selections
    ChatContext.load()

    -- Verify selections are still present
    assert.equal(2, #ChatContext.context.selections)
    assert.same(selection1, ChatContext.context.selections[1])
    assert.same(selection2, ChatContext.context.selections[2])

    -- Verify current_file was updated to the new file
    assert.is_not_nil(ChatContext.context.current_file)
    assert.equal('/tmp/baz.lua', ChatContext.context.current_file.path)
    assert.equal('baz.lua', ChatContext.context.current_file.name)

    -- Restore original functions
    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_file = original_get_current_file
    BaseContext.get_current_cursor_data = original_get_current_cursor_data
    BaseContext.is_context_enabled = original_is_context_enabled
    BaseContext.get_current_selection = original_get_current_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)

  it('treats same-named files in different directories as different current files', function()
    ChatContext.context.current_file = { path = '/workspace/src/main.lua', name = 'main.lua' }

    local should_update, is_different_file = ChatContext.should_update_current_file({
      path = '/workspace/tests/main.lua',
      name = 'main.lua',
    })

    assert.is_true(should_update)
    assert.is_true(is_different_file)
  end)

  it('tracks the current file while a visible tab is still a draft', function()
    local original_active_session = state.active_session
    local original_is_visible = state.ui.is_visible
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_file = BaseContext.get_current_file
    local original_get_current_cursor_data = BaseContext.get_current_cursor_data
    local original_is_context_enabled = BaseContext.is_context_enabled
    local original_get_diagnostics = ChatContext.get_diagnostics
    local original_current_file = ChatContext.context.current_file
    local current_file = { path = '/tmp/draft.lua', name = 'draft.lua', extension = 'lua' }

    state.session.clear_active()
    state.ui.set_opening(false)
    state.ui.is_visible = function()
      return true
    end
    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_current_file = function()
      return current_file
    end
    BaseContext.get_current_cursor_data = function()
      return nil
    end
    BaseContext.is_context_enabled = function(context_type)
      return context_type == 'current_file'
    end
    ChatContext.get_diagnostics = function()
      return {}
    end

    ChatContext.load()

    assert.same(current_file, ChatContext.context.current_file)

    state.ui.is_visible = original_is_visible
    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_file = original_get_current_file
    BaseContext.get_current_cursor_data = original_get_current_cursor_data
    BaseContext.is_context_enabled = original_is_context_enabled
    ChatContext.get_diagnostics = original_get_diagnostics
    ChatContext.context.current_file = original_current_file
    state.session.set_active(original_active_session)
  end)

  it('should add new visual selection from current buffer when load() is called', function()
    -- Start with one existing selection from another file
    local existing_selection = {
      file = { path = '/tmp/foo.lua', name = 'foo.lua', extension = 'lua' },
      content = 'existing',
      lines = '1, 2',
    }
    ChatContext.add_selection(existing_selection)

    -- Mock BaseContext to simulate a new file with an active visual selection
    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_file = BaseContext.get_current_file
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_get_current_cursor_data = BaseContext.get_current_cursor_data
    local original_is_context_enabled = BaseContext.is_context_enabled
    local original_get_current_selection = BaseContext.get_current_selection
    local original_new_selection = BaseContext.new_selection

    local current_file = { path = '/tmp/bar.lua', name = 'bar.lua', extension = 'lua' }

    BaseContext.get_current_buf = function()
      return 2, 2 -- Different buffer
    end
    BaseContext.get_current_file = function()
      return current_file
    end
    BaseContext.get_current_file_for_selection = function()
      return current_file
    end
    BaseContext.get_current_cursor_data = function()
      return { line = 5, column = 0, line_content = '', lines_before = 0, lines_after = 0 }
    end
    BaseContext.is_context_enabled = function(context_type)
      return context_type == 'selection'
    end
    BaseContext.get_current_selection = function()
      return { text = 'new selection', lines = '5, 7' }
    end
    BaseContext.new_selection = function(file, text, lines)
      return { file = file, content = text, lines = lines }
    end

    -- Mock get_diagnostics to return empty
    local original_get_diagnostics = ChatContext.get_diagnostics
    ChatContext.get_diagnostics = function()
      return {}
    end

    -- Call load() which should add the new visual selection
    ChatContext.load()

    -- Verify both selections are present
    assert.equal(2, #ChatContext.context.selections)
    assert.same(existing_selection, ChatContext.context.selections[1])
    assert.equal('/tmp/bar.lua', ChatContext.context.selections[2].file.path)
    assert.equal('new selection', ChatContext.context.selections[2].content)
    assert.equal('5, 7', ChatContext.context.selections[2].lines)

    -- Restore original functions
    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_file = original_get_current_file
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    BaseContext.get_current_cursor_data = original_get_current_cursor_data
    BaseContext.is_context_enabled = original_is_context_enabled
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.new_selection = original_new_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)

  it('should not restore a selection cleared after sending', function()
    local selection = {
      file = { path = '/tmp/bar.lua', name = 'bar.lua', extension = 'lua' },
      content = 'sent selection',
      lines = '5, 7',
    }
    ChatContext.add_selection(selection)

    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_file = BaseContext.get_current_file
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_get_current_cursor_data = BaseContext.get_current_cursor_data
    local original_is_context_enabled = BaseContext.is_context_enabled
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_diagnostics = ChatContext.get_diagnostics

    BaseContext.get_current_buf = function()
      return 2, 2
    end
    BaseContext.get_current_file = function()
      return selection.file
    end
    BaseContext.get_current_file_for_selection = function()
      return selection.file
    end
    BaseContext.get_current_cursor_data = function()
      return nil
    end
    BaseContext.is_context_enabled = function(context_type)
      return context_type == 'selection'
    end
    BaseContext.get_current_selection = function()
      return { text = selection.content, lines = selection.lines }
    end
    ChatContext.get_diagnostics = function()
      return {}
    end

    ChatContext.unload_attachments()
    ChatContext.load()

    assert.same({}, ChatContext.context.selections)

    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_file = original_get_current_file
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    BaseContext.get_current_cursor_data = original_get_current_cursor_data
    BaseContext.is_context_enabled = original_is_context_enabled
    BaseContext.get_current_selection = original_get_current_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)

  it('should clear stale current_file when current_file context is disabled', function()
    ChatContext.context.current_file = {
      path = '/tmp/stale.lua',
      name = 'stale.lua',
      extension = 'lua',
      sent_at = nil,
      sent_at_mtime = nil,
    }

    local original_get_current_buf = BaseContext.get_current_buf
    local original_get_current_file = BaseContext.get_current_file
    local original_get_current_cursor_data = BaseContext.get_current_cursor_data
    local original_is_context_enabled = BaseContext.is_context_enabled
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_diagnostics = ChatContext.get_diagnostics

    BaseContext.get_current_buf = function()
      return 1, 1
    end
    BaseContext.get_current_file = function()
      return nil
    end
    BaseContext.get_current_cursor_data = function()
      return nil
    end
    BaseContext.is_context_enabled = function()
      return false
    end
    BaseContext.get_current_selection = function()
      return nil
    end
    ChatContext.get_diagnostics = function()
      return {}
    end

    ChatContext.load()

    assert.is_nil(ChatContext.context.current_file)

    BaseContext.get_current_buf = original_get_current_buf
    BaseContext.get_current_file = original_get_current_file
    BaseContext.get_current_cursor_data = original_get_current_cursor_data
    BaseContext.is_context_enabled = original_is_context_enabled
    BaseContext.get_current_selection = original_get_current_selection
    ChatContext.get_diagnostics = original_get_diagnostics
  end)
end)

describe('add_visual_selection API', function()
  local context
  local BaseContext
  local util

  before_each(function()
    context = require('opencode.context')
    BaseContext = require('opencode.context.base_context')
    util = require('opencode.util')

    -- Clear selections before each test
    local ChatContext = require('opencode.context.chat_context')
    ChatContext.context.selections = {}
  end)

  it('should add a visual selection via add_visual_selection API', function()
    -- Mock the required functions
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_new_selection = BaseContext.new_selection

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function()
      return { text = 'function foo()\n  return 42\nend', lines = '10, 12' }
    end
    BaseContext.get_current_file_for_selection = function()
      return { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' }
    end
    BaseContext.new_selection = function(file, text, lines)
      return { file = file, content = text, lines = lines }
    end

    -- Mock vim.api.nvim_get_current_buf
    local original_get_current_buf = vim.api.nvim_get_current_buf
    vim.api.nvim_get_current_buf = function()
      return 5
    end

    -- Mock vim.notify to prevent output during tests
    local original_notify = vim.notify
    local notifications = {}
    vim.notify = function(msg, level)
      table.insert(notifications, { msg = msg, level = level })
    end

    -- Call add_visual_selection
    local success = context.add_visual_selection()

    -- Verify selection was added successfully
    assert.is_true(success)
    assert.equal(1, #notifications)
    assert.is_not_nil(notifications[1].msg:match('Selection added from test.lua'))

    -- Verify selection was added to context
    local selections = context.get_context().selections
    assert.equal(1, #selections)
    assert.equal('/tmp/test.lua', selections[1].file.path)
    assert.equal('function foo()\n  return 42\nend', selections[1].content)
    assert.equal('10, 12', selections[1].lines)

    -- Restore original functions
    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    BaseContext.new_selection = original_new_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.notify = original_notify
  end)

  it('should add a range-based selection via add_visual_selection with explicit range', function()
    -- Mock the required functions
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_new_selection = BaseContext.new_selection

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function(config, range)
      assert.is_not_nil(range)
      assert.equal(15, range.start)
      assert.equal(20, range.stop)
      return { text = 'range-based selection', lines = '15-20' }
    end
    BaseContext.get_current_file_for_selection = function()
      return { path = '/tmp/range.lua', name = 'range.lua', extension = 'lua' }
    end
    BaseContext.new_selection = function(file, text, lines)
      return { file = file, content = text, lines = lines }
    end

    local original_get_current_buf = vim.api.nvim_get_current_buf
    vim.api.nvim_get_current_buf = function()
      return 7
    end

    local original_notify = vim.notify
    local notifications = {}
    vim.notify = function(msg, level)
      table.insert(notifications, { msg = msg, level = level })
    end

    local range = { start = 15, stop = 20 }
    local success = context.add_visual_selection(range)

    assert.is_true(success)
    assert.equal(1, #notifications)
    assert.is_not_nil(notifications[1].msg:match('Selection added from range.lua'))

    local selections = context.get_context().selections
    assert.equal(1, #selections)
    assert.equal('/tmp/range.lua', selections[1].file.path)
    assert.equal('range-based selection', selections[1].content)
    assert.equal('15-20', selections[1].lines)

    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    BaseContext.new_selection = original_new_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.notify = original_notify
  end)

  it('should return false and notify when not a file buffer', function()
    local original_is_buf_a_file = util.is_buf_a_file

    util.is_buf_a_file = function()
      return false
    end

    local original_get_current_buf = vim.api.nvim_get_current_buf
    vim.api.nvim_get_current_buf = function()
      return 10
    end

    local original_notify = vim.notify
    local notifications = {}
    vim.notify = function(msg, level)
      table.insert(notifications, { msg = msg, level = level })
    end

    local success = context.add_visual_selection()

    assert.is_false(success)
    assert.equal(1, #notifications)
    assert.equal('Cannot add selection: not a file buffer', notifications[1].msg)
    assert.equal(vim.log.levels.WARN, notifications[1].level)

    util.is_buf_a_file = original_is_buf_a_file
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.notify = original_notify
  end)

  it('should return false and notify when no visual selection found', function()
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function()
      return nil -- No selection
    end

    local original_get_current_buf = vim.api.nvim_get_current_buf
    vim.api.nvim_get_current_buf = function()
      return 11
    end

    local original_notify = vim.notify
    local notifications = {}
    vim.notify = function(msg, level)
      table.insert(notifications, { msg = msg, level = level })
    end

    local success = context.add_visual_selection()

    assert.is_false(success)
    assert.equal(1, #notifications)
    assert.equal('No visual selection found', notifications[1].msg)
    assert.equal(vim.log.levels.WARN, notifications[1].level)

    -- Restore original functions
    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.notify = original_notify
  end)
end)

describe('build_inline_selection_text', function()
  local context
  local BaseContext
  local util

  before_each(function()
    context = require('opencode.context')
    BaseContext = require('opencode.context.base_context')
    util = require('opencode.util')
  end)

  it('should return formatted inline text for a visual selection', function()
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_get_current_buf = vim.api.nvim_get_current_buf

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function()
      return { text = 'function foo()\n  return 42\nend', lines = '10, 12' }
    end
    BaseContext.get_current_file_for_selection = function()
      return { path = '/tmp/test.lua', name = 'test.lua', extension = 'lua' }
    end
    vim.api.nvim_get_current_buf = function()
      return 5
    end

    -- Mock vim.bo to return a filetype
    local original_bo = vim.bo
    vim.bo = setmetatable({}, {
      __index = function(_, buf)
        return { filetype = 'lua' }
      end,
    })

    local text = context.build_inline_selection_text()

    assert.is_not_nil(text)
    assert.is_not_nil(text:match('%*%*`/tmp/test%.lua`%*%*'))
    assert.is_not_nil(text:match('```lua'))
    assert.is_not_nil(text:match('function foo%(%)'))
    assert.is_not_nil(text:match('```$'))

    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.bo = original_bo
  end)

  it('should return formatted text without file path for non-file buffer', function()
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_get_current_buf = vim.api.nvim_get_current_buf

    util.is_buf_a_file = function()
      return false
    end
    BaseContext.get_current_selection = function()
      return { text = '  function foo()\n  return 42\nend', lines = '10, 12' }
    end
    BaseContext.get_current_file_for_selection = function()
      return nil
    end
    vim.api.nvim_get_current_buf = function()
      return 10
    end

    local original_bo = vim.bo
    vim.bo = setmetatable({}, {
      __index = function(_, _)
        return { filetype = 'lua' }
      end,
    })

    local text = context.build_inline_selection_text()

    assert.is_not_nil(text)
    assert.is_nil(text:match('%*%*`'))
    assert.is_not_nil(text:match('```lua'))
    assert.is_not_nil(text:match('  function foo%(%)'))
    assert.is_not_nil(text:match('```$'))

    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.bo = original_bo
  end)

  it('should return nil and notify when no visual selection found', function()
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_buf = vim.api.nvim_get_current_buf

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function()
      return nil
    end
    vim.api.nvim_get_current_buf = function()
      return 11
    end

    local original_notify = vim.notify
    local notifications = {}
    vim.notify = function(msg, level)
      table.insert(notifications, { msg = msg, level = level })
    end

    local text = context.build_inline_selection_text()

    assert.is_nil(text)
    assert.equal(1, #notifications)
    assert.equal('No visual selection found', notifications[1].msg)
    assert.equal(vim.log.levels.WARN, notifications[1].level)

    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.notify = original_notify
  end)

  it('should include the filetype in the code fence', function()
    local original_is_buf_a_file = util.is_buf_a_file
    local original_get_current_selection = BaseContext.get_current_selection
    local original_get_current_file_for_selection = BaseContext.get_current_file_for_selection
    local original_get_current_buf = vim.api.nvim_get_current_buf

    util.is_buf_a_file = function()
      return true
    end
    BaseContext.get_current_selection = function()
      return { text = 'const x = 1', lines = '1, 1' }
    end
    BaseContext.get_current_file_for_selection = function()
      return { path = '/tmp/app.ts', name = 'app.ts', extension = 'ts' }
    end
    vim.api.nvim_get_current_buf = function()
      return 6
    end

    local original_bo = vim.bo
    vim.bo = setmetatable({}, {
      __index = function(_, buf)
        return { filetype = 'typescript' }
      end,
    })

    local text = context.build_inline_selection_text()

    assert.is_not_nil(text)
    assert.is_not_nil(text:match('```typescript'))

    util.is_buf_a_file = original_is_buf_a_file
    BaseContext.get_current_selection = original_get_current_selection
    BaseContext.get_current_file_for_selection = original_get_current_file_for_selection
    vim.api.nvim_get_current_buf = original_get_current_buf
    vim.bo = original_bo
  end)
end)
