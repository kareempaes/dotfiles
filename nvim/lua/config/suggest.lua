-- Option+Enter in Insert mode, inside a function with an empty body, asks for its comment and its logic and
-- draws them where they will land. In a function that has code it first asks what to change, and then marks the words
-- that change. The same key accepts, Tab accepts the next line, Esc dismisses, typing or a cursor move cancels. What is sent is the open file and what config.context finds for the function, and only when
-- the switch of the project and the filter allow it.
local context = require("config.context")
local review = require("config.review")
local M = {}
local ns = vim.api.nvim_create_namespace("suggest")
local augroup = vim.api.nvim_create_augroup("suggest", {})
local MODEL = "claude-sonnet-5-6"
local CONTEXT = 600 -- lines of the file sent on each side of the function
local NONE = "no function here"
local OFF = vim.fn.stdpath("state") .. "/suggest-off" -- one repository a line
local SYSTEM = "You write the comment and the logic of one function whose declaration the user has written. Answer "
  .. "in this form, each tag on a line of its own: <comment>, the comment that stands above the declaration, with "
  .. "its comment markers, </comment>, then <logic>, the statements of the body without the declaration and without "
  .. "the braces around it, </logic>. Write nothing outside the tags: no Markdown fence, no explanation. Do not "
  .. "change or repeat the declaration, and write no other function. Use only names that the code shows, or that "
  .. "the language and its standard library have. A comment that the user wrote above the declaration or in the "
  .. "body is an instruction: follow it and do not repeat it. A plan of the feature says what the function is for: "
  .. "follow it where it is about this function. Leave <comment> empty where a comment stands above "
  .. "the declaration already, where the function is an unnamed callback, and where the language documents a "
  .. "function inside its body, as Python does: there the documentation is the start of <logic>. If the declaration "
  .. "cannot work, for example because a return value or a parameter is missing, answer only <problem>one sentence "
  .. "of at most 12 words that says what is missing</problem>."
local EDIT = "You change one function that exists, together with the comment above it. You get its lines and the change "
  .. "wanted. Answer in this form, each tag on a line of its own: <function>, all the given lines as they are after "
  .. "the change, </function>. Copy each line that does not change exactly, with its indentation. Change no more than "
  .. "the change wanted needs, and keep the comment true. Change the declaration only where the change wanted asks "
  .. "for it. Where the change wanted is empty, bring the code in line with the declaration, the comment and the "
  .. "plan of the feature, and change nothing where it is in line already. Use only names that the code shows, or "
  .. "that the language and its standard library have. Where the change breaks some of the listed uses of the "
  .. "function, or gives them a result that they do not expect, add <breaks>, the place of each such use on a line "
  .. "of its own, as path:line and nothing else, </breaks>. Write nothing outside the tags: no Markdown fence, no "
  .. "explanation. If the change cannot be made, answer only <problem>one sentence of at most 12 words that says "
  .. "why</problem>."
local HINT = "   Tab next line  Option+Enter accept  Esc dismiss"
-- state: the one thing on screen, of `buf`. Waiting it holds `timer`, and `cancel` or then `proc`, showing a
-- suggestion `fn`, `comment`, `logic`, `indent` and `rest`, and after a Tab `at`, showing a message nothing more. For
-- a function with code a suggestion is `fn` and `new`, the lines that the rows `first` to `last` become.
-- sent: what the last request sent, kept in memory only.
local state, sent
local tint, added

local function stop()
  local s = state
  if not s then
    return
  end
  state = nil
  if s.cancel then
    s.cancel()
  end
  -- kill() does not check whether the process has exited
  if s.proc and not s.proc:is_closing() then
    s.proc:kill("sigterm")
  end
  Snacks.util.stop(s.timer)
  if vim.api.nvim_buf_is_valid(s.buf) then
    vim.api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
    vim.b[s.buf].snacks_scroll = nil
  end
  vim.api.nvim_clear_autocmds({ group = augroup })
  pcall(vim.keymap.del, "i", "<Esc>", { buffer = s.buf }) -- mapped only while a suggestion shows
end

-- The version of the text and the place of the cursor.
local function here()
  return { vim.b.changedtick, vim.api.nvim_win_get_cursor(0) }
end

