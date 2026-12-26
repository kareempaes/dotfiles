-- What config.suggest sends beside the open file: the plan of the feature, the definitions of the names in a
-- function, the types that those definitions name, and the parts of the files of the plan and of the other open files
-- that share the names. For a function that has code also the places that use it. Nothing runs before gather().
local M = {}
local DEFINITION, SYMBOL = "textDocument/definition", "workspace/symbol"
local REFERENCES = "textDocument/references"
local PART = 100 -- lines of one definition or part at most
local SAME = 3 -- symbols with the name of a word in a comment, more say nothing about which one is meant
local USES = 5 -- uses of a function that are sent
local TOTAL = 3000 -- lines in all, so that many open files cannot outgrow the prompt
-- names of files that are never sent, matched in lower case: env files, keys, certificates
local SECRET = {
  "^%.env",
  "%.env$",
  "%.env%.",
  "%.pem$",
  "%.key$",
  "%.p8$",
  "%.p12$",
  "%.pfx$",
  "%.jks$",
  "%.keystore$",
  "^id_rsa",
  "^id_dsa",
  "^id_ecdsa",
  "^id_ed25519",
  "%.crt$",
  "%.cer$",
  "%.der$",
}
-- paths from the project root, with a slash in front, that are no context: tests, and packages that git tracks
local SKIPPED = {
  "/tests?/",
  "/__tests__/",
  "/testdata/",
  "/test_[^/]*$",
  "/conftest%.py$",
  "[_.]test%.[^/]*$",
  "[_.]spec%.[^/]*$",
  "%lTests?%.%a+$",
  "/node_modules/",
  "/vendor/",
  "/site%-packages/",
}

-- Runs `start(resume)` and waits for the call of `resume`. A gathering that was cancelled is never resumed.
local function await(job, start)
  local co = coroutine.running()
  start(vim.schedule_wrap(function(...)
    if not job.cancelled then
      assert(coroutine.resume(co, ...))
    end
  end))
  return coroutine.yield()
end

