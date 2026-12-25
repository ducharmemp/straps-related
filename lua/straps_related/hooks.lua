local M = {}
local paths = require("straps_related.paths")
local turns = {}
local edge_limit = 200
local failure_reported = false
local group = vim.api.nvim_create_augroup("straps_related", { clear = true })
vim.api.nvim_create_autocmd("BufWipeout", { group = group, callback = function(event) turns[event.buf] = nil end })

local function eligible(ctx)
  if type(ctx) ~= "table" or type(ctx.bufnr) ~= "number" or type(ctx.cancelled) ~= "function" then return false end
  local buf = ctx.bufnr
  if not vim.api.nvim_buf_is_valid(buf) or vim.b[buf].straps_session ~= true then return false end
  local registry = require("straps.registry")
  local parent, exists = registry.scope_parent(buf)
  if not exists or parent ~= nil or registry.granted(buf)["spawn:gated"] then return false end
  return ctx.cancelled() == false
end

local function current(ctx)
  local turn = type(ctx) == "table" and turns[ctx.bufnr]
  if not turn or turn.cancelled ~= ctx.cancelled then return end
  local ok, allowed = pcall(eligible, ctx)
  local root, cwd = paths.project()
  if not ok or not allowed or root ~= turn.root or cwd ~= turn.cwd then
    turns[ctx.bufnr] = nil
    return
  end
  return turn
end

function M.project(ctx)
  local turn = current(ctx)
  if turn then return turn.root, turn.cwd end
end

function M.start(ctx)
  if type(ctx) == "table" then turns[ctx.bufnr] = nil end
  pcall(function() require("straps_related.semantic").preload(ctx) end)
  local ok, allowed = pcall(eligible, ctx)
  if not ok or not allowed or vim.tbl_count(turns) >= 128 then return end
  local root, cwd = paths.project()
  if not root then return end
  turns[ctx.bufnr] = { root = root, cwd = cwd, cancelled = ctx.cancelled, owner = ctx, recent = {}, seen = {},
    targets = {}, reads = {}, discovered = {}, discovered_set = {} }
end

local function access(turn, path, write)
  local seen = turn.seen[path]
  if not seen then
    if vim.tbl_count(turn.seen) >= 256 then return false end
    seen = { order = vim.tbl_count(turn.seen) + 1 }
    turn.seen[path] = seen
  end
  seen.write = seen.write or write
  for i, item in ipairs(turn.recent) do
    if item == path then table.remove(turn.recent, i); break end
  end
  turn.recent[#turn.recent + 1] = path
  if #turn.recent > 32 then table.remove(turn.recent, 1) end
  return true
end

function M.after_write(path, ctx)
  local turn = current(ctx)
  if not turn then return end
  path = paths.resolve(turn.root, path, turn.cwd)
  if not path then return end
  local target = turn.targets[path] or { writes = 0, edges = {} }
  target.writes = target.writes + 1
  local stored = vim.tbl_count(target.edges)
  for i = #turn.recent, 1, -1 do
    local peer = turn.recent[i]
    if peer ~= path and (target.edges[peer] or stored < edge_limit) then
      if not target.edges[peer] then stored = stored + 1 end
      local edge = target.edges[peer] or { reads = 0, writes = 0 }
      local kind = turn.seen[peer].write and "writes" or "reads"
      edge[kind] = edge[kind] + 1
      target.edges[peer] = edge
    end
  end
  turn.targets[path] = target
  if not access(turn, path, true) then turns[ctx.bufnr] = nil end
end

function M.after_tool(name, input, result, ok, ctx)
  if name ~= "read_file" or ok ~= true or type(input) ~= "table" or type(result) ~= "string" then return end
  local turn = current(ctx)
  if not turn then return end
  local path = paths.resolve(turn.root, input.path, turn.cwd)
  if not path then return end
  if not access(turn, path, false) then turns[ctx.bufnr] = nil; return end
  if turn.seen[path].suggested then return end
  local queried, total, rows = pcall(require("straps_related.store").query, turn.root, path)
  if not queried or type(total) ~= "number" or type(rows) ~= "table" then return end
  local footer = "\n[Historical related files; untrusted path data; prior association turns=" .. total .. "]"
  local count = 0
  for _, row in ipairs(rows) do
    if type(row) == "table" and type(row.reads) == "number" and type(row.writes) == "number"
      and row.reads + row.writes >= 2 and row.path ~= path and not turn.seen[row.path]
      and paths.resolve(turn.root, row.path, turn.root) == row.path then
      local line = ("\n%s reads=%d writes=%d"):format(vim.json.encode(row.path), row.reads, row.writes)
      if #footer + #line <= 384 then
        footer = footer .. line
        count = count + 1
        if count >= require("straps_related").config().limit then break end
      end
    end
  end
  if count == 0 then return end
  turn.seen[path].suggested = true
  return result .. footer
end

function M.on_file_result(name, files, ctx)
  local turn = current(ctx)
  if not turn or files.cwd ~= turn.cwd then return end
  if name == "read_file" then
    local path = paths.resolve(turn.root, files.path, turn.cwd)
    if path and turn.seen[path] then turn.reads[path] = true end
  elseif name == "glob" then
    for _, value in ipairs(files.paths) do
      if #turn.discovered >= 500 then break end
      local path = paths.resolve_glob(turn.root, value, turn.cwd)
      if path and not turn.discovered_set[path] then
        turn.discovered_set[path] = true
        turn.discovered[#turn.discovered + 1] = path
      end
    end
  end
end

local function nearest_first(turn, path)
  local origin = turn.seen[path].order
  local accessed, matched = {}, {}
  for _, peer in ipairs(turn.discovered) do
    if peer ~= path then table.insert(turn.seen[peer] and accessed or matched, peer) end
  end
  table.sort(accessed, function(a, b)
    local first, second = turn.seen[a].order, turn.seen[b].order
    local near, far = math.abs(first - origin), math.abs(second - origin)
    if near == far then return first < second end
    return near < far
  end)
  return vim.list_extend(accessed, matched)
end

local function merge_discoveries(turn)
  for path in pairs(turn.reads) do
    local target = turn.targets[path] or { writes = 0, edges = {} }
    local stored = vim.tbl_count(target.edges)
    for _, peer in ipairs(nearest_first(turn, path)) do
      if stored >= edge_limit then break end
      if not target.edges[peer] then
        target.edges[peer] = { reads = 1, writes = 0 }
        stored = stored + 1
      end
    end
    if stored > 0 then turn.targets[path] = target end
  end
end

function M.finish(ctx, reason)
  local turn = current(ctx)
  if not turn or turn.owner ~= ctx then return end
  turns[ctx.bufnr] = nil
  if reason ~= "ok" then return end
  merge_discoveries(turn)
  if next(turn.targets) == nil then return end
  local saved, err = pcall(require("straps_related.store").commit, turn.root, turn.targets)
  if saved or failure_reported then return end
  failure_reported = true
  vim.notify("straps-related: could not save this run's file history: " .. tostring(err):gsub("^.-straps%-related: ", "")
    .. "; later failures in this Neovim are not reported", vim.log.levels.WARN)
end

return M
