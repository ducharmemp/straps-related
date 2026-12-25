local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local core = vim.fn.fnamemodify(vim.env.STRAPS_ROOT or root .. "/../straps", ":p")
vim.opt.rtp:prepend(core)
vim.opt.rtp:prepend(root)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. core .. "/lua/?.lua;"
  .. core .. "/lua/?/init.lua;" .. package.path
local isolated = vim.fn.tempname()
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
local straps = require("straps").setup({ max_turns = 20, after_write_diagnostics = false })
straps.config.session_dir = isolated .. "/sessions"
local registry = require("straps.registry")
local state = require("straps.state")
local loop = require("straps.loop")
require("straps_related").setup({ limit = 3 })
local store = require("straps_related.store")
_G.related_integration = { scripts = {}, results = {}, endings = {}, saved = {} }
registry.define({ name = "hook.confirm", kind = "hook", source = "return function() return true end" })
registry.define({ name = "fn.provider", kind = "fn", source = [=[
return function(_, ctx)
  local fixture = _G.related_integration
  local script = fixture.scripts[ctx.bufnr]
  script.index = script.index + 1
  local batch = script.batches[script.index]
  if batch then return { stop_reason = "tool_use", content = batch } end
  if script.inspect then script.inspect() end
  if script.ending == "error" then error("integration provider failure") end
  if script.ending == "cancelled" then require("straps.loop").stop(ctx.bufnr) end
  ctx.emit({ type = "text_delta", text = "integration complete" })
  return { stop_reason = "end_turn", content = { { type = "text", text = "integration complete" } } }
end
]=] })
registry.define({ name = "hook.guard.integration", kind = "hook", source = [=[
return function(op, name, _, _, _, ctx)
  if op ~= "after" then return end
  local fixture = _G.related_integration.scripts[ctx.bufnr]
  local replacement = fixture.filtered and fixture.filtered[name]
  if replacement == false then return false, "fixture withheld" end
  return replacement
end
]=] })
registry.define({ name = "hook.after_tool.integration", kind = "hook", source = [=[
return function(name, input, result, ok, ctx)
  local results = _G.related_integration.results[ctx.bufnr]
  results[#results + 1] = { name = name, input = input, result = result, ok = ok }
end
]=] })
registry.define({ name = "hook.after_write.integration", kind = "hook", source = [=[
return function(path)
  _G.related_integration.saved[path] = table.concat(vim.fn.readfile(path), "\n")
end
]=] })
registry.define({ name = "hook.on_run_end.integration", kind = "hook", source = [=[
return function(ctx, reason) _G.related_integration.endings[ctx.bufnr] = reason end
]=] })
local sequence = 0
local function project()
  sequence = sequence + 1
  local path = isolated .. "/project-" .. sequence
  vim.fn.mkdir(path .. "/.git", "p")
  for _, name in ipairs({ "target.txt", "other.txt", "third.txt" }) do
    vim.fn.writefile({ "original " .. name }, path .. "/" .. name)
  end
  vim.cmd.cd(vim.fn.fnameescape(path))
  return path
end
local call_id = 0
local function tool(name, input)
  call_id = call_id + 1
  return { { type = "tool_use", id = "related-" .. call_id, name = name, input = input } }
end
local function read(path, extra)
  return tool("read_file", vim.tbl_extend("force", { path = path }, extra or {}))
end
local function write(path, content)
  return tool("write_file", { path = path, content = content or "changed\n" })
end
local function run(batches, options)
  options = options or {}
  local buffer = options.buffer or state.new_session()
  _G.related_integration.scripts[buffer] = { batches = batches, index = 0, ending = options.ending,
    inspect = options.inspect, filtered = options.filtered }
  _G.related_integration.results[buffer] = {}
  _G.related_integration.endings[buffer] = nil
  state.append(buffer, "user", nil, "Exercise related files integration " .. call_id)
  loop.start(buffer)
  check(vim.wait(10000, function() return not loop.running(buffer) end, 10), "real loop did not finish")
  check(_G.related_integration.endings[buffer] == (options.ending or "ok"), "unexpected real loop ending")
  return buffer, _G.related_integration.results[buffer]
end
local function query(path, target)
  local total, rows = store.query(path, target or "target.txt")
  return total, rows
end
local function find(rows, path)
  for _, row in ipairs(rows) do if row.path == path then return row end end
end

it("commits successful real reads and saved writes only after the completed run", function()
  local path = project()
  local total_before
  local _, results = run({ read(path .. "/other.txt"), write(path .. "/target.txt") }, {
    inspect = function() total_before = query(path) end,
  })
  local total, rows = query(path)
  check(total_before == 0, "history committed before successful run end")
  check(total == 1, "completed target-writing turn missing from SQLite")
  check(#rows == 0, "one writing turn qualified a related edge")
  run({ read(path .. "/other.txt"), write(path .. "/target.txt") })
  total, rows = query(path)
  local edge = find(rows, "other.txt")
  check(total == 2 and edge and edge.reads == 2 and edge.writes == 0, "successful read_file did not become a read edge")
  check(results[1].ok and results[1].result:find("original other.txt", 1, true) ~= nil, "read_file result missing")
  check(_G.related_integration.saved[path .. "/target.txt"] == "changed", "after_write ran before saved content")
  check(table.concat(vim.fn.readfile(path .. "/target.txt"), "\n") == "changed", "write_file did not save")
end)

it("counts distinct prior turns and leaves repeated reads unchanged", function()
  local path = project()
  local buffer = run({ read(path .. "/other.txt"), read(path .. "/other.txt"), write(path .. "/target.txt"),
    write(path .. "/target.txt", "again\n") })
  local total, rows = query(path)
  local edge = find(rows, "other.txt")
  check(total == 1 and #rows == 0, "repeated calls counted as multiple qualifying turns")
  local _, first = run({ read(path .. "/target.txt") }, { buffer = buffer })
  check(first[1].result:find("other.txt", 1, true) == nil, "one prior writing turn qualified for hints")
  run({ read(path .. "/other.txt"), write(path .. "/target.txt", "second turn\n") }, { buffer = buffer })
  local _, second = run({ read(path .. "/target.txt"), read(path .. "/target.txt") }, { buffer = buffer })
  check(second[1].result:find("other.txt", 1, true) ~= nil, "two distinct prior writing turns did not qualify")
  check(second[2].result:find("Historical related files", 1, true) == nil
    and second[1].result:sub(1, #second[2].result) == second[2].result, "repeated read changed the base read_file result")
  total, rows = query(path)
  edge = find(rows, "other.txt")
  check(total == 2 and edge and edge.reads == 2, "read-only turns changed learned history")
end)

it("does not treat a displayed hint as a file read", function()
  local path = project()
  for _ = 1, 2 do run({ read(path .. "/other.txt"), write(path .. "/target.txt") }) end
  local _, results = run({ read(path .. "/target.txt"), write(path .. "/third.txt") })
  check(results[1].result:find("other.txt", 1, true) ~= nil, "test did not display the hint")
  run({ read(path .. "/target.txt"), write(path .. "/third.txt") })
  local total, rows = query(path, "third.txt")
  local target = find(rows, "target.txt")
  check(total == 2 and target and target.reads == 2, "explicit target read was not learned")
  check(find(rows, "other.txt") == nil, "hint contributed an unrequested file read")
end)

it("discards cancelled and failed runs after their files were saved", function()
  for _, ending in ipairs({ "cancelled", "error" }) do
    local path = project()
    run({ read(path .. "/other.txt"), write(path .. "/target.txt") }, { ending = ending })
    local total, rows = query(path)
    check(total == 0 and #rows == 0, ending .. " run contributed history")
    check(_G.related_integration.saved[path .. "/target.txt"] == "changed", ending .. " run did not reach saved write")
  end
end)

it("ignores unsuccessful reads and writes", function()
  local path = project()
  local _, results = run({ read(path .. "/missing.txt"), write(path .. "/target.txt") })
  local total, rows = query(path)
  check(results[1].ok == false, "missing-file read did not fail")
  check(total == 1 and #rows == 0, "failed read became an edge")
  run({ read(path .. "/other.txt"), tool("edit_file", {
    path = path .. "/target.txt", old_string = "absent text", new_string = "replacement",
  }) })
  total, rows = query(path)
  check(total == 1 and #rows == 0, "failed edit became a writing turn")
end)

it("isolates project and session evidence", function()
  local first = project()
  for _ = 1, 2 do run({ read(first .. "/other.txt"), write(first .. "/target.txt") }) end
  local second = project()
  local _, results = run({ read(second .. "/target.txt"), write(second .. "/third.txt") })
  local total, rows = query(second, "third.txt")
  check(results[1].result:find("other.txt", 1, true) == nil, "another project supplied hints")
  check(total == 1 and find(rows, "other.txt") == nil, "another session leaked read evidence")
  local first_total, first_rows = query(first)
  check(first_total == 2 and find(first_rows, "other.txt").reads == 2, "second project modified first project history")
end)

it("tracks parallel read contexts and isolates separate sessions in one project", function()
  local path = project()
  for _ = 1, 2 do
    run({ read(path .. "/other.txt") })
    run({ write(path .. "/target.txt") })
  end
  local total, rows = query(path)
  check(total == 2 and #rows == 0, "read evidence crossed session boundaries")
  for _ = 1, 2 do
    local batch = read(path .. "/other.txt")
    vim.list_extend(batch, read(path .. "/third.txt"))
    local _, results = run({ batch, write(path .. "/target.txt") })
    check(results[1].ok and results[2].ok, "parallel read calls did not succeed")
  end
  total, rows = query(path)
  local other, third = find(rows, "other.txt"), find(rows, "third.txt")
  check(total == 4 and other and other.reads == 2 and third and third.reads == 2, "parallel read context lost evidence")
end)

local function glob(pattern)
  return tool("glob", { pattern = pattern })
end

local function final_result(buffer, id)
  for _, message in ipairs(state.parse(buffer).messages) do
    for _, part in ipairs(message.content) do
      if part.type == "tool_result" and part.tool_use_id == id then return part end
    end
  end
end

if loop.observes_file_results then
  it("learns glob peers for a read without a saved write or peer-to-peer edges", function()
    local path = project()
    run({ glob("*.txt") })
    local total = query(path)
    check(total == 0, "glob alone committed history")
    local batch = glob("*.txt")
    vim.list_extend(batch, read("target.txt"))
    local buffer = run({ batch })
    local output = final_result(buffer, batch[1].id)
    check(output and output.content == "other.txt\ntarget.txt\nthird.txt", "glob result changed or gained hints")
    local _, first = run({ read("target.txt") })
    check(not first[1].result:find("Historical related files", 1, true), "one turn displayed hints")
    run({ read("target.txt"), glob("*.txt") })
    local rows
    total, rows = query(path)
    check(total == 2 and #rows == 2 and find(rows, "other.txt").reads == 2 and find(rows, "third.txt").reads == 2,
      "read anchor did not learn both peers across two turns")
    check(query(path, "other.txt") == 0 and query(path, "third.txt") == 0, "glob peers became association targets")
    local _, result = run({ read("target.txt") })
    check(result[1].result:find('"other.txt" reads=2 writes=0', 1, true), "read_file did not display learned evidence")
  end)

  it("excludes filtered, injected, blocked, and unsafe glob paths", function()
    local path = project()
    vim.fn.writefile({}, path .. "/injected.data")
    assert(vim.uv.fs_symlink(path .. "/third.txt", path .. "/alias.txt"))
    vim.fn.writefile({}, path .. "/bad\\name.txt")
    for _ = 1, 2 do
      local call = glob("*.txt")
      local buffer = run({ call, read("target.txt") }, {
        filtered = { glob = "other.txt\nalias.txt\nbad\\name.txt\ninjected.data" },
      })
      local output = final_result(buffer, call[1].id)
      check(output and output.content == "other.txt\nalias.txt\nbad\\name.txt\ninjected.data", "guard did not replace glob result")
    end
    local total, rows = query(path)
    check(total == 2 and #rows == 1 and find(rows, "other.txt").reads == 2, "filtered or unsafe glob rows entered history")
    local blocked = glob("*.txt")
    local buffer = run({ blocked, read("target.txt") }, { filtered = { glob = false } })
    check(final_result(buffer, blocked[1].id).is_error and query(path) == 2, "withheld glob result contributed history")
    run({ glob("*.txt"), read("target.txt") }, { filtered = { read_file = false } })
    check(query(path) == 2, "withheld read became a discovery target")
    run({ glob("*.txt"), read("target.txt") }, { ending = "cancelled" })
    check(query(path) == 2, "cancelled run committed discoveries")
  end)

  it("excludes byte-truncated matches and preserves complete rows in mixed batches", function()
    local path = project()
    vim.fn.writefile({}, path .. "/a.txt")
    vim.fn.writefile({}, path .. "/b-long.txt")
    vim.fn.writefile({}, path .. "/b")
    local original = straps.config.max_tool_result_bytes
    straps.config.max_tool_result_bytes = #"a.txt\nb"
    local ok, err = pcall(function()
      for _ = 1, 2 do
        local batch = glob("*.txt")
        vim.list_extend(batch, write("third.txt"))
        local buffer = run({ batch, read("target.txt") })
        local output = final_result(buffer, batch[1].id)
        check(output and output.content:sub(1, 8) == "a.txt\nb\n", "test did not cut a glob row at an existing filename")
      end
    end)
    straps.config.max_tool_result_bytes = original
    assert(ok, err)
    local total, rows = query(path)
    check(total == 2 and #rows == 1 and find(rows, "a.txt").reads == 2, "byte-truncated row became evidence")
  end)

  it("learns the first 200 displayed entries from a capped glob", function()
    local path = project()
    for i = 1, 501 do vim.fn.writefile({}, ("match-%03d.lua"):format(i)) end
    for _ = 1, 2 do run({ glob("*.lua"), read("target.txt") }) end
    local total, rows = query(path)
    check(total == 2 and #rows == 200 and find(rows, "match-200.lua") and not find(rows, "match-201.lua"),
      "glob discovery did not learn exactly the first 200 displayed matches")
  end)
end

it("preserves concurrent commits from separate headless Neovim processes", function()
  local path = project()
  local barrier = isolated .. "/barrier"
  local jobs, outcomes = {}, {}
  for id = 1, 2 do
    jobs[id] = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-l", root .. "/tests/fixtures/commit_worker.lua" }, {
      text = true,
      env = { STRAPS_RELATED_ROOT = root, STRAPS_RELATED_PROJECT = path, STRAPS_RELATED_BARRIER = barrier,
        STRAPS_RELATED_WORKER = tostring(id) },
    }, function(result) outcomes[id] = result end)
  end
  local ready = vim.wait(15000, function()
    return vim.fn.filereadable(barrier .. ".1") == 1 and vim.fn.filereadable(barrier .. ".2") == 1
  end, 10)
  if ready then vim.fn.writefile({ "go" }, barrier) end
  local finished = vim.wait(30000, function() return outcomes[1] ~= nil and outcomes[2] ~= nil end, 10)
  if not finished then for _, job in ipairs(jobs) do job:kill(15) end end
  check(ready, "concurrent workers did not reach shared barrier")
  check(finished, "concurrent workers did not finish")
  for id = 1, 2 do check(outcomes[id].code == 0, "worker failed: " .. outcomes[id].stderr) end
  local total, rows = query(path)
  check(total == 40, "concurrent commits lost writing turns")
  local shared = find(rows, "other.txt")
  check(shared and shared.reads == 0 and shared.writes == 40, "concurrent shared edge updates were lost")
  for id = 1, 2 do
    local edge = find(rows, "worker-" .. id .. ".txt")
    check(edge and edge.reads == 20 and edge.writes == 0, "concurrent worker edge was lost")
  end
end)

it("only exposes explicit semantic lookup after trusted setup", function()
  local path = project()
  check(not registry.get("tool.semantic_search"), "semantic lookup enabled by default")
  local helper = path .. "/fixture"
  vim.fn.writefile({ "#!" .. vim.fn.exepath("bash"), [=[if [[ $1 == index ]]; then echo ok > "$2/refreshed"; exit; fi]=],
    "read -r query || :", "[[ $1 == search && $2 == $PWD && $query == 'my question' ]] || exit 1",
    [[echo '{"hits":[{"path":"target.txt","line":21},{"path":"../other.txt","line":1}],"stale":0,"skipped":0}']] }, helper)
  vim.fn.setfperm(helper, "rwx------")
  local opts = { semantic = { helper = helper, model = helper, tokenizer = helper } }
  require("straps_related").setup(opts)
  require("straps_related").setup(opts)
  check(registry.call("fn.capability", "semantic_search", { query = "my question" }) == "read", "semantic lookup not read category")
  check(registry.call("fn.readonly_policy", "semantic_search", { query = "my question" }) == true, "semantic lookup not auto-allowed")
  local original, interval, tick, timer = vim.fn.timer_start
  vim.fn.timer_start = function(ms, callback, options)
    if ms ~= 300000 then return original(ms, callback, options) end
    interval, tick = ms, callback
    timer = original(ms, callback, options)
    return timer
  end
  local _, results = run({ tool("semantic_search", { query = "my question" }) })
  vim.fn.timer_start = original
  check(results[1].ok, "search failed: " .. tostring(results[1].result))
  local data = vim.json.decode(results[1].result:match("\n(.+)$"))
  check(#data.hits == 1, "unsafe path returned")
  check(data.hits[1].path == path .. "/target.txt", "wrong project path")
  check(data.hits[1].line == 21, "chunk line lost")
  check(interval == 300000, "missing five minute refresh")
  check(vim.fn.timer_info(timer)[1]['repeat'] == -1, "refresh timer must repeat")
  tick(timer)
  check(vim.wait(2000, function() return vim.fn.filereadable(path .. "/refreshed") == 1 end), "refresh did not run")
  vim.cmd("StrapsRelatedIndex!")
  check(#vim.fn.timer_info(timer) == 0, "cancel left refresh timer active")
end)
teardown(function()
  for buffer in pairs(_G.related_integration.scripts) do
    if loop.running(buffer) then loop.stop(buffer) end
    if vim.api.nvim_buf_is_valid(buffer) then vim.api.nvim_buf_delete(buffer, { force = true }) end
  end
  vim.cmd.cd(vim.fn.fnameescape(old_cwd))
  vim.fn.delete(isolated, "rf")
  _G.related_integration = nil
  print("\nASSERTIONS=" .. assertions)
end)
