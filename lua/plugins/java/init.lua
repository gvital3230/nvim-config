local java_cfg_dir = vim.fn.stdpath("config") .. "/java"

-- Newest installed sdkman JDK per major version, e.g. { [21] = "~/.sdkman/candidates/java/21.0.9-amzn", ... }.
local function sdkman_jdks()
  local best, best_version = {}, {}
  for _, home in ipairs(vim.fn.glob(vim.fn.expand("~") .. "/.sdkman/candidates/java/*", false, true)) do
    local version = vim.fs.basename(home):match("^[%d.]+")
    local major = version and tonumber(version:match("^%d+"))
    if major and (not best[major] or vim.version.cmp(version, best_version[major]) > 0) then
      best[major], best_version[major] = home, version
    end
  end
  return best
end

local jdks = sdkman_jdks()

-- JVM to run Gradle on during import: org.gradle.java.home if the project sets it, else the newest
-- Java the wrapper's Gradle version supports (https://docs.gradle.org/current/userguide/compatibility.html).
local function gradle_java_home(root_dir)
  local props = root_dir .. "/gradle.properties"
  if vim.fn.filereadable(props) == 1 then
    for _, line in ipairs(vim.fn.readfile(props)) do
      local home = line:match("^%s*org%.gradle%.java%.home%s*=%s*(.-)%s*$")
      if home and home ~= "" then
        return vim.fn.expand(home)
      end
    end
  end
  local wrapper = root_dir .. "/gradle/wrapper/gradle-wrapper.properties"
  if vim.fn.filereadable(wrapper) == 0 then
    return
  end
  local version = table.concat(vim.fn.readfile(wrapper), "\n"):match("gradle%-([%d.]+)%-")
  if not version then
    return
  end
  local max_java = vim.version.lt(version, "7.3") and 11
    or vim.version.lt(version, "8.5") and 17
    or vim.version.lt(version, "9.1") and 21
    or 25
  for major = max_java, 8, -1 do
    if jdks[major] then
      return jdks[major]
    end
  end
end
local default_line_width = 150

-- IntelliJ code scheme: the shared project scheme, else an exported scheme (<code_scheme>) in the root.
local function find_code_scheme(root_dir)
  local shared = root_dir .. "/.idea/codeStyles/Project.xml"
  if vim.fn.filereadable(shared) == 1 then
    return shared
  end
  for _, path in ipairs(vim.fn.glob(root_dir .. "/*.xml", false, true)) do
    if table.concat(vim.fn.readfile(path, "", 3), "\n"):find("<code_scheme", 1, true) then
      return path
    end
  end
end

-- Line width from the project's IntelliJ scheme: the JAVA section's RIGHT_MARGIN wins over the top-level one.
local function project_line_width(root_dir)
  local path = root_dir and find_code_scheme(root_dir)
  if not path then
    return default_line_width
  end
  local xml = table.concat(vim.fn.readfile(path), "\n")
  local margin_pat = '<option name="RIGHT_MARGIN" value="(%d+)"'
  local java = xml:match('<codeStyleSettings language="JAVA">(.-)</codeStyleSettings>')
  local top = xml:match("^(.-)<codeStyleSettings") or xml
  return tonumber(java and java:match(margin_pat) or top:match(margin_pat)) or default_line_width
end

-- Tabs vs spaces come from the formatting request (buffer 'expandtab'/'shiftwidth'),
-- not from this profile, so it only carries width and wrapping.
local function write_formatter_profile(root_dir, project_name)
  local width = project_line_width(root_dir)
  local dir = vim.fn.stdpath("cache") .. "/jdtls/" .. project_name
  vim.fn.mkdir(dir, "p")
  local path = dir .. "/formatter.xml"
  local function s(id, value)
    return string.format('    <setting id="org.eclipse.jdt.core.formatter.%s" value="%s"/>', id, value)
  end
  vim.fn.writefile({
    '<?xml version="1.0" encoding="UTF-8" standalone="no"?>',
    '<profiles version="23">',
    '  <profile kind="CodeFormatterProfile" name="project" version="23">',
    s("lineSplit", width),
    s("comment.line_length", width),
    s("continuation_indentation", 2),
    s("continuation_indentation_for_array_initializer", 2),
    s("join_wrapped_lines", "false"),
    s("blank_lines_to_preserve", 1),
    s("blank_lines_before_first_class_body_declaration", 1),
    s("wrap_before_binary_operator", "true"),
    -- 18 = wrap where necessary (16) + indent on column (2): IntelliJ ALIGN_MULTILINE_PARAMETERS.
    -- Not for call arguments: ECJ then re-wraps every chained call, IntelliJ doesn't.
    s("alignment_for_parameters_in_method_declaration", 18),
    s("alignment_for_parameters_in_constructor_declaration", 18),
    s("insert_space_after_opening_brace_in_array_initializer", "do not insert"),
    s("insert_space_before_closing_brace_in_array_initializer", "do not insert"),
    s("comment.format_line_comments", "false"),
    s("comment.format_block_comments", "false"),
    s("comment.format_javadoc_comments", "false"),
    "  </profile>",
    "</profiles>",
  }, path)
  return path
