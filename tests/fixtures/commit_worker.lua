local root = assert(vim.env.STRAPS_RELATED_ROOT)
package.path = root .. "/lua/?.lua;" .. root .. "/lua/?/init.lua;" .. package.path
local store = require("straps_related.store")
local project = assert(vim.env.STRAPS_RELATED_PROJECT)
local barrier = assert(vim.env.STRAPS_RELATED_BARRIER)
local id = assert(vim.env.STRAPS_RELATED_WORKER)
vim.fn.writefile({ "ready" }, barrier .. "." .. id)
assert(vim.wait(20000, function() return vim.fn.filereadable(barrier) == 1 end, 10), "commit barrier timed out")
for _ = 1, 20 do
  store.commit(project, {
    ["target.txt"] = { writes = 1, edges = {
      ["other.txt"] = { reads = 1, writes = 1 },
      ["worker-" .. id .. ".txt"] = { reads = 1, writes = 0 },
    } },
  })
end
