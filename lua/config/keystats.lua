-- Logs every keymap that has a desc to the shared keystats log (see `keystats` in the shell).
-- Loaded before lazy.nvim so LazyVim, plugin and LSP keymaps all go through the wrapped vim.keymap.set.
-- KEYSTATS=0 nvim disables it.
if vim.env.KEYSTATS == "0" then
  return
end

local dir = (vim.env.XDG_STATE_HOME or (vim.env.HOME .. "/.local/state")) .. "/keystats"
local log_path = dir .. "/events.log"
local inventory_path = dir .. "/inventory-nvim.tsv"
vim.fn.mkdir(dir, "p")

local known = {}
local last_name, last_time = nil, 0

local function log(name)
  local now = vim.uv.now()
  -- a lazy-loaded key fires its stub and then the real mapping for one press
  if name == last_name and now - last_time < 1000 then
    return
  end
  last_name, last_time = name, now
  local f = io.open(log_path, "a")
  if f then
    f:write(os.time(), "\tnvim\t", name, "\n")
    f:close()
  end
end

local set = vim.keymap.set
---@diagnostic disable-next-line: duplicate-set-field
vim.keymap.set = function(mode, lhs, rhs, opts)
  local desc = opts and opts.desc
  if type(desc) == "string" and desc ~= "" and type(lhs) == "string" and not desc:find("^which%-key%-trigger") then
    local name = (type(mode) == "table" and table.concat(mode) or mode) .. " " .. lhs .. "  " .. desc
    known[name] = true
    if type(rhs) == "function" then
      local orig = rhs
      rhs = function(...)
        log(name)
        return orig(...)
      end
    elseif type(rhs) == "string" and rhs ~= "" and not opts.expr then
      -- an expr mapping that returns the original keys behaves like the plain string mapping
      local keys = rhs
      opts = vim.tbl_extend("force", opts, { expr = true, replace_keycodes = true })
      rhs = function()
        log(name)
        return keys
      end
    end
  end
  return set(mode, lhs, rhs, opts)
end

vim.api.nvim_create_autocmd("VimLeavePre", {
  callback = function()
    local f = io.open(inventory_path, "r")
    if f then
      for line in f:lines() do
        known[line] = true
      end
      f:close()
    end
    local names = vim.tbl_keys(known)
    table.sort(names)
    f = io.open(inventory_path, "w")
    if f then
      f:write(table.concat(names, "\n"), "\n")
      f:close()
    end
  end,
})
