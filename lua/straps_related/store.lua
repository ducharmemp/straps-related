local ffi = require('ffi')
local uv = vim.uv or vim.loop
local M = {}
local sqlite
local project_lifetime = 90 * 24 * 60 * 60

ffi.cdef([[
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
int sqlite3_open_v2(const char *, sqlite3 **, int, const char *);
int sqlite3_close(sqlite3 *);
int sqlite3_busy_timeout(sqlite3 *, int);
const char *sqlite3_errmsg(sqlite3 *);
int sqlite3_prepare_v2(sqlite3 *, const char *, int, sqlite3_stmt **, const char **);
int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int, void (*)(void *));
int sqlite3_bind_int64(sqlite3_stmt *, int, int64_t);
int sqlite3_step(sqlite3_stmt *);
int sqlite3_finalize(sqlite3_stmt *);
int64_t sqlite3_column_int64(sqlite3_stmt *, int);
const unsigned char *sqlite3_column_text(sqlite3_stmt *, int);
int64_t sqlite3_last_insert_rowid(sqlite3 *);
]])

local copy_text = ffi.cast('void (*)(void *)', -1)

local function library()
  if not sqlite then
    local name = vim.env.STRAPS_RELATED_SQLITE_LIB or 'sqlite3'
    if name ~= 'sqlite3' and (name:sub(1, 1) ~= '/' or name:find('%z')) then
      error('straps-related: SQLite library must be an absolute path')
    end
    sqlite = ffi.load(name)
  end
  return sqlite
end

local function relative(path)
  if type(path) ~= 'string' or #path == 0 or #path > 4096 or path:find('[%z\1-\31\127]')
    or path:sub(1, 1) == '/' or path:find('\\', 1, true) or path:sub(-1) == '/' or path:find('//', 1, true) then
    error('straps-related: invalid relative path')
  end
  for component in path:gmatch('[^/]+') do
    if component == '.' or component == '..' then error('straps-related: invalid relative path') end
  end
  return path
end

local function project(root)
  if type(root) ~= 'string' or root:sub(1, 1) ~= '/' or root:find('%z') then
    error('straps-related: invalid project root')
  end
  local real = uv.fs_realpath(root)
  local stat = real and uv.fs_stat(real)
  if not stat or stat.type ~= 'directory' then error('straps-related: project root is not a directory') end
  return real
end

local function count(n, positive)
  if type(n) ~= 'number' or n ~= math.floor(n) or n < (positive and 1 or 0) or n > 2147483647 then
    error('straps-related: invalid operation count')
  end
end

local function validate(targets)
  if type(targets) ~= 'table' or getmetatable(targets) then error('straps-related: invalid targets') end
  local total, size = 0, 0
  for target, record in pairs(targets) do
    relative(target)
    if type(record) ~= 'table' or getmetatable(record) then error('straps-related: invalid target record') end
    for key in pairs(record) do
      if key ~= 'writes' and key ~= 'edges' then error('straps-related: invalid target field') end
    end
    count(record.writes, false)
    if type(record.edges) ~= 'table' or getmetatable(record.edges) then error('straps-related: invalid edges') end
    if record.writes == 0 and next(record.edges) == nil then error('straps-related: empty target') end
    total, size = total + 1, size + 1
    for other, edge in pairs(record.edges) do
      relative(other)
      if other == target or type(edge) ~= 'table' or getmetatable(edge) then error('straps-related: invalid edge') end
      for key in pairs(edge) do
        if key ~= 'reads' and key ~= 'writes' then error('straps-related: invalid edge field') end
      end
      count(edge.reads, false)
      count(edge.writes, false)
      if edge.reads + edge.writes == 0 then error('straps-related: empty edge') end
      size = size + 1
      if size > 65536 then error('straps-related: too many edges') end
    end
    if total > 4096 then error('straps-related: too many targets') end
  end
  return total
end