end

-- Follow the indentation the file already uses (projects are mixed tabs/spaces).
local function detect_indent(buf)
  local tabs, spaces = 0, 0
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, 500, false)) do
    if line:match("^\t") then
      tabs = tabs + 1
    elseif line:match("^  +[^%s*]") then
      spaces = spaces + 1
    end
  end
  local bo = vim.bo[buf]
  bo.expandtab = spaces >= tabs
  bo.shiftwidth = 4
  bo.tabstop = 4
  bo.softtabstop = 4
end

-- ECJ (jdtls's compiler) false positives that javac/IntelliJ accept; Lua patterns matched against the message.
local ignored_diagnostics = {
  -- Spring Data Page/Slice.map() resolved as Streamable.map(); other Streamable conversions stay reported.
  "^Type mismatch: cannot convert from Streamable<.*> to Page<",
  "^Type mismatch: cannot convert from Streamable<.*> to Slice<",
}

local function filter_diagnostics(err, result, ctx)
  if result and result.diagnostics then
    result.diagnostics = vim.tbl_filter(function(d)
      for _, pat in ipairs(ignored_diagnostics) do
        if d.message:find(pat) then
          return false
        end
      end
      return true
    end, result.diagnostics)
  end
  return vim.lsp.diagnostic.on_publish_diagnostics(err, result, ctx)
end

-- Like IntelliJ's "Only VCS changed text": whole-file ECJ formatting rewrites hand-formatted code.
local function format_changed_hunks()
  local buf = vim.api.nvim_get_current_buf()
  local hunks = require("gitsigns").get_hunks(buf)
  if not hunks then
    vim.notify("Not tracked by gitsigns; use visual <leader>cf to format a selection", vim.log.levels.WARN)
    return
  end
  -- Bottom-up so earlier ranges stay valid after later ones re-wrap.
  table.sort(hunks, function(a, b)
    return a.added.start > b.added.start
  end)
  local formatted = 0
  for _, h in ipairs(hunks) do
    if h.type ~= "delete" and h.added.count > 0 then
      local last = h.added.start + h.added.count - 1
      local last_line = vim.api.nvim_buf_get_lines(buf, last - 1, last, false)[1] or ""
      vim.lsp.buf.format({
        bufnr = buf,
        name = "jdtls",
        timeout_ms = 10000,
        range = { start = { h.added.start, 0 }, ["end"] = { last, #last_line } },
      })
      formatted = formatted + 1
    end
  end
  vim.notify(string.format("Formatted %d changed hunk(s)", formatted))
end

-- nvim-jdtls opens library classes as buftype=nofile, which snacks.picker won't treat as the
-- main window, so pickers jump into another window (e.g. neo-tree).
vim.api.nvim_create_autocmd("BufEnter", {
  pattern = "jdt://*",
  callback = function(args)
    vim.b[args.buf].snacks_main = true
  end,
})

-- Library classes are named jdt://contents/<jar>/<pkg>/<Class>.class?...(<Class>.class
local function jdt_parts(name)
  return name:match("^jdt://contents/([^/]+)/"), name:match("%(([%w_$]+)%.class$")
end

local function java_class_name(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  local _, class = jdt_parts(name)
  return class or vim.fn.fnamemodify(name, ":t:r")
end

local function java_package(buf)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, 60, false)) do
    local pkg = line:match("^%s*package%s+([%w_.]+)")
    if pkg then
      return pkg
    end
  end
end

local winbar_symbols
function _G.JavaWinbar(win)
  if not vim.api.nvim_win_is_valid(win) then
    return ""
  end
  local buf = vim.api.nvim_win_get_buf(win)
  local jar = jdt_parts(vim.api.nvim_buf_get_name(buf))
  local parts = {}
  if jar then
    table.insert(parts, "%#Comment#" .. jar .. "%*")
  end
  local pkg = java_package(buf)
  if pkg then
    table.insert(parts, "%#Directory#" .. pkg .. "%*")
  end
  if not winbar_symbols then
    local ok, trouble = pcall(require, "trouble")
    winbar_symbols = ok
      and trouble.statusline({
        mode = "symbols",
        groups = {},
        title = false,
        filter = { range = true },
        format = "{kind_icon}{symbol.name:Normal}",
        hl_group = "WinBar",
      })
      or false
  end
  -- trouble's breadcrumb (Class › method) tracks the cursor of the current window only.
  if winbar_symbols and win == vim.api.nvim_get_current_win() and winbar_symbols.has() then
    table.insert(parts, winbar_symbols.get())
  else
    table.insert(parts, "%#Bold#" .. java_class_name(buf) .. "%*")
  end
  return " " .. table.concat(parts, " › ")
end

-- Visibility icons & modifiers for Java in snacks.picker lsp_symbols (<leader>ss).
local java_decl_types = {
  method_declaration = true,
  constructor_declaration = true,
  compact_constructor_declaration = true,
  field_declaration = true,
  constant_declaration = true,
  annotation_type_element_declaration = true,
  enum_constant = true,
  class_declaration = true,
  interface_declaration = true,
  enum_declaration = true,
  record_declaration = true,
  annotation_type_declaration = true,
}

local java_visibility = {
  public = { icon = "", hl = "DiagnosticOk" },
  protected = { icon = "", hl = "DiagnosticWarn" },
  private = { icon = "", hl = "DiagnosticError" },
  package = { icon = "󰏗", hl = "Comment" },
}

local function java_symbol_mods(buf, pos, encoding)
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "java")
  if not ok or not parser then
    return
  end
  local tree = (parser:parse() or {})[1]
  if not tree then
    return
  end
  local row, col = math.max(0, pos[1] - 1), math.max(0, pos[2] or 0)
  -- pos[2] is an LSP character offset (utf-16 for jdtls); tree-sitter wants a byte column
  local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
  if line and encoding ~= "utf-8" then
    col = vim.str_byteindex(line, encoding or "utf-16", col, false)
  end
  local node = tree:root():named_descendant_for_range(row, col, row, col)
  while node and not java_decl_types[node:type()] do
    node = node:parent()
  end
  if not node then
    return
  end
  if node:type() == "enum_constant" then
    return "public", {}
  end

  local vis
  local flags = {}
  for child in node:iter_children() do
    if child:type() == "modifiers" then
      for mod in child:iter_children() do
        local t = mod:type()
        if t == "public" or t == "protected" or t == "private" then
          vis = t
        elseif t == "static" or t == "abstract" or t == "final" then
          flags[t] = true
        end
      end
      break
    end
  end
  if not vis then
    local parent = node:parent()
    local pt = parent and parent:type()
    -- Interface / annotation members are implicitly public unless marked private.
    vis = (pt == "interface_body" or pt == "annotation_type_body") and "public" or "package"
  end

  local extras = {}
  for _, flag in ipairs({ "static", "abstract", "final" }) do
    if flags[flag] then
      table.insert(extras, flag)
    end
  end
  return vis, extras
end

local function format_java_symbol(item, picker)
  local opts = picker.opts
  local buf = item.buf or (picker.input and picker.input.filter and picker.input.filter.current_buf)
  local kind = item.lsp_kind or item.kind or "Unknown"
  if
    opts.workspace
    or not buf
    or not vim.api.nvim_buf_is_loaded(buf)
    or vim.bo[buf].filetype ~= "java"
    or kind == "Package"
    or not item.pos
  then
    return Snacks.picker.format.lsp_symbol(item, picker)
  end

  local vis, extras = java_symbol_mods(buf, item.pos, item.loc and item.loc.encoding)
  if not vis then
    return Snacks.picker.format.lsp_symbol(item, picker)
  end

  local ret = {}
  if item.tree then
    vim.list_extend(ret, Snacks.picker.format.tree(item, picker))
  end
  local icon_kind = opts.icons.kinds[kind] and kind or "Unknown"
  ret[#ret + 1] = { opts.icons.kinds[icon_kind], "SnacksPickerIcon" .. icon_kind }
  ret[#ret + 1] = { " " }
  local v = java_visibility[vis]
  ret[#ret + 1] = { v.icon, v.hl }
  ret[#ret + 1] = { " " }
  local name = vim.trim((item.name or ""):gsub("\r?\n", " "))
  name = name == "" and (item.detail or "") or name
  Snacks.picker.highlight.format(item, name, ret)
  if #extras > 0 then
    ret[#ret + 1] = { "  " .. table.concat(extras, " "), "Comment" }
  end
  return ret
end

vim.api.nvim_create_autocmd({ "BufWinEnter", "FileType" }, {
  callback = function(args)
    local win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_buf(win) ~= args.buf or vim.api.nvim_win_get_config(win).relative ~= "" then
      return
    end
    if vim.bo[args.buf].filetype == "java" then
      -- g:statusline_winid isn't reliably set for winbar, so bake the window id in.
      vim.wo[win].winbar = "%{%v:lua.JavaWinbar(" .. win .. ")%}"
      vim.w[win].java_winbar = true
    elseif vim.w[win].java_winbar then
      vim.wo[win].winbar = ""
      vim.w[win].java_winbar = nil
    end
  end,
})

vim.api.nvim_create_autocmd("FileType", {
  pattern = "java",
  callback = function(args)
    -- Match IntelliJ: no format-on-save.
    vim.b[args.buf].autoformat = false
    -- Class › method breadcrumb lives in the winbar (JavaWinbar), not the statusline.
    vim.b[args.buf].trouble_lualine = false
    detect_indent(args.buf)
    vim.keymap.set("n", "<leader>cf", format_changed_hunks, { buffer = args.buf, desc = "Format Changed Lines" })
  end,
})

require("plugins.java.javadoc").setup()

return {
  {
    "nvim-treesitter/nvim-treesitter",
    opts = { ensure_installed = { "javadoc" } },
  },
  {
    "folke/snacks.nvim",
    optional = true,
    opts = function(_, opts)
      opts.picker = opts.picker or {}
      opts.picker.sources = opts.picker.sources or {}
      opts.picker.sources.lsp_symbols = vim.tbl_deep_extend("force", opts.picker.sources.lsp_symbols or {}, {
        format = format_java_symbol,
      })
    end,
  },
  {
    "nvim-lualine/lualine.nvim",
    optional = true,
    opts = function(_, opts)
      -- Show the class name instead of the raw jdt:// URI for library classes.
      local c = opts.sections and opts.sections.lualine_c or {}
      for i, comp in ipairs(c) do
        if type(comp) == "table" and comp[1] == "filetype" and type(c[i + 1]) == "table" then
          local pretty_path = c[i + 1][1]
          c[i + 1][1] = function(self)
            if vim.api.nvim_buf_get_name(0):match("^jdt://") then
              return java_class_name(0)
            end
            return pretty_path(self)
          end
          break
        end
      end
    end,
  },
  {
    "mfussenegger/nvim-jdtls",
    opts = function(_, opts)
      -- Extend (not replace) LazyVim's cmd: it carries the lombok -javaagent.
      -- jdtls 1.63+ needs Java 25 to run, independent of the projects' JDKs.
      if jdks[25] then
        vim.list_extend(opts.cmd, { "--java-executable", jdks[25] .. "/bin/java" })
      end

      -- Projects pick the matching JavaSE-N from their build file; 21 for those that don't say.
      local runtimes = {}
      for major, home in pairs(jdks) do
        local name = major <= 8 and ("JavaSE-1." .. major) or ("JavaSE-" .. major)
        table.insert(runtimes, { name = name, path = home, default = major == 21 or nil })
      end

      opts.settings = vim.tbl_deep_extend("force", opts.settings or {}, {
        java = {
          configuration = { runtimes = runtimes },
          -- Eclipse compiler problem severities (IntelliJ doesn't flag these).
          settings = { url = java_cfg_dir .. "/jdtls.prefs" },
          errors = { incompleteClasspath = { severity = "ignore" } },
          sources = {
            organizeImports = { starThreshold = 9999, staticStarThreshold = 9999 },
          },
        },
      })

      opts.jdtls = function(config)
        config.handlers = vim.tbl_extend("force", config.handlers or {}, {
          ["textDocument/publishDiagnostics"] = filter_diagnostics,
        })
        if not config.root_dir then
          return config
        end
        config.settings = vim.deepcopy(config.settings)
        local gradle_home = gradle_java_home(config.root_dir)
        if gradle_home then
          config.settings.java.import = { gradle = { java = { home = gradle_home } } }
        end
        config.settings.java.format = {
          settings = {
            url = write_formatter_profile(config.root_dir, opts.project_name(config.root_dir)),
            profile = "project",
          },
        }
        return config
      end
    end,
  },
}
