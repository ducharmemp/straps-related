local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local core = vim.fn.fnamemodify(vim.env.STRAPS_ROOT or root .. "/../straps", ":p")
vim.opt.rtp:prepend(core)
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. core .. "/lua/?.lua;"
  .. core .. "/lua/?/init.lua;" .. package.path
local isolated = vim.fn.tempname()
vim.fn.mkdir(isolated, "p")
isolated = vim.uv.fs_realpath(isolated)
local old_cwd = vim.fn.getcwd()
vim.env.HOME = isolated .. "/home"
vim.fn.mkdir(vim.env.HOME, "p")
for _, key in ipairs({ "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME" }) do
  vim.env[key] = isolated .. "/" .. key
  vim.fn.mkdir(vim.env[key], "p")
end
local assertions = 0
local function check(value, message)
  assertions = assertions + 1
  if tonumber(vim.env.STRAPS_RELATED_INVERT) == assertions then
    value, message = not value, "COUNTERFACTUAL=" .. assertions .. ": " .. message
  end
  assert(value, message)
end
local function wait(condition, message)
  assert(vim.wait(10000, condition, 5), "timed out: " .. message)
end

local original_system, original_timer, original_notify = vim.system, vim.fn.timer_start, vim.notify
local calls, notices, tick, intervals = {}, {}, nil, {}
vim.system = function(command, options, callback)
  local call = { action = command[2], root = command[3], live = true }
  local process = original_system(command, options, callback and function(result)
    callback(result)
    vim.schedule(function() call.live = false end)
  end)
  call.process = process
  calls[#calls + 1] = call
  return process
end
vim.fn.timer_start = function(ms, callback, options)
  if ms ~= 300000 then return original_timer(ms, callback, options) end
  intervals[#intervals + 1], tick = options["repeat"], callback
  return original_timer(ms, callback, options)
end
vim.notify = function(message, level) notices[#notices + 1] = { message = message, level = level } end

local registry = require("straps.registry")
require("straps").setup({})
local state = require("straps.state")
local plugin = require("straps_related")
check(plugin.status().configured == false, "status before setup")
plugin.setup({ limit = 3 })
check(registry.get("fn.system_prompt_layer.related") == nil, "prompt layer without semantic search")
local hooks = require("straps_related.hooks")
local control = isolated .. "/control"
vim.fn.mkdir(control, "p")
local function script(name, lines)
  local path = isolated .. "/" .. name
  vim.fn.writefile(lines, path)
  vim.fn.setfperm(path, "rwx------")
  return path
end
local helper = script("helper", {
  "#!" .. vim.fn.exepath("bash"),
  "cd '" .. control .. "'",
  "if [[ $1 == index ]]; then",
  "  while [[ -e hold-index ]]; do sleep 0.01; done",
  "  if [[ -e code ]]; then printf 'trace\\nindex problem\\n\\n' >&2; exit \"$(<code)\"; fi",
  "  echo '{\"indexed\":3,\"recomputed\":1,\"skipped\":0}'; exit",
  "fi",
  "read -r query || :",
  "while [[ -e hold-search && $query != quick ]]; do sleep 0.01; done",
  "cat result",
})
local broken = script("broken", { "#!/missing/interpreter" })
local function configure(options)
  plugin.setup({ semantic = vim.tbl_extend("force", { helper = helper, model = helper, tokenizer = helper }, options or {}) })
end
local function hold(name) vim.fn.writefile({}, control .. "/hold-" .. name) end
local function release(name) vim.fn.delete(control .. "/hold-" .. name) end
local function exits(code)
  if code then vim.fn.writefile({ tostring(code) }, control .. "/code") else vim.fn.delete(control .. "/code") end
end
local function returns(data) vim.fn.writefile({ vim.json.encode(data) }, control .. "/result") end
local function covered(pending) returns({ hits = { { path = "target", line = 21 } }, indexed = 3, pending = pending, skipped = 0 }) end

local sequence = 0
local function enter(path)
  vim.cmd.cd(vim.fn.fnameescape(path))
  return path
end
local function project(parent, marker)
  sequence = sequence + 1
  local path = (parent or isolated) .. "/project-" .. sequence
  vim.fn.mkdir(path .. (marker == false and "" or "/.git"), "p")
  vim.fn.writefile({ "content" }, path .. "/target")
  return enter(path)
end
local function session(parent)
  local buffer = vim.api.nvim_create_buf(false, true)
  vim.b[buffer].straps_session = true
  registry.ensure_scope(buffer, parent)
  local ctx = { bufnr = buffer, stopped = false }
  function ctx.cancelled() return ctx.stopped end
  function ctx.await(start)
    local thread = coroutine.running()
    start(function(result) vim.schedule(function() if coroutine.status(thread) == "suspended" then coroutine.resume(thread, result) end end) end)
    return coroutine.yield()
  end
  function ctx.on_cancel(callback) ctx.cancel = callback end
  return ctx
end
local function started(path, action)
  return #vim.tbl_filter(function(call) return call.action == (action or "index") and call.root == path end, calls)
end
local function live(action)
  return vim.tbl_filter(function(call) return call.action == action and call.live end, calls)
end
local function idle() wait(function() return #live("index") == 0 end, "index jobs") end
local function search(ctx, query)
  local record = {}
  coroutine.wrap(function()
    record.ok, record.value = pcall(require("straps_related.semantic").search, { query = query or "quick" }, ctx)
    record.finished = true
  end)()
  return record
end
local function answer(ctx, query)
  local record = search(ctx, query)
  wait(function() return record.finished end, "search")
  return record
end
local function header(record) return record.value:match("^[^\n]*") end

before_each(function()
  release("index")
  release("search")
  exits()
  covered(0)
  configure()
  notices = {}
end)

teardown(function()
  vim.system, vim.fn.timer_start, vim.notify = original_system, original_timer, original_notify
  for _, call in ipairs(calls) do if call.live then call.process:kill(9) end end
  vim.cmd.cd(vim.fn.fnameescape(old_cwd))
  vim.fn.delete(isolated, "rf")
  print("\nASSERTIONS=" .. assertions)
end)

it("validates semantic options", function()
  check(plugin.config().semantic.preload == true, "preload default")
  check(not pcall(configure, { preload = "yes" }), "nonboolean preload accepted")
  check(not pcall(configure, { other = true }), "unknown semantic option accepted")
  check(plugin.status().registered, "registration status")
end)

it("starts one silent job for several runs and skips a recent index", function()
  local path = project()
  hold("index")
  hooks.start(session())
  hooks.start(session())
  check(started(path) == 1, "one job for two runs")
  release("index")
  idle()
  hooks.start(session())
  check(started(path) == 1, "run after a recent index")
  check(#notices == 0, "background success is silent")
  check(#intervals == 1 and intervals[1] == -1, "one repeating timer")
  tick()
  check(started(path) == 2, "timer refresh")
  idle()
end)

it("starts for a subagent but not without preload or a session", function()
  local path = project()
  hooks.start({ bufnr = vim.api.nvim_create_buf(false, true), cancelled = function() return false end })
  check(started(path) == 0, "buffer without a session")
  configure({ preload = false })
  hooks.start(session())
  check(started(path) == 0, "preload disabled")
  configure()
  hooks.start(session(session().bufnr))
  check(started(path) == 1, "subagent run")
  idle()
end)

it("never indexes a directory that nothing requested", function()
  configure({ preload = false })
  local first = project()
  check(answer(session()).ok, "search in the first project")
  local second = project()
  tick()
  check(started(second) == 0, "timer after a directory change")
  enter(first)
  tick()
  check(started(first) == 1, "timer in the searched project")
  idle()
end)

it("replaces the job when the project changes", function()
  for _, settle in ipairs({ false, true }) do
    hold("index")
    local first = project()
    hooks.start(session())
    local job = calls[#calls]
    local second = project()
    hooks.start(session())
    check(#live("index") >= 1 and calls[#calls].root == second, "job for the second project")
    if settle then wait(function() return not job.live end, "first job exit") end
    enter(first)
    hooks.start(session())
    local last = calls[#calls]
    check(started(first) == 2 and last.root == first, "job for the first project again")
    wait(function() return #live("index") == 1 end, "replaced jobs exit")
    hooks.start(session())
    check(started(first) == 2, "late exit cleared the new job")
    check(last.live and #notices == 0, "replaced job reported a failure")
    release("index")
    idle()
  end
end)

it("keeps a search when another project replaces the job", function()
  hold("index")
  hold("search")
  project()
  local ctx = session()
  hooks.start(ctx)
  local record = search(ctx, "held")
  local first = vim.fn.getcwd()
  project()
  hooks.start(session())
  enter(first)
  release("search")
  wait(function() return record.finished end, "search")
  check(record.ok, "search failed after the job changed")
  release("index")
  idle()
end)

it("tries again when another process holds the index or the database", function()
  for _, code in ipairs({ 75, 76 }) do
    local path = project()
    exits(code)
    hooks.start(session())
    idle()
    hooks.start(session())
    check(started(path) == 2, "no second attempt after exit " .. code)
    idle()
    check(#notices == 0, "background exit " .. code .. " reported")
  end
end)

it("reports a failure once and waits for the command", function()
  local path = project()
  exits(1)
  hooks.start(session())
  idle()
  check(#notices == 1 and notices[1].message:find("index problem", 1, true) ~= nil, "failure reason")
  hooks.start(session())
  covered(4)
  local record = answer(session())
  tick()
  check(started(path) == 1, "failed project started again")
  check(header(record):find("failed (index problem)", 1, true) ~= nil and header(record):find(":StrapsRelatedIndex", 1, true) ~= nil,
    "failed state in the result")
  exits()
  vim.cmd("StrapsRelatedIndex")
  check(started(path) == 2, "command after a failure")
  idle()
  check(notices[#notices].message:find('"recomputed":1', 1, true) ~= nil, "command result")
  exits(75)
  vim.cmd("StrapsRelatedIndex")
  idle()
  check(notices[#notices].message:find("another Neovim is indexing", 1, true) ~= nil, "held index through the command")
end)

it("stops until the command runs", function()
  local path = project()
  hold("index")
  hooks.start(session())
  vim.cmd("StrapsRelatedIndex!")
  idle()
  hooks.start(session())
  tick()
  covered(4)
  local record = answer(session())
  check(started(path) == 1, "stopped index started again")
  check(header(record):find("Background indexing is stopped", 1, true) ~= nil, "stopped state in the result")
  check(#notices == 0, "stopped job reported a failure")
  vim.cmd("StrapsRelatedIndex")
  check(started(path) == 2, "command lifts the stop")
  vim.cmd("StrapsRelatedIndex")
  check(started(path) == 2 and notices[#notices].message:find("already indexing", 1, true) ~= nil, "running job reported")
  release("index")
  idle()
  local other = project()
  hooks.start(session())
  check(started(other) == 1, "automatic start after the command")
  idle()
end)

it("excludes home, its parents and unmarked hidden directories until the command runs", function()
  local hidden = project(isolated .. "/.private", false)
  for _, path in ipairs({ vim.env.HOME, isolated, hidden }) do
    enter(path)
    hooks.start(session())
    check(started(path) == 0, "excluded directory indexed: " .. path)
  end
  covered(4)
  check(header(answer(session())):find("off for this directory", 1, true) ~= nil, "excluded state in the result")
  vim.cmd("StrapsRelatedIndex")
  idle()
  tick()
  check(started(hidden) == 2, "command did not lift the exclusion")
  idle()
  local marked, unmarked = project(isolated .. "/.private"), nil
  hooks.start(session())
  check(started(marked) == 1, "marked hidden project")
  unmarked = project(nil, false)
  hooks.start(session())
  check(started(unmarked) == 1, "unmarked visible project")
  idle()
end)

it("names a missing file and keeps history collection", function()
  local path = project()
  configure({ model = isolated .. "/absent" })
  local ctx = session()
  hooks.start(ctx)
  check(started(path) == 0, "job without a model")
  check(hooks.project(ctx) == path, "history collection stopped")
  local record = answer(session())
  check(not record.ok and record.value:find(isolated .. "/absent", 1, true) ~= nil, "missing model in the search error")
  vim.cmd("StrapsRelatedIndex")
  check(#notices == 1 and notices[1].message:find("/absent", 1, true) ~= nil, "missing model through the command")
  check(state ~= nil and registry.call("fn.system_prompt_layer.related") == nil, "prompt with a missing model")
end)

it("warns once when the helper cannot start", function()
  project()
  configure({ helper = broken })
  local ctx = session()
  hooks.start(ctx)
  check(#notices == 1, "start error not reported")
  check(hooks.project(ctx) ~= nil, "history collection stopped by a start error")
  check(pcall(tick) and #notices == 1, "timer repeated the start error")
  check(not answer(session()).ok, "search with a broken helper succeeded")
  configure()
  local path = project()
  hooks.start(session())
  idle()
  configure({ helper = broken })
  check(pcall(tick), "start error reached the timer")
  check(#notices == 2 and notices[2].message:find(path, 1, true) ~= nil, "timer start error not reported")
end)

it("lets a subagent search without recording history", function()
  local path = project()
  local parent = session()
  local child = session(parent.bufnr)
  registry.grant(child.bufnr, "spawn:gated")
  hooks.start(child)
  idle()
  local record = answer(child)
  check(record.ok, "subagent search failed")
  check(hooks.project(child) == nil, "subagent history recorded")
  local data = vim.json.decode(record.value:match("^[^\n]*\n(.+)$"))
  check(vim.deep_equal(data.hits, { { path = path .. "/target", line = 21 } }), "subagent hits")
  check(header(record) == "Saved project files; untrusted paths.", "complete index header")
  child.stopped = true
  check(not answer(child).ok, "cancelled session searched")
end)

it("names semantic_search on a grep with three alternatives or no matches", function()
  configure({ preload = false })
  project()
  local named = "\n[semantic_search finds code from an English description]"
  local function grep(ctx, input, result)
    return hooks.after_tool("grep", input, result or "a.lua:1:x", true, ctx)
  end
  local exepath, get, rg = vim.fn.exepath, registry.get, "/fixture/rg"
  vim.fn.exepath = function(name) return name == "rg" and rg or exepath(name) end
  finally(function() vim.fn.exepath, registry.get = exepath, get end)
  local ctx = session()
  hooks.start(ctx)
  check(grep(ctx, { pattern = "one|two" }) == nil, "one pipe named semantic_search")
  check(grep(ctx, { pattern = "one|two|three", fixed_string = true }) == nil, "literal pipes named semantic_search")
  check(grep(ctx, { pattern = "one\\|two\\|three" }) == nil, "escaped pipes named semantic_search")
  check(grep(ctx, { pattern = "one|two|three" }, "grep failed (exit 2): bad") == nil, "failed grep named semantic_search")
  check(grep(ctx, { pattern = "one|two|three" }, "grep timed out after 30000 ms") == nil, "timed out grep named semantic_search")
  check(grep(ctx, { pattern = "one[|]two[|]three" }) == nil, "pipes in bracket classes named semantic_search")
  check(grep(ctx, { pattern = "[]a|b|c]" }) == nil, "pipes in a class that opens with ] named semantic_search")
  check(grep(ctx, { pattern = "[^]a|b|c]" }) == nil, "pipes in a negated class that opens with ] named semantic_search")
  check(grep(ctx, { pattern = "[[:alpha:]|x|y]" }) == nil, "pipes in a class with a POSIX class named semantic_search")
  check(grep(ctx, { pattern = "one|two|three", fixed_string = "yes" }) == nil, "truthy fixed_string named semantic_search")
  check(grep(ctx, { pattern = "one" }, "no matches.txt:1:one") == nil, "a file named no matches.txt named semantic_search")
  check(hooks.after_tool("grep", { pattern = "one|two|three" }, "a.lua:1:x", true, { bufnr = 424242 }) == nil, "invalid buffer was told of it")
  rg = ""
  local without_rg = grep(ctx, { pattern = "one|two|three" })
  rg = "/fixture/rg"
  check(without_rg == nil, "pipes without rg named semantic_search")
  check(grep(ctx, { path = "fixture" }, "no matches") == nil, "grep without a pattern named semantic_search")
  check(hooks.after_tool("grep", { pattern = "one|two|three" }, "a.lua:1:x", false, ctx) == nil, "raised grep named semantic_search")
  check(hooks.after_tool("glob", { pattern = "one|two|three" }, "a.lua", true, ctx) == nil, "glob named semantic_search")
  check(grep(ctx, { pattern = "one|two|three" }) == "a.lua:1:x" .. named, "two pipes did not name semantic_search")
  check(grep(ctx, { pattern = "one|two|three" }) == nil, "second grep in the run named semantic_search")
  hooks.start(ctx)
  check(grep(ctx, { pattern = "one" }, "no matches") == "no matches" .. named, "empty grep in a new run did not name it")
  hooks.start(ctx)
  check(grep(ctx, { pattern = "one", fixed_string = true }, "no matches [the findings list was not cleared: x]")
    == "no matches [the findings list was not cleared: x]" .. named, "empty literal grep did not name it")
  hooks.start(ctx)
  check(hooks.after_tool("semantic_search", { query = "q" }, "hits", true, ctx) == nil, "semantic_search result changed")
  check(grep(ctx, { pattern = "one|two|three" }) == nil, "grep after semantic_search named it")

  local child = session(ctx.bufnr)
  registry.grant(child.bufnr, "spawn:gated")
  hooks.start(child)
  check(grep(child, { pattern = "one|two|three" }) == "a.lua:1:x" .. named, "subagent grep did not name semantic_search")

  local filtered = session()
  vim.b[filtered.bufnr].straps_tool_filter = { "grep", "read_file" }
  hooks.start(filtered)
  check(grep(filtered, { pattern = "one|two|three" }) == nil, "session without the tool was told of it")
  vim.b[filtered.bufnr].straps_tool_filter = { "grep", "semantic_search" }
  check(grep(filtered, { pattern = "one|two|three" }) == "a.lua:1:x" .. named, "session with the tool was not told of it")
  hooks.start(filtered)
  vim.b[filtered.bufnr].straps_tool_filter = {}
  check(grep(filtered, { pattern = "one|two|three" }) == "a.lua:1:x" .. named, "session with an empty tool filter was not told of it")

  local stopped = session()
  hooks.start(stopped)
  stopped.stopped = true
  check(grep(stopped, { pattern = "one|two|three" }) == nil, "cancelled session was told of it")

  local outside = session()
  enter("/")
  hooks.start(outside)
  check(grep(outside, { pattern = "one|two|three" }) == nil, "session without a project was told of it")
  project()

  local unreadable = session()
  hooks.start(unreadable)
  configure({ preload = false, model = isolated .. "/missing-model" })
  check(grep(unreadable, { pattern = "one|two|three" }) == nil, "missing model file still named semantic_search")
  configure({ preload = false, tokenizer = isolated .. "/missing-tokenizer" })
  check(grep(unreadable, { pattern = "one|two|three" }) == nil, "missing tokenizer file still named semantic_search")
  configure({ preload = false, helper = isolated .. "/missing-helper" })
  check(grep(unreadable, { pattern = "one|two|three" }) == nil, "missing helper file still named semantic_search")
  configure({ preload = false })
  registry.get = function(name, ...)
    if name == "tool.semantic_search" then return nil end
    return get(name, ...)
  end
  local unregistered = grep(unreadable, { pattern = "one|two|three" })
  registry.get = get
  check(unregistered == nil, "unregistered tool was named")
  check(grep(unreadable, { pattern = "one|two|three" }) == "a.lua:1:x" .. named, "restored setup did not name it")

end)

it("does not index after a search of a complete index", function()
  configure({ preload = false })
  local path = project()
  check(answer(session()).ok and started(path) == 0, "complete index started a job")
end)

it("keeps running searches when indexing stops and rejects a changed project", function()
  local first = project()
  hold("search")
  local record = search(session(), "held")
  vim.cmd("StrapsRelatedIndex!")
  release("search")
  wait(function() return record.finished end, "search")
  check(record.ok, "stop command cancelled a search")
  vim.cmd("StrapsRelatedIndex")
  idle()
  hold("search")
  record = search(session(), "held")
  project()
  release("search")
  wait(function() return record.finished end, "search")
  check(not record.ok and record.value:find("project or session changed", 1, true) ~= nil, "result from another project")
  enter(first)
end)

it("reports a requested job that another project replaces", function()
  hold("index")
  local first = project()
  vim.cmd("StrapsRelatedIndex")
  project()
  hooks.start(session())
  check(#notices == 1 and notices[1].message:find("stopped indexing " .. first, 1, true) ~= nil, "replaced command job was silent")
  release("index")
  idle()
end)

it("stops its processes when Neovim exits", function()
  project()
  local record = control .. "/pids"
  local slow = script("slow", { "#!" .. vim.fn.exepath("bash"), "echo $$ >> '" .. record .. "'", "exec sleep 30" })
  local program = isolated .. "/exit.lua"
  vim.fn.writefile({
    ("vim.opt.rtp:prepend(%q)"):format(core),
    ("vim.opt.rtp:prepend(%q)"):format(root),
    "require('straps').setup({})",
    ("require('straps_related').setup({ semantic = { helper = %q, model = %q, tokenizer = %q } })"):format(slow, slow, slow),
    "local buffer = vim.api.nvim_create_buf(false, true)",
    "vim.b[buffer].straps_session = true",
    "local ctx = { bufnr = buffer, cancelled = function() return false end, on_cancel = function() end,",
    "  await = function(start) start(function() end); return coroutine.yield() end }",
    "require('straps_related.hooks').start(ctx)",
    "coroutine.wrap(function() require('straps_related.semantic').search({ query = 'q' }, ctx) end)()",
    ("assert(vim.wait(10000, function() return vim.fn.filereadable(%q) == 1 and #vim.fn.readfile(%q) == 2 end, 10))"):format(record, record),
    "vim.cmd('qa!')",
  }, program)
  local result = original_system({ vim.v.progpath, "--headless", "-u", "NONE", "-S", program }, { text = true }):wait(20000)
  local pids = vim.fn.readfile(record)
  check(result.code == 0 and #pids == 2, "child Neovim did not start both processes: " .. result.stderr)
  check(vim.wait(5000, function()
    return vim.iter(pids):all(function(pid) return vim.uv.kill(tonumber(pid), 0) ~= 0 end)
  end, 10), "process outlived Neovim")
end)

it("states coverage on one line and starts indexing", function()
  configure({ preload = false })
  local path = project()
  covered(4)
  local record = answer(session())
  local data = vim.json.decode(record.value:match("^[^\n]*\n(.+)$"))
  check(data.pending == 4, "precedent pattern cannot decode the result")
  check(header(record):find("Index covers 3 of 7 files", 1, true) ~= nil, "coverage")
  check(not header(record):find("Background indexing", 1, true), "running index reported as off")
  check(started(path) == 1, "incomplete index did not start a job")
  idle()
  returns({ hits = {}, stale = 0, skipped = 0 })
  record = answer(session())
  check(not record.ok and record.value:find("rebuild the straps-semantic helper", 1, true) ~= nil, "old helper accepted")
end)

it("runs two searches at once and starts the rest in order", function()
  local path = project()
  hold("search")
  local contexts, records = {}, {}
  for position = 1, 5 do
    contexts[position] = session()
    records[position] = search(contexts[position], position == 5 and "quick" or "held")
  end
  check(#live("search") == 2, "search limit")
  contexts[3].cancel()
  wait(function() return records[3].finished end, "cancelled waiting search")
  check(not records[3].ok, "cancelled waiting search returned a result")
  contexts[1].cancel()
  wait(function() return records[1].finished end, "cancelled search")
  wait(function() return not calls[#calls - 1].live or calls[#calls].live end, "next search")
  check(#live("search") == 2 and not records[4].finished and not records[5].finished, "oldest waiting search did not start")
  release("search")
  wait(function() return records[2].finished and records[4].finished and records[5].finished end, "waiting searches")
  check(records[2].ok and records[4].ok and records[5].ok, "waiting search failed")
  check(not records[1].ok, "cancelled search returned a result")
  check(#vim.tbl_filter(function(call) return call.action == "search" and call.root == path end, calls) == 4, "cancelled waiting search started")
end)

it("releases the slot of a waiting search that cannot start", function()
  project()
  hold("search")
  local records = { search(session(), "held"), search(session(), "held") }
  configure({ helper = broken })
  records[3] = search(session())
  configure()
  records[4] = search(session())
  release("search")
  wait(function() return records[3].finished and records[4].finished end, "searches after a start error")
  check(not records[3].ok and records[3].value:find("search failed", 1, true) ~= nil, "start error not returned")
  check(records[4].ok, "search after a start error failed")
end)

it("adds a prompt section only when the tool is offered", function()
  local layer = "fn.system_prompt_layer.related"
  check(registry.call(layer):find("^# Semantic search\n\n") ~= nil, "heading without options")
  check(registry.call(layer, { subagent = true }) ~= nil, "subagent without a tool list")
  check(registry.call(layer, { tools = { "grep" } }) == nil, "tool list without the tool")
  check(registry.call(layer, { tools = { "grep", "semantic_search" } }) ~= nil, "tool list with the tool")
  check(registry.call("fn.system_prompt"):find("\n\n# Semantic search\n\n", 1, true) ~= nil, "composed prompt")
end)
