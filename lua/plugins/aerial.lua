return {
  {
    "LazyVim/LazyVim",
    opts = {
      -- data files: every key is a symbol worth seeing, not only code-like kinds
      kind_filter = { yaml = false, json = false, jsonc = false },
    },
  },
  {
    "stevearc/aerial.nvim",
    opts = {
      filter_kind = { yaml = false, json = false, jsonc = false },
    },
  },
}
