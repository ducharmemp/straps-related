package.path = './lua/?.lua;./lua/?/init.lua;' .. package.path
local store = require('straps_related.store')
local ffi = require('ffi')
local uv = vim.uv or vim.loop
local sqlite = ffi.load(vim.env.STRAPS_RELATED_SQLITE_LIB or 'sqlite3')
local saved_stdpath = vim.fn.stdpath
local mutation = tonumber(vim.env.RELATED_MUTATION)
local assertion_count = 0
if mutation then
  for _, name in ipairs({ 'equals', 'same', 'is_false', 'is_true', 'is_nil' }) do
    local original = assert[name]
    assert[name] = function(...)
      assertion_count = assertion_count + 1
      local args = { ... }
      if assertion_count == mutation then
        if name == 'equals' or name == 'same' then args[1] = '__counterfactual__'
        elseif name == 'is_true' then args[1] = false
        else args[1] = true end
      end
      return original(unpack(args))
    end
  end
  teardown(function() print('ASSERTION_COUNT=' .. assertion_count) end)
end
local base, root, other

local function raw(sql, fn)
  local db = ffi.new('sqlite3 *[1]')
  assert.equals(0, sqlite.sqlite3_open_v2(base .. '/straps-related/history.sqlite3', db, 2, nil))
  local stmt = ffi.new('sqlite3_stmt *[1]')
  assert.equals(0, sqlite.sqlite3_prepare_v2(db[0], sql, -1, stmt, nil))
  local rc = sqlite.sqlite3_step(stmt[0])
  local result = rc == 100 and tonumber(sqlite.sqlite3_column_int64(stmt[0], 0)) or rc
  sqlite.sqlite3_finalize(stmt[0])
  if fn then fn(db[0]) end
  sqlite.sqlite3_close(db[0])
  return result
end

local function commit(edges, writes, target)
  store.commit(root, { [target or 'target.lua'] = { writes = writes or 1, edges = edges or {} } })
end

before_each(function()
  base = vim.fn.tempname()
  root, other = base .. '/project', base .. '/other'
  vim.fn.mkdir(root, 'p', 448)
  vim.fn.mkdir(other, 'p', 448)
  vim.fn.stdpath = function(kind) return kind == 'state' and base or saved_stdpath(kind) end
end)

after_each(function()
  vim.fn.stdpath = saved_stdpath
  vim.fn.delete(base, 'rf')
end)

it('does not create storage for missing history or an empty writing turn', function()
  local total, rows = store.query(root, 'target.lua')
  assert.equals(0, total)
  assert.same({}, rows)
  store.commit(root, {})
  assert.is_nil(uv.fs_lstat(base .. '/straps-related'))
end)

it('counts turns, excludes self edges, retains operation counts and ranks supported neighbors', function()
  local edges = { ['read.lua'] = { reads = 9, writes = 0 }, ['write.lua'] = { reads = 8, writes = 3 },
    ['a.lua'] = { reads = 0, writes = 2 }, ['once.lua'] = { reads = 1, writes = 0 } }
  commit(edges, 7)
  edges['once.lua'] = nil
  commit(edges, 4)
  local total, rows = store.query(root, 'target.lua')
  assert.equals(2, total)
  assert.same({ { path = 'a.lua', reads = 0, writes = 2 }, { path = 'write.lua', reads = 0, writes = 2 },
    { path = 'read.lua', reads = 2, writes = 0 } }, rows)
  assert.equals(11, raw('SELECT SUM(writes) FROM targets'))
  assert.equals(18, raw("SELECT SUM(reads) FROM edges WHERE path='read.lua'"))
  assert.equals(6, raw("SELECT SUM(writes) FROM edges WHERE path='write.lua'"))
  assert.equals(0, store.query(other, 'target.lua'))
  assert.equals(0, store.query(root, 'absent.lua'))
end)

it('uses one read-only or write support vote per turn and combines mixed votes', function()
  commit({ ['mixed.lua'] = { reads = 50, writes = 0 } })
  commit({ ['mixed.lua'] = { reads = 50, writes = 50 } })
  local _, rows = store.query(root, 'target.lua')
  assert.same({ { path = 'mixed.lua', reads = 1, writes = 1 } }, rows)
end)

