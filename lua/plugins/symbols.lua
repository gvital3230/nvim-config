local data_ft = { yaml = true, json = true, jsonc = true }

-- Parent keys of a data-file symbol, e.g. "deploys › apsydp" for deploys.apsydp.values.
-- Added to the search text too, so "apsydp values" finds that exact key.
local function add_parent_path(item, ctx)
  local buf = ctx.filter.current_buf
  if not (buf and vim.api.nvim_buf_is_valid(buf) and data_ft[vim.bo[buf].filetype]) then
    return
  end
  local names, p = {}, item.parent
  while p and not p.root and p.name do
    table.insert(names, 1, p.name)
    p = p.parent
  end
  if #names > 0 then
    item.parent_path = table.concat(names, " › ")
    item.text = item.text .. " " .. table.concat(names, " ")
  end
end

return {
  {
    "LazyVim/LazyVim",
    opts = {
      -- data files: every key is a symbol worth seeing, not only code-like kinds
      kind_filter = { yaml = false, json = false, jsonc = false },
    },
  },
  {
    "folke/snacks.nvim",
    opts = function(_, opts)
      opts.picker = opts.picker or {}
      opts.picker.sources = opts.picker.sources or {}
      local src = opts.picker.sources.lsp_symbols or {}
      opts.picker.sources.lsp_symbols = src
      local format = src.format or "lsp_symbol"
      src.transform = add_parent_path
      src.format = function(item, picker)
        local base = type(format) == "function" and format or Snacks.picker.format[format]
        local ret = base(item, picker)
        -- the tree already shows parents; the path only helps in a filtered, flat result
        if item.parent_path and picker.input and picker.input.filter.pattern ~= "" then
          ret[#ret + 1] = { "  " }
          ret[#ret + 1] = { item.parent_path, "Comment" }
        end
        return ret
      end
    end,
  },
}
