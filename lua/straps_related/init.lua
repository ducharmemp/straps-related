local M = {}
local installed = {}
local config

function M.setup(value)
  assert(value == nil or type(value) == "table", "straps-related: setup options must be a table")
  local candidate = { limit = 5 }
  for key, item in pairs(value or {}) do
    if key == "semantic" then
      assert(type(item) == "table", "straps-related: semantic requires helper, model and tokenizer paths")
      for _, field in ipairs({ "helper", "model", "tokenizer" }) do
        assert(type(item[field]) == "string" and item[field]:sub(1, 1) == "/", "straps-related: expected absolute " .. field .. " path")
      end
      for option in pairs(item) do
        assert(vim.tbl_contains({ "helper", "model", "tokenizer", "preload" }, option), "straps-related: unknown semantic option " .. tostring(option))
      end
      assert(item.preload == nil or type(item.preload) == "boolean", "straps-related: semantic.preload must be a boolean")
      candidate.semantic = vim.tbl_extend("force", { preload = true }, vim.deepcopy(item))
    else
      assert(key == "limit", "straps-related: unknown option " .. tostring(key))
      assert(type(item) == "number" and item % 1 == 0 and item >= 1 and item <= 5,
        "straps-related: limit must be an integer from 1 to 5")
      candidate.limit = item
    end
  end
  local registry = require("straps.registry")
  assert(registry.active_scope() == nil, "straps-related: setup requires trusted configuration")
  assert(registry.get("fn.capability"), "straps-related: run Straps setup first")
  local specs = {
    { "on_run_start", "start", "ctx" },
    { "after_tool", "after_tool", "name, input, result, ok, ctx" },
    { "on_file_result", "on_file_result", "name, files, ctx" },
    { "after_write", "after_write", "path, ctx" },
    { "on_run_end", "finish", "ctx, reason" },
  }
  for _, spec in ipairs(specs) do
    local name = "hook." .. spec[1] .. ".related"
    local existing = registry.get(name)
    assert(existing == nil and installed[name] == nil or existing and installed[name] and vim.deep_equal(existing, installed[name]),
      "straps-related: registry collision at " .. name)
  end
  if candidate.semantic or installed["tool.semantic_search"] then
    require("straps_related.semantic").setup(registry, installed, candidate.semantic)
  end
  for _, spec in ipairs(specs) do
    local name = "hook." .. spec[1] .. ".related"
    if not installed[name] then
      registry.define({ name = name, kind = "hook", doc = spec[1] == "after_tool" and "Observe eligible related-file history, and name semantic_search on a grep result."
          or "Observe eligible related-file history.",
        source = ('return function(%s) return require("straps_related.hooks").%s(%s) end'):format(spec[3], spec[2], spec[3]),
      }, { scope = "global" })
      installed[name] = registry.get(name)
    end
  end
  config = candidate
  return M
end

function M.status()
  local registered = config ~= nil
  for name, definition in pairs(installed) do
    registered = registered and vim.deep_equal(require("straps.registry").get(name), definition)
  end
  return { configured = config ~= nil, registered = registered }
end

function M.config()
  assert(config, "straps-related: run setup first")
  return vim.deepcopy(config)
end

return M