local function begin(buf)
  vim.api.nvim_clear_autocmds({ group = augroup })
  vim.api.nvim_create_autocmd({ "InsertLeave", "BufLeave" }, { group = augroup, buffer = buf, callback = stop })
  vim.api.nvim_create_autocmd({ "TextChangedI", "TextChangedP", "CursorMovedI" }, {
    group = augroup,
    buffer = buf,
    callback = function()
      -- a Tab, and the box for a change, move the cursor themselves
      if not (state and vim.deep_equal(state.at, here())) then
        stop()
      end
    end,
  })
  state = { buf = buf }
end

-- The one mark at the end of the cursor line, for the spinner and the messages.
local function note(chunk)
  local row = vim.api.nvim_win_get_cursor(0)[1] - 1
  vim.api.nvim_buf_set_extmark(state.buf, ns, row, 0, { id = 1, virt_text = { chunk }, virt_text_pos = "eol" })
end

local function message(text)
  note({ text:match("[^\n]*"), "Comment" })
end

local function spin(s)
  s.timer = assert(vim.uv.new_timer())
  s.timer:start(
    150,
    80,
    vim.schedule_wrap(function()
      -- a tick can still be queued when the answer is there
      if state == s and s.timer then
        note({ Snacks.util.spinner(), "SuggestBar" })
      end
    end)
  )
end

-- The root of the work tree, and the repository, which all its work trees share, so the switch holds for each.
local function project(dir)
  local cmd = { "git", "-C", dir, "rev-parse", "--path-format=absolute", "--show-toplevel", "--git-common-dir" }
  local out = vim.system(cmd, { text = true }):wait()
  if out.code ~= 0 then
    local cwd = vim.uv.fs_realpath(vim.fn.getcwd())
    return cwd, cwd
  end
  return unpack(vim.split(out.stdout, "\n", { trimempty = true }))
end

local function switched_off()
  return vim.uv.fs_stat(OFF) and vim.fn.readfile(OFF) or {}
end

-- The path of the file from the project root, and the root, or nil and why nothing of the buffer may be sent.
local function allow(buf)
  local path = context.path_of(buf)
  if not path then
    return nil, "not sent: the file has no place on disk"
  end
  local root, repo = project(vim.fs.dirname(path))
  if vim.tbl_contains(switched_off(), repo) then
    return nil, "suggestions are off for this project (:SuggestToggle)"
  end
  local why = context.blocked(vim.api.nvim_buf_get_name(buf), path, root)
  if why then
    return nil, "not sent: " .. why
  end
  return vim.fs.relpath(root, path), root
end

-- The function around code that exists: its rows `top` to `er`, `first` with the comment above it, and what stands on
-- its first and last row outside it.
local function edit_of(buf, node, root, lang)
  local name, outer = context.name_of(node)
  outer = outer or node
  local top, col, er, ec = outer:range()
  if ec == 0 and er > top then
    er, ec = er - 1, -1
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, er + 1, false)
  return {
    code = true,
    node = node,
    name = name and vim.treesitter.get_node_text(name, buf) or "this function",
    lang = lang,
    top = top,
    er = er,
    first = context.with_comment(root, lines, top),
    before = lines[top + 1]:sub(1, col),
    after = ec < 0 and "" or lines[er + 1]:sub(ec + 1),
  }
end