-- The name of the buffer with symlinks resolved, also for a file that is not written yet.
function M.path_of(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  if name == "" then
    return
  end
  local dir = vim.uv.fs_realpath(vim.fs.dirname(name))
  return vim.uv.fs_realpath(name) or dir and vim.fs.joinpath(dir, vim.fs.basename(name))
end

-- Why the file may not be sent, or nil. Both names are tested: a .env can be a link to a file with another name.
-- With a `job` git runs without blocking the editor.
function M.blocked(name, path, root, job)
  for _, file in ipairs({ name, path }) do
    local base = vim.fs.basename(file):lower()
    for _, pattern in ipairs(SECRET) do
      if base:find(pattern) then
        return "a secret file"
      end
    end
  end
  if not vim.fs.relpath(root, path) then
    return "outside the project"
  end
  local cmd = { "git", "-C", root, "check-ignore", "-q", "--", path }
  local out = job and await(job, function(resume)
    vim.system(cmd, resume)
  end) or vim.system(cmd):wait()
  -- in a repository an unclear answer never sends the file
  if out.code == 0 or out.code ~= 1 and vim.uv.fs_stat(vim.fs.joinpath(root, ".git")) then
    return "ignored by git"
  end
end

-- Whether a word of a comment, or a name that no server knows, looks like a name in code.
local function wordy(word)
  return #word > 2 and (word:find("^%u") or word:find("%l%u") or word:find("%w_%w")) ~= nil
end

local function is_comment(node)
  return node:type():find("comment") ~= nil
end

-- The name of a function, and the node that it names: the function, or what holds it, as in `const f = () => {}`.
function M.name_of(fn)
  local held = fn:parent() and fn:parent():field("name")[1]
  local declarator = fn:field("declarator")[1] -- C
  local own = fn:field("name")[1] or declarator and declarator:field("declarator")[1]
  if own then
    return own, fn
  elseif held then
    return held, fn:parent()
  end
end

-- The first row of the comment above `row`, or `row`.
function M.with_comment(root, lines, row)
  while row > 0 do
    local col = lines[row]:find("%S")
    local node = col and root:named_descendant_for_range(row - 1, col - 1, row - 1, col)
    if not (node and is_comment(node)) then
      break
    end
    row = node:start()
  end
  return row
end

-- Calls `visit` with each name in the rows `first` to `last` of the node, and its text.
local function each_name(node, source, first, last, visit)
  for child in node:iter_children() do
    if child:start() <= last and child:end_() >= first then
      if child:child_count() == 0 and child:type():find("identifier") then
        visit(child, vim.treesitter.get_node_text(child, source))
      else
        each_name(child, source, first, last, visit)
      end
    end
  end
end

-- The file as its buffer has it, else as the disk has it: its lines, and its parser where there is one.
local function read(job, path)
  local file = job.files[path]
  if not file then
    local buf = job.buffers[path]
    local ok, lines = true, nil
    if buf and vim.api.nvim_buf_is_loaded(buf) then
      lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
    else
      ok, lines = pcall(vim.fn.readfile, path)
    end
    file = { lines = ok and lines or {}, filetype = vim.filetype.match({ filename = path }) or "" }
    file.text = table.concat(file.lines, "\n")
    local lang = vim.treesitter.language.get_lang(file.filetype)
    if lang and vim.treesitter.language.add(lang) then
      file.parser = vim.treesitter.get_string_parser(file.text, lang)
      file.parser:parse(true)
    end
    job.files[path] = file
  end
  return file
end

-- The declaration around a position, with its comment: the largest node of at most PART lines, or the first
-- lines of a larger one that starts there. Nil for an import and for a comment.
local function part_at(file, row, col)
  if not file.parser or not file.lines[row + 1] then
    return
  end
  local range = { row, col, row, math.min(col + 1, #file.lines[row + 1]) }
  local node = file.parser:named_node_for_range(range, { ignore_injections = true })
  if node and node:type() == "raw_text" then -- the script of a Svelte file
    node = file.parser:named_node_for_range(range, { ignore_injections = false })
  end
  if not node or not node:parent() or is_comment(node) then
    return
  end
  local root, last = node:tree():root(), nil
  while true do
    local parent = node:parent()
    if not parent or parent:equal(root) then
      break
    end
    local from, _, to = parent:range()
    if to - from >= PART then
      if from == node:start() then
        node, last = parent, from + PART - 1
      end
      break
    end
    node = parent
  end
  local kind = node:type()
  if kind:find("import") or kind:find("package") or kind:find("^use_") then
    return
  end
  local from, _, to, to_col = node:range()
  last = last or (to_col == 0 and to > from and to - 1 or to)
  return { node = node, first = M.with_comment(root, file.lines, from), last = last }
end

local function skipped(job, path)
  local relative = vim.fs.relpath(job.root, path)
  return not relative
    or vim.iter(SKIPPED):any(function(pattern)
      return ("/" .. relative):find(pattern) ~= nil
    end)
end

-- Whether the file may be context: past the filter, no test, no installed package.
local function allowed(job, name, path)
  if job.allowed[path] == nil then
    job.allowed[path] = not skipped(job, path) and not M.blocked(name, path, job.root, job)
  end
  return job.allowed[path]
end

-- Adds the rows of the part that are not sent yet to the text, each run of rows with its place above it.
local function add(job, title, path, part)
  local file, sent = read(job, path), job.sent[path] or {}
  job.sent[path] = sent
  local row = part.first
  while row <= part.last do
    local first = row
    while row <= part.last and not sent[row] and job.left > 0 do
      sent[row], job.left, row = true, job.left - 1, row + 1
    end
    if row > first then
      local place = ("%s, %s, lines %d-%d:"):format(title, vim.fs.relpath(job.root, path), first + 1, row)
      job.out[#job.out + 1] = place .. "\n<<<\n" .. table.concat(file.lines, "\n", first + 1, row) .. "\n>>>\n"
    end
    row = math.max(row, first + 1)
  end
end

-- Sends the requests `{ method, params(client), path }` to each server of the buffer that knows the method, and
-- gives back for each request the places `{ name, path, row, col, symbol }`, or none.
local function ask(job, requests)
  local calls, opened, places = {}, {}, {}
  for i, request in ipairs(requests) do
    places[i] = {}
    for _, client in ipairs(vim.lsp.get_clients({ bufnr = job.buf, method = request.method })) do
      calls[#calls + 1] = { i = i, client = client, request = request }
    end
  end
  if #calls == 0 then
    return places
  end
  -- vtsls answers only for a file that it was told to open, so it is told, without a buffer
  local function close()
    for _, doc in pairs(opened) do
      doc.client:notify("textDocument/didClose", { textDocument = { uri = doc.uri } })
    end
  end
  for _, call in ipairs(calls) do
    local path, client = call.request.path, call.client
    local buf = path and job.buffers[path]
    if path and not (buf and client.attached_buffers[buf]) and not opened[client.id .. path] then
      local file, uri = read(job, path), vim.uri_from_fname(path)
      opened[client.id .. path] = { client = client, uri = uri }
      client:notify("textDocument/didOpen", {
        textDocument = { uri = uri, languageId = file.filetype, version = 0, text = file.text .. "\n" },
      })
    end
  end
  local ids = {}
  job.stop = function()
    for _, call in ipairs(ids) do
      call.client:cancel_request(call.id)
    end
    close()
  end
  await(job, function(resume)
    local waiting = #calls
    local function answered()
      waiting = waiting - 1
      if waiting == 0 then
        resume()
      end
    end
    for _, call in ipairs(calls) do
      local client = call.client
      local ok, id = client:request(call.request.method, call.request.params(client), function(_, result)
        for _, item in ipairs(result and (vim.islist(result) and result or { result }) or {}) do
          local at = item.location or item
          local uri, range = at.uri or at.targetUri, at.range or at.targetSelectionRange
          local name = uri and vim.startswith(uri, "file:") and vim.uri_to_fname(uri)
          local path = name and vim.uv.fs_realpath(name)
          if path and range then
            table.insert(places[call.i], {
              name = name,
              path = path,
              row = range.start.line,
              character = range.start.character,
              encoding = client.offset_encoding,
              symbol = item.location and item.name,
            })
          end
        end
        answered()
      end, job.buf)
      if ok then
        ids[#ids + 1] = { client = client, id = id }
      else
        answered()
      end
    end
  end)
  job.stop = nil
  close()
  return places
end

local function lookup(method, path, file, row, col)
  return {
    method = method,
    path = path,
    params = function(client)
      local character = vim.str_utfindex(file.lines[row + 1], client.offset_encoding, col, false)
      return {
        textDocument = { uri = vim.uri_from_fname(path) },
        position = { line = row, character = character },
        context = method == REFERENCES and { includeDeclaration = false } or nil,
      }
    end,
  }
end

-- Puts the declaration at the place into the text, and gives it back with its path. Nil where it may not be sent.
local function define(job, place, title)
  if not allowed(job, place.name, place.path) then
    return
  end
  local file = read(job, place.path)
  local line = file.lines[place.row + 1]
  local col = line and vim.str_byteindex(line, place.encoding, place.character, false)
  local part = col and part_at(file, place.row, col)
  if part then
    add(job, title or "Definition", place.path, part)
    part.path = place.path
    return part
  end
end

-- Adds the code around some uses of the function, one of each file first, and keeps in `job.uses` how many there are
-- and the lines of those that are sent.
local function show_uses(job, fn, own)
  local row, col = own:start()
  local seen, files, order, rest = {}, {}, {}, {}
  for _, place in ipairs(ask(job, { lookup(REFERENCES, job.path, read(job, job.path), row, col) })[1]) do
    local path, key = place.path, place.path .. ":" .. place.row
    local inside = path == job.path and place.row >= fn.top and place.row <= fn.er
    if not seen[key] and not inside and not skipped(job, path) then
      seen[key] = true
      local new = not files[path]
      if new then
        local ok, lines = pcall(vim.fn.readfile, path)
        files[path] = ok and lines or {}
      end
      -- an import is no use
      local line = files[path][place.row + 1] or ""
      if not (line:find("^%s*import%f[%W]") or line:find("^%s*from%s.*%simport%s") or line:find("^%s*use%s")) then
        table.insert(new and order or rest, place)
      end
    end
  end
  vim.list_extend(order, rest)
  if #order == 0 then
    return
  end
  local lines, sent = {}, 0
  local function is_sent(place)
    return (job.sent[place.path] or {})[place.row]
  end
  for _, place in ipairs(order) do
    if sent < USES and (is_sent(place) or define(job, place, "Use")) and is_sent(place) then
      sent = sent + 1
      local text = vim.trim(read(job, place.path).lines[place.row + 1])
      lines[sent] = { at = ("%s:%d"):format(vim.fs.relpath(job.root, place.path), place.row + 1), text = text }
    end
  end
  job.uses = { count = #order, shown = lines }
end

-- vtsls answers with the import line while it loads the project. The limit is for a report that never ends.
local function loaded(job)
  for _ = 1, 100 do
    local busy = vim.iter(vim.lsp.get_clients({ bufnr = job.buf, method = DEFINITION })):any(function(client)
      return next(client.progress.pending) ~= nil
    end)
    if not busy then
      return
    end
    await(job, function(resume)
      vim.defer_fn(resume, 100)
    end)
  end
end

-- A plan, `.tasks/<name>/brief.md`, as a table: the lines of its goal and rules, its files `{ path, line }` and its
-- functions `{ name, path, lines }`:
--   Goal: apply discounts when an order total is calculated
--   Files:
--   - internal/orders/service.go: where the logic goes
--   Rules:
--   - Amounts are in cents
--   Functions:
--   Total (internal/orders/service.go)
--     does: adds up the items, then applies one discount
--     uses: pricing.BestDiscount
local function parse(lines)
  local plan, section = { goal = {}, files = {}, rules = {}, functions = {} }, nil
  for _, line in ipairs(lines) do
    local title, rest = line:match("^#*%s*(%a+):%s*(.*)$")
    local entry = plan.functions[#plan.functions]
    if title and plan[title:lower()] then
      section = title:lower()
      line = rest
    end
    if not section or vim.trim(line) == "" then
      -- nothing to keep
    elseif section == "files" then
      local path = line:match("^%s*[-*]%s+`?([^:`]+)")
      if path then
        table.insert(plan.files, { path = vim.trim(path), line = line })
      end
    elseif section ~= "functions" then
      table.insert(plan[section], line)
    elseif line:find("^%s") and entry then
      table.insert(entry.lines, line)
    else
      local name, path = line:match("^[-*%s]*`?([%w_.:]+)[`()]*%s*%(?`?([^)`]*)")
      -- `Service.Total` is the function Total
      name = name and name:match("[%w_]+$")
      table.insert(plan.functions, { name = name, path = path or "", lines = { line } })
    end
  end
  return plan
end

-- The plan that names the function, else the one that lists the open file, the one changed last where several do.
-- And its entry for the function.
local function plan_of(job, name)
  local file, best, entry, rank, changed = vim.fs.relpath(job.root, job.path), nil, nil, 0, 0
  for dir in vim.fs.dir(vim.fs.joinpath(job.root, ".tasks")) do
    local path = vim.fs.joinpath(job.root, ".tasks", dir, "brief.md")
    local stat = vim.uv.fs_stat(path)
    -- the filter does not see a plan, which git ignores, so a link to another file is none
    if stat and vim.uv.fs_realpath(path) == path then
      local plan, found = parse(vim.fn.readfile(path)), nil
      for _, item in ipairs(plan.functions) do
        if name and item.name == name and (item.path == "" or item.path == file) then
          found = item
        end
      end
      local listed = vim.iter(plan.files):any(function(item)
        return item.path == file
      end)
      local r = found and 2 or listed and 1 or 0
      if r > rank or r > 0 and r == rank and stat.mtime.sec > changed then
        best, entry, rank, changed = plan, found, r, stat.mtime.sec
      end
    end
  end
  return best, entry
end

-- Adds the parts of the file that hold one of the names.
local function share(job, names, title, path)
  local file = read(job, path)
  for row, line in ipairs(file.lines) do
    for col, word in line:gmatch("()([%w_]+)") do
      local part = names[word] and part_at(file, row - 1, col - 1)
      if part then
        add(job, title, path, part)
      end
    end
  end
end

-- Puts the plan of the function into `job.plan`, adds the names of its entry, and gives back the files that it lists.
local function follow(job, name, names)
  local plan, entry = plan_of(job, name)
  local paths, out = {}, {}
  if not plan then
    return paths
  end
  local function section(title, lines)
    if #lines > 0 then
      vim.list_extend(vim.list_extend(out, { title }), lines)
    end
  end
  local listed = {}
  for _, item in ipairs(plan.files) do
    local full = vim.fs.normalize(vim.fs.joinpath(job.root, item.path))
    local path = vim.uv.fs_realpath(full)
    if path and vim.fn.isdirectory(path) == 0 and allowed(job, full, path) then
      paths[#paths + 1] = path
      listed[#listed + 1] = item.line
    end
  end
  section("Goal:", plan.goal)
  section("Files:", listed)
  section("Rules:", plan.rules)
  section("This function:", entry and entry.lines or {})
  job.plan = table.concat(out, "\n")
  for i, line in ipairs(entry and entry.lines or {}) do
    local uses = line:match("^%s*uses:(.*)")
    for word in (uses or i > 1 and line or ""):gmatch("[%w_.:]+") do
      word = word:match("[%w_]+$")
      if word and (uses or wordy(word)) then
        names[word] = true
      end
    end
  end
  return paths
end

local function run(job, fn)
  local file = read(job, job.path)
  local first = M.with_comment(fn.node:tree():root(), file.lines, fn.top)
  local own = M.name_of(fn.node)
  local names = {} -- what the open files are searched for
  local seen, texts, requests = {}, {}, {}
  if own then
    local text = vim.treesitter.get_node_text(own, job.buf)
    seen[text], names[text] = true, true
  end
  each_name(fn.node, job.buf, fn.top, fn.er, function(node, text)
    if not seen[text] then
      local row, col = node:start()
      seen[text] = true
      texts[#texts + 1] = text
      requests[#requests + 1] = lookup(DEFINITION, job.path, file, row, col)
    end
  end)
  -- a server knows no position in a comment, so its words are looked up by name
  local commented = #requests + 1
  local function words(from, to)
    for row = from, to do
      for word in (file.lines[row + 1] or ""):gmatch("[%w_]+") do
        if not seen[word] and wordy(word) then
          seen[word] = true
          texts[#texts + 1] = word
          requests[#requests + 1] = {
            method = SYMBOL,
            params = function()
              return { query = word }
            end,
          }
        end
      end
    end
  end
  words(first, fn.top - 1)
  words(fn.top + 1, fn.er)
  local planned = follow(job, own and vim.treesitter.get_node_text(own, job.buf), names)

  loaded(job)
  if fn.code and own then
    show_uses(job, fn, own)
  end
  local parts = {}
  for i, places in ipairs(ask(job, requests)) do
    local text = texts[i]
    if i < commented then
      names[text] = #places == 0 and wordy(text) or nil
    else
      -- the search is a loose one, and the name of a symbol can be `pricing.Rule` or `total()`
      places = vim.tbl_filter(function(place)
        return place.symbol:gsub("%(.*", ""):match("[%w_]+$") == text
      end, places)
      places = #places <= SAME and places or {}
    end
    for _, place in ipairs(places) do
      local inside = place.path == job.path and place.row >= fn.top and place.row <= fn.er
      local part = not inside and define(job, place)
      if part then
        names[text] = true
        parts[#parts + 1] = part
      end
    end
  end

  seen, requests = {}, {}
  for _, part in ipairs(parts) do
    local target = read(job, part.path)
    each_name(part.node, target.text, part.first, part.last, function(node, text)
      local row, col = node:start()
      -- Python has one kind of node for each name, so there a capital tells a type
      local type_name = node:type() == "type_identifier" or node:type() == "identifier" and text:find("^%u")
      if type_name and row <= part.last and not seen[part.path .. text] then
        seen[part.path .. text] = true
        requests[#requests + 1] = lookup(DEFINITION, part.path, target, row, col)
      end
    end)
  end
  for _, places in ipairs(ask(job, requests)) do
    for _, place in ipairs(places) do
      define(job, place)
    end
  end

  for _, path in ipairs(planned) do
    share(job, names, "File of the plan", path)
  end
  for _, path in ipairs(job.open) do
    if allowed(job, vim.api.nvim_buf_get_name(job.buffers[path]), path) then
      share(job, names, "Open file", path)
    end
  end
end

-- Gathers the context of the function `fn` (config.suggest) and calls `done` with its text, the plan, and
-- `{ count, shown = { at, text } }` for the uses of a function that has code. The rows `first` to `last` of the buffer
-- are sent already. Gives back a function that cancels.
function M.gather(buf, fn, root, first, last, done)
  local job = { buf = buf, root = root, path = M.path_of(buf), left = TOTAL, out = {}, plan = "" }
  job.files, job.allowed, job.sent, job.buffers, job.open = {}, {}, {}, {}, {}
  job.sent[job.path] = {}
  for row = first, last do
    job.sent[job.path][row] = true
  end
  local infos = vim.fn.getbufinfo({ buflisted = 1 })
  table.sort(infos, function(a, b)
    return a.lastused > b.lastused
  end)
  for _, info in ipairs(infos) do
    local path = vim.bo[info.bufnr].buftype == "" and M.path_of(info.bufnr)
    if path and not job.buffers[path] then
      job.buffers[path] = info.bufnr
      if path ~= job.path then
        job.open[#job.open + 1] = path
      end
    end
  end
  coroutine.wrap(function()
    -- the suggestion comes without the context rather than not at all
    local ok, err = xpcall(run, debug.traceback, job, fn)
    if not ok then
      vim.notify("Suggestion without its full context: " .. err, vim.log.levels.WARN)
    end
    done(table.concat(job.out, "\n"), job.plan, job.uses)
  end)()
  return function()
    job.cancelled = true
    if job.stop then
      job.stop()
    end
  end
end

return M
