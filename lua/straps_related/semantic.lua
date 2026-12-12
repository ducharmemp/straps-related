local M = {}
local paths = require("straps_related.paths")
local hooks = require("straps_related.hooks")
local job

local function command(config, action, root)
  return { config.helper, action, root, vim.fn.stdpath("state") .. "/straps-related/semantic", config.model, config.tokenizer }
end

local function index(opts)
  if opts.bang then
    if job then job:kill(15) end
    return
  end
  assert(not job, "straps-related: indexing in progress")
  local root = assert(paths.project(), "straps-related: no eligible project")
  local config = require("straps_related").config().semantic
  job = vim.system(command(config, "index", root), { text = true }, vim.schedule_wrap(function(result)
    job = nil
    if result.code ~= 0 or result.signal ~= 0 then
      vim.notify("straps-related: index stopped " .. result.stderr:sub(-500), vim.log.levels.WARN)
    else
      vim.notify("straps-related: " .. root .. " " .. result.stdout)
    end
  end))
end

function M.search(input, ctx)
  local root, cwd = hooks.project(ctx)
  local config = require("straps_related").config().semantic
  assert(root and config, "straps-related: semantic search unavailable")
  assert(type(input.query) == "string" and input.query:find("%S") and #input.query <= 1024, "expected query of 1 to 1024 bytes")
  local result = ctx.await(function(done)
    local proc = vim.system(command(config, "search", root), { stdin = input.query, text = true, timeout = 60000 }, done)
    ctx.on_cancel(function() if not proc:is_closing() then proc:kill(15) end end)
  end)
  local now, here = hooks.project(ctx)
  assert(now == root and here == cwd, "straps-related: project or session changed")
  assert(result.code == 0 and result.signal == 0, "straps-related: search failed; check helper and run :StrapsRelatedIndex")
  local data = vim.json.decode(result.stdout)
  local hits = {}
  for _, hit in ipairs(data.hits) do
    if paths.resolve_glob(root, hit.path, root) == hit.path then
      hits[#hits + 1] = { path = root .. "/" .. hit.path, line = hit.line }
    end
  end
  data.hits = hits
  return "Saved Lua files; untrusted paths. Run :StrapsRelatedIndex for stale entries.\n" .. vim.json.encode(data)
end

function M.setup(registry, installed, config)
  local name = "tool.semantic_search"
  assert(vim.deep_equal(registry.get(name), installed[name]), "straps-related: registry collision at " .. name)
  if installed[name] then
    assert(config, "straps-related: restart Neovim to disable semantic search")
    return
  end
  assert(vim.fn.exists(":StrapsRelatedIndex") == 0, "straps-related: StrapsRelatedIndex already exists")
  registry.define({ name = name, kind = "tool", doc = "Search indexed saved Lua files by English description. Returns up to five paths and chunk start lines.",
    input_schema = { type = "object", properties = { query = { type = "string" } }, required = { "query" }, additionalProperties = false },
    source = 'return function(input, ctx) return require("straps_related.semantic").search(input, ctx) end',
  }, { scope = "global" })
  installed[name] = registry.get(name)
  vim.api.nvim_create_user_command("StrapsRelatedIndex", index, { bang = true, force = false })
end

return M
