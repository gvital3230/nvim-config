-- Rendered javadoc, like IntelliJ's "Render documentation comments": the source of a /** */ block is
-- hidden and its text is drawn in its place. The source comes back while the cursor is in the block.
-- Not a plugin spec: lazy.nvim imports only plugins/*.lua and plugins/*/init.lua; init.lua requires this.
local M = {}

local max_width = 120
local ns = vim.api.nvim_create_namespace("javadoc_view")
local group = vim.api.nvim_create_augroup("javadoc_view", { clear = true })

---@class JavadocBlock
---@field first integer 0-based first line
---@field last integer 0-based last line
---@field lines table[] virt_lines
---@field marks integer[]? extmark ids while rendered

---@type table<integer, {enabled: boolean, blocks: JavadocBlock[], tick?: integer, width?: integer, cache: table}>
local states = {}

local function set_highlights()
  local comment = vim.api.nvim_get_hl(0, { name = "Comment", link = false })
  local function hl(name, val)
    val.default = true
    vim.api.nvim_set_hl(0, name, val)
  end
  hl("JavadocText", { fg = comment.fg })
  hl("JavadocBar", { link = "NonText" })
  hl("JavadocLabel", { link = "@keyword.javadoc" })
  hl("JavadocBullet", { link = "Special" })
  hl("JavadocCode", { link = "@markup.raw.markdown_inline" })
  hl("JavadocLink", { link = "@markup.link" })
  hl("JavadocTitle", { link = "Title" })
  hl("JavadocBold", { bold = true })
  hl("JavadocItalic", { italic = true })
end

-- stylua: ignore
local entities = {
  lt = "<", gt = ">", amp = "&", quot = '"', apos = "'", nbsp = " ", copy = "©", reg = "®", trade = "™",
  mdash = "—", ndash = "–", hellip = "…", bull = "•", middot = "·", times = "×", deg = "°", sect = "§",
  larr = "←", rarr = "→", uarr = "↑", darr = "↓", harr = "↔", rArr = "⇒", lArr = "⇐",
  le = "≤", ge = "≥", ne = "≠", laquo = "«", raquo = "»", lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”",
}

local function decode_entities(s)
  return (
    s:gsub("&(#?%w+);", function(name)
      local hex, dec = name:match("^#[xX](%x+)$"), name:match("^#(%d+)$")
      local code = hex and tonumber(hex, 16) or tonumber(dec)
      if code then
        return code > 0 and code <= 0x10FFFF and vim.fn.nr2char(code, 1) or nil
      end
      return entities[name]
    end)
  )
end

-- Drops the leading " * " of every continuation line.
local function strip_stars(s)
  return (s:gsub("\r", ""):gsub("\n[ \t]*%*+ ?", "\n\2"):gsub("\n[ \t]+([^\2])", "\n%1"):gsub("\2", ""))
end

-- "Foo#bar(int, String) label" -> "Foo#bar(int, String)", "label"
local function split_reference(s)
  s = vim.trim(s:gsub("%s+", " "))
  local ref, rest = s:match("^([^%s(]*%b())%s*(.*)$")
  if not ref then
    ref, rest = s:match("^(%S*)%s*(.*)$")
  end
  return ref, rest
end

local function reference_text(s)
  local ref, label = split_reference(s)
  if label ~= "" then
    return label
  end
  ref = ref:gsub("^#", ""):gsub("#", ".")
  return (ref:gsub("^[%l%d_.]+%.(%u)", "%1"))
end

-- stylua: ignore
local styles = {
  b = "JavadocBold", strong = "JavadocBold", i = "JavadocItalic", em = "JavadocItalic", cite = "JavadocItalic",
  var = "JavadocItalic", dfn = "JavadocItalic", code = "JavadocCode", tt = "JavadocCode", kbd = "JavadocCode",
  samp = "JavadocCode", a = "JavadocLink", th = "JavadocBold", dt = "JavadocBold", caption = "JavadocBold",
}

local known_tags = {}
-- stylua: ignore
for _, tag in ipairs({
  "p", "br", "hr", "ul", "ol", "li", "dl", "dt", "dd", "pre", "blockquote", "div", "span", "table", "thead", "tbody",
  "tfoot", "tr", "td", "th", "caption", "h1", "h2", "h3", "h4", "h5", "h6", "u", "s", "small", "big", "sub", "sup",
  "font", "center", "img", "section", "article",
}) do
  known_tags[tag] = true
end
for tag in pairs(styles) do
  known_tags[tag] = true
end

