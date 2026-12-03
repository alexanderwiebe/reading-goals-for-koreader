--[[
Read-only access to KOReader's reading statistics database.

The database belongs to the built-in Statistics plugin. This module never
writes to it: every connection is opened in read-only mode, no statement
other than SELECT is issued, and connections and statements are closed even
when a query raises an error.

Compatibility is checked by preparing a SELECT over exactly the tables and
columns this plugin needs, instead of trusting PRAGMA user_version alone.
]]

local StatsDB = {}
StatsDB.__index = StatsDB

-- Tables and columns this plugin reads. Anything else in the database is ignored.
StatsDB.REQUIRED_SCHEMA = {
    { table = "book", columns = { "id", "title", "authors", "md5", "pages" } },
    { table = "page_stat_data", columns = { "id_book", "page", "start_time", "duration", "total_pages" } },
}

local function lazyRequire(name)
    local ok, module = pcall(require, name)
    if ok then return module end
    return nil
end

--- Classify a SQLite error message into a stable status code.
function StatsDB.classifyError(err)
    local message = tostring(err or ""):lower()
    if message:find("locked", 1, true) or message:find("busy", 1, true) then
        return "locked"
    end
    if message:find("no such table", 1, true) or message:find("no such column", 1, true) then
        return "incompatible"
    end
    if message:find("unable to open", 1, true) or message:find("cantopen", 1, true) then
        return "missing"
    end
    if message:find("not a database", 1, true) or message:find("malformed", 1, true) then
        return "incompatible"
    end
    return "error"
end

