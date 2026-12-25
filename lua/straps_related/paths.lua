local M = {}
local markers = { ".jj", ".git", ".straps.lua", ".hg", ".svn" }

function M.safe(path)
  return type(path) == "string" and path ~= "" and #path <= 4096 and not path:find("[%z\1-\31\127]")
    and vim.fn.strtrans(path) == path and not path:find("\226\128[\139-\143\170-\174]")
    and not path:find("\226\129[\160-\175]") and not path:find("\239\187\191")
end

function M.project()
  local cwd = vim.fn.getcwd()
  if not M.safe(cwd) or cwd ~= vim.fn.getcwd(-1, -1) then return end
  cwd = vim.uv.fs_realpath(cwd)
  if not cwd then return end
  local marker = vim.fs.find(markers, { upward = true, path = cwd })[1]
  local root = marker and vim.uv.fs_realpath(vim.fs.dirname(marker)) or cwd
  if not M.safe(root) or root == "/" then return end
  return root, cwd
end

function M.marked(root)
  return vim.iter(markers):any(function(name) return vim.uv.fs_stat(root .. "/" .. name) ~= nil end)
end

function M.resolve(root, path, cwd)
  if not M.safe(root) or not M.safe(path) or path:match("^%a[%w+.-]*://") then return end
  if path:sub(1, 1) == "~" then path = vim.fn.fnamemodify(path, ":p") end
  local absolute = path:sub(1, 1) == "/" and path or (cwd or root) .. "/" .. path
  local real = vim.uv.fs_realpath(absolute)
  if not M.safe(real) or real:sub(1, #root + 1) ~= root .. "/" then return end
  local stat = vim.uv.fs_stat(real)
  if not stat or stat.type ~= "file" then return end
  local relative = real:sub(#root + 2)
  if not M.safe(relative) or relative:find("\\", 1, true) then return end
  return relative
end

function M.resolve_glob(root, path, cwd)
  if not M.safe(path) or path:find("\\", 1, true) or path:match("^%a[%w+.-]*://") then return end
  local absolute = path:sub(1, 1) == "/" and path or cwd .. "/" .. path
  local components = {}
  for part in absolute:gmatch("[^/]+") do
    if part == ".." then return end
    if part ~= "." then components[#components + 1] = part end
  end
  local literal = "/" .. table.concat(components, "/")
  if literal:sub(1, #root + 1) ~= root .. "/" or vim.uv.fs_realpath(absolute) ~= literal then return end
  local stat = vim.uv.fs_stat(literal)
  local relative = literal:sub(#root + 2)
  if stat and stat.type == "file" and M.safe(relative) then return relative end
end

return M