---@class JavadocPara
---@field indent integer
---@field bullet? string
---@field pre? boolean
---@field spans {[1]: string, [2]: string[]}[]

-- Turns comment text into paragraphs. inline[n] is the {text, hl} that stands for the placeholder \1n\1.
---@return JavadocPara[]
local function to_paragraphs(body, inline)
  local paras, cur, bullet = {}, nil, nil
  local lists, active, quote, pre, blank = {}, {}, 0, false, false

  local function finish()
    if cur and #cur.spans > 0 then
      paras[#paras + 1] = cur
    end
    cur = nil
  end
  local function gap()
    finish()
    blank = true
  end
  local function emit(text, extra)
    if text == "" or (not cur and not pre and text:match("^%s*$")) then
      return
    end
    if not cur then
      if blank and #paras > 0 and not bullet then
        paras[#paras + 1] = { indent = 0, spans = {} }
      end
      blank = false
      cur = { indent = #lists * 2 + quote * 2 + (pre and 2 or 0), bullet = bullet, pre = pre, spans = {} }
      bullet = nil
    end
    local hls = { "JavadocText" }
    for _, a in ipairs(active) do
      hls[#hls + 1] = a.hl
    end
    if pre then
      hls[#hls + 1] = "JavadocCode"
    end
    hls[#hls + 1] = extra
    cur.spans[#cur.spans + 1] = { text, hls }
  end
  local function emit_lines(text, extra)
    if not pre then
      emit(text:gsub("%s+", " "), extra)
      return
    end
    for i, line in ipairs(vim.split(text, "\n", { plain = true })) do
      if i > 1 then
        -- keep blank lines inside <pre>, but not the one right after the tag
        if not cur and pre == "started" then
          emit(" ")
        end
        finish()
      end
      if line:match("%S") then
        emit(line, extra)
        pre = "started"
      elseif cur then
        emit(line, extra)
      end
    end
  end
  local function emit_text(text)
    local pos = 1
    while pos <= #text do
      local s, e, id = text:find("\1(%d+)\1", pos)
      local plain = decode_entities(text:sub(pos, (s or 0) - 1))
      if pre then
        emit_lines(plain)
      else
        -- a blank source line reads as a paragraph break, though HTML would ignore it
        local from = 1
        while true do
          local bs, be = plain:find("\n%s*\n", from)
          emit_lines(plain:sub(from, (bs or 0) - 1))
          if not bs then
            break
          end
          gap()
          from = be + 1
        end
      end
      if not s then
        break
      end
      local item = inline[tonumber(id)]
      emit_lines(item[1], item[2])
      pos = e + 1
    end
  end
  local function close_style(tag)
    for i = #active, 1, -1 do
      if active[i].tag == tag then
        table.remove(active, i)
        return
      end
    end
  end

  local function handle_tag(closing, tag)
    if tag == "p" or tag == "div" or tag == "section" or tag == "article" or tag == "table" then
      if not bullet then
        gap()
      end
    elseif tag == "br" then
      finish()
    elseif tag == "hr" then
      finish()
      emit(("─"):rep(20), "JavadocBar")
      finish()
    elseif tag == "ul" or tag == "ol" or tag == "dl" then
      finish()
      bullet = nil
      if closing then
        table.remove(lists)
      else
        lists[#lists + 1] = { ordered = tag == "ol", n = 0 }
      end
      blank = false
    elseif tag == "li" then
      finish()
      blank, bullet = false, nil
      local list = lists[#lists]
      if not closing then
        if list and list.ordered then
          list.n = list.n + 1
          bullet = list.n .. ". "
        else
          bullet = "• "
        end
      end
    elseif tag == "pre" then
      finish()
      while closing and #paras > 0 and paras[#paras].pre and not paras[#paras].spans[1][1]:match("%S") do
        paras[#paras] = nil
      end
      pre = not closing
    elseif tag == "blockquote" then
      gap()
      quote = math.max(0, quote + (closing and -1 or 1))
    elseif tag == "tr" or tag == "dt" or tag == "dd" or tag == "caption" then
      finish()
    elseif (tag == "td" or tag == "th") and not closing and cur then
      emit(" │ ", "JavadocBar")
    elseif tag:match("^h%d$") then
      gap()
      if closing then
        close_style(tag)
      else
        active[#active + 1] = { tag = tag, hl = "JavadocTitle" }
      end
    end
    if styles[tag] then
      if closing then
        close_style(tag)
      else
        active[#active + 1] = { tag = tag, hl = styles[tag] }
      end
    end
  end

  body = body:gsub("<!%-%-.-%-%->", "")
  local pos, text_from = 1, 1
  while true do
    local s, e, slash, tag = body:find("<(/?)(%a%w*)[^<>]*>", pos)
    if not s then
      break
    end
    tag = tag:lower()
    if known_tags[tag] then
      emit_text(body:sub(text_from, s - 1))
      handle_tag(slash == "/", tag)
      text_from = e + 1
    end
    pos = e + 1
  end
  emit_text(body:sub(text_from))
  finish()
  return paras
end

-- Appends the paragraphs to `out` as virt_lines chunks, wrapped to `width`.
-- `first` and `rest` are the chunks before the first and the other lines, both `lead` cells wide.
local function layout(out, paras, width, first, rest, lead)
  for _, para in ipairs(paras) do
    local bullet_width = para.bullet and vim.fn.strdisplaywidth(para.bullet) or 0
    -- the bullet hangs in the indent of its list level
    local pad = (" "):rep(math.max(0, para.indent - bullet_width))
    local avail = math.max(20, width - lead - #pad - bullet_width)
    local line, used

    local function start_line(continued)
      line = vim.deepcopy(#out == 0 and first or out.started and rest or first)
      out.started = true
      line[#line + 1] = { pad, "JavadocText" }
      if para.bullet then
        line[#line + 1] = { continued and (" "):rep(bullet_width) or para.bullet, "JavadocBullet" }
      end
      used = 0
    end
    start_line(false)

    if para.pre then
      for _, span in ipairs(para.spans) do
        line[#line + 1] = { (span[1]:gsub("\t", "    ")), span[2] }
      end
    else
      -- words: pieces without a space between them, which may differ in highlight
      local words, word, space = {}, nil, nil
      for _, span in ipairs(para.spans) do
        for blank, text in span[1]:gmatch("(%s*)(%S*)") do
          if blank ~= "" then
            word, space = nil, span[2]
          end
          if text ~= "" then
            if not word then
              word = { space = space or span[2], width = 0 }
              words[#words + 1] = word
            end
            word[#word + 1] = { text, span[2] }
            word.width = word.width + vim.fn.strdisplaywidth(text)
          end
        end
      end
      for _, w in ipairs(words) do
        if used > 0 and used + 1 + w.width > avail then
          out[#out + 1] = line
          start_line(true)
        elseif used > 0 then
          line[#line + 1] = { " ", w.space }
          used = used + 1
        end
        vim.list_extend(line, w)
        used = used + w.width
      end
    end
    out[#out + 1] = line
  end
end

-- stylua: ignore
local labels = {
  param = "Params:", ["return"] = "Returns:", throws = "Throws:", exception = "Throws:", see = "See also:",
  since = "Since:", author = "Author:", version = "Version:", deprecated = "Deprecated:", apiNote = "API note:",
  implSpec = "Impl spec:", implNote = "Impl note:",
}

---@param text string the whole comment
---@param width integer
---@return table[]? virt_lines without the indent
local function render(text, width)
  local ok, parser = pcall(vim.treesitter.get_string_parser, text, "javadoc")
  if not ok then
    return
  end
  local root = parser:parse()[1]:root()
  local stop = #(text:gsub("%s*%*+/%s*$", ""))

  -- Inline tags become placeholders; block tags split the text into sections. Text that the parser
  -- did not understand stays in its section, so nothing is lost.
  local inline, replacements, sections = {}, {}, { { from = 4 } }
  local function visit(node)
    for child in node:iter_children() do
      local _, _, from = child:start()
      local _, _, to = child:end_()
      -- a block tag on the opening line ("/** @return x */") starts with the space before it
      from = from + #text:sub(from + 1, to):match("^%s*")
      local name = child:type():match("_tag$") and text:sub(from + 1, to):match("^@([%w_.%-]+)")
      if name and text:sub(from, from) == "{" then
        local close = text:find("}", to + 1, true)
        local content = strip_stars(text:sub(from + #name + 2, to))
        local item
        if name == "code" or name == "literal" or name == "snippet" then
          item = { (content:gsub("^ ", ""):gsub("%s+$", "")), name ~= "literal" and "JavadocCode" or nil }
        elseif name == "link" or name == "linkplain" or name == "value" then
          item = { reference_text(content), "JavadocLink" }
        elseif name == "inheritDoc" then
          item = { "(inherited)", "JavadocItalic" }
        elseif name == "docRoot" then
          item = { "", nil }
        else
          item = { vim.trim(content), nil }
        end
        inline[#inline + 1] = item
        replacements[#replacements + 1] = { from = from, to = close or to }
      else
        if name and node == root then
          sections[#sections].to = from
          sections[#sections + 1] = { from = from + #name + 2, name = name }
        end
        visit(child)
      end
    end
  end
  visit(root)
  sections[#sections].to = stop

  local next_inline = 1
  local function body_of(section)
    local parts, pos = {}, section.from
    while replacements[next_inline] and replacements[next_inline].from <= section.to do
      local r = replacements[next_inline]
      parts[#parts + 1] = text:sub(pos, r.from - 1)
      parts[#parts + 1] = "\1" .. next_inline .. "\1"
      pos, next_inline = r.to + 1, next_inline + 1
    end
    parts[#parts + 1] = text:sub(pos, section.to)
    return strip_stars(table.concat(parts))
  end

  local bar = { "▎ ", "JavadocBar" }
  local out = {}
  local label_width = 0
  for i, section in ipairs(sections) do
    section.body = body_of(section)
    if i > 1 then
      section.label = labels[section.name] or ("@" .. section.name)
      label_width = math.max(label_width, vim.fn.strdisplaywidth(section.label) + 1)
    end
  end

  layout(out, to_paragraphs(sections[1].body, inline), width, { bar }, { bar }, 2)
  local previous
  for i = 2, #sections do
    local section = sections[i]
    local body = section.body
    if section.name == "param" or section.name == "throws" or section.name == "exception" then
      local subject, rest = body:match("^%s*(%S+)%s*(.*)$")
      if subject then
        inline[#inline + 1] = {
          section.name == "param" and subject or reference_text(subject),
          section.name == "param" and "JavadocCode" or "JavadocLink",
        }
        body = "\1" .. #inline .. "\1" .. (rest:match("%S") and " – " .. rest or "")
      end
    elseif section.name == "see" and body:match("^%s*[%w_.#]") then
      inline[#inline + 1] = { reference_text(body), "JavadocLink" }
      body = "\1" .. #inline .. "\1"
    end
    if i == 2 and #out > 0 then
      out[#out + 1] = { bar }
    end
    local shown = section.label ~= previous and section.label or ""
    previous = section.label
    local fill = (" "):rep(label_width - vim.fn.strdisplaywidth(shown))
    local paras = to_paragraphs(body, inline)
    if #paras == 0 then
      paras = { { indent = 0, spans = {} } }
    end
    out.started = false
    layout(
      out,
      paras,
      width,
      { bar, { shown, "JavadocLabel" }, { fill, "JavadocText" } },
      { bar, { (" "):rep(label_width), "JavadocText" } },
      2 + label_width
    )
  end
  out.started = nil
  return #out > 0 and out or nil
end

local function windows(buf)
  return vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative == ""
  end, vim.fn.win_findbuf(buf))
end

-- Text width of the narrowest window, or nil where the view cannot work: line-level conceal needs
-- 'conceallevel' 2, and in diff mode it would break the alignment of the two sides.
local function usable_width(wins)
  local width
  for _, win in ipairs(wins) do
    if vim.wo[win].diff or vim.wo[win].conceallevel < 2 then
      return
    end
    local w = vim.api.nvim_win_get_width(win) - vim.fn.getwininfo(win)[1].textoff - 1
    width = math.min(width or w, w)
  end
  return width
end

local function find_blocks(buf, width, cache)
  local blocks, fresh = {}, {}
  local ok, parser = pcall(vim.treesitter.get_parser, buf, "java")
  if not ok or not parser then
    return blocks, fresh
  end
  local query = vim.treesitter.query.parse("java", "(block_comment) @comment")
  local count = vim.api.nvim_buf_line_count(buf)
  local tabstop = vim.bo[buf].tabstop
  for _, node in query:iter_captures(parser:parse()[1]:root(), buf) do
    local first, col, last, end_col = node:range()
    local text = vim.treesitter.get_node_text(node, buf)
    local before = vim.api.nvim_buf_get_text(buf, first, 0, first, col, {})[1]
    local after = vim.api.nvim_buf_get_lines(buf, last, last + 1, false)[1]:sub(end_col + 1)
    -- the rendered text hangs above the line after the block, so there must be one
    if text:match("^/%*%*[^*/]") and not before:match("%S") and not after:match("%S") and last + 1 < count then
      local indent = 0
      for c in before:gmatch(".") do
        indent = indent + (c == "\t" and tabstop - indent % tabstop or 1)
      end
      local key = indent .. ":" .. text
      local lines = cache[key]
      if lines == nil then
        lines = render(text, math.min(max_width, width - indent)) or false
        for _, line in ipairs(lines or {}) do
          table.insert(line, 1, { (" "):rep(indent), "JavadocText" })
        end
      end
      fresh[key] = lines
      if lines then
        blocks[#blocks + 1] = { first = first, last = last, lines = lines }
      end
    end
  end
  return blocks, fresh
end

local function refresh(buf)
  local state = states[buf]
  if not state or not vim.api.nvim_buf_is_loaded(buf) then
    return
  end
  local wins = windows(buf)
  if #wins == 0 then
    return
  end
  local width = state.enabled and usable_width(wins)
  if not width then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    state.blocks, state.tick = {}, nil
    return
  end
  local tick = vim.api.nvim_buf_get_changedtick(buf)
  if state.tick ~= tick or state.width ~= width then
    vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    state.blocks, state.cache = find_blocks(buf, width, state.width == width and state.cache or {})
    state.tick, state.width = tick, width
  end

  local cursors = vim.tbl_map(function(win)
    return vim.api.nvim_win_get_cursor(win)[1] - 1
  end, wins)
  for _, block in ipairs(state.blocks) do
    local inside = vim.iter(cursors):any(function(row)
      return row >= block.first and row <= block.last
    end)
    if inside and block.marks then
      for _, id in ipairs(block.marks) do
        vim.api.nvim_buf_del_extmark(buf, ns, id)
      end
      block.marks = nil
    elseif not inside and not block.marks then
      block.marks = {
        vim.api.nvim_buf_set_extmark(buf, ns, block.first, 0, { end_row = block.last, conceal_lines = "" }),
        vim.api.nvim_buf_set_extmark(buf, ns, block.last + 1, 0, { virt_lines = block.lines, virt_lines_above = true }),
      }
    end
  end
end

local pending = {}
local function refresh_later(buf)
  if pending[buf] then
    return
  end
  pending[buf] = true
  vim.defer_fn(function()
    pending[buf] = nil
    refresh(buf)
  end, 60)
end

local function block_at_cursor(state)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  for _, block in ipairs(state.blocks) do
    if row >= block.first and row <= block.last then
      return block
    end
  end
end

-- Moves the cursor to the declaration under the block; <C-o> goes back to the source.
local function leave_block(block)
  vim.cmd("normal! m'")
  vim.api.nvim_win_set_cursor(0, { block.last + 2, 0 })
  vim.cmd("normal! ^")
  -- the rendered text belongs to the line under the block: scroll up if the window starts inside it
  if vim.fn.line("w0") > block.first then
    vim.fn.winrestview({ topline = math.max(1, block.first) })
  end
end

local function attach(buf)
  if states[buf] or (vim.bo[buf].buftype ~= "" and not vim.api.nvim_buf_get_name(buf):match("^jdt://")) then
    return
  end
  if not pcall(vim.treesitter.language.inspect, "javadoc") then
    return -- the parser is still being installed; the next Java buffer gets the view
  end
  states[buf] = { enabled = true, blocks = {}, cache = {} }

  vim.api.nvim_create_autocmd({ "CursorMoved", "CursorMovedI" }, {
    group = group,
    buffer = buf,
    callback = function()
      -- after an edit the stored lines are stale: wait for the new parse
      if states[buf].tick == vim.api.nvim_buf_get_changedtick(buf) then
        refresh(buf)
      else
        refresh_later(buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "BufWinEnter", "WinEnter" }, {
    group = group,
    buffer = buf,
    callback = function()
      refresh_later(buf)
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = buf,
    callback = function()
      states[buf] = nil
    end,
  })

  Snacks.toggle({
    name = "Rendered Javadoc",
    -- A block shows its source while the cursor is in it, so there the key always means "render this".
    get = function()
      local state = states[buf]
      return state ~= nil and state.enabled and not block_at_cursor(state)
    end,
    set = function(on)
      local state = states[buf]
      if not state then
        return
      end
      state.enabled = on
      refresh(buf)
      local block = on and block_at_cursor(state)
      if block then
        leave_block(block)
        refresh(buf)
      end
    end,
  }):map("<leader>uj", { buffer = buf })
  refresh_later(buf)
end

function M.setup()
  set_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
  vim.api.nvim_create_autocmd("FileType", {
    group = group,
    pattern = "java",
    callback = function(args)
      attach(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd({ "WinResized", "OptionSet" }, {
    group = group,
    callback = function(args)
      if
        args.event == "OptionSet"
        and not vim.tbl_contains({ "diff", "conceallevel", "number", "signcolumn" }, args.match)
      then
        return
      end
      for buf in pairs(states) do
        refresh_later(buf)
      end
    end,
  })
end

return M
