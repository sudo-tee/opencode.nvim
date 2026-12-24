-- Default and user-provided settings for opencode.nvim
---@type OpencodeConfigModule
---@diagnostic disable-next-line: missing-fields
local M = {}
-- Default configuration
---@type OpencodeConfig
M.defaults = {
  preferred_picker = nil,
  default_global_keymaps = true,
  default_mode = 'build',
  default_system_prompt = nil,
  keymap_prefix = '<leader>o',
  opencode_executable = 'opencode',
  lock_session_to_directory = false,
  program_status = { enabled = true, tmux = false },
  server = {
    url = nil,
    port = nil,
    timeout = 5,
    retry_delay = 2000,
    health_check_ttl_ms = 5000,
    spawn_command = nil,
    kill_command = nil,
    auto_kill = true,
    path_map = nil,
    reverse_path_map = nil,
    username = nil,
    password = nil,
    password_file = nil,
  },
  -- stylua: ignore
  keymap = {
    session_diff = {
      list = {
        ['<CR>'] = { 'activate', desc = 'Open file or toggle folder' },
        ['gf'] = { 'open_file', desc = 'Open working-tree file in a new tab' },
        ['<Tab>'] = { 'next_file', desc = 'Next file' },
        ['<S-Tab>'] = { 'prev_file', desc = 'Previous file' },
        ['r'] = { 'toggle_range', desc = 'Choose message range', nowait = true },
        ['p'] = { 'toggle_view', desc = 'Toggle diff layout' },
        ['q'] = { 'close', desc = 'Close diff', nowait = true },
        ['g?'] = { 'toggle_help', desc = 'Toggle keymap help' },
      },
      messages = {
        ['<CR>'] = { 'activate', desc = 'Review selected range' },
        ['r'] = { 'toggle_range', desc = 'Return to files' },
        ['f'] = { 'mark_from', desc = 'Mark range start' },
        ['t'] = { 'mark_to', desc = 'Mark range end' },
        ['K'] = { 'show_message_preview', desc = 'Preview message' },
        ['<Esc>'] = { 'toggle_range', desc = 'Return to files' },
        ['q'] = { 'toggle_range', desc = 'Return to files', nowait = true },
        ['g?'] = { 'toggle_help', desc = 'Toggle keymap help' },
      },
      preview = {
        ['gf'] = { 'open_file', desc = 'Open working-tree file in a new tab' },
        ['<Tab>'] = { 'next_file', desc = 'Next file' },
        ['<S-Tab>'] = { 'prev_file', desc = 'Previous file' },
        ['q'] = { 'close', desc = 'Close diff', nowait = true },
        ['p'] = { 'toggle_view', desc = 'Toggle diff layout' },
        ['g?'] = { 'toggle_help', desc = 'Toggle keymap help' },
        ['c'] = { 'add_comment', mode = { 'n', 'x' },  desc = 'Add or edit review comment', nowait = true  },
        ['dc'] = { 'delete_comment', desc = 'Delete review comment' },
        [']r'] = { 'next_comment', desc = 'Next review comment' },
        ['[r'] = { 'prev_comment', desc = 'Previous review comment' },
      },
      comment = {
        ['<CR>'] = { 'submit_comment', mode = 'n', desc = 'Save review comment' },
        ['<C-s>'] = { 'submit_comment', mode = { 'n', 'i' }, desc = 'Save review comment' },
        ['q'] = { 'cancel_comment', desc = 'Cancel review comment', nowait = true },
        ['<Esc>'] = { 'cancel_comment', desc = 'Cancel review comment' },
      },
      message_preview = {
        ['q'] = { 'hide_message_preview', desc = 'Close message preview', nowait = true },
        ['<Esc>'] = { 'hide_message_preview', desc = 'Close message preview' },
        ['g?'] = { 'toggle_help', desc = 'Toggle keymap help' },
      },
      help = {
        ['g?'] = { 'toggle_help' },
        ['q'] = { 'toggle_help', nowait = true },
        ['<Esc>'] = { 'toggle_help' },
      },
    },
    editor = {
      ['<leader>og'] =  { 'toggle',                                            desc = 'Toggle Opencode window' },
      ['<leader>oi'] =  { 'open_input',                                        desc = 'Open input window' },
      ['<leader>oI'] =  { 'open_input_new_session',                            desc = 'Open input (new session)' },
      ['<leader>oN'] =  { 'open_session_tab',                                  desc = 'Open new Opencode session tab' },
      ['<leader>o<'] =  { 'prev_session_tab',                                  desc = 'Previous Opencode session tab' },
      ['<leader>o>'] =  { 'next_session_tab',                                  desc = 'Next Opencode session tab' },
      ['<leader>o?'] =  { 'select_session_tab',                                desc = 'Select Opencode session tab' },
      ['<leader>o1'] =  { 'select_session_tab', { 1 },                          desc = 'Select Opencode session tab 1' },
      ['<leader>o2'] =  { 'select_session_tab', { 2 },                          desc = 'Select Opencode session tab 2' },
      ['<leader>o3'] =  { 'select_session_tab', { 3 },                          desc = 'Select Opencode session tab 3' },
      ['<leader>o4'] =  { 'select_session_tab', { 4 },                          desc = 'Select Opencode session tab 4' },
      ['<leader>o5'] =  { 'select_session_tab', { 5 },                          desc = 'Select Opencode session tab 5' },
      ['<leader>o6'] =  { 'select_session_tab', { 6 },                          desc = 'Select Opencode session tab 6' },
      ['<leader>o7'] =  { 'select_session_tab', { 7 },                          desc = 'Select Opencode session tab 7' },
      ['<leader>o8'] =  { 'select_session_tab', { 8 },                          desc = 'Select Opencode session tab 8' },
      ['<leader>o9'] =  { 'select_session_tab', { 9 },                          desc = 'Select Opencode session tab 9' },
      ['<leader>oh'] =  { 'select_history',                                    desc = 'Select from history' },
      ['<leader>oo'] =  { 'open_output',                                       desc = 'Open output window' },
      ['<leader>ot'] =  { 'toggle_focus',                                      desc = 'Toggle focus' },
      ['<leader>oT'] =  { 'timeline',                                          desc = 'Session timeline' },
      ['<leader>oq'] =  { 'close',                                             desc = 'Close Opencode window' },
      ['<leader>oQ'] =  { 'close_session_tab',                                 desc = 'Close current Opencode session tab' },
      ['<leader>os'] =  { 'select_session',                                    desc = 'Select session' },
      ['<leader>oS'] =  { 'navigate_session_tree', { 'child', 'picker' },     desc = 'Select child session' },
      ['<leader>oP'] =  { 'navigate_session_tree', { 'parent' },              desc = 'Go to parent session' },
      ['<leader>oB'] =  { 'navigate_session_tree', { 'sibling', 'picker' },   desc = 'Select sibling session' },
      ['<leader>oR'] =  { 'rename_session',                                    desc = 'Rename session' },
      ['<leader>op'] =  { 'configure_provider',                                desc = 'Configure provider' },
      ['<leader>oV'] =  { 'configure_variant',                                 desc = 'Configure model variant' },
      ['<leader>oy'] =  { 'add_visual_selection',         mode = { 'v' },      desc = 'Add visual selection to context' },
      ['<leader>oY'] =  { 'add_visual_selection_inline',  mode = { 'v' },      desc = 'Insert visual selection inline into input' },
      ['<leader>oz'] =  { 'toggle_zoom',                                       desc = 'Toggle zoom' },
      ['<leader>ov'] =  { 'paste_image',                                       desc = 'Paste image from clipboard' },
      ['<leader>od'] =  { 'diff_open',                                         desc = 'Open diff view' },
      ['<leader>o]'] =  { 'diff_next',                                         desc = 'Next diff' },
      ['<leader>o['] =  { 'diff_prev',                                         desc = 'Previous diff' },
      ['<leader>oc'] =  { 'diff_close',                                        desc = 'Close diff view' },
      ['<leader>ora'] = { 'diff_revert_all_last_prompt',                       desc = 'Revert all (last prompt)' },
      ['<leader>ort'] = { 'diff_revert_this_last_prompt',                      desc = 'Revert this (last prompt)' },
      ['<leader>orA'] = { 'diff_revert_all',                                   desc = 'Revert all changes' },
      ['<leader>orT'] = { 'diff_revert_this',                                  desc = 'Revert this change' },
      ['<leader>orr'] = { 'diff_restore_snapshot_file',                        desc = 'Restore file snapshot' },
      ['<leader>orR'] = { 'diff_restore_snapshot_all',                         desc = 'Restore all snapshots' },
      ['<leader>ox'] =  { 'swap_position',                                     desc = 'Swap window position' },
      ['<leader>otr'] = { 'toggle_reasoning_output',                           desc = 'Toggle reasoning output' },
      ['<leader>ott'] = { 'toggle_tool_output',                                desc = 'Toggle tool output' },
      ['<leader>otm'] = { 'toggle_max_messages',                               desc = 'Toggle max messages' },
      ['<leader>o/'] =  { 'quick_chat',                   mode = { 'n', 'x' }, desc = 'Quick chat with current context' },
      ['<leader>oDu'] = { 'copy_server_url',                                   desc = 'Copy server url' },

    },
    output_window = {
      ['gg'] =         { 'first_message',                                     desc = 'Load history and go to the first message' },
      ['<esc>'] =       { 'close',                                             desc = 'Close Opencode windows' },
      ['<C-c>'] =       { 'cancel',                                            desc = 'Cancel running request' },
      [']]']   =        { 'next_message',                                      desc = 'Go to next message' },
      ['[[']   =        { 'prev_message',                                      desc = 'Go to previous message' },
      [']u']   =        { 'next_user_message',                                 desc = 'Go to next user message' },
      ['[u']   =        { 'prev_user_message',                                 desc = 'Go to previous user message' },
      ['<tab>'] =       { 'toggle_pane',                  mode = { 'n' },      desc = 'Toggle input/output panes' },
      ['i']     =       { 'focus_input',                                       desc = 'Focus input window' },
      ['gr']    =       { 'references',                                        desc = 'Browse code references' },
      ['gf']    =       { 'jump_to_file',                                       desc = 'Jump to file at cursor' },
      ['<CR>']  =       { 'jump_to_target_at_cursor',                          desc = 'Jump to target at cursor' },
      ['gd']    =       { 'jump_to_target_at_cursor',                          desc = 'Jump to target at cursor' },
      ['<M-i>'] =       { 'toggle_input',                 mode = { 'n' },      desc = 'Toggle input window' },
      ['<M-r>'] =       { 'cycle_variant',                mode = { 'n' },      desc = 'Cycle model variants' },
      ['<leader>oS'] =  { 'navigate_session_tree', { 'child', 'picker' },     desc = 'Select child session' },
      ['<leader>oP'] =  { 'navigate_session_tree', { 'parent' },              desc = 'Go to parent session' },
      ['<leader>oB'] =  { 'navigate_session_tree', { 'sibling', 'picker' },   desc = 'Select sibling session' },
      ['<leader>oD'] =  { 'debug_message',                                     desc = 'Open raw message debug view' },
      ['<leader>oO'] =  { 'debug_output',                                      desc = 'Open raw output debug view' },
      ['<leader>oDs'] = { 'debug_session',                                     desc = 'Open raw session debug view' },
    },
    tab_strip_window = {
      ['<LeftMouse>'] =   { 'select_session_tab_target', { 'mouse' },  nowait = true, desc = 'Select tab under mouse' },
      ['<2-LeftMouse>'] = { 'select_session_tab_target', { 'mouse' },  nowait = true, desc = 'Select tab under mouse' },
      ['<CR>'] =          { 'select_session_tab_target', { 'cursor' }, nowait = true, desc = 'Select tab under cursor' },
    },
    input_window = {
      ['<cr>']   =      { 'submit_input_prompt',          mode = { 'n' },      desc = 'Submit prompt'                                            },
      ['<S-cr>'] =      { 'submit_input_prompt',          mode = { 'n', 'i' }, desc = 'Submit prompt'                                            },
      ['<esc>']  =      { 'close',                                             desc = 'Close Opencode windows',       defer_to_completion = true },
      ['<C-c>']  =      { 'cancel',                                            desc = 'Cancel running request' ,      defer_to_completion = true },
      ['~']      =      { 'mention_file',                 mode = 'i',          desc = 'Mention file in context'                                  },
      ['@']      =      { 'mention',                      mode = 'i',          desc = 'Open mention picker'                                      },
      ['/']      =      { 'slash_commands',               mode = 'i',          desc = 'Open slash commands picker'                               },
      ['#']      =      { 'context_items',                mode = 'i',          desc = 'Open context items picker'                                },
      ['<M-v>']  =      { 'paste_image',                  mode = 'i',          desc = 'Paste image from clipboard'                               },
      ['<tab>']  =      { 'toggle_pane',                  mode = { 'n' },      desc = 'Toggle input/output panes',    defer_to_completion = true },
      ['<up>']   =      { 'prev_prompt_history',          mode = { 'n', 'i' }, desc = 'Previous prompt history item', defer_to_completion = true },
      ['<down>'] =      { 'next_prompt_history',          mode = { 'n', 'i' }, desc = 'Next prompt history item' ,    defer_to_completion = true },
      ['<M-m>']  =      { 'switch_mode',                  mode = { 'n', 'i' }, desc = 'Switch agent mode'                                        },
      ['<M-r>']  =      { 'cycle_variant',                mode = { 'n', 'i' }, desc = 'Cycle model variants'                                     },
      ['<M-i>']  =      { 'toggle_input',                 mode = { 'n', 'i' }, desc = 'Toggle input window'                                      },
      ['gr']     =      { 'references',                                        desc = 'Browse code references'                                   },
      ['<leader>oS'] =  { 'navigate_session_tree', { 'child', 'picker' },     desc = 'Select child session' },
      ['<leader>oP'] =  { 'navigate_session_tree', { 'parent' },              desc = 'Go to parent session' },
      ['<leader>oB'] =  { 'navigate_session_tree', { 'sibling', 'picker' },   desc = 'Select sibling session' },
      ['<leader>oD'] =  { 'debug_message',                                     desc = 'Open raw message debug view'                              },
      ['<leader>oO'] =  { 'debug_output',                                      desc = 'Open raw output debug view'                               },
      ['<leader>oDs'] = { 'debug_session',                                     desc = 'Open raw session debug view'                              },
    },
    session_picker = {
      rename_session = { '<C-r>',                                              desc = 'Rename selected session' },
      delete_session = { '<C-d>',                                              desc = 'Delete selected sessions' },
      new_session =    { '<C-s>',                                              desc = 'Create a new session' },
      open_in_tab =    { '<C-t>',                                              desc = 'Open selected session in a new panel tab' },
      fork_session =  { '<C-f>',                                              desc = 'Fork selected session' },
      toggle_scope =  { '<C-g>',                                              desc = 'Toggle between project/global scope' },
    },
    session_tab_picker = {
      new_tab =   { '<C-s>', desc = 'Create a new panel tab' },
      close_tab = { '<C-d>', desc = 'Close selected panel tab' },
    },
    timeline_picker = {
      undo = { '<C-u>',                                   mode = { 'i', 'n' }, desc = 'Undo to selected message' },
      fork = { '<C-f>',                                   mode = { 'i', 'n' }, desc = 'Fork from selected message' },
    },
    history_picker = {
      delete_entry = { '<C-d>',                           mode = { 'i', 'n' }, desc = 'Delete selected history entries' },
      clear_all =    { '<C-X>',                           mode = { 'i', 'n' }, desc = 'Clear all history entries' },
    },
    model_picker = {
      toggle_favorite = { '<C-f>',                        mode = { 'i', 'n' }, desc = 'Toggle model favorite' },
    },
    mcp_picker = {
      toggle_connection = { '<C-t>',                      mode = { 'i', 'n' }, desc = 'Toggle MCP server connection' },
    },
    quick_chat = {
      cancel = { '<C-c>',                                 mode = { 'i', 'n' }, desc = 'Cancel active quick chat requests' },
    },
  },
  ui = {
    enable_treesitter_markdown = true,
    position = 'right',
    input_position = 'bottom',
    window_width = 0.40,
    zoom_width = 0.8,
    float = {
      width = 0.95,
      height = 0.9,
      row = nil,
      col = nil,
      border = 'rounded',
      gap = 1,
      zindex = 40,
      opts = {
        winblend = 0,
      },
    },
    picker_width = 100,
    display_model = true,
    display_context_size = true,
    display_cost = true,
    hide_single_tab = true,
    notify_on_background_prompt = true,
    window_highlight = 'Normal:OpencodeBackground,FloatBorder:OpencodeBorder',
    persist_state = true,
    restore_tabs_on_startup = true,
    icons = {
      preset = 'nerdfonts',
      overrides = {},
    },
    loading_animation = {
      frames = { '⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏' },
    },
    output = {
      filetype = 'opencode_output',
      time_format = nil,
      compact_assistant_headers = false,
      actions = {
        open_in_new_tab = false,
      },
      rendering = {
        markdown_debounce_ms = 250,
        on_data_rendered = nil,
        markdown_on_idle = false,
        -- If set to a number, markdown rendering will be deferred while
        -- `state.user_message_count[session_id]` is greater than this value.
        -- If `nil`, the existing behavior is used (defer while > 0).
        markdown_on_idle_threshold = nil,
        event_throttle_ms = 40,
        event_collapsing = true,
      },
      tools = {
        show_output = true,
        show_reasoning_output = true,
        use_folds = true,
        fold_exclude = { { server = 'sequential-thinking', tool = 'sequentialthinking' } },
        -- Reduced default threshold to make small tool outputs foldable by default.
        -- Users can override this in their config if they prefer the previous value.
        folding_threshold = 25,
        -- Keep trailing content visible while a folded tool or reasoning part streams; 0 disables.
        streaming_preview_lines = 1,
      },

      max_messages = nil,
      always_scroll_to_bottom = false,
    },
    questions = {
      use_vim_ui_select = false, -- If true, render questions with vim.ui.select instead of in the output buffer
      inline_other_input = true, -- If true, show an inline floating input for "Other" instead of cmdline prompt
    },
    input = {
      min_height = 0.10,
      max_height = 0.25,
      text = {
        wrap = false,
      },
      -- Auto-hide input window when prompt is submitted or focus switches to output window
      auto_hide = false,
      -- Window-local options applied to the input window.
      -- Any valid Neovim window option can be added here.
      -- Users can override these and add any extra option, e.g.:
      --   win_options = { signcolumn = 'no', cursorline = true, conceallevel = 2 }
      win_options = {
        signcolumn = 'yes',
        cursorline = false,
        number = false,
        relativenumber = false,
      },
    },
    picker = {
      snacks_layout = nil,
    },
    completion = {
      file_sources = {
        enabled = true,
        preferred_cli_tool = 'server',
        ignore_patterns = {
          '^%.git/',
          '^%.svn/',
          '^%.hg/',
          '^%.jj/',
          'node_modules/',
          '%.pyc$',
          '%.o$',
          '%.obj$',
          '%.exe$',
          '%.dll$',
          '%.so$',
          '%.dylib$',
          '%.class$',
          '%.jar$',
          '%.war$',
          '%.ear$',
          'target/',
          'build/',
          'dist/',
          'out/',
          'deps/',
          '%.tmp$',
          '%.temp$',
          '%.log$',
          '%.cache$',
        },
        max_files = 10,
        max_display_length = 50,
      },
    },
  },
  context = {
    enabled = true,
    providers = {
      cursor_data = { enabled = false, context_lines = 5 },
      diagnostics = { enabled = true, info = false, warning = true, error = true, only_closest = true },
      git_diff = { enabled = false },
    },
    current_file = {
      enabled = true,
      show_full_path = true,
    },
    files = {
      enabled = true,
      show_full_path = true,
    },
    selection = {
      enabled = true,
    },
    review_comments = {
      enabled = true,
    },
    agents = {
      enabled = true,
    },
    buffer = {
      enabled = false, -- Disable entire buffer context by default, only used in quick chat
    },
    -- Clipboard backend for image paste: 'auto' (OS/WSL detection), 'wayland' (wl-paste),
    -- 'x11' (xclip), 'windows' (powershell.exe, slow) or 'macos' (osascript)
    clipboard_image_provider = 'auto',
  },
  logging = {
    enabled = false,
    level = 'info', -- debug, info, warn, error
    outfile = nil,
  },
  debug = {
    enabled = false,
    capture_streamed_events = false,
    show_ids = true,
    highlight_changed_lines = false,
    highlight_changed_lines_timeout_ms = 120,
    quick_chat = {
      keep_session = false,
      set_active_session = false,
    },
  },
  prompt_guard = nil,
  child_readonly = true,
  snapshot_path = nil,
  hooks = {
    on_file_edited = nil,
    on_session_loaded = nil,
    on_done_thinking = nil,
    on_permission_requested = nil,
    on_question_asked = nil,
    on_topbar_render = nil,
    on_footer_render = nil,
  },
  quick_chat = {
    default_model = nil,
    default_agent = nil,
    instructions = nil, -- Use instructions prompt by default
  },
}