it('retains the newest 64 project writing turns and cascades removed observations', function()
  commit({ ['old.lua'] = { reads = 1, writes = 0 } })
  commit({ ['old.lua'] = { reads = 1, writes = 0 } })
  store.commit(other, { ['other.lua'] = { writes = 1, edges = {} } })
  for _ = 1, 63 do commit({}, 1, 'new.lua') end
  local total, rows = store.query(root, 'target.lua')
  assert.equals(1, total)
  assert.same({}, rows)
  assert.equals(63, store.query(root, 'new.lua'))
  assert.equals(1, store.query(other, 'other.lua'))
  assert.equals(65, raw('SELECT COUNT(*) FROM turns'))
  assert.equals(1, raw('SELECT COUNT(*) FROM edges'))
end)

it('creates no new FFI type over 60 commits', function()
  local spelling = 'int (*)(int)'
  local function next_type_id()
    spelling = spelling .. ' '
    return tonumber(ffi.typeof(spelling))
  end
  commit({ ['peer.lua'] = { reads = 1, writes = 0 } })
  local first = next_type_id()
  local second = next_type_id()
  for _ = 1, 60 do commit({ ['peer.lua'] = { reads = 1, writes = 0 } }) end
  local third = next_type_id()
  assert.is_true(second > first)
  assert.equals(second - first, third - second)
end)

it('deletes projects whose newest turn is older than 90 days and keeps the rest', function()
  local day = 24 * 60 * 60
  local recent = base .. '/recent'
  vim.fn.mkdir(recent, 'p', 448)
  local edges = { ['peer.lua'] = { reads = 1, writes = 0 } }
  for _ = 1, 2 do
    store.commit(other, { ['other.lua'] = { writes = 1, edges = edges } })
    store.commit(recent, { ['recent.lua'] = { writes = 1, edges = edges } })
  end
  local function age(path, days)
    assert.equals(101, raw(("UPDATE turns SET saved_at=%d WHERE root='%s'"):format(os.time() - days * day, uv.fs_realpath(path))))
  end
  age(other, 91)
  age(recent, 91)
  assert.equals(101, raw(("UPDATE turns SET saved_at=%d WHERE id=(SELECT MAX(id) FROM turns WHERE root='%s')")
    :format(os.time() - 89 * day, uv.fs_realpath(recent))))
  commit()
  assert.equals(0, store.query(other, 'other.lua'))
  assert.equals(2, store.query(recent, 'recent.lua'))
  assert.equals(1, store.query(root, 'target.lua'))
  assert.equals(0, raw("SELECT COUNT(*) FROM targets WHERE path='other.lua'"))
  assert.equals(2, raw('SELECT COUNT(*) FROM edges'))
end)

it('keeps a returning project whose earlier turns are older than 90 days', function()
  commit()
  assert.equals(101, raw('UPDATE turns SET saved_at=1'))
  commit()
  assert.equals(2, store.query(root, 'target.lua'))
end)

it('dates turns from a database without dates at the first commit and keeps them', function()
  commit()
  store.commit(other, { ['other.lua'] = { writes = 1, edges = {} } })
  assert.equals(101, raw('ALTER TABLE turns DROP COLUMN saved_at'))
  assert.equals(1, store.query(other, 'other.lua'))
  local before = os.time()
  commit()
  assert.equals(2, store.query(root, 'target.lua'))
  assert.equals(1, store.query(other, 'other.lua'))
  assert.equals(3, raw('SELECT COUNT(*) FROM turns WHERE saved_at>=' .. before))
  assert.equals(101, raw("INSERT INTO turns(root) VALUES ('/written-by-an-older-version')"))
  commit()
  assert.equals(1, raw("SELECT COUNT(*) FROM turns WHERE root='/written-by-an-older-version' AND saved_at>=" .. before))
end)

it('canonicalizes roots and persists across module reloads', function()
  commit()
  package.loaded['straps_related.store'] = nil
  local fresh = require('straps_related.store')
  assert.equals(1, fresh.query(root .. '/.', 'target.lua'))
  assert.equals(448, bit.band(uv.fs_stat(base .. '/straps-related').mode, 511))
  assert.equals(384, bit.band(uv.fs_stat(base .. '/straps-related/history.sqlite3').mode, 511))
end)

it('rejects invalid records before touching history', function()
  local cases = { { ['../escape'] = { writes = 1, edges = {} } },
    { ['/absolute'] = { writes = 1, edges = {} } }, { ['target.lua'] = { writes = 0, edges = {} } },
    { ['target.lua'] = { writes = 1.5, edges = {} } }, { ['target.lua'] = { writes = 0 / 0, edges = {} } },
    { ['target.lua'] = { writes = 1, edges = { ['target.lua'] = { reads = 1, writes = 0 } } } },
    { ['target.lua'] = { writes = 1, edges = { ['a'] = { reads = 0, writes = 0 } } } },
    { ['target.lua'] = { writes = 1, edges = { ['a'] = { reads = -1, writes = 0 } } } },
    { ['target.lua'] = { writes = 1, edges = {}, extra = true } } }
  for _, value in ipairs(cases) do assert.is_false(pcall(store.commit, root, value)) end
  assert.is_false(pcall(store.query, 'relative', 'target.lua'))
  assert.is_false(pcall(store.query, root, 'a/../b'))
  assert.is_nil(uv.fs_lstat(base .. '/straps-related'))
end)