--- Create a reader.
-- @param options table
--   db_path  string  path to statistics.sqlite3 (defaults to KOReader's settings dir)
--   sqlite   table   module exposing open(path, mode); defaults to lua-ljsqlite3
--   lfs      table   module exposing attributes(path, field); defaults to KOReader's lfs
function StatsDB:new(options)
    options = options or {}
    local o = setmetatable({}, self)
    o.sqlite = options.sqlite
    o.lfs = options.lfs
    o.db_path = options.db_path
    if not o.db_path then
        local DataStorage = lazyRequire("datastorage")
        if DataStorage and DataStorage.getSettingsDir then
            o.db_path = DataStorage:getSettingsDir() .. "/statistics.sqlite3"
        end
    end
    return o
end

function StatsDB:_sqlite()
    if not self.sqlite then self.sqlite = lazyRequire("lua-ljsqlite3/init") end
    return self.sqlite
end

function StatsDB:_lfs()
    if not self.lfs then self.lfs = lazyRequire("libs/libkoreader-lfs") or lazyRequire("lfs") end
    return self.lfs
end

function StatsDB:exists()
    if not self.db_path then return false end
    local lfs = self:_lfs()
    if lfs and lfs.attributes then
        return lfs.attributes(self.db_path, "mode") == "file"
    end
    local handle = io.open(self.db_path, "rb")
    if handle then handle:close() return true end
    return false
end

--- Run `fn(conn)` with a read-only connection that is always closed.
-- @return result, nil on success; nil, code, message on failure
function StatsDB:withConnection(fn)
    if not self:exists() then return nil, "missing", "database file not found" end
    local sqlite = self:_sqlite()
    if not sqlite or not sqlite.open then return nil, "error", "SQLite module unavailable" end
    local ok_open, conn = pcall(sqlite.open, self.db_path, "ro")
    if not ok_open or not conn then
        return nil, StatsDB.classifyError(conn), tostring(conn)
    end
    local ok, result = pcall(fn, conn)
    pcall(conn.close, conn)
    if not ok then return nil, StatsDB.classifyError(result), tostring(result) end
    return result
end

--- Prepare, bind, iterate every row, and close the statement.
-- `on_row(row)` receives a 1-indexed array of column values.
function StatsDB.query(conn, sql, binds, on_row)
    local stmt = conn:prepare(sql)
    local ok, err = pcall(function()
        stmt:reset()
        if binds and #binds > 0 then stmt:bind((table.unpack or unpack)(binds)) end
        while true do
            local row = stmt:step()
            if row == nil then break end
            if on_row then on_row(row) end
        end
    end)
    pcall(stmt.close, stmt)
    if not ok then error(err, 0) end
end

--- Check that every required table and column is present.
-- @return true, or false and a human-readable list of what is missing
function StatsDB.validateSchema(conn)
    local missing = {}
    for _, spec in ipairs(StatsDB.REQUIRED_SCHEMA) do
        local sql = string.format("SELECT %s FROM %s LIMIT 0;", table.concat(spec.columns, ", "), spec.table)
        local ok = pcall(function() StatsDB.query(conn, sql) end)
        if not ok then
            -- Narrow down which part is missing, for a useful diagnostic.
            local table_ok = pcall(function()
                StatsDB.query(conn, string.format("SELECT 1 FROM %s LIMIT 0;", spec.table))
            end)
            if not table_ok then
                missing[#missing + 1] = spec.table
            else
                for _, column in ipairs(spec.columns) do
                    local column_ok = pcall(function()
                        StatsDB.query(conn, string.format("SELECT %s FROM %s LIMIT 0;", column, spec.table))
                    end)
                    if not column_ok then missing[#missing + 1] = spec.table .. "." .. column end
                end
            end
        end
    end
    if #missing > 0 then return false, table.concat(missing, ", ") end
    return true
end

--- Book ids whose partial MD5 matches. Several rows can share a file when its
-- title or authors differ between devices, so every match is returned.
function StatsDB.findBookIdsByMD5(conn, md5)
    local ids = {}
    if type(md5) ~= "string" or md5 == "" then return ids end
    StatsDB.query(conn, "SELECT id FROM book WHERE md5 = ? ORDER BY id;", { md5 }, function(row)
        local id = tonumber(row[1])
        if id then ids[#ids + 1] = id end
    end)
    return ids
end

--- Book ids that share a title and authors with any of `ids`, or with the
-- given title and authors. Matching ignores case and surrounding spaces.
-- Copies of one book can have different fingerprints on two devices (for
-- example when Calibre writes metadata into the file on send), and KOReader's
-- sync then keeps them as separate books.
function StatsDB.findBookIdsByTitleAuthors(conn, ids, title, authors)
    local found = {}
    local clauses, binds = {}, {}
    if type(ids) == "table" and #ids > 0 then
        local placeholders = {}
        for index, id in ipairs(ids) do
            placeholders[index] = "?"
            binds[#binds + 1] = id
        end
        clauses[#clauses + 1] = string.format([[EXISTS (
            SELECT 1 FROM book AS m WHERE m.id IN (%s)
              AND lower(trim(m.title)) = lower(trim(b.title))
              AND lower(trim(coalesce(m.authors, ''))) = lower(trim(coalesce(b.authors, ''))))]],
            table.concat(placeholders, ", "))
    end
    if type(title) == "string" and title:match("%S") then
        clauses[#clauses + 1] = "(lower(trim(b.title)) = lower(trim(?)) AND lower(trim(coalesce(b.authors, ''))) = lower(trim(?)))"
        binds[#binds + 1] = title
        binds[#binds + 1] = type(authors) == "string" and authors or ""
    end
    if #clauses == 0 then return found end
    StatsDB.query(conn, string.format([[
        SELECT DISTINCT b.id FROM book AS b
        WHERE trim(coalesce(b.title, '')) <> '' AND (%s)
        ORDER BY b.id;
    ]], table.concat(clauses, " OR ")), binds, function(row)
        local id = tonumber(row[1])
        if id then found[#found + 1] = id end
    end)
    return found
end

--- Distinct pages per layout (total_pages) for the given book ids in a window.
-- @return map total_pages -> page count
function StatsDB.bookLayouts(conn, ids, start_ts, end_ts)
    local layouts = {}
    if type(ids) ~= "table" or #ids == 0 then return layouts end
    local placeholders, binds = {}, {}
    for index, id in ipairs(ids) do
        placeholders[index] = "?"
        binds[index] = id
    end
    binds[#binds + 1] = start_ts
    binds[#binds + 1] = end_ts
    StatsDB.query(conn, string.format([[
        SELECT total_pages, count(DISTINCT page) FROM page_stat_data
        WHERE id_book IN (%s) AND start_time >= ? AND start_time < ? AND duration > 0
        GROUP BY total_pages;
    ]], table.concat(placeholders, ", ")), binds, function(row)
        layouts[tonumber(row[1]) or 0] = tonumber(row[2]) or 0
    end)
    return layouts
end

--[[
Page identity.

A page is identified by (book, total_pages, page): the page number together
with the page count of the layout it was read in. Each device records pages
in its own layout, so 20 pages on one device and 29 on another add up to 49
on both, regardless of which device runs the query. Several records for the
same page on the same day (the table is unique on id_book, page, start_time)
collapse into one page.

The page_stat view was considered and not used: it rescales every record to
the *local* device's current page count, so the same synchronized data would
produce different totals on each device, and a single page read in a small
layout can expand into two pages after rescaling.
]]

--- Distinct pages read across all books in [start_ts, end_ts).
-- Books sharing a partial MD5 are treated as one logical book.
function StatsDB.countAllBooks(conn, start_ts, end_ts)
    local pages, seconds = 0, 0
    StatsDB.query(conn, [[
        SELECT count(*), coalesce(sum(page_duration), 0)
        FROM (
            SELECT sum(p.duration) AS page_duration
            FROM page_stat_data AS p
            LEFT JOIN book AS b ON b.id = p.id_book
            WHERE p.start_time >= ? AND p.start_time < ? AND p.duration > 0
            GROUP BY coalesce(b.md5, 'id:' || p.id_book), p.total_pages, p.page
        );
    ]], { start_ts, end_ts }, function(row)
        pages = tonumber(row[1]) or 0
        seconds = tonumber(row[2]) or 0
    end)
    return pages, seconds
end

--- Distinct pages for the given book ids in [start_ts, end_ts).
-- @return set keyed by "total_pages:page" -> seconds, page count, seconds
function StatsDB.bookPages(conn, ids, start_ts, end_ts)
    local set, count, seconds = {}, 0, 0
    if type(ids) ~= "table" or #ids == 0 then return set, 0, 0 end
    local placeholders = {}
    local binds = {}
    for index, id in ipairs(ids) do
        placeholders[index] = "?"
        binds[index] = id
    end
    binds[#binds + 1] = start_ts
    binds[#binds + 1] = end_ts
    StatsDB.query(conn, string.format([[
        SELECT total_pages, page, sum(duration)
        FROM page_stat_data
        WHERE id_book IN (%s) AND start_time >= ? AND start_time < ? AND duration > 0
        GROUP BY total_pages, page;
    ]], table.concat(placeholders, ", ")), binds, function(row)
        local key = string.format("%d:%d", tonumber(row[1]) or 0, tonumber(row[2]) or 0)
        if not set[key] then count = count + 1 end
        local duration = tonumber(row[3]) or 0
        set[key] = (set[key] or 0) + duration
        seconds = seconds + duration
    end)
    return set, count, seconds
end

--- Distinct pages read for the given book ids in [since_ts, before_ts).
-- @return set keyed by "total_pages:page"
function StatsDB.bookPagesBetween(conn, ids, since_ts, before_ts)
    local set = {}
    if type(ids) ~= "table" or #ids == 0 then return set end
    local placeholders, binds = {}, {}
    for index, id in ipairs(ids) do
        placeholders[index] = "?"
        binds[index] = id
    end
    binds[#binds + 1] = since_ts or 0
    binds[#binds + 1] = before_ts
    StatsDB.query(conn, string.format([[
        SELECT DISTINCT total_pages, page
        FROM page_stat_data
        WHERE id_book IN (%s) AND start_time >= ? AND start_time < ? AND duration > 0
          AND total_pages > 0 AND page >= 1 AND page <= total_pages;
    ]], table.concat(placeholders, ", ")), binds, function(row)
        set[string.format("%d:%d", tonumber(row[1]) or 0, tonumber(row[2]) or 0)] = true
    end)
    return set
end

return StatsDB
