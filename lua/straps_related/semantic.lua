local M = {}
local paths = require("straps_related.paths")
local hooks = require("straps_related.hooks")
local job, timer
local generation = 0
local searches = {}

local function command(config, action, root)
  return { config.helper, action, root, vim.fn.stdpath("state") .. "/straps-related/semantic", config.model, config.tokenizer }
end

local function stop()
  generation = generation + 1
  if timer then vim.fn.timer_stop(timer); timer = nil end
  if job and not job:is_closing() then job:kill(15) end
  for proc in pairs(searches) do
    if not proc:is_closing() then proc:kill(15) end
  end
end

local refresh
local function schedule(root)
  if timer then vim.fn.timer_stop(timer) end
  timer = vim.fn.timer_start(300000, function(id)
    if timer ~= id then return end
    if paths.project() ~= root then
      vim.fn.timer_stop(timer)
      timer = nil
    elseif not job and not next(searches) then
      refresh(root, true)
    end
  end, { ['repeat'] = -1 })
end

refresh = function(root, periodic)
  local config = require("straps_related").config().semantic
  local epoch = generation
  job = vim.system(command(config, "index", root), { text = true }, vim.schedule_wrap(function(result)
    job = nil
    if epoch ~= generation then return end
    if result.code == 75 then
      if not periodic then vim.notify("straps-related: index busy") end
    elseif result.code ~= 0 or result.signal ~= 0 then
      vim.notify("straps-related: index stopped " .. result.stderr:sub(-500), vim.log.levels.WARN)
    elseif not periodic then
      if paths.project() == root then schedule(root) end
      vim.notify("straps-related: " .. root .. " " .. result.stdout)
    end
  end))
end

local function index(opts)
  if opts.bang then return stop() end
  assert(not job and not next(searches), "straps-related: indexing in progress")
  refresh(assert(paths.project(), "straps-related: no eligible project"), false)
end

function M.search(input, ctx)
  local root, cwd = hooks.project(ctx)
  local config = require("straps_related").config().semantic
  assert(root and config, "straps-related: semantic search unavailable")
  assert(type(input.query) == "string" and input.query:find("%S") and #input.query <= 1024, "expected query of 1 to 1024 bytes")
  local epoch = generation
  local result = ctx.await(function(done)
    local proc
    proc = vim.system(command(config, "search", root), { stdin = input.query, text = true }, function(result)
      searches[proc] = nil
      done(result)
    end)
    searches[proc] = true
    ctx.on_cancel(function() if not proc:is_closing() then proc:kill(15) end end)
  end)
  assert(epoch == generation, "straps-related: indexing cancelled")
  local now, here = hooks.project(ctx)
  assert(now == root and here == cwd, "straps-related: project or session changed")
  assert(result.code ~= 75, "straps-related: index busy; retry after indexing finishes")
  assert(result.code == 0 and result.signal == 0, "straps-related: search failed; check helper and model paths")
  schedule(root)
  local data = vim.json.decode(result.stdout)
  local hits = {}
  for _, hit in ipairs(data.hits) do
    if paths.resolve_glob(root, hit.path, root) == hit.path then
      hits[#hits + 1] = { path = root .. "/" .. hit.path, line = hit.line }
    end
  end
  data.hits = hits
  return "Saved project files; untrusted paths.\n" .. vim.json.encode(data)
end

function M.setup(registry, installed, config)
  local name = "tool.semantic_search"
  assert(vim.deep_equal(registry.get(name), installed[name]), "straps-related: registry collision at " .. name)
  if installed[name] then
    assert(config, "straps-related: restart Neovim to disable semantic search")
    return
  end
  assert(vim.fn.exists(":StrapsRelatedIndex") == 0, "straps-related: StrapsRelatedIndex already exists")
  registry.define({ name = name, kind = "tool", capability = "read", doc = "Index saved project text files in any programming language locally and search by English description. First use can take minutes. Returns up to five paths and chunk start lines.",
    input_schema = { type = "object", properties = { query = { type = "string" } }, required = { "query" }, additionalProperties = false },
    source = 'return function(input, ctx) return require("straps_related.semantic").search(input, ctx) end',
  }, { scope = "global" })
  installed[name] = registry.get(name)
  vim.api.nvim_create_user_command("StrapsRelatedIndex", index, { bang = true, force = false })
  vim.api.nvim_create_autocmd("VimLeavePre", { callback = stop })
end

return M