local function check_private(path, kind)
  local stat, err = uv.fs_lstat(path)
  if not stat then
    if err and not err:find('ENOENT', 1, true) then error(err) end
    return false
  end
  if kind == 'file' and stat.nlink == 0 then return false end
  if stat.type ~= kind or stat.uid ~= uv.getuid() or bit.band(stat.mode, 63) ~= 0
    or (kind == 'file' and stat.nlink ~= 1) then
    error('straps-related: unsafe private path: ' .. path)
  end
  return true
end

local function database_path(create)
  local base = vim.fn.stdpath('state')
  if not uv.fs_stat(base) then
    if not create then return end
    vim.fn.mkdir(base, 'p', 448)
  end
  local base_stat = uv.fs_stat(base)
  if not base_stat or base_stat.type ~= 'directory' or base_stat.uid ~= uv.getuid()
    or bit.band(base_stat.mode, 18) ~= 0 then error('straps-related: unsafe state directory') end
  local dir = base .. '/straps-related'
  if not check_private(dir, 'directory') then
    if not create then return end
    local ok, err = uv.fs_mkdir(dir, 448)
    if not ok and not tostring(err):find('EEXIST', 1, true) then error(err) end
    check_private(dir, 'directory')
  end
  local path = dir .. '/history.sqlite3'
  if not check_private(path, 'file') then
    if not create then return end
    local fd, err = uv.fs_open(path, 'wx', 384)
    if fd then uv.fs_close(fd)
    elseif not tostring(err):find('EEXIST', 1, true) then error(err) end
    check_private(path, 'file')
  end
  for _, suffix in ipairs({ '-journal', '-wal', '-shm' }) do check_private(path .. suffix, 'file') end
  return path
end

