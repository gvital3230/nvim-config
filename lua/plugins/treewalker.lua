return {
  "aaronik/treewalker.nvim",
  opts = {},
  keys = {
    { "]n", "<cmd>Treewalker Down<cr>", desc = "Next sibling node" },
    { "[n", "<cmd>Treewalker Up<cr>", desc = "Prev sibling node" },
    { "<C-A-h>", "<cmd>Treewalker Left<cr>", desc = "Parent node" },
    { "<C-A-l>", "<cmd>Treewalker Right<cr>", desc = "Child node" },
    { "<C-A-j>", "<cmd>Treewalker SwapDown<cr>", desc = "Swap with next sibling" },
    { "<C-A-k>", "<cmd>Treewalker SwapUp<cr>", desc = "Swap with prev sibling" },
  },
}
