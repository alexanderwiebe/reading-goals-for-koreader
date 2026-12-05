-- Statistics-backed progress tests.
-- Runs against a real SQLite database built with KOReader's statistics schema.
--   luajit tests/test_statistics_provider.lua .

local root = arg[1] or "."
package.path = root .. "/?.lua;" .. root .. "/tests/?.lua;" .. package.path

local sqlite = require("support/sqlite_ffi")

-- KOReader stubs -------------------------------------------------------------

local function stub(name, value)
    package.preload[name] = function() return value end
end

local shown = {}
local scheduled = {}
local next_ticks = {}

local function constructor()
    return {
        new = function(_, value)
            value = value or {}
            function value:addWidget(widget)
                self.widgets = self.widgets or {}
                self.widgets[#self.widgets + 1] = widget
            end
            function value:getInputText() return self.input end
            return value
        end,
    }
end

stub("ui/widget/checkbutton", constructor())
stub("ui/widget/confirmbox", constructor())
stub("ui/widget/infomessage", constructor())
stub("ui/widget/inputdialog", constructor())
stub("ui/widget/textviewer", constructor())
stub("dispatcher", { registerAction = function() end })
stub("ui/event", { new = function(_, name, ...) return { name = name, args = { ... } } end })
stub("ui/uimanager", {
    show = function(_, widget) shown[#shown + 1] = widget end,
    close = function() end,
    broadcastEvent = function() end,
    scheduleIn = function(_, seconds, callback) scheduled[#scheduled + 1] = { seconds = seconds, callback = callback } end,
    unschedule = function() end,
    nextTick = function(_, callback) next_ticks[#next_ticks + 1] = callback end,
})
stub("ui/widget/container/widgetcontainer", { extend = function(_, value) return value end })
stub("gettext", function(value) return value end)
stub("ffi/util", {
    template = function(value, ...)
        local values = { ... }
        return (value:gsub("%%(%d+)", function(index) return tostring(values[tonumber(index)] or "") end))
    end,
})
local log_lines = {}
stub("logger", {
    warn = function(...) log_lines[#log_lines + 1] = table.concat({ ... }, " ") end,
    info = function() end,
    dbg = function() end,
})
stub("lua-ljsqlite3/init", sqlite)

local setting_store = {}
G_reader_settings = {
    readSetting = function(_, key, default)
        local value = setting_store[key]
        if value == nil then return default end
        return value
    end,
    saveSetting = function(_, key, value) setting_store[key] = value end,
}

local ReadingGoal = dofile(root .. "/main.lua")
local StatsDB = require("readinggoal/statsdb")
local StatisticsProvider = require("readinggoal/statisticsprovider")
local PeriodClock = require("readinggoal/periodclock")

-- Assertions -------------------------------------------------------------------

local failures, assertions = 0, 0
local function fail(message)
    failures = failures + 1
    io.stderr:write("FAIL  " .. message .. "\n")
end
local function equal(name, actual, expected)
    assertions = assertions + 1
    if actual ~= expected then
        fail(string.format("%s: got %s, expected %s", name, tostring(actual), tostring(expected)))
    end
end
local function truthy(name, value)
    assertions = assertions + 1
    if not value then fail(name .. ": expected a truthy value") end
end
local function contains(name, value, fragment)
    assertions = assertions + 1
    if not value or not tostring(value):find(fragment, 1, true) then
        fail(string.format("%s: %q does not contain %q", name, tostring(value), fragment))
    end
end

-- Database fixtures ----------------------------------------------------------------

local tmp_dir = os.getenv("TMPDIR") or "/tmp"
local db_counter = 0

-- Schema copied from KOReader's statistics.koplugin (schema 20221111).
local KOREADER_SCHEMA = [[
CREATE TABLE IF NOT EXISTS book (
    id integer PRIMARY KEY autoincrement, title text, authors text, notes integer,
    last_open integer, highlights integer, pages integer, series text, language text,
    md5 text, total_read_time integer, total_read_pages integer);
CREATE UNIQUE INDEX IF NOT EXISTS book_title_authors_md5 ON book(title, authors, md5);
CREATE TABLE IF NOT EXISTS page_stat_data (
    id_book integer, page integer NOT NULL DEFAULT 0, start_time integer NOT NULL DEFAULT 0,
    duration integer NOT NULL DEFAULT 0, total_pages integer NOT NULL DEFAULT 0,
    UNIQUE (id_book, page, start_time), FOREIGN KEY(id_book) REFERENCES book(id));
CREATE INDEX IF NOT EXISTS page_stat_data_start_time ON page_stat_data(start_time);
CREATE TABLE IF NOT EXISTS numbers (number INTEGER PRIMARY KEY);
WITH RECURSIVE counter AS (SELECT 1 as N UNION ALL SELECT N + 1 FROM counter WHERE N < 1000)
    INSERT INTO numbers SELECT N AS number FROM counter;
CREATE VIEW IF NOT EXISTS page_stat AS
    SELECT id_book, first_page + idx - 1 AS page, start_time, duration / (last_page - first_page + 1) AS duration
    FROM (
        SELECT id_book, page, total_pages, pages, start_time, duration,
            ((page - 1) * pages) / total_pages + 1 AS first_page,
            max(((page - 1) * pages) / total_pages + 1, (page * pages) / total_pages) AS last_page,
            idx
        FROM page_stat_data
        JOIN book ON book.id = id_book
        JOIN (SELECT number as idx FROM numbers) AS N ON idx <= (last_page - first_page + 1)
    );
PRAGMA user_version=20221111;
]]

local Fixture = {}
Fixture.__index = Fixture

local function newFixture(schema)
    db_counter = db_counter + 1
    local path = string.format("%s/readinggoal-test-%d-%d.sqlite3", tmp_dir, os.time(), db_counter)
    os.remove(path)
    local conn = sqlite.open(path, "rwc")
    conn:exec(schema or KOREADER_SCHEMA)
    conn:close()
    return setmetatable({ path = path }, Fixture)
end

function Fixture:exec(sql)
    local conn = sqlite.open(self.path, "rwc")
    conn:exec(sql)
    conn:close()
end

function Fixture:addBook(title, md5, pages, authors)
    local conn = sqlite.open(self.path, "rwc")
    local stmt = conn:prepare("INSERT INTO book (title, authors, md5, pages, last_open, notes, highlights, total_read_time, total_read_pages) VALUES (?, ?, ?, ?, 0, 0, 0, 0, 0);")
    stmt:reset():bind(title, authors or "Author", md5, pages or 300):step()
    stmt:close()
    stmt = conn:prepare("SELECT last_insert_rowid();")
    local id = tonumber(stmt:reset():step()[1])
    stmt:close()
    conn:close()
    return id
end

--- Insert reading records: pages first..last, one per `step` seconds from `start_ts`.
function Fixture:read(id_book, first, last, start_ts, total_pages, duration)
    local conn = sqlite.open(self.path, "rwc")
    conn:exec("BEGIN;")
    local stmt = conn:prepare("INSERT OR IGNORE INTO page_stat_data VALUES (?, ?, ?, ?, ?);")
    local ts = start_ts
    for page = first, last do
        stmt:reset():bind(id_book, page, ts, duration or 30, total_pages or 300):step()
        ts = ts + (duration or 30)
    end
    stmt:close()
    conn:exec("COMMIT;")
    conn:close()
end

function Fixture:checksum()
    local handle = io.open(self.path, "rb")
    local data = handle:read("*a")
    handle:close()
    local sum = 0
    for index = 1, #data, 7 do sum = (sum * 31 + data:byte(index)) % 2147483647 end
    return sum .. ":" .. #data
end

function Fixture:remove()
    os.remove(self.path)
    os.remove(self.path .. "-wal")
    os.remove(self.path .. "-shm")
end

local function at(year, month, day, hour, minute)
    return os.time({ year = year, month = month, day = day, hour = hour or 12, min = minute or 0, sec = 0 })
end

-- Plugin instance ---------------------------------------------------------------

local function resetEnvironment()
    setting_store = {}
    shown = {}
    scheduled = {}
    next_ticks = {}
    log_lines = {}
end

local function makeInstance(options)
    options = options or {}
    local state = {
        current = options.current or 10,
        total = options.total or 300,
        file = options.file or "/mnt/us/books/book-a.epub",
        md5 = options.md5,
    }
    local now = options.now or { value = at(2026, 11, 23, 12) }
    local doc_store = options.doc_store or {}
    if state.md5 then doc_store.partial_md5_checksum = state.md5 end
    local instance = setmetatable({
        statistics_options = {
            db_path = options.db_path,
            sqlite = sqlite,
            lfs = { attributes = function(path, field)
                local handle = io.open(path, "rb")
                if not handle then return nil end
                handle:close()
                return field == "mode" and "file" or { mode = "file" }
            end },
            partial_md5 = function() return state.md5 end,
        },
        ui = {
            getCurrentPage = function() return state.current end,
            document = {
                file = state.file,
                getCurrentPage = function() return state.current end,
                getPageCount = function() return state.total end,
            },
            pagemap = { wantsPageLabels = function() return false end },
            doc_settings = {
                readSetting = function(_, key) return doc_store[key] end,
                saveSetting = function(_, key, value) doc_store[key] = value end,
                delSetting = function(_, key) doc_store[key] = nil end,
            },
            view = { footer = { settings = { item_prefix = "letters" },
                addAdditionalFooterContent = function() end, removeAdditionalFooterContent = function() end } },
            crelistener = { addAdditionalHeaderContent = function() end, removeAdditionalHeaderContent = function() end },
            menu = { registerToMainMenu = function() end },
            statistics = options.statistics,
        },
        goal_type = nil, goal_percentage = 0, goal_page = 0, goal_stable_page_idx = 0,
        last_goal_percentage = 0, start_percentage = 0, start_page = 0, start_stable_page_idx = 0,
        reminder_enabled = false, reminder_interval = 25, reminders_fired = {},
    }, { __index = ReadingGoal })
    instance._now = function() return now.value end
    if options.source then
        setting_store.reading_goal_settings = { progress_source = options.source }
    end
    instance:init()
    return instance, state, now, doc_store
end

local function turnTo(goal, state, page)
    state.current = page
    goal:onPageUpdate(page)
end

-- Unit tests: StatsDB queries -------------------------------------------------------

local function withConn(fixture, fn)
    local db = StatsDB:new({ db_path = fixture.path, sqlite = sqlite })
    local result, code, message = db:withConnection(function(conn) return { fn(conn) } end)
    if code then fail("connection failed: " .. tostring(code) .. " " .. tostring(message)) end
    return unpack(result or {})
end

local function dayWindow(year, month, day)
    return PeriodClock.window(string.format("%04d-%02d-%02d", year, month, day), "daily", 0)
end

local function testBasicDailyAggregation()
    local fx = newFixture()
    local book = fx:addBook("A", "md5-a")
    fx:read(book, 1, 20, at(2026, 11, 23, 9))
    local w = dayWindow(2026, 11, 23)
    local pages = withConn(fx, function(conn) return StatsDB.countAllBooks(conn, w.start_ts, w.end_ts) end)
    equal("test 1: 20 unique pages", pages, 20)
    fx:remove()
end

local function testMultipleBooks()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    local b = fx:addBook("B", "md5-b")
    fx:read(a, 1, 20, at(2026, 11, 23, 9))
    fx:read(b, 50, 78, at(2026, 11, 23, 20))
    local w = dayWindow(2026, 11, 23)
    local pages = withConn(fx, function(conn) return StatsDB.countAllBooks(conn, w.start_ts, w.end_ts) end)
    equal("test 2: all-books progress", pages, 49)
    fx:remove()
end

local function testDuplicatePageRecords()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    fx:read(a, 1, 10, at(2026, 11, 23, 9))
    fx:read(a, 1, 10, at(2026, 11, 23, 15)) -- re-read the same ten pages later that day
    fx:read(a, 5, 5, at(2026, 11, 23, 18))
    local w = dayWindow(2026, 11, 23)
    local pages, ids_pages = withConn(fx, function(conn)
        local all = StatsDB.countAllBooks(conn, w.start_ts, w.end_ts)
        local _set, count = StatsDB.bookPages(conn, { a }, w.start_ts, w.end_ts)
        return all, count
    end)
    equal("test 3: duplicates counted once (all books)", pages, 10)
    equal("test 3: duplicates counted once (book)", ids_pages, 10)
    fx:remove()
end

local function testSamePageDifferentDays()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    fx:read(a, 20, 20, at(2026, 11, 23, 9)) -- Monday
    fx:read(a, 20, 20, at(2026, 11, 24, 9)) -- Tuesday
    local mon, tue = dayWindow(2026, 11, 23), dayWindow(2026, 11, 24)
    local m, t = withConn(fx, function(conn)
        return StatsDB.countAllBooks(conn, mon.start_ts, mon.end_ts), StatsDB.countAllBooks(conn, tue.start_ts, tue.end_ts)
    end)
    equal("test 4: Monday", m, 1)
    equal("test 4: Tuesday", t, 1)
    fx:remove()
end

local function testFontLayoutChanges()
    local fx = newFixture()
    -- The book is now laid out in 600 pages; earlier records used 300.
    local a = fx:addBook("A", "md5-a", 600)
    fx:read(a, 5, 9, at(2026, 11, 23, 9), 300)    -- 5 pages before a font change
    fx:read(a, 20, 24, at(2026, 11, 23, 10), 600) -- 5 pages after it
    local w = dayWindow(2026, 11, 23)
    local pages, view_pages = withConn(fx, function(conn)
        local count = StatsDB.countAllBooks(conn, w.start_ts, w.end_ts)
        local view
        StatsDB.query(conn, "SELECT count(*) FROM (SELECT 1 FROM page_stat WHERE start_time >= ? AND start_time < ? GROUP BY id_book, page);",
            { w.start_ts, w.end_ts }, function(row) view = tonumber(row[1]) end)
        return count, view
    end)
    equal("test 9: pages counted in the layout they were read in", pages, 10)
    truthy("test 9: rescaling view would inflate the same records", view_pages > pages)
    fx:remove()
end

local function testWeeklyAggregation()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    local b = fx:addBook("B", "md5-b")
    fx:read(a, 1, 10, at(2026, 11, 23, 9))   -- Mon
    fx:read(b, 1, 15, at(2026, 11, 25, 9))   -- Wed
    fx:read(a, 11, 30, at(2026, 11, 29, 22)) -- Sun night
    fx:read(a, 31, 40, at(2026, 11, 30, 9))  -- next Monday, excluded
    fx:read(b, 1, 5, at(2026, 11, 22, 9))    -- previous Sunday, excluded
    local week = PeriodClock.window(PeriodClock.weekKey("2026-11-26"), "weekly", 0)
    equal("test 8: week starts Monday", week.key, "2026-11-23")
    local pages = withConn(fx, function(conn) return StatsDB.countAllBooks(conn, week.start_ts, week.end_ts) end)
    equal("test 8: weekly total", pages, 45)
    fx:remove()
end

local function testMidnightRolloverAndDayStart()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    fx:read(a, 1, 5, at(2026, 11, 23, 23, 50), 300, 60)  -- 23:50 .. 23:54
    fx:read(a, 6, 10, at(2026, 11, 24, 0, 10), 300, 60)  -- 00:10 .. 00:14
    local function count(window)
        return withConn(fx, function(conn) return StatsDB.countAllBooks(conn, window.start_ts, window.end_ts) end)
    end
    equal("test 7: midnight boundary, first day", count(PeriodClock.window("2026-11-23", "daily", 0)), 5)
    equal("test 7: midnight boundary, second day", count(PeriodClock.window("2026-11-24", "daily", 0)), 5)
    local offset = PeriodClock.offsetSeconds(4, 0)
    equal("test 7: 04:00 day start keeps late reading", count(PeriodClock.window("2026-11-23", "daily", offset)), 10)
    equal("test 7: 02:00 belongs to previous statistics day", PeriodClock.dayKey(at(2026, 11, 24, 2), offset), "2026-11-23")
    equal("test 7: 05:00 belongs to the new day", PeriodClock.dayKey(at(2026, 11, 24, 5), offset), "2026-11-24")
    fx:remove()
end

local function testDaylightSavingWindows()
    -- Only meaningful when the test process runs in a DST zone (CI sets TZ=America/New_York).
    local spring = PeriodClock.window("2026-03-08", "daily", 0)
    local fall = PeriodClock.window("2026-11-01", "daily", 0)
    local normal = PeriodClock.window("2026-11-24", "daily", 0)
    equal("normal day is 24h", normal.end_ts - normal.start_ts, 86400)
    if os.getenv("TZ") == "America/New_York" then
        equal("spring-forward day is 23h", spring.end_ts - spring.start_ts, 23 * 3600)
        equal("fall-back day is 25h", fall.end_ts - fall.start_ts, 25 * 3600)
        equal("day start survives DST", os.date("%H:%M", PeriodClock.window("2026-03-09", "daily", 4 * 3600).start_ts), "04:00")
    end
end

-- Provider tests -----------------------------------------------------------------

local function providerHost(file, md5, now, stats_plugin)
    return {
        ui = {
            document = { file = file },
            doc_settings = { readSetting = function(_, key) if key == "partial_md5_checksum" then return md5 end end },
            statistics = stats_plugin,
        },
        _now = function() return now.value end,
        _statisticsRefreshInterval = function() return 60 end,
    }
end

local function testDifferentDevicesAndBookIdentity()
    -- One merged database after sync. The Oasis reads in a 300-page layout,
    -- the Palma in 410 pages, and the book is stored under different paths.
    local fx = newFixture()
    fx:exec("PRAGMA journal_mode=WAL;") -- KOReader uses WAL where the device supports it
    local book = fx:addBook("The Book", "md5-same-file", 300)
    -- After metadata was edited on one device, sync added a second row for the same file.
    local renamed = fx:addBook("The Book (Edited)", "md5-same-file", 410)
    local other = fx:addBook("Other", "md5-other", 200)
    fx:read(book, 1, 20, at(2026, 11, 23, 8), 300)       -- Oasis: 20 pages
    fx:read(renamed, 100, 128, at(2026, 11, 23, 19), 410) -- Palma: 29 pages
    fx:read(other, 1, 3, at(2026, 11, 22, 9), 200)        -- yesterday, excluded
    local now = { value = at(2026, 11, 23, 21) }
    local window = dayWindow(2026, 11, 23)
    local before = fx:checksum()

    local oasis = StatisticsProvider:new(providerHost("/mnt/us/documents/The Book.epub", "md5-same-file", now),
        { db_path = fx.path, sqlite = sqlite, statistics_settings = function() return {} end })
    local palma = StatisticsProvider:new(providerHost("/storage/emulated/0/Books/the-book.epub", "md5-same-file", now),
        { db_path = fx.path, sqlite = sqlite, statistics_settings = function() return {} end })

    local o_all = oasis:getProgress({ scope = "global" }, {}, window)
    local p_all = palma:getProgress({ scope = "global" }, {}, window)
    local o_book = oasis:getProgress({ scope = "book" }, {}, window)
    equal("test 5: device A all books", o_all.pages_read, 49)
    equal("test 5: device B all books", p_all.pages_read, 49)
    equal("test 6: same book, different paths and rows", o_book.pages_read, 49)
    equal("test 5: time read summed", o_all.time_read, 49 * 30)
    equal("normalized source", o_all.source, "statistics")
    equal("normalized period start", o_all.period_start, window.start_ts)
    equal("book matched", oasis:getStatus().book, "matched")

    local stranger = StatisticsProvider:new(providerHost("/books/new.epub", "md5-unknown", now),
        { db_path = fx.path, sqlite = sqlite, statistics_settings = function() return {} end })
    equal("book not found shows zero", stranger:getProgress({ scope = "book" }, {}, window).pages_read, 0)
    equal("book not found status", stranger:getStatus().book, "not_found")
    equal("unknown book still sees all books", stranger:getProgress({ scope = "global" }, {}, window).pages_read, 49)

    equal("database not modified", fx:checksum(), before)
    for _, mode in ipairs(sqlite.modes) do
        if mode ~= "ro" and mode ~= "rwc" then fail("unexpected open mode " .. mode) end
    end
    fx:remove()
end

local function testReadOnlyAndConnectionsClosed()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a")
    fx:read(a, 1, 5, at(2026, 11, 23, 9))
    sqlite.modes = {}
    local opened, closed = sqlite.opened, sqlite.closed
    local now = { value = at(2026, 11, 23, 21) }
    local provider = StatisticsProvider:new(providerHost("/b/a.epub", "md5-a", now),
        { db_path = fx.path, sqlite = sqlite, statistics_settings = function() return {} end })
    provider:getProgress({ scope = "global" }, {}, dayWindow(2026, 11, 23))
    provider:invalidate()
    provider:getProgress({ scope = "book" }, {}, dayWindow(2026, 11, 23))
    equal("every connection read-only", table.concat(sqlite.modes, ","), "ro,ro")
    equal("every connection closed", sqlite.closed - closed, sqlite.opened - opened)

    -- A failing query still closes the connection.
    local db = StatsDB:new({ db_path = fx.path, sqlite = sqlite })
    local before_open, before_close = sqlite.opened, sqlite.closed
    local result, code = db:withConnection(function(conn) StatsDB.query(conn, "SELECT nope FROM missing_table;") end)
    equal("failed query returns nil", result, nil)
    equal("failed query classified", code, "incompatible")
    equal("failed query closed connection", sqlite.closed - before_close, sqlite.opened - before_open)
    fx:remove()
end

local function testCachingAndUnflushedLocalPages()
    local fx = newFixture()
    local a = fx:addBook("A", "md5-a", 300)
    fx:read(a, 1, 10, at(2026, 11, 23, 9), 300)
    local now = { value = at(2026, 11, 23, 12) }
    -- The Statistics plugin holds pages 10..14 in memory (page 10 is already in the DB).
    local stats = {
        id_curr_book = a,
        data = { pages = 300 },
        settings = { is_enabled = true },
        page_stat = {
            [10] = { { now.value - 300, 40 } },
            [11] = { { now.value - 260, 40 } },
            [12] = { { now.value - 220, 40 } },
            [13] = { { now.value - 180, 40 } },
            [14] = { { now.value - 140, 0 } }, -- current page, no duration yet
        },
    }
    local provider = StatisticsProvider:new(providerHost("/b/a.epub", "md5-a", now, stats),
        { db_path = fx.path, sqlite = sqlite })
    local window = dayWindow(2026, 11, 23)
    equal("unflushed pages included without duplicates", provider:getProgress({ scope = "book" }, {}, window).pages_read, 13)
    equal("unflushed pages count toward all books", provider:getProgress({ scope = "global" }, {}, window).pages_read, 13)

    -- Rows written by another device are not visible until the cache expires.
    local b = fx:addBook("B", "md5-b")
    fx:read(b, 1, 7, at(2026, 11, 23, 10))
    equal("cached within refresh interval", provider:getProgress({ scope = "global" }, {}, window).pages_read, 13)
    now.value = now.value + 61
    equal("refreshed after interval", provider:getProgress({ scope = "global" }, {}, window).pages_read, 20)

    -- The Statistics plugin flushes memory to the database: no dip in progress.
    fx:read(a, 11, 13, now.value - 260, 300, 40)
    stats.page_stat = { [14] = { { now.value - 140, 0 } } }
    equal("flush is detected and re-read", provider:getProgress({ scope = "book" }, {}, window).pages_read, 13)
    fx:remove()
end

local function testUnavailableDatabases()
    local now = { value = at(2026, 11, 23, 12) }
    local window = dayWindow(2026, 11, 23)

    local missing = StatisticsProvider:new(providerHost("/b/a.epub", "x", now),
        { db_path = tmp_dir .. "/definitely-missing-statistics.sqlite3", sqlite = sqlite, statistics_settings = function() return {} end })
    local result = missing:getProgress({ scope = "global" }, {}, window)
    equal("missing database fails gracefully", result.ok, false)
    equal("missing database status", missing:getStatus().code, "missing")

    local disabled = StatisticsProvider:new(providerHost("/b/a.epub", "x", now),
        { db_path = tmp_dir .. "/whatever.sqlite3", sqlite = sqlite, statistics_settings = function() return { is_enabled = false } end })
    disabled:getProgress({ scope = "global" }, {}, window)
    equal("statistics disabled status", disabled:getStatus().code, "disabled")

    local fx = newFixture("CREATE TABLE book (id integer, title text); CREATE TABLE page_stat_data (id_book integer, page integer);")
    local incompatible = StatisticsProvider:new(providerHost("/b/a.epub", "x", now),
        { db_path = fx.path, sqlite = sqlite, statistics_settings = function() return {} end })
    equal("incompatible schema fails gracefully", incompatible:getProgress({ scope = "global" }, {}, window).ok, false)
    equal("incompatible schema status", incompatible:getStatus().code, "incompatible")
    contains("incompatible schema names columns", incompatible:getStatus().detail, "page_stat_data.start_time")
    fx:remove()

    local garbage = tmp_dir .. "/readinggoal-garbage.sqlite3"
    local handle = io.open(garbage, "wb")
    handle:write(string.rep("not a database ", 100))
    handle:close()
    local corrupt = StatisticsProvider:new(providerHost("/b/a.epub", "x", now),
        { db_path = garbage, sqlite = sqlite, statistics_settings = function() return {} end })
    equal("corrupt database fails gracefully", corrupt:getProgress({ scope = "global" }, {}, window).ok, false)
    os.remove(garbage)
end

-- Goal engine integration -----------------------------------------------------------

local function testPrimaryUseCaseAndLifecycle()
    resetEnvironment()
    local fx = newFixture()
    local book = fx:addBook("The Book", "md5-book", 300)
    local now = { value = at(2026, 11, 23, 7) }
    local goal = makeInstance({ db_path = fx.path, md5 = "md5-book", now = now, source = "statistics" })
    goal:onReaderReady()
    truthy("global daily set", goal:_setPeriodicGoal("global", "daily", 45, "normal"))
    truthy("book daily set", goal:_setPeriodicGoal("book", "daily", 30, "normal"))
    equal("starts at zero", goal:_getDailyWeeklyRead(goal.settings.global_daily), 0)
    truthy("refresh scheduled in statistics mode", #scheduled > 0)

    fx:read(book, 1, 20, at(2026, 11, 23, 8), 300)       -- Kindle Oasis
    fx:read(book, 100, 128, at(2026, 11, 23, 19), 410)   -- Boox Palma 2, merged by sync
    now.value = at(2026, 11, 23, 21)
    goal:_refreshStatisticsProgress(true)
    contains("49 / 45 daily goal achieved", goal:_statusBarText(), "✓ 49/45pg all/day")
    contains("book goal uses the same records", goal:_statusBarText(), "✓ 49/30pg book/day")
    local reached = 0
    for _, widget in ipairs(shown) do
        if widget.text and widget.text:find("Daily goal reached", 1, true) then reached = reached + 1 end
    end
    equal("completion notified once per goal", reached, 2)
    local state = goal:_goalProgressState(goal.settings.global_daily)
    equal("normalized observed pages", state.observed_pages, 49)
    equal("normalized completion", state.completed, true)
    equal("normalized source", state.source, "statistics")

    -- Page turns do not add to statistics goals.
    local _g, st = goal, goal.ui
    goal.ui.getCurrentPage = function() return 60 end
    goal.ui.document.getCurrentPage = function() return 60 end
    goal:onPageUpdate(60)
    equal("page turn does not increment", goal:_getDailyWeeklyRead(goal.settings.global_daily), 49)

    -- Next day: history archived, then a short day carries over.
    now.value = at(2026, 11, 24, 9)
    fx:read(book, 200, 229, at(2026, 11, 24, 8), 410)
    goal:_refreshStatisticsProgress(true)
    equal("day two observed", goal:_getDailyWeeklyRead(goal.settings.global_daily), 30)
    local history = goal:_historyEntries()
    local archived
    for _, entry in ipairs(history) do
        if entry.scope == "global" and entry.date == "2026-11-23" then archived = entry end
    end
    truthy("day one archived", archived)
    equal("day one archived as reached", archived and archived.status, "reached")
    equal("day one archived read", archived and archived.read, 49)
    equal("day one archived source", archived and archived.source, "statistics")

    now.value = at(2026, 11, 25, 9)
    goal:_refreshStatisticsProgress(true)
    equal("carry-over from 30/45", goal:_effectivePeriodicTarget(goal.settings.global_daily), 60)
    fx:remove()
end

local function testBackfillAfterGapUsesSyncedData()
    resetEnvironment()
    local fx = newFixture()
    local book = fx:addBook("The Book", "md5-book", 300)
    local now = { value = at(2026, 11, 23, 9) }
    local goal = makeInstance({ db_path = fx.path, md5 = "md5-book", now = now, source = "statistics" })
    goal:_setPeriodicGoal("global", "daily", 40, "normal")
    goal:_getDailyWeeklyRead(goal.settings.global_daily)
    -- This device sleeps for two days while the other device reads and syncs.
    fx:read(book, 1, 85, at(2026, 11, 24, 20), 410) -- covers 40 + 40 carried
    now.value = at(2026, 11, 25, 9)
    goal:_refreshStatisticsProgress(true)
    local by_date = {}
    for _, entry in ipairs(goal:_historyEntries()) do by_date[entry.date] = entry end
    equal("missed day before gap", by_date["2026-11-23"] and by_date["2026-11-23"].status, "missed")
    equal("gap day filled from statistics", by_date["2026-11-24"] and by_date["2026-11-24"].read, 85)
    equal("gap day reached its carried target", by_date["2026-11-24"] and by_date["2026-11-24"].status, "reached")
    equal("no carry after catch-up", goal:_effectivePeriodicTarget(goal.settings.global_daily), 40)
    fx:remove()
end

local function testProviderSwitching()
    resetEnvironment()
    local fx = newFixture()
    local book = fx:addBook("The Book", "md5-book", 300)
    local now = { value = at(2026, 11, 23, 9) }
    local goal, state = makeInstance({ db_path = fx.path, md5 = "md5-book", now = now, current = 10 })
    equal("default source is page turns", goal:_progressSource(), "page_turn")
    equal("default stored in settings", goal.settings.progress_source, "page_turn")
    goal:_setPeriodicGoal("book", "daily", 30, "normal")
    goal:_setPeriodicGoal("global", "weekly", 200, "normal")
    turnTo(goal, state, 15)
    equal("page-turn progress", goal:_getDailyWeeklyRead(goal.book_daily), 5)

    -- Statistics hold 12 pages for today (including the 5 turned above, flushed).
    fx:read(book, 10, 21, at(2026, 11, 23, 8), 300)
    truthy("switch to statistics", goal:_setProgressSource("statistics"))
    equal("statistics replaces, not adds", goal:_getDailyWeeklyRead(goal.book_daily), 12)
    equal("weekly also recalculated", goal:_getDailyWeeklyRead(goal.settings.global_weekly), 12)
    equal("targets unchanged", goal.book_daily.target_pages, 30)
    turnTo(goal, state, 25)
    equal("no double counting while in statistics mode", goal:_getDailyWeeklyRead(goal.book_daily), 12)

    truthy("switch back to page turns", goal:_setProgressSource("page_turn"))
    equal("value kept on switch back", goal:_getDailyWeeklyRead(goal.book_daily), 12)
    turnTo(goal, state, 20) -- backward: nothing
    turnTo(goal, state, 28) -- forward from the baseline at 25
    equal("resumes from a safe baseline", goal:_getDailyWeeklyRead(goal.book_daily), 15)
    equal("goal configuration intact", goal.book_daily.target_pages, 30)
    equal("weekly goal intact", goal.settings.global_weekly.target_pages, 200)
    equal("switching again is a no-op", goal:_setProgressSource("page_turn"), false)
    fx:remove()
end

local function testStablePageGoalsStayOnPageTurns()
    resetEnvironment()
    local fx = newFixture()
    local now = { value = at(2026, 11, 23, 9) }
    local goal = makeInstance({ db_path = fx.path, md5 = "x", now = now, source = "statistics" })
    local stable_goal = { scope = "book", mode = "daily", page_mode = "stable", target_pages = 10 }
    local normal_goal = { scope = "book", mode = "daily", page_mode = "normal", target_pages = 10 }
    equal("stable goal uses page turns", goal:_goalSource(stable_goal), "page_turn")
    equal("normal goal uses statistics", goal:_goalSource(normal_goal), "statistics")
    fx:remove()
end

local function testFailurePreservesLastValue()
    resetEnvironment()
    local fx = newFixture()
    local book = fx:addBook("The Book", "md5-book", 300)
    fx:read(book, 1, 25, at(2026, 11, 23, 8), 300)
    local now = { value = at(2026, 11, 23, 9) }
    local goal = makeInstance({ db_path = fx.path, md5 = "md5-book", now = now, source = "statistics" })
    goal:_setPeriodicGoal("global", "daily", 45, "normal")
    equal("initial read", goal:_getDailyWeeklyRead(goal.settings.global_daily), 25)
    fx:remove()
    now.value = now.value + 120
    goal:_refreshStatisticsProgress(true)
    equal("last valid value preserved", goal:_getDailyWeeklyRead(goal.settings.global_daily), 25)
    contains("stale value is marked", goal:_statusBarText(), "25?/45pg")
    contains("diagnostic explains", goal:_statisticsStatusText(), "not found")
end

local function testMigrationFromVersion4()
    resetEnvironment()
    setting_store.reading_goal_settings = {
        schema_version = 4,
        global_daily = { scope = "global", mode = "daily", target_pages = 20, page_mode = "normal",
            log = { ["2026-11-23"] = { pages_read = 7, carry_in = 0, effective_target = 20 } } },
        history = { { id = "old", kind = "periodic", status = "reached" } },
    }
    local goal = makeInstance({ now = { value = at(2026, 11, 23, 12) } })
    equal("missing progress_source defaults to page turns", goal.settings.progress_source, "page_turn")
    equal("schema bumped", goal.settings.schema_version, 5)
    equal("existing goal intact", goal.settings.global_daily.target_pages, 20)
    equal("existing progress intact", goal:_getDailyWeeklyRead(goal.settings.global_daily), 7)
    equal("existing history intact", goal:_historyEntries()[1].id, "old")
end


-- Daily percentage goal ----------------------------------------------------------

local BookCoverage = require("readinggoal/bookcoverage")

local function near(name, actual, expected, tolerance)
    assertions = assertions + 1
    if type(actual) ~= "number" or math.abs(actual - expected) > (tolerance or 0.01) then
        fail(string.format("%s: got %s, expected %.4f", name, tostring(actual), expected))
    end
end

local function shownText(fragment)
    for _, widget in ipairs(shown) do
        if widget.text and tostring(widget.text):find(fragment, 1, true) then return widget.text end
    end
    return nil
end

local function historyBy(goal, kind)
    local found = {}
    for _, entry in ipairs(goal:_historyEntries()) do
        if entry.kind == kind then found[#found + 1] = entry end
    end
    return found
end

local function testCoverageMath()
    equal("Nov 27 to Dec 17 counts 21 days", BookCoverage.daysInclusive("2026-11-27", "2026-12-17"), 21)
    equal("Nov 27 to Dec 3 counts 7 days", BookCoverage.daysInclusive("2026-11-27", "2026-12-03"), 7)
    equal("deadline today is one day", BookCoverage.daysInclusive("2026-12-03", "2026-12-03"), 1)
    equal("past deadline is zero days", BookCoverage.daysInclusive("2026-12-04", "2026-12-03"), 0)
    near("example 1: whole book by Dec 17", BookCoverage.dailyTarget(1, 21), 100 / 21)
    near("example 2: half the book by Dec 3", BookCoverage.dailyTarget(0.5, 7), 50 / 7)
    -- Page sets compare pages within one layout only.
    local set = {}
    BookCoverage.pageSetAddRange(set, 3441, 1, 300)
    BookCoverage.pageSetAddRange(set, 3441, 299, 320)
    equal("ranges merge", #set["3441"], 1)
    truthy("page in set", BookCoverage.pageSetHas(set, 3441, 310))
    equal("same page number, other layout, not in set", BookCoverage.pageSetHas(set, 4600, 310), false)
    near("one page is worth 1/total", BookCoverage.newShare({ ["3441:321"] = true }, {}, set), 1 / 3441, 1e-12)
    near("re-read in same layout adds nothing", BookCoverage.newShare({ ["3441:100"] = true }, {}, set), 0, 1e-12)
    near("zoom does not change the share", BookCoverage.newShare({ ["4600:1"] = true, ["4600:2"] = true }, {}, {})
        * 4600, 2, 1e-9)
    equal("invalid keys ignored", BookCoverage.parseKey("10:11"), nil)
end

local function testFinishByPreviewExamples()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal = makeInstance({ now = now, current = 1, total = 400 })
    local first = goal:_finishByPreview("2026-12-17")
    equal("example 1 days", first.days, 21)
    near("example 1 remaining", first.remaining, 99.75)
    near("example 1 daily", first.daily, 99.75 / 21)
    local second, state = makeInstance({ now = now, current = 200, total = 400 })
    local preview = second:_finishByPreview("2026-12-03")
    equal("example 2 days", preview.days, 7)
    near("example 2 daily", preview.daily, 50 / 7)
    equal("past date rejected", second:_finishByPreview("2026-11-26"), nil)
    truthy("today allowed", second:_finishByPreview("2026-11-27"))
end

local function testDeadlineGoalWithPageTurns()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal, state = makeInstance({ now = now, current = 500, total = 1000 })
    truthy("finish-by goal set", goal:_setPercentGoal({ pace = "deadline", deadline = "2026-12-03" }))
    local today = goal:_percentGoalState()
    near("50% left over 7 days", today.target, 50 / 7)
    near("starts at zero today", today.read, 0)
    contains("status bar shows percent goal", goal:_statusBarText(), "0.0/7.1% book/day")
    for page = 501, 572 do turnTo(goal, state, page) end
    near("72 pages of 1000 read", goal:_percentGoalState().read, 7.2)
    contains("status bar reached", goal:_statusBarText(), "✓ 7.2/7.1% book/day")
    truthy("reached notification", shownText("Daily % goal reached"))

    -- Next morning the target is recalculated from what is left.
    now.value = at(2026, 11, 28, 9)
    local next_day = goal:_percentGoalState()
    near("re-paced target", next_day.target, (100 - 57.2) / 6)
    local days = historyBy(goal, "percent")
    equal("yesterday archived", days[1] and days[1].date, "2026-11-27")
    equal("yesterday reached", days[1] and days[1].status, "reached")

    -- Jumping to the endnotes adds only the page read there.
    turnTo(goal, state, 990)
    turnTo(goal, state, 572)
    for page = 573, 582 do turnTo(goal, state, page) end
    near("jump counts one page, then ten more", goal:_percentGoalState().read, 1.1)

    -- Missed days re-pace instead of carrying over.
    now.value = at(2026, 12, 1, 9)
    local later = goal:_percentGoalState()
    near("re-paced after missed days", later.target, (100 - 58.3) / 3, 0.05)
    equal("missed gap days archived", #historyBy(goal, "percent"), 4)

    -- Deadline passes without finishing.
    now.value = at(2026, 12, 4, 9)
    equal("expired goal is removed", goal:_percentGoalState(), nil)
    local final = historyBy(goal, "percent-goal")
    equal("expiry recorded", final[1] and final[1].status, "expired")
    truthy("expiry announced", shownText("ended on"))
end

local function testFixedPaceCarriesOver()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal, state = makeInstance({ now = now, current = 100, total = 1000 })
    truthy("fixed goal set", goal:_setPercentGoal({ pace = "fixed", percent_per_day = 5 }))
    for page = 101, 120 do turnTo(goal, state, page) end
    near("2% read", goal:_percentGoalState().read, 2)
    now.value = at(2026, 11, 28, 9)
    near("3% shortfall carried", goal:_percentGoalState().target, 8)
    equal("fixed goal rejects 0", goal:_setPercentGoal({ pace = "fixed", percent_per_day = 0 }), false)
end

local function testFinishingTheBook()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal, state, _now, doc_store = makeInstance({ now = now, current = 90, total = 100 })
    goal:_setPercentGoal({ pace = "deadline", deadline = "2026-12-17" })
    for page = 91, 98 do turnTo(goal, state, page) end
    truthy("finished at 98% coverage", goal.book_percent == nil)
    local final = historyBy(goal, "percent-goal")
    equal("finish recorded", final[1] and final[1].status, "finished")
    truthy("finish announced", shownText("Book finished"))
    equal("finished goal cleared from document", doc_store.reading_goal.book_percent, nil)

    -- KOReader marking the book complete also finishes it, but not when the
    -- goal was set on an already-complete book (a re-read).
    resetEnvironment()
    local reread, reread_state, _n, reread_store = makeInstance({ now = now, current = 1, total = 100,
        doc_store = { summary = { status = "complete" } } })
    reread:_setPercentGoal({ pace = "fixed", percent_per_day = 5 })
    turnTo(reread, reread_state, 3)
    truthy("re-read of a complete book keeps going", reread.book_percent ~= nil)
    resetEnvironment()
    local marked, marked_state, _m, marked_store = makeInstance({ now = now, current = 10, total = 100 })
    marked:_setPercentGoal({ pace = "fixed", percent_per_day = 5 })
    marked_store.summary = { status = "complete" }
    turnTo(marked, marked_state, 11)
    truthy("marking complete finishes the goal", marked.book_percent == nil)
end

local function testPercentGoalAcrossDevicesWithStatistics()
    resetEnvironment()
    local fx = newFixture()
    local book = fx:addBook("The Book", "md5-book", 300)
    local now = { value = at(2026, 11, 27, 7) }
    -- Last month's full read of the book must not count (this is a re-read
    -- from the middle, and only reading since the goal was set counts).
    fx:read(book, 1, 300, at(2026, 10, 1, 8), 300, 6)
    local oasis, oasis_state = makeInstance({ db_path = fx.path, md5 = "md5-book", now = now,
        source = "statistics", current = 150, total = 300 })
    truthy("goal set at 50%", oasis:_setPercentGoal({ pace = "deadline", deadline = "2026-12-03" }))
    near("target from position, not old statistics", oasis:_percentGoalState().target, 50 / 7)

    fx:read(book, 151, 180, at(2026, 11, 27, 8), 300)  -- Oasis: 50% to 60%
    fx:read(book, 247, 287, at(2026, 11, 27, 19), 410) -- Palma: 60% to 70% in a 410-page layout
    now.value = at(2026, 11, 27, 21)
    oasis:_refreshStatisticsProgress(true)
    near("both devices' reading counts", oasis:_percentGoalState().read, 20, 0.3)
    oasis_state.current = 160
    oasis:onPageUpdate(160)
    near("page turns add nothing in statistics mode", oasis:_percentGoalState().read, 20, 0.3)

    -- The Palma has its own copy of the goal (set at the same point) and its own layout.
    local palma = makeInstance({ db_path = fx.path, md5 = "md5-book", now = { value = at(2026, 11, 27, 7) },
        source = "statistics", current = 205, total = 410, file = "/storage/Books/the-book.epub" })
    palma:_setPercentGoal({ pace = "deadline", deadline = "2026-12-03" })
    palma._now = function() return at(2026, 11, 27, 21) end
    palma:_refreshStatisticsProgress(true)
    near("same percentage on the other layout", palma:_percentGoalState().read, 20, 0.3)

    -- The next day starts from the combined coverage.
    now.value = at(2026, 11, 28, 9)
    oasis:_refreshStatisticsProgress(true)
    near("re-paced from 70%", oasis:_percentGoalState().target, 30 / 6, 0.1)
    local days = historyBy(oasis, "percent")
    equal("day archived from statistics", days[1] and days[1].source, "statistics")
    near("archived read", days[1] and days[1].read, 20, 0.3)

    -- Switching to page turns keeps the coverage and continues from it.
    truthy("switch to page turns", oasis:_setProgressSource("page_turn"))
    oasis_state.current = 210
    oasis:onPageUpdate(210)
    for page = 211, 225 do turnTo(oasis, oasis_state, page) end
    near("page turns continue past combined coverage", oasis:_percentGoalState().read, 5, 0.5)
    fx:remove()
end

local function testPercentGoalStatusBars()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal, state = makeInstance({ now = now, current = 500, total = 1000 })
    goal:_setPercentGoal({ pace = "deadline", deadline = "2026-12-03" })
    equal("status bar turned on with the goal", goal.settings.show_value_in_footer, true)
    for page = 501, 540 do turnTo(goal, state, page) end
    equal("status bar text", goal.additional_footer_content_func(), "G: 4.0/7.1% book/day")
    goal.settings.show_value_in_header = true
    equal("alt status bar text", goal.additional_header_content_func(), "⚑ 4.0/7.1% book/day")
    shown = {}
    goal:_showPercentGoalDialog()
    local dialog = shown[#shown]
    local labels = {}
    for _, widget in ipairs(dialog and dialog.widgets or {}) do labels[#labels + 1] = widget.text end
    contains("dialog offers alt status bar", table.concat(labels, "|"), "Show goal in alt status bar")
    contains("dialog offers status bar", table.concat(labels, "|"), "Show goal in status bar")
end

local function testDifferentFilesOfTheSameBook()
    resetEnvironment()
    local fx = newFixture()
    -- Oasis copy and Palma copy have different fingerprints (Calibre rewrote one).
    local oasis_row = fx:addBook("War and Peace", "md5-oasis", 1200, "Leo Tolstoy")
    local now = { value = at(2026, 12, 2, 7) }
    local goal, state = makeInstance({ db_path = fx.path, md5 = "md5-oasis", now = now, source = "statistics",
        current = 600, total = 1200 })
    goal.ui.doc_props = { display_title = "War and Peace", authors = "Leo Tolstoy" }
    goal:_setPercentGoal({ pace = "fixed", percent_per_day = 2 })
    goal:_setPeriodicGoal("book", "daily", 30, "normal")
    fx:read(oasis_row, 601, 612, at(2026, 12, 2, 8), 1200) -- 12 of 1200 pages = 1%

    -- Before sync: only this device.
    now.value = at(2026, 12, 2, 9)
    goal:_refreshStatisticsProgress(true)
    near("before sync: this device only", goal:_percentGoalState().read, 1, 0.01)

    -- Sync brings the Palma's record for its own copy, with different case.
    local palma_row = fx:addBook("war and peace ", "md5-palma", 900, "leo tolstoy")
    local other = fx:addBook("War and Peace", "md5-other-author", 500, "Somebody Else")
    fx:read(palma_row, 460, 477, at(2026, 12, 2, 12), 900) -- 18 pages of 900 = 2%
    fx:read(other, 1, 50, at(2026, 12, 2, 12), 500)
    now.value = at(2026, 12, 2, 13)
    goal:_refreshStatisticsProgress(true)
    near("after sync: both copies count, without reopening", goal:_percentGoalState().read, 3, 0.01)
    equal("page goal also sees both copies", goal:_getDailyWeeklyRead(goal.book_daily), 30)

    local status = goal:_statisticsStatusText(true)
    contains("diagnostic counts records", status, "This book has 2 statistics record(s).")
    contains("diagnostic explains title match", status, "1 of them matched by title and author")
    contains("diagnostic shows other devices", status, "Today on other layouts (another device, or a font, zoom, or rotation change): 18 pages read.")

    -- Nothing synced yet from other devices: say so.
    resetEnvironment()
    local fx2 = newFixture()
    local only = fx2:addBook("Solo", "md5-solo", 300, "A")
    fx2:read(only, 1, 5, at(2026, 12, 2, 8), 300)
    local lonely = makeInstance({ db_path = fx2.path, md5 = "md5-solo", now = { value = at(2026, 12, 2, 9) },
        source = "statistics", total = 300 })
    lonely:_setPercentGoal({ pace = "fixed", percent_per_day = 2 })
    contains("hint to sync", lonely:_statisticsStatusText(true), "Run Sync now on the other device first")
    fx:remove()
    fx2:remove()
end

local function testSyncNowUsesKOReaderSync()
    resetEnvironment()
    local synced = 0
    local goal = makeInstance({ source = "statistics", statistics = {
        settings = { is_enabled = true },
        canSync = function() return true end,
        onSyncBookStats = function(_, interactive) if interactive then synced = synced + 1 end end,
    } })
    goal:_syncStatisticsNow()
    equal("KOReader sync triggered", synced, 1)
    truthy("refresh scheduled after sync", #scheduled >= 2)
    resetEnvironment()
    local unset = makeInstance({ source = "statistics", statistics = {
        settings = { is_enabled = true },
        canSync = function() return false end,
        onSyncBookStats = function() synced = synced + 1 end,
    } })
    unset:_syncStatisticsNow()
    equal("no sync without a server", synced, 1)
    truthy("explains how to set a server", shownText("Cloud sync"))
end

local function testZoomDoesNotChangePercentage()
    -- Your Dec 4: an hour zoomed in (60 pages of a 4,600-page layout), then
    -- zoomed out (57 pages of a 3,441-page layout), with earlier days read in
    -- other layouts on both devices.
    resetEnvironment()
    local fx = newFixture()
    local ZOOM_IN, ZOOM_OUT, OASIS = 4600, 3441, 2800
    local book = fx:addBook("War and Peace", "md5-wp", ZOOM_OUT, "Leo Tolstoy")
    local now = { value = at(2026, 12, 2, 7) }
    local goal = makeInstance({ db_path = fx.path, md5 = "md5-wp", now = now, source = "statistics",
        current = 300, total = ZOOM_OUT })
    goal:_setPercentGoal({ pace = "deadline", deadline = "2026-12-30" })
    -- Dec 2 and 3: Boox zoomed out and the Oasis, pages beyond the start.
    fx:read(book, 301, 360, at(2026, 12, 2, 20), ZOOM_OUT)
    fx:read(book, 250, 300, at(2026, 12, 3, 8), OASIS)
    fx:read(book, 361, 380, at(2026, 12, 3, 20), ZOOM_OUT)
    -- Dec 4 morning zoomed in, then zoomed out for the rest of the day.
    local p = math.floor(380 / ZOOM_OUT * ZOOM_IN)
    fx:read(book, p + 1, p + 60, at(2026, 12, 4, 7), ZOOM_IN, 60)
    local q = math.floor((p + 60) / ZOOM_IN * ZOOM_OUT)
    fx:read(book, q + 1, q + 57, at(2026, 12, 4, 19), ZOOM_OUT, 60)
    now.value = at(2026, 12, 4, 21)
    goal:_refreshStatisticsProgress(true)
    near("both zoom levels count fully", goal:_percentGoalState().read, (60 / ZOOM_IN + 57 / ZOOM_OUT) * 100, 0.01)
    local days = {}
    for _, entry in ipairs(historyBy(goal, "percent")) do days[entry.date] = entry.read end
    near("Dec 3 includes the Oasis pages", days["2026-12-03"], (51 / OASIS + 20 / ZOOM_OUT) * 100, 0.06)
    -- Re-reading yesterday's pages in the same layout adds nothing.
    fx:read(book, 361, 380, at(2026, 12, 4, 20), ZOOM_OUT)
    now.value = now.value + 120
    goal:_refreshStatisticsProgress(true)
    near("same-layout re-read adds nothing", goal:_percentGoalState().read, (60 / ZOOM_IN + 57 / ZOOM_OUT) * 100, 0.01)
    -- Book completed = start position + everything counted.
    local expected = 300 / ZOOM_OUT + 60 / ZOOM_OUT + 51 / OASIS + 20 / ZOOM_OUT + 60 / ZOOM_IN + 57 / ZOOM_OUT
    near("share of book completed", goal:_percentGoalState().covered, expected, 0.0005)
    fx:remove()
end

local function testMigratesIntervalGoals()
    resetEnvironment()
    local now = { value = at(2026, 12, 4, 9) }
    local doc_store = { reading_goal = { book_percent = {
        goal_id = "book-percent-1", kind = "percent", scope = "book", mode = "daily", page_mode = "normal",
        pace = "deadline", deadline = "2026-12-30", created_at = at(2026, 12, 2, 7), active = true,
        covered = { { 0, 0.1 }, { 0.2, 0.25 } }, archived_periods = {},
        log = { ["2026-12-04"] = { percent_read = 1.3, effective_target = 3.4, intervals = { { 0.2, 0.25 } } } },
    } } }
    local goal, state = makeInstance({ now = now, current = 900, total = 3441, doc_store = doc_store })
    goal:onReaderReady()
    local migrated = goal.book_percent
    near("covered share becomes the starting point", migrated.start_fraction, 0.15, 1e-9)
    equal("old intervals removed", migrated.covered, nil)
    for page = 901, 910 do turnTo(goal, state, page) end
    near("counting continues per layout", goal:_percentGoalState().read, 10 / 3441 * 100, 0.001)
end

local function testPercentGoalPersistsAndStops()
    resetEnvironment()
    local now = { value = at(2026, 11, 27, 10) }
    local goal, state, _n, doc_store = makeInstance({ now = now, current = 100, total = 1000 })
    goal:_setPercentGoal({ pace = "fixed", percent_per_day = 3 })
    for page = 101, 110 do turnTo(goal, state, page) end
    truthy("stored in the document", doc_store.reading_goal.book_percent)
    local reopened = makeInstance({ now = now, current = 110, total = 1000, doc_store = doc_store })
    reopened:onReaderReady()
    near("restored after reopening", reopened:_percentGoalState().read, 1)
    truthy("page goals untouched", reopened.book_daily == nil)
    reopened:_stopPercentGoal()
    equal("stopped", reopened.book_percent, nil)
    local final = historyBy(reopened, "percent-goal")
    equal("stop recorded", final[1] and final[1].status, "stopped")
end

testBasicDailyAggregation()
testMultipleBooks()
testDuplicatePageRecords()
testSamePageDifferentDays()
testDifferentDevicesAndBookIdentity()
testMidnightRolloverAndDayStart()
testDaylightSavingWindows()
testWeeklyAggregation()
testFontLayoutChanges()
testReadOnlyAndConnectionsClosed()
testCachingAndUnflushedLocalPages()
testUnavailableDatabases()
testPrimaryUseCaseAndLifecycle()
testBackfillAfterGapUsesSyncedData()
testProviderSwitching()
testStablePageGoalsStayOnPageTurns()
testFailurePreservesLastValue()
testMigrationFromVersion4()
testCoverageMath()
testFinishByPreviewExamples()
testDeadlineGoalWithPageTurns()
testFixedPaceCarriesOver()
testFinishingTheBook()
testPercentGoalAcrossDevicesWithStatistics()
testPercentGoalPersistsAndStops()
testPercentGoalStatusBars()
testDifferentFilesOfTheSameBook()
testSyncNowUsesKOReaderSync()
testZoomDoesNotChangePercentage()
testMigratesIntervalGoals()

if failures > 0 then
    io.stderr:write(string.format("%d/%d assertions failed\n", failures, assertions))
    os.exit(1)
end
print(string.format("PASS  %d assertions", assertions))
