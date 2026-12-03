return {
  "folke/snacks.nvim",
  opts = function()
    local scope = require("snacks.scope")
    -- upstream `jump` puts the cursor one line past EOF when the scope's bottom edge is the last line
    scope.jump = function(opts)
      opts = Snacks.config.get("scope", {}, opts or {})
      scope.get(function(s)
        if not s then
          return opts.notify ~= false and Snacks.notify.warn("No scope in range")
        end
        local last = vim.api.nvim_buf_line_count(0)
        while s do
          local line = math.min(opts.bottom and s.to or s.from, last)
          local pos = { line, vim.fn.indent(line) }
          if not vim.deep_equal(vim.api.nvim_win_get_cursor(0), pos) then
            return vim.api.nvim_win_set_cursor(0, pos)
          end
          s = s:parent()
        end
      end, opts)
    end
  end,
}