-- The function at the cursor: its first row `top`, the white space from `sr, sc` to `er, ec` that the logic
-- replaces, its node and language, and whether a comment stands above it. Where it has
-- code, what edit_of gives for the nearest function with a name. Or nil and why there is none.
local function find(buf)
  local parser = vim.treesitter.get_parser(buf)
  if not parser then
    return nil, "no parser for this file type"
  end
  -- the last character at or before the cursor, which may stand on a blank line of the body
  local line, col = unpack(vim.fn.searchpos([[\S]], "bcnW"))
  local row, fn, root, lang, named = line - 1, nil, nil, nil, nil
  if line == 0 then
    return nil, NONE
  end
  parser:parse({ row, row + 1 })
  -- every tree: in Svelte the function is in the injected one, and a comment is a tree of its own
  parser:for_each_tree(function(tree, ltree)
    local query = vim.treesitter.query.get(ltree:lang(), "textobjects")
    if not query then
      return
    end
    for id, node in query:iter_captures(tree:root(), buf, row, row + 1) do
      if query.captures[id] == "function.outer" and vim.treesitter.is_in_node_range(node, row, col - 1) then
        if not fn or node:byte_length() < fn:byte_length() then
          fn, root, lang = node, tree:root(), ltree:lang()
        end
        if context.name_of(node) and (not named or node:byte_length() < named[1]:byte_length()) then
          named = { node, tree:root(), ltree:lang() }
        end
      end
    end
  end)
  local body = fn and fn:field("body")[1]
  if not body then
    return nil, NONE
  end
  local sr, sc = body:start()
  local er, ec
  local text = vim.treesitter.get_node_text(body, buf)
  local cur = vim.api.nvim_win_get_cursor(0)[1] - 1
  local function edit()
    -- below a function that ends with a token of its own, as `}` or `end`, the cursor is outside it
    local last = fn:end_()
    if cur > last and (text:find("}$") or body:end_() ~= last) then
      return nil, NONE
    end
    return edit_of(buf, unpack(named or { fn, root, lang }))
  end
  if text:find("^{.*}$") then
    er, ec = body:end_()
    sc, ec = sc + 1, ec - 1
    if cur > er then
      return nil, NONE
    end
    for child in body:iter_children() do
      if child:type():find("comment") then
        sr, sc = child:end_()
      elseif child:named() then
        return edit()
      end
    end
  elseif vim.trim(text) ~= "" then
    return edit()
  elseif cur > sr then
    er, ec = cur, #vim.api.nvim_get_current_line()
  else
    er, ec = sr, sc
  end
  local top = fn:start()
  local above = top > 0 and vim.api.nvim_buf_get_lines(buf, top - 1, top, false)[1]
  local first = above and above:find("%S")
  local commented = first and root:named_descendant_for_range(top - 1, first - 1, top - 1, first):type():find("comment")
  return { node = fn, top = top, sr = sr, sc = sc, er = er, ec = ec, lang = lang, commented = commented }
end

local function colours()
  local blend, color = Snacks.util.blend, Snacks.util.color
  local accent, bg = color({ "Type", "Normal" }), color("Normal", "bg") or "#000000"
  tint, added = blend(accent, bg, 0.12), blend(color("Added"), bg, 0.25)
  local removed = blend(color({ "Error", "DiagnosticError" }), bg, 0.25)
  vim.api.nvim_set_hl(0, "SuggestOld", { fg = blend(color("Normal"), bg, 0.6), bg = removed, strikethrough = true })
  vim.api.nvim_set_hl(0, "SuggestSign", { fg = accent })
  vim.api.nvim_set_hl(0, "SuggestTint", { bg = tint })
  vim.api.nvim_set_hl(0, "SuggestBar", { fg = accent, bg = tint })
  vim.api.nvim_set_hl(0, "SuggestHint", { fg = blend(color("Normal"), tint, 0.6), bg = tint })
end

-- The group on the background of a new word.
local function strong(group)
  local hl = vim.api.nvim_get_hl(0, { name = group or "Normal", link = false })
  local name = "SuggestNew" .. (group or "Normal")
  vim.api.nvim_set_hl(0, name, { fg = hl.fg, bg = added, italic = hl.italic, bold = hl.bold })
  return name
end

-- The group on the tint, a bright text colour softened towards it.
local function soft(group)
  local hl = vim.api.nvim_get_hl(0, { name = group or "Normal", link = false })
  local fg = hl.fg and ("#%06x"):format(hl.fg) or Snacks.util.color("Normal")
  local r, g, b = tonumber(fg:sub(2, 3), 16), tonumber(fg:sub(4, 5), 16), tonumber(fg:sub(6, 7), 16)
  if 0.299 * r + 0.587 * g + 0.114 * b > 165 then
    fg = Snacks.util.blend(fg, tint, 0.75)
  end
  local name = "Suggest" .. (group or "Normal")
  vim.api.nvim_set_hl(0, name, { fg = fg, bg = tint, italic = hl.italic, bold = hl.bold })
  return name
end

local function unit_of(buf)
  return vim.bo[buf].expandtab and (" "):rep(vim.fn.shiftwidth()) or "\t"
end

