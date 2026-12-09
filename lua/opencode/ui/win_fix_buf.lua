--- Keeps a window displaying its intended buffer without Neovim's 'winfixbuf' option.
---
--- When a foreign buffer enters a protected window, it is bounced to another
--- usable window (or a new split if none exists in the tab) and the pinned
--- buffer is restored along with its view.
local M = {}

---@class WinFixBufOpts
---@field get_target_win? fun(foreign_buf: integer, fixed_win: integer): integer?
---@field can_target_win? fun(win: integer): boolean
---@field split_side? 'left'|'right'
---@field on_leave? fun(win: integer, buf: integer)
---@field on_restore? fun(win: integer, buf: integer)

---@class WinFixBufEntry
---@field buf integer
---@field opts WinFixBufOpts
---@field saved_view? table
---@field pending boolean

---@type table<integer, WinFixBufEntry>
local win_to_entry = {}
local global_autocmd_setup = false
local redirecting = false

---@param win integer
---@param tab integer
---@param opts WinFixBufOpts
---@return boolean
local function is_usable_target_win(win, tab, opts)
  if not vim.api.nvim_win_is_valid(win) or win_to_entry[win] ~= nil then
    return false
  end
  if vim.api.nvim_win_get_tabpage(win) ~= tab then
    return false
  end
  if vim.api.nvim_win_get_config(win).relative ~= '' then
    return false
  end
  return not vim.wo[win].winfixbuf and (not opts.can_target_win or opts.can_target_win(win))
end

---@param buf integer
---@param exclude_win integer
---@return integer?
local function find_owner_win(buf, exclude_win)
  for win, entry in pairs(win_to_entry) do
    if win ~= exclude_win and entry.buf == buf and vim.api.nvim_win_is_valid(win) then
      return win
    end
  end
  return nil
end

---@param foreign_buf integer
---@param fixed_win integer
---@param opts WinFixBufOpts
---@param tab integer
---@return integer?
local function resolve_target_win(foreign_buf, fixed_win, opts, tab)
  if opts.get_target_win then
    local preferred = opts.get_target_win(foreign_buf, fixed_win)
    if preferred and is_usable_target_win(preferred, tab, opts) then
      return preferred
    end
  end

  local fallback
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_usable_target_win(win, tab, opts) then
      local buf = vim.api.nvim_win_get_buf(win)
      if vim.bo[buf].buftype == '' then
        return win
      end
      fallback = fallback or win
    end
  end

  return fallback
end

---@param tab integer
---@return integer?
local function find_non_floating_win(tab)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_config(win).relative == '' then
      return win
    end
  end
  return nil
end

---@param foreign_buf integer
---@param tab integer
---@param split_side? 'left'|'right'
---@return integer?
local function open_target_split(foreign_buf, tab, split_side)
  local side = split_side == 'right' and 'right' or 'left'
  local win_anchor = -1
  if vim.api.nvim_get_current_tabpage() ~= tab then
    local anchor = find_non_floating_win(tab)
    if not anchor then
      return nil
    end
    win_anchor = anchor
  end

  ---@type vim.api.keyset.win_config
  local win_config = {
    split = side,
    win = win_anchor,
  }
  local ok, new_win = pcall(vim.api.nvim_open_win, foreign_buf, false, win_config)
  if not ok then
    return nil
  end
  return new_win
end

