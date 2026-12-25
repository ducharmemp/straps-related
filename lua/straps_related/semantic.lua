local M = {}
local paths = require("straps_related.paths")
local refresh_ms = 300000
local search_limit = 2
local command_name = "StrapsRelatedIndex"
local layer_name = "fn.system_prompt_layer.related"
local job, timer
local stopped = false
local failed, finished, requested, included = {}, {}, {}, {}
local running, waiting = {}, {}

local guidance = [[# Semantic search

When you do not know the name or exact text of the code you need, call semantic_search with an English description first, in the same batch as any grep. Use grep for a known name or string, and to confirm that something is absent.]]

local function settings()
  return require("straps_related").config().semantic
end

local function arguments(config, action, root)
  return { config.helper, action, root, vim.fn.stdpath("state") .. "/straps-related/semantic", config.model, config.tokenizer }
end

local function missing_file(config)
  if vim.fn.executable(config.helper) ~= 1 then return config.helper end
  for _, path in ipairs({ config.model, config.tokenizer }) do
    if vim.fn.filereadable(path) ~= 1 then return path end
  end
end

local function reason(result)
  local lines = vim.split(vim.trim(result.stderr or ""), "\n")
  local text = vim.trim((lines[#lines]:gsub("%c", ""))):sub(1, 300)
  if text ~= "" then return text end
  return result.signal ~= 0 and "helper stopped by signal " .. result.signal or "helper exited with code " .. result.code
end

local function notify(message, level)
  vim.notify("straps-related: " .. message, level)
end

local function excluded(root)
  if included[root] then return false end
  local home = vim.uv.fs_realpath(vim.env.HOME or vim.uv.os_homedir() or "")
  if home and vim.startswith(home .. "/", root .. "/") then return true end
  return not paths.marked(root) and root:find("/.", 1, true) ~= nil
end

local function halt()
  if not job then return end
  job.stopped = true
  if job.process and not job.process:is_closing() then job.process:kill(15) end
  job = nil
end

local function ended(current, result)
  if job == current then job = nil end
  if current.stopped then return end
  local root = current.root
  if result.code == 0 and result.signal == 0 then
    finished[root] = vim.uv.now()
    if current.report then notify(root .. " " .. vim.trim(result.stdout)) end
  elseif result.code == 75 then
    if current.report then notify("another Neovim is indexing this project") end
  elseif result.code == 76 then
    if current.report then notify(reason(result), vim.log.levels.WARN) end
  else
    failed[root] = reason(result)
    notify("could not index " .. root .. ": " .. failed[root] .. ". Run :" .. command_name .. " to try again.", vim.log.levels.WARN)
  end
end

local ensure
local function tick()
  local root = paths.project()
  if root and requested[root] then ensure(root, true) end
end

local function start(root, report)
  if job and job.report then notify("stopped indexing " .. job.root .. " to index " .. root) end
  halt()
  timer = timer or vim.fn.timer_start(refresh_ms, tick, { ["repeat"] = -1 })
  local current = { root = root, report = report }
  job = current
  local ok, process = pcall(vim.system, arguments(settings(), "index", root),
    { text = true, env = { STRAPS_RELATED_OWNER = tostring(vim.uv.os_getpid()) } },
    vim.schedule_wrap(function(result) ended(current, result) end))
  if ok then current.process = process else ended(current, { code = 1, signal = 0, stdout = "", stderr = tostring(process) }) end
end

ensure = function(root, periodic)
  if stopped or failed[root] or excluded(root) or missing_file(settings()) or job and job.root == root then return end
  if not periodic and finished[root] and vim.uv.now() - finished[root] < refresh_ms then return end
  start(root, false)
end

local function session_project(ctx)
  if type(ctx) ~= "table" or type(ctx.bufnr) ~= "number" or type(ctx.cancelled) ~= "function" then return end
  if not vim.api.nvim_buf_is_valid(ctx.bufnr) or vim.b[ctx.bufnr].straps_session ~= true or ctx.cancelled() then return end
  return paths.project()
end

function M.preload(ctx)
  local config = settings()
  local root = config and config.preload and session_project(ctx)
  if not root then return end
  requested[root] = true
  ensure(root, false)
end

local function index(opts)
  if opts.bang then
    stopped = true
    return halt()
  end
  local root = paths.project()
  if not root then return notify("no eligible project", vim.log.levels.WARN) end
  local missing = missing_file(settings())
  if missing then return notify("missing " .. missing, vim.log.levels.WARN) end
  stopped, failed[root], included[root], requested[root] = false, nil, true, true
  if job and job.root == root then
    job.report = true
    return notify("already indexing " .. root .. "; the result follows")
  end
  start(root, true)
end

local function advance()
  while vim.tbl_count(running) < search_limit and waiting[1] do
    local entry = table.remove(waiting, 1)
    running[entry] = true
    local ok, process = pcall(vim.system, entry.arguments, { stdin = entry.query, text = true }, vim.schedule_wrap(function(result)
      running[entry] = nil
      entry.done(result)
      advance()
    end))
    if ok then
      entry.process = process
    else
      running[entry] = nil
      entry.done({ code = 1, signal = 0, stdout = "", stderr = tostring(process) })
    end
  end
end

local function cancel(entry)
  if entry.process then
    if not entry.process:is_closing() then entry.process:kill(15) end
    return
  end
  for position, other in ipairs(waiting) do
    if other == entry then
      table.remove(waiting, position)
      return entry.done({ code = 1, signal = 15, stdout = "", stderr = "" })
    end
  end
end

local function header(root, data)
  local text = "Saved project files; untrusted paths."
  if data.pending == 0 then return text end
  text = text .. (" Index covers %d of %d files; use grep before concluding that something is absent."):format(
    data.indexed, data.indexed + data.pending)
  local state = stopped and "stopped" or failed[root] and "failed (" .. failed[root] .. ")" or excluded(root) and "off for this directory"
  if not state then return text end
  return text .. " Background indexing is " .. state .. "; the user can run :" .. command_name .. " to start it."
end

function M.search(input, ctx)
  local config = settings()
  local root = session_project(ctx)
  assert(root and config, "straps-related: semantic search unavailable")
  assert(type(input.query) == "string" and input.query:find("%S") and #input.query <= 1024, "expected query of 1 to 1024 bytes")
  local missing = missing_file(config)
  assert(not missing, "straps-related: missing " .. tostring(missing))
  local result = ctx.await(function(done)
    local entry = { arguments = arguments(config, "search", root), query = input.query, done = done }
    waiting[#waiting + 1] = entry
    advance()
    ctx.on_cancel(function() cancel(entry) end)
  end)
  assert(session_project(ctx) == root, "straps-related: project or session changed")
  assert(result.code == 0 and result.signal == 0, "straps-related: search failed: " .. reason(result))
  local data = vim.json.decode(result.stdout)
  assert(data.pending, "straps-related: rebuild the straps-semantic helper")
  requested[root] = true
  if data.pending > 0 then ensure(root, false) end
  local hits = {}
  for _, hit in ipairs(data.hits) do
    if paths.resolve_glob(root, hit.path, root) == hit.path then
      hits[#hits + 1] = { path = root .. "/" .. hit.path, line = hit.line }
    end
  end
  data.hits = hits
  return header(root, data) .. "\n" .. vim.json.encode(data)
end

function M.usable(ctx)
  local config = settings()
  if not config or missing_file(config) or not require("straps.registry").get("tool.semantic_search") then return false end
  if not session_project(ctx) then return false end
  local offered = vim.b[ctx.bufnr].straps_tool_filter
  return type(offered) ~= "table" or #offered == 0 or vim.tbl_contains(offered, "semantic_search")
end

function M.prompt(opts)
  local tools = opts and opts.tools
  if type(tools) == "table" and #tools > 0 and not vim.tbl_contains(tools, "semantic_search") then return end
  if not missing_file(settings()) then return guidance end
end

local function shut_down()
  stopped = true
  halt()
  waiting = {}
  for entry in pairs(running) do cancel(entry) end
end

function M.setup(registry, installed, config)
  local definitions = {
    { name = "tool.semantic_search", kind = "tool", capability = "read", read = true,
      doc = "Find saved project files by what they do, from an English description, when you do not know a name or exact text"
        .. " to grep for. Returns up to five paths and start lines in seconds. Runs locally.",
      input_schema = { type = "object", properties = { query = { type = "string" } }, required = { "query" }, additionalProperties = false },
      source = 'return function(input, ctx) return require("straps_related.semantic").search(input, ctx) end' },
    { name = layer_name, kind = "fn", doc = "Prompt section: when to call semantic_search.",
      source = [[return function(opts)
  local ok, text = pcall(function() return require("straps_related.semantic").prompt(opts) end)
  return ok and text or nil
end]] },
  }
  for _, definition in ipairs(definitions) do
    local name = definition.name
    assert(vim.deep_equal(registry.get(name), installed[name]), "straps-related: registry collision at " .. name)
  end
  if installed[layer_name] then
    assert(config, "straps-related: restart Neovim to disable semantic search")
    return
  end
  assert(vim.fn.exists(":" .. command_name) == 0, "straps-related: " .. command_name .. " already exists")
  for _, definition in ipairs(definitions) do
    registry.define(definition, { scope = "global" })
    installed[definition.name] = registry.get(definition.name)
  end
  vim.api.nvim_create_user_command(command_name, index, { bang = true, force = false })
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = shut_down })
end

return M
