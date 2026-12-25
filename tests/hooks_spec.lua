local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local core = vim.env.STRAPS_ROOT or root .. "/../straps"
vim.opt.rtp:prepend(core)
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. core .. "/lua/?.lua;" .. core .. "/lua/?/init.lua;" .. package.path
local assertions = 0
local function check(value, message)
  assertions = assertions + 1
  if tonumber(vim.env.STRAPS_RELATED_INVERT) == assertions then
    value, message = not value, "COUNTERFACTUAL=" .. assertions .. ": " .. message
  end
  assert(value, message)
end
local registry = require("straps.registry")
require("straps").setup({})
local plugin = require("straps_related")
local hooks = require("straps_related.hooks")
local paths = require("straps_related.paths")
local original_store = package.loaded["straps_related.store"]
local base = vim.fn.tempname()
local original_cwd = vim.fn.getcwd()
local original_home = vim.env.HOME
local project, ctx, commits, queries, rows, buffer
local function read(path, context, ok)
  return hooks.after_tool("read_file", { path = path }, "original", ok ~= false, context or ctx)
end
local function save(path, context) hooks.after_write(path, context or ctx) end
local function file(name)
  vim.fn.writefile({ "content" }, project .. "/" .. name)
  return project .. "/" .. name
end

before_each(function()
  vim.fn.mkdir(base .. "/project/.git", "p")
  project = vim.uv.fs_realpath(base .. "/project")
  vim.cmd.cd(vim.fn.fnameescape(project))
  for _, name in ipairs({ "target", "peer", "other", "fourth", 'quoted"name' }) do file(name) end
  buffer = vim.api.nvim_create_buf(false, true)
  vim.b[buffer].straps_session = true
  registry.ensure_scope(buffer)
  ctx = { bufnr = buffer, cancelled = function() return false end }
  commits, queries, rows = {}, {}, {}
  package.loaded["straps_related.store"] = {
    commit = function(p, targets) commits[#commits + 1] = { root = p, targets = vim.deepcopy(targets) } end,
    query = function(p, target) queries[#queries + 1] = { p, target }; return 4, rows end,
  }
  plugin.setup()
  hooks.start(ctx)
end)

after_each(function()
  vim.env.HOME = original_home
  hooks.finish(ctx, "error")
  vim.api.nvim_buf_delete(buffer, { force = true })
  package.loaded["straps_related.store"] = original_store
  vim.cmd.cd(vim.fn.fnameescape(original_cwd))
  vim.fn.delete(base, "rf")
end)

it("does not name semantic_search on a grep when semantic search is off", function()
  local result = hooks.after_tool("grep", { pattern = "one|two|three" }, "a.lua:1:x", true, ctx)
  check(result == nil, "grep result changed without semantic search")
  check(hooks.after_tool("grep", { pattern = "one" }, "no matches", true, ctx) == nil, "empty grep result changed")
end)

it("validates trusted idempotent setup without replacing existing hooks", function()
  local base_hook = registry.get("hook.after_write")
  local entry = registry.get("hook.after_tool.related")
  plugin.setup({ limit = 1 })
  check(plugin.config().limit == 1 and plugin.status().registered, "limit/status unavailable")
  check(vim.deep_equal(entry, registry.get("hook.after_tool.related")), "setup duplicated subscriber")
  check(vim.deep_equal(base_hook, registry.get("hook.after_write")), "setup replaced base hook")
  for _, value in ipairs({ 0, 6, 1.5, "5", math.huge }) do
    check(not pcall(plugin.setup, { limit = value }), "invalid limit accepted")
  end
  check(not pcall(plugin.setup, { unknown = true }), "unknown setting accepted")
  local previous = registry.set_active_scope(buffer)
  local ok = pcall(plugin.setup)
  registry.set_active_scope(previous)
  check(not ok, "session setup accepted")
end)

it("collects directed per-save operation counts with write priority and no read inflation", function()
  read("peer")
  read("peer")
  read("target")
  save("target")
  save("peer")
  save("target")
  check(#commits == 0, "committed before finish")
  hooks.finish(ctx, "ok")
  local targets = commits[1].targets
  check(commits[1].root == project and targets.target.writes == 2, "target save count wrong")
  check(targets.target.edges.peer.reads == 1 and targets.target.edges.peer.writes == 1, "peer operation counts wrong")
  check(targets.target.edges.target == nil and targets.peer.edges.target.writes == 1, "directed/self edge wrong")
end)

it("uses shared parallel contexts but isolates full runs and sessions", function()
  local child = { bufnr = buffer, cancelled = ctx.cancelled }
  read("peer", child)
  save("target", child)
  hooks.finish(child, "ok")
  check(#commits == 0, "parallel child closed run")
  hooks.finish(ctx, "ok")
  check(#commits == 1 and commits[1].targets.target.edges.peer.reads == 1, "parallel access lost")
  hooks.start(ctx)
  save("other")
  hooks.finish(ctx, "ok")
  check(next(commits[2].targets.other.edges) == nil, "prior run access leaked")
end)

it("discards unsuccessful endings and ignores failed reads", function()
  for _, reason in ipairs({ "cancelled", "error", "max_turns", "blank", "stalled" }) do
    hooks.start(ctx)
    read("peer")
    save("target")
    hooks.finish(ctx, reason)
  end
  check(#commits == 0, "unsuccessful run committed")
  hooks.start(ctx)
  read("peer", nil, false)
  save("target")
  hooks.finish(ctx, "ok")
  check(next(commits[1].targets.target.edges) == nil, "failed read learned")
end)

it("appends quoted historical counts once after nonempty results and excludes seen paths", function()
  read("target")
  rows = { { path = "peer", reads = 2, writes = 1 }, { path = 'quoted"name', reads = 0, writes = 2 },
    { path = "other", reads = 2, writes = 0 }, { path = "fourth", reads = 2, writes = 0 } }
  read("peer")
  local result = read("target")
  check(result and result:sub(1, 8) == "original" and result:find("Historical", 1, true), "original result/history absent")
  check(result:find('"quoted\\"name" reads=0 writes=2', 1, true) ~= nil, "path was not JSON quoted")
  check(not result:find('"peer"', 1, true) and result:find('"other"', 1, true), "seen filtering changed")
  check(read("target") == nil, "footer repeated after nonempty result")
  check(#result - #"original" <= 384, "footer exceeds byte bound")
end)

it("defaults to five hints from six eligible short paths and accepts the maximum", function()
  for i = 1, 6 do
    local name = "hint" .. i
    file(name)
    rows[#rows + 1] = { path = name, reads = 2, writes = 0 }
  end
  check(plugin.config().limit == 5, "default limit differs from five")
  for _, options in ipairs({ {}, { limit = 5 } }) do
    plugin.setup(options)
    hooks.start(ctx)
    local result = read("target")
    check(result and select(2, result:gsub("reads=", "")) == 5, "six eligible paths did not produce exactly five hints")
    check(not result:find('"hint6"', 1, true), "sixth candidate exceeded the maximum")
    check(#result - #"original" <= 384, "five-hint footer exceeds byte bound")
  end
  plugin.setup({ limit = 2 })
  hooks.start(ctx)
  local result = read("target")
  check(result and select(2, result:gsub("reads=", "")) == 2, "lower override did not produce exactly two hints")
end)

it("retains the byte bound when eligible paths exceed the budget", function()
  for _, prefix in ipairs({ "x", "y" }) do
    local name = string.rep(prefix, 240)
    file(name)
    rows[#rows + 1] = { path = name, reads = 2, writes = 0 }
  end
  local result = read("target")
  check(result and select(2, result:gsub("reads=", "")) == 1, "byte budget did not exclude the second long path")
  check(#result - #"original" <= 384, "long-path footer exceeds byte bound")
end)

it("caps paths and bytes without learning suggestions", function()
  local long = string.rep("x", 240)
  file(long)
  rows = { { path = long, reads = 2, writes = 0 }, { path = "peer", reads = 2, writes = 0 },
    { path = "other", reads = 2, writes = 0 }, { path = "fourth", reads = 2, writes = 0 } }
  plugin.setup({ limit = 1 })
  local result = read("target")
  check(result and #result - #"original" <= 384, "byte budget violated")
  check(select(2, result:gsub("reads=", "")) == 1, "limit exceeded")
  save("other")
  hooks.finish(ctx, "ok")
  check(commits[1].targets.other.edges.target.reads == 1 and commits[1].targets.other.edges[long] == nil, "hint learned as access")
end)

it("canonicalizes existing files and excludes unsafe outside and missing candidates", function()
  local outside = base .. "/outside"
  vim.fn.writefile({ "outside" }, outside)
  vim.uv.fs_symlink(project .. "/peer", project .. "/alias")
  vim.uv.fs_symlink(outside, project .. "/escape")
  check(paths.resolve(project, "./alias", project) == "peer", "symlink identity differs")
  for _, path in ipairs({ "missing", "escape", outside, "bad\nname", "file://peer", "." }) do
    check(paths.resolve(project, path, project) == nil, "unsafe path accepted")
  end
  rows = { { path = "missing", reads = 3, writes = 0 }, { path = "escape", reads = 3, writes = 0 },
    { path = "target", reads = 3, writes = 0 }, { path = "peer", reads = 1, writes = 0 } }
  check(read("target") == nil, "unsafe or unsupported candidate displayed")
end)

it("expands the home prefix without running or globbing the rest of the path", function()
  vim.env.HOME = vim.fs.dirname(project)
  check(paths.resolve(project, "~/project/peer", project) == "peer", "home path not resolved")
  check(paths.resolve(project, "~/project/pee*", project) == nil, "home path globbed")
  local command = "`touch ran`"
  file(command)
  read("peer")
  save("~/project/" .. command)
  check(vim.uv.fs_stat(project .. "/ran") == nil, "saved path ran a command")
  read("~/project/" .. command)
  check(vim.uv.fs_stat(project .. "/ran") == nil, "read path ran a command")
  hooks.finish(ctx, "ok")
  check(#commits == 1 and commits[1].targets[command] ~= nil, "literal backtick path not recorded")
end)

it("retains only the last 32 distinct accesses and abandons runaway turns", function()
  for i = 1, 33 do file("file" .. i); read("file" .. i) end
  save("target")
  hooks.finish(ctx, "ok")
  local edges = commits[1].targets.target.edges
  check(vim.tbl_count(edges) == 32 and edges.file1 == nil and edges.file33.reads == 1, "recent window wrong")
  hooks.start(ctx)
  for i = 1, 257 do file("file" .. i); read("file" .. i) end
  save("target")
  hooks.finish(ctx, "ok")
  check(#commits == 1, "runaway turn committed")
end)

local function glob(names)
  hooks.on_file_result("glob", { cwd = project, paths = names }, ctx)
end

local function deliver(path)
  read(path)
  hooks.on_file_result("read_file", { cwd = project, path = path }, ctx)
end

it("stores 200 matched paths per read file, read files first and nearest in reading order", function()
  local names = {}
  for i = 1, 300 do names[i] = ("match-%03d"):format(i); file(names[i]) end
  deliver("match-300")
  deliver("target")
  glob(names)
  deliver("match-299")
  hooks.finish(ctx, "ok")
  local targets = commits[1].targets
  local edges = targets.target.edges
  check(vim.tbl_count(edges) == 200, "read file did not store exactly 200 matches")
  check(edges["match-300"] and edges["match-299"], "a matched file that the agent read was dropped")
  check(edges["match-198"] and not edges["match-199"], "unread matches were not kept in match order")
  check(vim.tbl_count(targets["match-299"].edges) == 200, "a second read file has a different limit")
end)

it("keeps the matched files read nearest to a file when more than 200 were read", function()
  local names = {}
  for i = 1, 230 do names[i] = ("match-%03d"):format(i); file(names[i]) end
  glob(names)
  for _, name in ipairs(names) do deliver(name) end
  hooks.finish(ctx, "ok")
  local targets = commits[1].targets
  local first, last, middle = targets["match-001"].edges, targets["match-230"].edges, targets["match-110"].edges
  check(first["match-201"] and not first["match-202"], "the first read did not keep the next 200 reads")
  check(last["match-030"] and not last["match-029"], "the last read did not keep the previous 200 reads")
  check(middle["match-010"] and middle["match-210"] and not middle["match-009"] and not middle["match-211"],
    "a middle read did not keep 100 reads on each side")
end)

it("stores 200 paths per saved file and keeps the reads nearest to each save", function()
  for i = 1, 210 do
    file("read-" .. i)
    read("read-" .. i)
    if i == 180 or i % 30 == 0 then save("target") end
  end
  hooks.finish(ctx, "ok")
  local edges = commits[1].targets.target.edges
  check(vim.tbl_count(edges) == 200, "saved file did not store exactly 200 paths")
  check(edges["read-210"] and edges["read-191"] and not edges["read-190"], "the final save did not keep its nearest reads")
end)

it("reports the first failed commit once and still raises no error", function()
  local notices, notify = {}, vim.notify
  vim.notify = function(message, level) notices[#notices + 1] = { message, level } end
  package.loaded["straps_related.hooks"] = nil
  local fresh = require("straps_related.hooks")
  package.loaded["straps_related.store"].commit = function() error("straps-related: database is locked") end
  local finished = true
  for _ = 1, 2 do
    fresh.start(ctx)
    fresh.after_write("target", ctx)
    finished = pcall(fresh.finish, ctx, "ok") and finished
  end
  vim.notify = notify
  package.loaded["straps_related.hooks"] = hooks
  check(finished, "a failed commit raised an error")
  check(#notices == 1, "a failed commit did not notify exactly once")
  check(notices[1] and notices[1][1]:find("could not save this run's file history: database is locked; ", 1, true) ~= nil,
    "the notice omitted the reason")
  check(notices[1] and notices[1][2] == vim.log.levels.WARN, "the notice is not a warning")
end)

it("suppresses cancelled and changed-directory contexts", function()
  local cancelled = false
  ctx.cancelled = function() return cancelled end
  hooks.start(ctx)
  cancelled = true
  read("peer")
  check(#queries == 0, "cancelled context queried")
  cancelled = false
  hooks.start(ctx)
  vim.fn.mkdir(project .. "/nested", "p")
  vim.cmd.cd(vim.fn.fnameescape(project .. "/nested"))
  save(project .. "/target")
  hooks.finish(ctx, "ok")
  check(#commits == 0, "changed cwd committed")
end)

it("suppresses restricted unknown and child contexts", function()
  registry.grant(buffer, "spawn:gated")
  hooks.start(ctx)
  read("peer")
  save("target")
  hooks.finish(ctx, "ok")
  check(#queries == 0 and #commits == 0, "restricted context observed")
  local other = vim.api.nvim_create_buf(false, true)
  local unknown = { bufnr = other, cancelled = ctx.cancelled }
  hooks.start(unknown)
  read("peer", unknown)
  check(#queries == 0, "unknown context queried")
  vim.b[other].straps_session = true
  registry.ensure_scope(other, buffer)
  hooks.start(unknown)
  read("peer", unknown)
  check(#queries == 0, "spawned child queried")
  vim.api.nvim_buf_delete(other, { force = true })
end)

it("collects and suggests with a registered guard", function()
  registry.define({ name = "hook.guard.related_test", kind = "hook", source = "return function() end" }, { scope = "global" })
  hooks.start(ctx)
  rows = { { path = "peer", reads = 2, writes = 0 } }
  local result = read("target")
  save("other")
  hooks.finish(ctx, "ok")
  registry.remove("hook.guard.related_test", { scope = "global" })
  check(result and result:find('"peer" reads=2 writes=0', 1, true), "registered guard suppressed hints")
  check(#commits == 1 and commits[1].targets.other.edges.target.reads == 1, "registered guard suppressed learning")
end)

it("fails closed on session policy lookup errors and storage failures", function()
  local saved = registry.scope_parent
  registry.scope_parent = function() error("unknown policy") end
  hooks.start(ctx)
  read("peer")
  check(#queries == 0, "unknown policy queried")
  registry.scope_parent = saved
  hooks.start(ctx)
  package.loaded["straps_related.store"].query = function() error("storage unavailable") end
  check(pcall(read, "peer"), "storage query broke read")
  save("target")
  package.loaded["straps_related.store"].commit = function() error("storage unavailable") end
  check(pcall(hooks.finish, ctx, "ok"), "storage commit broke finish")
end)

teardown(function() print("\nASSERTIONS=" .. assertions) end)
