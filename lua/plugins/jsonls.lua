return {
  "neovim/nvim-lspconfig",
  opts = {
    servers = {
      jsonls = {
        settings = {
          json = { keepLines = { enable = true } },
        },
      },
    },
  },
}