M.values = vim.deepcopy(M.defaults)

local function update_keymap_prefix(prefix, default_prefix)
  if prefix == default_prefix or not prefix then
    return
  end

  for category, mappings in pairs(M.values.keymap) do
    local new_mappings = {}
    for key, opts in pairs(mappings) do
      if vim.startswith(key, default_prefix) then
        local new_key = prefix .. key:sub(#default_prefix + 1)

        -- make sure there's not already a mapping for that key
        if new_mappings[new_key] == nil then
          new_mappings[new_key] = opts
        end
      else
        new_mappings[key] = opts
      end
    end
    M.values.keymap[category] = new_mappings
  end
end

function M.normalize_context(context, moved)
  local ctx = vim.tbl_extend('force', {}, context or {})
  if ctx.providers then
    ctx.providers = vim.tbl_extend('force', {}, ctx.providers)
  end
  for _, name in ipairs({ 'cursor_data', 'diagnostics', 'git_diff' }) do
    if ctx[name] then
      ctx.providers = ctx.providers or {}
      ctx.providers[name] = vim.tbl_deep_extend('force', ctx[name], ctx.providers[name] or {}) --[[@as table]]
      ctx[name] = nil
      if moved then
        moved[name] = 'context.' .. name .. ' -> context.providers.' .. name
      end
    end
  end
  return ctx
end

--- Resolve aliases within one option source, before applying precedence between sources.
function M.merge_options(layers)
  local merged, moved = {}, {}
  for _, opts in ipairs(layers) do
    if opts.context then
      opts = vim.tbl_extend('force', opts, { context = vim.deepcopy(M.normalize_context(opts.context, moved)) })
    end
    merged = vim.tbl_deep_extend('force', merged, opts) --[[@as table]]
  end
  if next(moved) then
    vim.notify(
      'Deprecated context configuration: ' .. table.concat(vim.fn.sort(vim.tbl_values(moved)), ', '),
      vim.log.levels.WARN
    )
  end
  return merged --[[@as OpencodeConfig]]
end

---@param opts? OpencodeConfig
function M.setup(opts)
  M.apply(M.merge_options(opts and { opts } or {}))
end

---@param opts OpencodeConfig
function M.apply(opts)
  M.values = vim.tbl_deep_extend('force', M.values, opts --[[@as OpencodeConfig]])

  if opts.default_global_keymaps == false then
    M.values.keymap.editor = opts.keymap and opts.keymap.editor or {}
  end

  update_keymap_prefix(M.values.keymap_prefix, M.defaults.keymap_prefix)
end

--- Get the key binding for a specific function in a scope
--- @param scope 'editor'|'input_window'|'output_window'
--- @param function_name string
--- @return string|nil
function M.get_key_for_function(scope, function_name)
  local keymap_config = M.values.keymap and M.values.keymap[scope]
  if not keymap_config then
    return nil
  end

  -- All configs are normalized after setup, so only handle new format
  for key, config in pairs(keymap_config) do
    if type(config) == 'string' then
      -- New format: key = 'function_name'
      if config == function_name then
        return key
      end
    elseif type(config) == 'table' then
      -- New format: key = { 'function_name', mode = 'mode' }
      local func = config[1]
      if func == function_name then
        return key
      end
    end
  end
  return nil
end

---@export Config
return setmetatable(M, {
  __index = function(_, key)
    return M.values[key]
  end,
  __newindex = function(_, key, value)
    M.values[key] = value
  end,
  __tostring = function(_)
    return vim.inspect(M.values)
  end,
}) --[[@as OpencodeConfig &  OpencodeConfigModule]]