local function statement(db, sql, args, collect)
  local lib = library()
  local ptr = ffi.new('sqlite3_stmt *[1]')
  local rc = lib.sqlite3_prepare_v2(db, sql, -1, ptr, nil)
  if rc ~= 0 then error('straps-related: ' .. ffi.string(lib.sqlite3_errmsg(db))) end
  local stmt = ptr[0]
  local ok, result = pcall(function()
    for i, value in ipairs(args or {}) do
      if type(value) == 'string' then
        rc = lib.sqlite3_bind_text(stmt, i, value, #value, copy_text)
      else
        rc = lib.sqlite3_bind_int64(stmt, i, value)
      end
      if rc ~= 0 then error('straps-related: SQLite bind failed') end
    end
    local rows = {}
    while true do
      rc = lib.sqlite3_step(stmt)
      if rc == 101 then return rows end
      if rc ~= 100 then error('straps-related: ' .. ffi.string(lib.sqlite3_errmsg(db))) end
      if collect then rows[#rows + 1] = collect(stmt, lib) end
    end
  end)
  lib.sqlite3_finalize(stmt)
  if not ok then error(result, 0) end
  return result
end

local function connection(path, write, fn)
  local lib = library()
  local ptr = ffi.new('sqlite3 *[1]')
  local rc = lib.sqlite3_open_v2(path, ptr, (write and 2 or 1) + 0x1000000, nil)
  local db = ptr[0]
  if rc ~= 0 then
    local err = db ~= nil and ffi.string(lib.sqlite3_errmsg(db)) or 'SQLite open failed'
    if db ~= nil then lib.sqlite3_close(db) end
    error('straps-related: ' .. err)
  end
  local ok, a, b = pcall(function()
    if lib.sqlite3_busy_timeout(db, 250) ~= 0 then error('straps-related: SQLite busy timeout failed') end
    statement(db, 'PRAGMA trusted_schema=OFF')
    statement(db, 'PRAGMA foreign_keys=ON')
    return fn(db)
  end)
  lib.sqlite3_close(db)
  if not ok then error(a, 0) end
  return a, b
end

function M.commit(root, targets)
  root = project(root)
  if validate(targets) == 0 then return end
  local path = database_path(true)
  return connection(path, true, function(db)
    statement(db, 'BEGIN IMMEDIATE')
    local ok, err = pcall(function()
      statement(db, 'CREATE TABLE IF NOT EXISTS turns (id INTEGER PRIMARY KEY, root TEXT NOT NULL, saved_at INTEGER)')
      local dated = statement(db, "SELECT COUNT(*) FROM pragma_table_info('turns') WHERE name='saved_at'", nil,
        function(stmt, lib) return tonumber(lib.sqlite3_column_int64(stmt, 0)) end)[1]
      if dated == 0 then statement(db, 'ALTER TABLE turns ADD COLUMN saved_at INTEGER') end
      local now = os.time()
      statement(db, 'UPDATE turns SET saved_at=? WHERE saved_at IS NULL', { now })
      statement(db, 'CREATE INDEX IF NOT EXISTS turns_root ON turns(root,id)')
      statement(db, [[CREATE TABLE IF NOT EXISTS targets (turn INTEGER NOT NULL REFERENCES turns(id) ON DELETE CASCADE,
        path TEXT NOT NULL, writes INTEGER NOT NULL, PRIMARY KEY(turn,path))]])
      statement(db, [[CREATE TABLE IF NOT EXISTS edges (turn INTEGER NOT NULL, target TEXT NOT NULL,
        path TEXT NOT NULL, reads INTEGER NOT NULL, writes INTEGER NOT NULL, PRIMARY KEY(turn,target,path),
        FOREIGN KEY(turn,target) REFERENCES targets(turn,path) ON DELETE CASCADE)]])
      statement(db, 'INSERT INTO turns(root,saved_at) VALUES (?,?)', { root, now })
      local turn = tonumber(library().sqlite3_last_insert_rowid(db))
      for target, record in pairs(targets) do
        statement(db, 'INSERT INTO targets(turn,path,writes) VALUES (?,?,?)', { turn, target, record.writes })
        for other, edge in pairs(record.edges) do
          statement(db, 'INSERT INTO edges(turn,target,path,reads,writes) VALUES (?,?,?,?,?)',
            { turn, target, other, edge.reads, edge.writes })
        end
      end
      statement(db, 'DELETE FROM turns WHERE root=? AND id NOT IN (SELECT id FROM turns WHERE root=? ORDER BY id DESC LIMIT 64)',
        { root, root })
      statement(db, 'DELETE FROM turns WHERE root IN (SELECT root FROM turns GROUP BY root HAVING MAX(saved_at)<?)',
        { now - project_lifetime })
      statement(db, 'COMMIT')
    end)
    if not ok then pcall(statement, db, 'ROLLBACK'); error(err, 0) end
  end)
end

function M.query(root, target)
  root, target = project(root), relative(target)
  local path = database_path(false)
  if not path then return 0, {} end
  return connection(path, false, function(db)
    statement(db, 'BEGIN')
    local total = statement(db, 'SELECT COUNT(*) FROM targets t JOIN turns u ON u.id=t.turn WHERE u.root=? AND t.path=?',
      { root, target }, function(stmt, lib) return tonumber(lib.sqlite3_column_int64(stmt, 0)) end)[1]
    local rows = statement(db, [[SELECT e.path, SUM(CASE WHEN e.writes=0 AND e.reads>0 THEN 1 ELSE 0 END),
      SUM(CASE WHEN e.writes>0 THEN 1 ELSE 0 END) FROM edges e JOIN turns u ON u.id=e.turn
      WHERE u.root=? AND e.target=? GROUP BY e.path HAVING COUNT(*)>=2
      ORDER BY SUM(CASE WHEN e.writes>0 THEN 2 ELSE 1 END) DESC, e.path COLLATE BINARY ASC]], { root, target },
      function(stmt, lib)
        return { path = ffi.string(lib.sqlite3_column_text(stmt, 0)),
          reads = tonumber(lib.sqlite3_column_int64(stmt, 1)), writes = tonumber(lib.sqlite3_column_int64(stmt, 2)) }
      end)
    statement(db, 'COMMIT')
    return total, rows
  end)
end

return M