---@param win integer
---@param entry WinFixBufEntry
local function redirect_foreign_buf(win, entry)
  entry.pending = false
  if win_to_entry[win] ~= entry then
    return
  end
  if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(entry.buf) then
    win_to_entry[win] = nil
    return
  end

  local foreign_buf = vim.api.nvim_win_get_buf(win)
  if foreign_buf == entry.buf then
    entry.saved_view = nil
    return
  end

  local focus_target = vim.api.nvim_get_current_win() == win
  local foreign_view = vim.api.nvim_win_call(win, function()
    return vim.fn.winsaveview()
  end)
  local tab = vim.api.nvim_win_get_tabpage(win)

  redirecting = true
  local ok, err = pcall(function()
    local owner_win = find_owner_win(foreign_buf, win)
    local target_win = owner_win
    if not target_win then
      -- Keep the foreign buffer displayed while moving it: hiding it first can
      -- wipe scratch buffers or fail on unsaved changes with 'nohidden'.
      target_win = resolve_target_win(foreign_buf, win, entry.opts, tab)
      if target_win then
        vim.api.nvim_win_set_buf(target_win, foreign_buf)
      else
        target_win = open_target_split(foreign_buf, tab, entry.opts.split_side)
      end
    end
    if
      not target_win
      or not vim.api.nvim_win_is_valid(target_win)
      or vim.api.nvim_win_get_buf(target_win) ~= foreign_buf
      or win_to_entry[win] ~= entry
      or vim.api.nvim_win_get_buf(win) ~= foreign_buf
    then
      return
    end

    local saved_view = entry.saved_view
    entry.saved_view = nil
    vim.api.nvim_win_set_buf(win, entry.buf)
    if entry.opts.on_restore then
      entry.opts.on_restore(win, entry.buf)
    end
    if saved_view then
      vim.api.nvim_win_call(win, function()
        pcall(vim.fn.winrestview, saved_view)
      end)
    end

    if not owner_win and vim.api.nvim_win_is_valid(target_win) then
      vim.api.nvim_win_call(target_win, function()
        pcall(vim.fn.winrestview, foreign_view)
      end)
    end
    if focus_target and vim.api.nvim_get_current_win() == win and vim.api.nvim_win_is_valid(target_win) then
      vim.api.nvim_set_current_win(target_win)
    end
  end)
  redirecting = false

  if not ok then
    error(err)
  end
end

local function setup()
  if global_autocmd_setup then
    return
  end
  global_autocmd_setup = true

  local augroup = vim.api.nvim_create_augroup('OpenCodeWinFixBuf', { clear = true })

  vim.api.nvim_create_autocmd('BufWinLeave', {
    group = augroup,
    callback = function(args)
      if redirecting then
        return
      end
      local win = vim.api.nvim_get_current_win()
      local entry = win_to_entry[win]
      if entry and args.buf == entry.buf then
        entry.saved_view = vim.fn.winsaveview()
        if entry.opts.on_leave then
          entry.opts.on_leave(win, entry.buf)
        end
      end
    end,
  })

  -- Window entry also catches buffer changes made with buffer events suppressed.
  vim.api.nvim_create_autocmd({ 'BufWinEnter', 'WinEnter', 'TabEnter' }, {
    group = augroup,
    callback = function()
      if redirecting then
        return
      end
      local win = vim.api.nvim_get_current_win()
      local entry = win_to_entry[win]
      if not entry or vim.api.nvim_win_get_buf(win) == entry.buf or entry.pending then
        return
      end
      -- Defer until the next tick so callers (pickers, :edit +line, LSP jumps)
      -- can finish positioning the cursor before the buffer moves.
      entry.pending = true
      vim.schedule(function()
        redirect_foreign_buf(win, entry)
      end)
    end,
  })

  vim.api.nvim_create_autocmd('WinClosed', {
    group = augroup,
    callback = function(args)
      local closed_win = tonumber(args.match)
      if closed_win then
        win_to_entry[closed_win] = nil
      end
    end,
  })

  vim.api.nvim_create_autocmd({ 'BufDelete', 'BufWipeout' }, {
    group = augroup,
    callback = function(args)
      for win, entry in pairs(win_to_entry) do
        if entry.buf == args.buf then
          win_to_entry[win] = nil
        end
      end
    end,
  })
end

---Pin a window to a specific buffer by bouncing foreign buffers elsewhere.
---@param win integer Window ID
---@param buf integer Buffer ID to keep displayed in `win`
---@param opts? WinFixBufOpts
function M.fix_to_buf(win, buf, opts)
  setup()
  win_to_entry[win] = {
    buf = buf,
    opts = opts or {},
    saved_view = nil,
    pending = false,
  }
end

---Remove buffer pinning from a window.
---@param win integer Window ID
function M.unfix(win)
  win_to_entry[win] = nil
end

---Check whether a window is currently pinned.
---@param win integer Window ID
---@return boolean
function M.is_fixed(win)
  return win_to_entry[win] ~= nil
end

return M