local function prompt_of(buf, fn, file, extra, plan, uses, change)
  local function lines(first, last)
    return table.concat(vim.api.nvim_buf_get_lines(buf, first, last, false), "\n")
  end
  local unit = unit_of(buf)
  local level = unit == "\t" and "a tab" or #unit .. " spaces"
  if extra ~= "" then
    extra = "Other code of the project, for context only.\n\n" .. extra .. "\n"
  end
  local used = ""
  if uses then
    used = ("The function is used in %d places, %d shown:\n"):format(uses.count, #uses.shown)
    for _, use in ipairs(uses.shown) do
      used = used .. ("- %s: %s\n"):format(use.at, use.text)
    end
  end
  if plan ~= "" then
    extra = "The plan of the feature:\n<<<\n" .. plan .. "\n>>>\n" .. extra
  end
  return ("File %s, language %s. One level of indentation is %s.\n"):format(file, fn.lang, level)
    .. extra
    .. "The code around the function, for context only:\n<<<\n"
    .. lines(math.max(fn.top - CONTEXT, 0), fn.er + CONTEXT + 1)
    .. "\n>>>\n"
    .. used
    .. (fn.code and "The function to change, the only lines that may change" or "The function to write, the only one")
    .. ":\n<<<\n"
    .. lines(fn.first or fn.top, fn.er + 1)
    .. "\n>>>"
    .. (fn.code and "\nThe change wanted: " .. (change ~= "" and change or "(empty)") or "")
end

-- The code of an answer as lines at the indentation `base`. `unit` is one level of indentation in the file,
-- without it the kind of indentation stays. `commentstring` is for a comment that came without its markers.
local function tidy(text, base, unit, commentstring)
  local lines = {}
  for _, line in ipairs(vim.split(text, "\n")) do
    if not line:find("^%s*```") then
      lines[#lines + 1] = line:gsub("%s+$", "")
    end
  end
  while lines[1] == "" do
    table.remove(lines, 1)
  end
  while lines[#lines] == "" do
    table.remove(lines)
  end
  local common, step = math.huge, math.huge
  for _, line in ipairs(lines) do
    if line ~= "" then
      common = math.min(common, #line:match("^%s*"))
    end
  end
  for i, line in ipairs(lines) do
    lines[i] = line:sub(common + 1)
    local spaces = lines[i]:match("^  +")
    step = spaces and math.min(step, #spaces) or step
  end
  local bare = commentstring and lines[1] and lines[1]:find("^%w")
  for i, line in ipairs(lines) do
    if unit == "\t" then
      line = line:gsub("^  +", function(spaces)
        local tabs = math.floor(#spaces / step)
        return ("\t"):rep(tabs) .. spaces:sub(tabs * step + 1)
      end)
    elseif unit then
      line = line:gsub("^\t+", function(tabs)
        return unit:rep(#tabs)
      end)
    end
    if bare then
      line = commentstring:gsub("%%s", function()
        return line
      end)
      line = line:gsub("%s+$", "")
    end
    lines[i] = line ~= "" and base .. line or ""
  end
  return lines
end

local function commentstring_of(buf, lang)
  if vim.treesitter.language.get_lang(vim.bo[buf].filetype) == lang then
    return vim.bo[buf].commentstring
  end
  return vim.filetype.get_option(lang, "commentstring") -- the script of a Svelte file
end

-- One virtual line over the whole width: the bar in the last cell of the gutter, the code, the hint, and
-- spaces that the window edge cuts.
local function drawn(chunks, gutter, tabstop, hint)
  local line = { { (" "):rep(gutter - 1) }, { "▎", "SuggestBar" } }
  for _, chunk in ipairs(chunks) do
    line[#line + 1] = { (chunk[1]:gsub("\t", (" "):rep(tabstop))), soft(chunk[2]) }
  end
  if hint then
    line[#line + 1] = { hint, "SuggestHint" }
  end
  line[#line + 1] = { (" "):rep(vim.o.columns), "SuggestTint" }
  return line
end

-- Scrolls so that the suggestion is in view, without a cursor move, which would cancel it: the smooth scroll of
-- snacks moves the cursor on its way, so it is off while a suggestion shows.
local function reveal(top, comment_height, height)
  vim.b.snacks_scroll = false
  local view = vim.empty_dict() -- a plain {} would be a list, which winrestview refuses
  if vim.fn.winline() + height + 1 > vim.fn.winheight(0) then
    view.topline = math.max(top + 1 - vim.o.scrolloff, 1)
  end
  -- virtual lines above the first line of the window are hidden unless it scrolls into them
  if (view.topline or vim.fn.line("w0")) == top + 1 then
    view.topfill = comment_height
  end
  vim.fn.winrestview(view)
end

-- The lines of the buffer as `new` in colour, each a list of chunks `{ text, group }`.
local function coloured(buf, new)
  return Snacks.picker.highlight.get_virtual_lines(table.concat(new, "\n"), { ft = vim.bo[buf].filetype })
end

local function gutter_width()
  return vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
end

local function map_esc(buf)
  vim.keymap.set("i", "<Esc>", stop, { buffer = buf, nowait = true, desc = "Dismiss the suggestion" })
end

local function show(s, fn, comment, logic, indent)
  local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
  local rest = lines[fn.er + 1]:sub(fn.ec + 1)
  -- the whole file as it will be, so the new code is coloured in its place
  local new = vim.list_slice(lines, 1, fn.top)
  vim.list_extend(new, comment)
  vim.list_extend(new, lines, fn.top + 1, fn.sr)
  new[#new + 1] = lines[fn.sr + 1]:sub(1, fn.sc)
  vim.list_extend(new, logic)
  if rest ~= "" then
    new[#new + 1] = indent .. rest
  end
  vim.list_extend(new, lines, fn.er + 2)
  local chunks, gutter = coloured(s.buf, new), gutter_width()
  local function virtual(first, count, hint)
    local out = {}
    for i = 1, count do
      out[i] = drawn(chunks[first + i - 1], gutter, vim.bo[s.buf].tabstop, i == 1 and hint or nil)
    end
    return out
  end
  -- a `{}` on one line: its `}` is drawn below the logic, and blanked where it is now
  local moved = fn.sr == fn.er and rest ~= ""
  local above = virtual(fn.top + 1, #comment)
  local below = virtual(fn.sr + #comment + 2, #logic + (moved and 1 or 0), HINT)
  -- after a Tab in the logic the line of the cursor is the first to keep in view
  reveal(s.at and #comment == 0 and fn.sr or fn.top, #above, #above + #below)
  if #above > 0 then
    local opts = { virt_lines = above, virt_lines_above = true, virt_lines_leftcol = true }
    vim.api.nvim_buf_set_extmark(s.buf, ns, fn.top, 0, opts)
  end
  vim.api.nvim_buf_set_extmark(s.buf, ns, fn.sr, 0, { virt_lines = below, virt_lines_leftcol = true })
  if moved then
    local blank = (" "):rep(vim.fn.strdisplaywidth(rest))
    local opts = { virt_text = { { blank } }, virt_text_pos = "overlay", hl_mode = "combine" }
    vim.api.nvim_buf_set_extmark(s.buf, ns, fn.er, fn.ec, opts)
  end
  map_esc(s.buf)
  s.fn, s.comment, s.logic, s.indent, s.rest = fn, comment, logic, indent, rest
end

-- The words of a line: names, runs of white space, and each other character.
local function words_of(line)
  local out, pos = {}, 1
  while pos <= #line do
    local word = line:match("^%s+", pos) or line:match("^[%w_\128-\255]+", pos) or line:sub(pos, pos)
    out[#out + 1], pos = word, pos + #word
  end
  return out
end

-- What changes between two versions of a line, as byte ranges `{ from, to, new_from, new_to }`. Nil where less than
-- half of it stays, which is easier to read as a line that goes and a line that comes.
local function changed_words(old, new)
  if old == "" or new == "" then
    return
  end
  local a, b = words_of(old), words_of(new)
  local function starts(words)
    local out = { 0 }
    for i, word in ipairs(words) do
      out[i + 1] = out[i] + #word
    end
    return out
  end
  local at, new_at = starts(a), starts(b)
  local function code(line)
    return #line:gsub("%s", "")
  end
  local out, gone, come = {}, 0, 0
  local text = { table.concat(a, "\n") .. "\n", table.concat(b, "\n") .. "\n" }
  for _, h in ipairs(vim.text.diff(text[1], text[2], { result_type = "indices" })) do
    local i, j = h[2] > 0 and h[1] or h[1] + 1, h[4] > 0 and h[3] or h[3] + 1
    local range = { at[i], at[i + h[2]], new_at[j], new_at[j + h[4]] }
    gone, come = gone + code(old:sub(range[1] + 1, range[2])), come + code(new:sub(range[3] + 1, range[4]))
    out[#out + 1] = range
  end
  if 2 * gone <= code(old) and 2 * come <= code(new) then
    return out
  end
end

-- What turns the old lines into the new ones, from the top: at `row`, counted from 0, the line `old` becomes the line
-- `new`, which is the `index`th. With no `new` it goes, with no `old` a line comes before the row.
local function steps_of(old, new)
  local out = {}
  local text = { table.concat(old, "\n") .. "\n", table.concat(new, "\n") .. "\n" }
  for _, h in ipairs(vim.text.diff(text[1], text[2], { result_type = "indices", linematch = 60 })) do
    local row, gone, first, come = h[2] > 0 and h[1] - 1 or h[1], h[2], h[3], h[4]
    for k = 0, math.max(gone, come) - 1 do
      out[#out + 1] = {
        row = row + math.min(k, gone),
        old = k < gone and old[row + k + 1] or nil,
        new = k < come and new[first + k] or nil,
        index = first + k,
      }
    end
  end
  return out
end

-- The bytes `from` to `to` of a line of chunks, as new words.
local function cut(chunks, from, to, tabstop)
  local out, pos = {}, 0
  for _, chunk in ipairs(chunks) do
    local text = chunk[1]:sub(math.max(from - pos, 0) + 1, math.max(to - pos, 0))
    if text ~= "" then
      out[#out + 1] = { (text:gsub("\t", (" "):rep(tabstop))), strong(chunk[2]) }
    end
    pos = pos + #chunk[1]
  end
  return out
end

-- Draws what the function still needs to become `s.new`: old words struck through with the new ones after them, and
-- whole new lines as in show(). Gives back whether there was anything to draw.
local function show_edit(s)
  local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
  local steps = steps_of(vim.list_slice(lines, s.first + 1, s.last + 1), s.new)
  if #steps == 0 then
    return false
  end
  local new = vim.list_slice(lines, 1, s.first)
  vim.list_extend(vim.list_extend(new, s.new), lines, s.last + 2)
  local chunks, gutter, tabstop = coloured(s.buf, new), gutter_width(), vim.bo[s.buf].tabstop
  local function mark(row, col, opts)
    vim.api.nvim_buf_set_extmark(s.buf, ns, row, col, opts)
  end
  -- the first change may be out of sight
  local top, bottom = s.first + steps[1].row, s.first + steps[#steps].row
  local cursor = vim.api.nvim_win_get_cursor(0)
  if top + 1 < vim.fn.line("w0") or top + 1 > vim.fn.line("w$") then
    vim.api.nvim_buf_set_mark(s.buf, "'", cursor[1], cursor[2], {})
    cursor = { math.min(top + 1, #lines), 0 }
    vim.api.nvim_win_set_cursor(0, cursor)
  end
  local below, count = {}, 0 -- the new lines by the row above them
  for i, step in ipairs(steps) do
    local row, hint = s.first + step.row, i == 1 and HINT or nil
    local words = step.old and step.new and changed_words(step.old, step.new)
    if step.old then
      mark(row, 0, { sign_text = "▎", sign_hl_group = "SuggestSign", priority = 200 })
    end
    for _, word in ipairs(words or step.old and { { #step.old:match("^%s*"), #step.old } } or {}) do
      -- above the references of the word at the cursor, which the language server marks at 200
      mark(row, word[1], { end_col = word[2], hl_group = "SuggestOld", priority = 201 })
      if words and word[4] > word[3] then
        local text = cut(chunks[s.first + step.index], word[3], word[4], tabstop)
        mark(row, word[2], { virt_text = text, virt_text_pos = "inline" })
      end
    end
    if step.new and not words then
      local above = step.old and row or row - 1
      below[above], count = below[above] or {}, count + 1
      table.insert(below[above], drawn(chunks[s.first + step.index], gutter, tabstop, hint))
    elseif hint then
      -- shorter, since the line has its own text
      mark(row, 0, { virt_text = { { "   Tab  Option+Enter  Esc", "Comment" } }, virt_text_pos = "eol" })
    end
  end
  for row, virtual in pairs(below) do
    local first = row < 0
    mark(first and 0 or row, 0, { virt_lines = virtual, virt_lines_above = first, virt_lines_leftcol = true })
  end
  reveal(math.min(top, cursor[1] - 1), below[-1] and #below[-1] or 0, math.max(bottom + 1 - cursor[1], 0) + count)
  map_esc(s.buf)
  s.at = here()
  return true
end

-- Puts one step of the suggestion into the buffer.
local function apply(s, step)
  local row = s.first + step.row
  vim.api.nvim_buf_set_lines(s.buf, row, row + (step.old and 1 or 0), false, { step.new })
  s.last = s.last + (step.new and 1 or 0) - (step.old and 1 or 0)
  return row
end

local function receive_edit(s, fn, answer, uses)
  local text = answer:match("<function>[ \t]*\n?(.*)</function>")
  local new = text and vim.split((text:gsub("%s+$", "")), "\n") or {}
  if new[1] and new[1]:find("^%s*```") then
    new = vim.list_slice(new, 2, #new - 1)
  end
  if #new == 0 then
    return message("no suggestion")
  end
  -- an answer that starts further left has lost the indentation of the whole function
  local base = vim.api.nvim_buf_get_lines(s.buf, fn.first, fn.first + 1, false)[1]:match("^%s*")
  local lost = base:sub(#new[1]:match("^%s*") + 1)
  for i, line in ipairs(new) do
    new[i] = line ~= "" and lost .. line or line
  end
  local kept = vim.iter(new):any(function(line)
    return vim.startswith(line, fn.before)
  end)
  if not kept or not vim.endswith(new[#new], fn.after) then
    return message("no suggestion: it changes code outside the function")
  end
  s.fn, s.new, s.first, s.last = fn, new, fn.first, fn.er
  if not show_edit(s) then
    s.fn = nil
    return message("nothing to change")
  end
  -- only places that were sent, so that no caller is made up
  local broken = {}
  for place in (answer:match("<breaks>(.-)</breaks>") or ""):gmatch("[^\n]+") do
    for _, use in ipairs(uses and uses.shown or {}) do
      if place:match("^[%s`-]*(.-)[%s`]*$") == use.at then
        broken[#broken + 1] = use.at .. ": " .. use.text
      end
    end
  end
  if #broken > 0 then
    local title = ("This change may break %d of the %d callers checked, %d in all:\n"):format(
      #broken,
      #uses.shown,
      uses.count
    )
    vim.notify(title .. table.concat(broken, "\n"), vim.log.levels.WARN)
  end
end

local function receive(s, fn, answer, err, uses)
  if not answer then
    return message(err)
  end
  local problem = answer:match("<problem>%s*(.-)%s*</problem>")
  if problem then
    return message("no suggestion: " .. problem)
  end
  if fn.code then
    return receive_edit(s, fn, answer, uses)
  end
  local indent = vim.api.nvim_buf_get_lines(s.buf, fn.top, fn.top + 1, false)[1]:match("^%s*")
  local unit = unit_of(s.buf)
  local logic = tidy(answer:match("<logic>(.-)</logic>") or "", indent .. unit, unit)
  if #logic == 0 then
    return message("no suggestion")
  end
  local comment = {}
  if not fn.commented then
    local text = answer:match("<comment>(.-)</comment>") or ""
    comment = tidy(text, indent, nil, commentstring_of(s.buf, fn.lang))
  end
  show(s, fn, comment, logic, indent)
end

-- `change` is what the user typed for a function that has code.
local function request(buf, fn, file, root, change)
  local s, system = state, fn.code and EDIT or SYSTEM
  spin(s)
  local first, last = math.max(fn.top - CONTEXT, 0), fn.er + CONTEXT
  s.cancel = context.gather(buf, fn, root, first, last, function(extra, plan, uses)
    s.cancel = nil
    local prompt = prompt_of(buf, fn, file, extra, plan, uses, change)
    sent = ("Model: %s\n\nSystem prompt:\n%s\n\nPrompt:\n<user>\n%s\n</user>"):format(MODEL, system, prompt)
    s.proc = review.request({ { role = "user", content = prompt } }, function(answer, err)
      if state ~= s then
        return
      end
      Snacks.util.stop(s.timer)
      s.proc, s.timer = nil, nil
      vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
      receive(s, fn, answer, err, uses)
    end, { model = MODEL, system = system })
  end)
end

-- Runs `change` as an undo step of its own.
local function undoable(change)
  vim.cmd("let &g:undolevels = &g:undolevels") -- what is there keeps its own undo step
  change()
  vim.api.nvim_feedkeys(vim.keycode("<C-g>u"), "n", false)
end

-- Puts these lines of the suggestion into the buffer, and moves the place of what is left behind them.
local function take(s, comment, logic)
  local fn = s.fn
  -- the logic first, so that the rows above it stay where they are
  if #logic > 0 then
    local lines = vim.list_extend({ "" }, logic)
    if s.rest ~= "" then
      lines[#lines + 1] = s.indent
    end
    vim.api.nvim_buf_set_text(s.buf, fn.sr, fn.sc, fn.er, fn.ec, lines)
    fn.er, fn.ec = fn.sr + #lines - 1, #lines[#lines]
    fn.sr, fn.sc = fn.sr + #logic, #logic[#logic]
    vim.api.nvim_win_set_cursor(0, { fn.sr + 1, fn.sc })
  end
  vim.api.nvim_buf_set_lines(s.buf, fn.top, fn.top, false, comment) -- moves the cursor along
  fn.top, fn.sr, fn.er = fn.top + #comment, fn.sr + #comment, fn.er + #comment
end

local function rest_of(s)
  return steps_of(vim.api.nvim_buf_get_lines(s.buf, s.first, s.last + 1, false), s.new)
end

-- Opens the box for the change, and goes on in Insert mode where the cursor was. Nothing happens where the box is
-- cancelled.
local function ask_change(buf, fn, done)
  local cursor, tick = vim.api.nvim_win_get_cursor(0), vim.b.changedtick
  vim.ui.input({ prompt = ("Change %s (empty: match its comment)"):format(fn.name) }, function(change)
    vim.api.nvim_create_autocmd("InsertEnter", {
      buffer = buf,
      once = true,
      callback = vim.schedule_wrap(function()
        if vim.api.nvim_get_current_buf() ~= buf or vim.b.changedtick ~= tick then
          return
        end
        vim.api.nvim_win_set_cursor(0, cursor)
        if change then
          done(vim.trim(change))
        end
      end),
    })
    vim.cmd.startinsert()
  end)
end

function M.key()
  if state and state.fn then
    local s = state
    stop()
    return undoable(function()
      if not s.new then
        return take(s, s.comment, s.logic)
      end
      -- from the bottom, so that the rows of the other steps stay right
      local steps = rest_of(s)
      for i = #steps, 1, -1 do
        apply(s, steps[i])
      end
    end)
  elseif state and state.timer then
    return
  end
  stop()
  if vim.bo.buftype ~= "" then
    return
  end
  local buf = vim.api.nvim_get_current_buf()
  begin(buf)
  local file, root = allow(buf)
  if not file then
    return message(root)
  end
  local fn, why = find(buf)
  if not fn then
    return message(why)
  end
  colours()
  if not fn.code then
    return request(buf, fn, file, root)
  end
  stop()
  ask_change(buf, fn, function(change)
    begin(buf)
    state.at = here()
    request(buf, fn, file, root, change)
  end)
end

-- What Tab types while a suggestion shows, else nil. blink's Tab is an expression mapping, which may not change
-- the text itself, so the step runs as a command.
function M.tab()
  if state and state.fn then
    return vim.keycode('<Cmd>lua require("config.suggest").step()<CR>')
  end
end

-- Accepts the next line of the suggestion.
function M.step()
  local s = state
  if not (s and s.fn) then
    return
  end
  undoable(function()
    if s.new then
      local step = rest_of(s)[1]
      local row = math.min(apply(s, step) + 1, vim.api.nvim_buf_line_count(s.buf))
      vim.api.nvim_win_set_cursor(0, { row, step.new and #step.new or 0 })
    elseif #s.comment > 0 then
      take(s, { table.remove(s.comment, 1) }, {})
    else
      take(s, {}, { table.remove(s.logic, 1) })
    end
  end)
  if s.new then
    vim.api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
    return show_edit(s) or stop()
  end
  if #s.logic == 0 then
    return stop()
  end
  s.at = here()
  vim.api.nvim_buf_clear_namespace(s.buf, ns, 0, -1)
  show(s, s.fn, s.comment, s.logic, s.indent)
end

function M.toggle()
  local path = context.path_of(vim.api.nvim_get_current_buf())
  local root, repo = project(path and vim.fs.dirname(path) or vim.fn.getcwd())
  local off = switched_off()
  local kept = vim.tbl_filter(function(line)
    return line ~= repo
  end, off)
  if #kept == #off then
    kept[#kept + 1] = repo
  end
  vim.fn.mkdir(vim.fs.dirname(OFF), "p")
  vim.fn.writefile(kept, OFF)
  vim.notify(("Suggestions: %s for %s"):format(#kept > #off and "off" or "on", root))
end

function M.show_sent()
  if not sent then
    return vim.notify("Nothing was sent yet")
  end
  vim.cmd("botright new")
  vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(sent, "\n"))
  vim.bo.buftype, vim.bo.bufhidden, vim.bo.modifiable = "nofile", "wipe", false
end

return M
