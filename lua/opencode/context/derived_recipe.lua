local base = require('opencode.context.base_context')

local M = {}

function M.setup(opencode)
  opencode.register_context_provider({
    name = 'cursor_data',
    collect = function(ctx, opts)
      if not ctx.buf or not ctx.win then
        return {}
      end
      return {
        {
          source = 'Cursor in ' .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(ctx.buf), ':t'),
          text = base.cursor_text(ctx.buf, ctx.win, opts.context_lines),
        },
      }
    end,
  })

  opencode.register_context_provider({
    name = 'diagnostics',
    empty_message = 'No matching diagnostics.',
    collect = function(ctx, opts)
      if not ctx.buf then
        return nil
      end
      local diagnostics = base.diagnostics(ctx.buf, ctx.win, ctx.ranges, opts)
      if not diagnostics then
        return nil
      end
      if #diagnostics == 0 then
        return {}
      end
      local file = vim.api.nvim_buf_get_name(ctx.buf)
      return {
        {
          source = 'Diagnostics for ' .. vim.fn.fnamemodify(file, ':t'),
          text = file .. '\n' .. base.diagnostic_text(diagnostics),
        },
      }
    end,
  })

  opencode.register_context_provider({
    name = 'git_diff',
    empty_message = 'No staged changes.',
    collect = function(ctx)
      return base.staged_diff(ctx.cwd):and_then(function(result)
        return result.stdout ~= '' and { { text = result.stdout } } or {}
      end)
    end,
  })
end

return M