it('rejects unsafe directory, database, and sidecar paths without following them', function()
  local dir = base .. '/straps-related'
  assert(uv.fs_symlink(other, dir))
  assert.is_false(pcall(commit))
  assert.is_nil(uv.fs_stat(other .. '/history.sqlite3'))
  assert(uv.fs_unlink(dir))
  commit()
  assert(uv.fs_chmod(dir, 493))
  assert.is_false(pcall(commit))
  assert(uv.fs_chmod(dir, 448))
  local db = dir .. '/history.sqlite3'
  assert(uv.fs_chmod(db, 420))
  assert.is_false(pcall(store.query, root, 'target.lua'))
  assert(uv.fs_chmod(db, 384))
  assert(uv.fs_symlink(other .. '/outside', db .. '-journal'))
  assert.is_false(pcall(commit))
  assert.is_nil(uv.fs_lstat(other .. '/outside'))
end)

it('rolls back every target and edge when SQLite rejects an insert', function()
  commit()
  assert.equals(101, raw([[CREATE TRIGGER reject_edge BEFORE INSERT ON edges BEGIN SELECT RAISE(ABORT,'test failure'); END]]))
  assert.is_false(pcall(commit, { ['a.lua'] = { reads = 1, writes = 0 } }))
  assert.equals(1, store.query(root, 'target.lua'))
  assert.equals(1, raw('SELECT COUNT(*) FROM turns'))
  assert.equals(0, raw('SELECT COUNT(*) FROM edges'))
end)

it('bounds lock contention and releases failed connections', function()
  commit()
  raw('BEGIN IMMEDIATE', function(db)
    local before = uv.hrtime()
    assert.is_false(pcall(commit))
    local elapsed = (uv.hrtime() - before) / 1e6
    assert.is_true(elapsed >= 100 and elapsed < 2000)
    local stmt = ffi.new('sqlite3_stmt *[1]')
    assert.equals(0, sqlite.sqlite3_prepare_v2(db, 'ROLLBACK', -1, stmt, nil))
    assert.equals(101, sqlite.sqlite3_step(stmt[0]))
    sqlite.sqlite3_finalize(stmt[0])
  end)
  commit()
  assert.equals(2, store.query(root, 'target.lua'))
end)

it('accepts a journal that another process is deleting', function()
  local lstat = uv.fs_lstat
  local links, mode = 0, 33152
  uv.fs_lstat = function(path)
    if not path:find('-journal', 1, true) then return lstat(path) end
    return { type = 'file', uid = uv.getuid(), mode = mode, nlink = links }
  end
  local accepted = pcall(commit)
  links = 2
  local linked = pcall(commit)
  links, mode = 0, 33188
  local readable = pcall(commit)
  uv.fs_lstat = lstat
  assert.is_true(accepted)
  assert.is_false(readable)
  assert.is_false(linked)
  assert.equals(1, raw('SELECT COUNT(*) FROM turns'))
end)

it('keeps independently running commits atomic', function()
  commit()
  local script = [[package.path='./lua/?.lua;./lua/?/init.lua;'..package.path
local store=require('straps_related.store')
vim.fn.stdpath=function() return vim.env.RELATED_TEST_STATE end
for i=1,8 do store.commit(vim.env.RELATED_TEST_ROOT,{['parallel.lua']={writes=1,edges={['edge.lua']={reads=1,writes=0}}}}) end]]
  local env = { RELATED_TEST_STATE = base, RELATED_TEST_ROOT = root }
  local jobs = {}
  for _ = 1, 3 do
    jobs[#jobs + 1] = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-l', '-' }, { stdin = script, env = env, text = true })
  end
  for _, job in ipairs(jobs) do
    local result = job:wait(10000)
    assert.equals(0, result.code, result.stderr)
  end
  assert.equals(24, store.query(root, 'parallel.lua'))
  local _, rows = store.query(root, 'parallel.lua')
  assert.same({ { path = 'edge.lua', reads = 24, writes = 0 } }, rows)
  assert.equals(25, raw('SELECT COUNT(*) FROM turns'))
end)
