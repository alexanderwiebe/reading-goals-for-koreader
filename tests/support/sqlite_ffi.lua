-- Minimal LuaJIT FFI SQLite binding for tests.
--
-- Mirrors the small part of KOReader's lua-ljsqlite3 API that the plugin
-- uses: open(path, mode), conn:prepare(sql), conn:exec(sql), conn:close(),
-- stmt:reset(), stmt:bind(...), stmt:step(), stmt:close().
-- Like ljsqlite3, errors are raised with the SQLite message.

local ffi = require("ffi")

ffi.cdef[[
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef long long sqlite3_int64;
int sqlite3_open_v2(const char *filename, sqlite3 **ppDb, int flags, const char *zVfs);
int sqlite3_close_v2(sqlite3*);
const char *sqlite3_errmsg(sqlite3*);
int sqlite3_exec(sqlite3*, const char *sql, void *callback, void *arg, char **errmsg);
void sqlite3_free(void*);
int sqlite3_prepare_v2(sqlite3 *db, const char *zSql, int nByte, sqlite3_stmt **ppStmt, const char **pzTail);
int sqlite3_step(sqlite3_stmt*);
int sqlite3_reset(sqlite3_stmt*);
int sqlite3_clear_bindings(sqlite3_stmt*);
int sqlite3_finalize(sqlite3_stmt*);
int sqlite3_column_count(sqlite3_stmt*);
int sqlite3_column_type(sqlite3_stmt*, int iCol);
sqlite3_int64 sqlite3_column_int64(sqlite3_stmt*, int iCol);
double sqlite3_column_double(sqlite3_stmt*, int iCol);
const unsigned char *sqlite3_column_text(sqlite3_stmt*, int iCol);
int sqlite3_bind_int64(sqlite3_stmt*, int, sqlite3_int64);
int sqlite3_bind_double(sqlite3_stmt*, int, double);
int sqlite3_bind_text(sqlite3_stmt*, int, const char*, int, void(*)(void*));
int sqlite3_bind_null(sqlite3_stmt*, int);
]]

local ok, lib = pcall(ffi.load, "sqlite3")
if not ok then ok, lib = pcall(ffi.load, "libsqlite3.so.0") end
if not ok then error("libsqlite3 not found: " .. tostring(lib)) end

local SQLITE_OK, SQLITE_ROW, SQLITE_DONE = 0, 100, 101
local SQLITE_INTEGER, SQLITE_FLOAT, SQLITE_NULL = 1, 2, 5
local OPEN_MODES = { ro = 0x01, rw = 0x02, rwc = 0x06 }
local SQLITE_TRANSIENT = ffi.cast("void(*)(void*)", -1)

local M = { opened = 0, closed = 0, modes = {} }

local Stmt = {}
Stmt.__index = Stmt

function Stmt:reset()
    lib.sqlite3_reset(self.handle)
    lib.sqlite3_clear_bindings(self.handle)
    return self
end

function Stmt:bind(...)
    local count = select("#", ...)
    for index = 1, count do
        local value = select(index, ...)
        local rc
        if value == nil then
            rc = lib.sqlite3_bind_null(self.handle, index)
        elseif type(value) == "number" then
            if value == math.floor(value) and math.abs(value) < 2 ^ 53 then
                rc = lib.sqlite3_bind_int64(self.handle, index, value)
            else
                rc = lib.sqlite3_bind_double(self.handle, index, value)
            end
        else
            local text = tostring(value)
            rc = lib.sqlite3_bind_text(self.handle, index, text, #text, SQLITE_TRANSIENT)
        end
        if rc ~= SQLITE_OK then error(ffi.string(lib.sqlite3_errmsg(self.conn.handle))) end
    end
    return self
end

function Stmt:step()
    local rc = lib.sqlite3_step(self.handle)
    if rc == SQLITE_DONE then return nil end
    if rc ~= SQLITE_ROW then error(ffi.string(lib.sqlite3_errmsg(self.conn.handle))) end
    local row = {}
    for column = 0, lib.sqlite3_column_count(self.handle) - 1 do
        local kind = lib.sqlite3_column_type(self.handle, column)
        if kind == SQLITE_INTEGER then
            row[column + 1] = lib.sqlite3_column_int64(self.handle, column) -- int64 cdata, like ljsqlite3
        elseif kind == SQLITE_FLOAT then
            row[column + 1] = lib.sqlite3_column_double(self.handle, column)
        elseif kind == SQLITE_NULL then
            row[column + 1] = nil
        else
            row[column + 1] = ffi.string(lib.sqlite3_column_text(self.handle, column))
        end
    end
    return row
end

function Stmt:close()
    if self.handle ~= nil then
        lib.sqlite3_finalize(self.handle)
        self.handle = nil
        self.conn.open_statements = self.conn.open_statements - 1
    end
end

local Conn = {}
Conn.__index = Conn

function Conn:prepare(sql)
    local out = ffi.new("sqlite3_stmt*[1]")
    if lib.sqlite3_prepare_v2(self.handle, sql, #sql, out, nil) ~= SQLITE_OK then
        error(ffi.string(lib.sqlite3_errmsg(self.handle)))
    end
    self.open_statements = self.open_statements + 1
    return setmetatable({ handle = out[0], conn = self }, Stmt)
end

function Conn:exec(sql)
    local err = ffi.new("char*[1]")
    if lib.sqlite3_exec(self.handle, sql, nil, nil, err) ~= SQLITE_OK then
        local message = err[0] ~= nil and ffi.string(err[0]) or "exec failed"
        if err[0] ~= nil then lib.sqlite3_free(err[0]) end
        error(message)
    end
end

function Conn:close()
    if self.handle ~= nil then
        lib.sqlite3_close_v2(self.handle)
        self.handle = nil
        M.closed = M.closed + 1
    end
end

function M.open(path, mode)
    mode = mode or "rwc"
    local flags = OPEN_MODES[mode]
    if not flags then error("unknown open mode " .. tostring(mode)) end
    local out = ffi.new("sqlite3*[1]")
    local rc = lib.sqlite3_open_v2(path, out, flags, nil)
    if rc ~= SQLITE_OK then
        local message = out[0] ~= nil and ffi.string(lib.sqlite3_errmsg(out[0])) or "unable to open database file"
        if out[0] ~= nil then lib.sqlite3_close_v2(out[0]) end
        error(message)
    end
    M.opened = M.opened + 1
    M.modes[#M.modes + 1] = mode
    return setmetatable({ handle = out[0], open_statements = 0 }, Conn)
end

return M
