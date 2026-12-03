--[[
Statistics progress provider.

Calculates goal progress from KOReader's reading statistics database
(statistics.sqlite3) instead of from page-turn events. When statistics are
synchronized between devices, pages read on every device count toward the
same goal.

Sources combined for one goal period:
  1. Rows already in the database, for every device whose data has been
     merged locally (queried read-only, cached for the refresh interval).
  2. Pages the Statistics plugin on *this* device has recorded in memory but
     not flushed yet. KOReader writes to the database only every 50 page
     turns or on certain events, so without this overlay local progress would
     lag behind by up to 50 pages.

The provider only reports observed pages. Targets, carry-over, completion,
notifications, and history stay in the goal engine (main.lua).
]]

local BookCoverage = require("readinggoal/bookcoverage")
local StatsDB = require("readinggoal/statsdb")

local StatisticsProvider = {}
StatisticsProvider.__index = StatisticsProvider

StatisticsProvider.source = "statistics"

local DEFAULT_REFRESH_INTERVAL = 60
local MIN_RETRY_DELAY = 10

local function lazyRequire(name)
    local ok, module = pcall(require, name)
    if ok then return module end
    return nil
end

local function logWarn(...)
    local logger = lazyRequire("logger")
    if logger and logger.warn then pcall(logger.warn, "ReadingGoal statistics:", ...) end
end

local function logInfo(...)
    local logger = lazyRequire("logger")
    if logger and logger.info then pcall(logger.info, "ReadingGoal statistics:", ...) end
end

--- @param host table the ReadingGoal plugin instance
-- @param options table|nil
--   db                  StatsDB instance (tests inject one)
--   db_path, sqlite, lfs  forwarded to StatsDB:new when db is not given
--   statistics_settings function returning KOReader's "statistics" settings table
--   partial_md5         function(file) returning the document's partial MD5
function StatisticsProvider:new(host, options)
    options = options or {}
    local o = setmetatable({}, self)
    o.host = host
    o.db = options.db or StatsDB:new(options)
    o.statistics_settings = options.statistics_settings
    o.partial_md5 = options.partial_md5
    o.cache = {}
    o.book = nil
    o.schema_ok = false
    o.retry_after = 0
    o.pending_count = nil
    o.status = { ok = false, code = "unknown" }
    o.book_status = { code = "unknown" }
    return o
end

function StatisticsProvider:_now()
    if self.host and self.host._now then return self.host:_now() end
    return os.time()
end

function StatisticsProvider:_refreshInterval()
    local value = self.host and self.host._statisticsRefreshInterval and self.host:_statisticsRefreshInterval()
    value = tonumber(value) or DEFAULT_REFRESH_INTERVAL
    return math.max(5, value)
end

function StatisticsProvider:_ui()
    return self.host and self.host.ui
end

function StatisticsProvider:_statsPlugin()
    local ui = self:_ui()
    return ui and ui.statistics
end

function StatisticsProvider:_statisticsSettings()
    if self.statistics_settings then return self.statistics_settings() end
    local stats = self:_statsPlugin()
    if stats and type(stats.settings) == "table" then return stats.settings end
    if G_reader_settings and G_reader_settings.readSetting then
        local ok, value = pcall(G_reader_settings.readSetting, G_reader_settings, "statistics")
        if ok then return value end
    end
    return nil
end

function StatisticsProvider:isStatisticsEnabled()
    local settings = self:_statisticsSettings()
    if type(settings) == "table" and settings.is_enabled == false then return false end
    return true
end

function StatisticsProvider:_setStatus(code, detail)
    local now = self:_now()
    self.status = {
        ok = code == "ok",
        code = code,
        detail = detail,
        checked_at = now,
        updated_at = code == "ok" and now or (self.status and self.status.updated_at),
    }
end

-- Book identity -----------------------------------------------------------

function StatisticsProvider:_documentFile()
    local ui = self:_ui()
    return ui and ui.document and ui.document.file
end

function StatisticsProvider:_documentMD5(file)
    local ui = self:_ui()
    if ui and ui.doc_settings and ui.doc_settings.readSetting then
        local ok, md5 = pcall(ui.doc_settings.readSetting, ui.doc_settings, "partial_md5_checksum")
        if ok and type(md5) == "string" and md5 ~= "" then return md5 end
    end
    local stats = self:_statsPlugin()
    if stats and type(stats.doc_md5) == "string" and stats.doc_md5 ~= "" then return stats.doc_md5 end
    if not file then return nil end
    local compute = self.partial_md5
    if not compute then
        local util = lazyRequire("util")
        compute = util and util.partialMD5
    end
    if compute then
        local ok, md5 = pcall(compute, file)
        if ok and type(md5) == "string" and md5 ~= "" then return md5 end
    end
    return nil
end

function StatisticsProvider:_documentTitleAuthors()
    local stats = self:_statsPlugin()
    if stats and type(stats.data) == "table" and type(stats.data.title) == "string" then
        return stats.data.title, stats.data.authors
    end
    local ui = self:_ui()
    local props = ui and ui.doc_props
    if type(props) == "table" then
        return props.display_title or props.title, props.authors
    end
    return nil, nil
end

--- Resolve the open document to its statistics book ids.
-- 1. Every record with the same partial MD5 fingerprint as this file (the
--    Statistics plugin's own identity), plus the plugin's current record.
-- 2. Every record with the same title and authors as those, because copies
--    of one book can have different fingerprints on different devices.
-- Never the title alone or the file path (paths differ between devices).
-- Resolved again on every database read, so records added by a sync are
-- picked up without reopening the book.
function StatisticsProvider:_resolveBookIds(conn)
    local file = self:_documentFile()
    if not file then
        self.book = nil
        self.book_status = { code = "no_document" }
        return {}
    end
    local md5 = (self.book and self.book.file == file and self.book.md5) or self:_documentMD5(file)
    local ids = md5 and StatsDB.findBookIdsByMD5(conn, md5) or {}
    local seen = {}
    for _, id in ipairs(ids) do seen[id] = true end
    local stats = self:_statsPlugin()
    local stats_id = stats and tonumber(stats.id_curr_book)
    if stats_id and not seen[stats_id] then
        ids[#ids + 1] = stats_id
        seen[stats_id] = true
    end
    local by_fingerprint = #ids
    local title, authors = self:_documentTitleAuthors()
    for _, id in ipairs(StatsDB.findBookIdsByTitleAuthors(conn, ids, title, authors)) do
        if not seen[id] then
            ids[#ids + 1] = id
            seen[id] = true
        end
    end
    table.sort(ids)
    self.book = { file = file, md5 = md5, ids = ids }
    self.book_status = {
        code = #ids > 0 and "matched" or "not_found",
        ids = ids,
        by_fingerprint = by_fingerprint,
        by_title = #ids - by_fingerprint,
    }
    return ids
end

--- What the database holds for the open book today, for troubleshooting.
-- @return { records, by_title, local_pages_count, local_layout_pages, other_layout_pages } or nil, code
function StatisticsProvider:diagnoseBook(window)
    if not window then return nil, "error" end
    local result, code = self.db:withConnection(function(conn)
        local ids = self:_resolveBookIds(conn)
        return { ids = ids, layouts = StatsDB.bookLayouts(conn, ids, window.start_ts, window.end_ts) }
    end)
    if not result then return nil, code end
    local stats = self:_statsPlugin()
    local ui = self:_ui()
    local local_total = tonumber(stats and stats.data and stats.data.pages)
    if not local_total and ui and ui.document and ui.document.getPageCount then
        local ok, count = pcall(ui.document.getPageCount, ui.document)
        if ok then local_total = tonumber(count) end
    end
    local local_pages, other_pages, other_layouts = 0, 0, 0
    for total, pages in pairs(result.layouts) do
        if local_total and total == local_total then
            local_pages = local_pages + pages
        else
            other_pages = other_pages + pages
            other_layouts = other_layouts + 1
        end
    end
    return {
        records = #result.ids,
        by_title = self.book_status and self.book_status.by_title or 0,
        local_total = local_total,
        local_pages = local_pages,
        other_pages = other_pages,
        other_layouts = other_layouts,
    }
end

-- Unflushed local statistics --------------------------------------------------

local function idSet(ids)
    local set = {}
    for _, id in ipairs(ids or {}) do set[id] = true end
    return set
end

function StatisticsProvider:_pendingTupleCount()
    local stats = self:_statsPlugin()
    if not stats or type(stats.page_stat) ~= "table" then return 0 end
    local count = 0
    for _, tuples in pairs(stats.page_stat) do
        if type(tuples) == "table" then
            for _, tuple in ipairs(tuples) do
                if type(tuple) == "table" and (tonumber(tuple[2]) or 0) > 0 then count = count + 1 end
            end
        end
    end
    return count
end

--- When the Statistics plugin flushes its memory to the database, pages move
-- from the overlay into the database. Drop the cached query so they are not
-- missing from either side until the next refresh.
function StatisticsProvider:_detectFlush()
    local count = self:_pendingTupleCount()
    if self.pending_count and count < self.pending_count then
        self.cache = {}
    end
    self.pending_count = count
end

--- Pages recorded in memory by the Statistics plugin for the current book,
-- inside the window, and not already present in `db_set`.
function StatisticsProvider:_pendingPages(window, ids, db_set)
    local stats = self:_statsPlugin()
    if not stats or type(stats.page_stat) ~= "table" then return 0, 0 end
    if stats.is_doc_not_frozen == false then return 0, 0 end
    local id = tonumber(stats.id_curr_book)
    if not id or not idSet(ids)[id] then return 0, 0 end
    local total = math.floor(tonumber(stats.data and stats.data.pages) or 0)
    local pages, seconds = 0, 0
    local seen = {}
    for page, tuples in pairs(stats.page_stat) do
        local page_number = tonumber(page)
        if page_number and type(tuples) == "table" then
            for _, tuple in ipairs(tuples) do
                local ts = type(tuple) == "table" and tonumber(tuple[1])
                local duration = type(tuple) == "table" and tonumber(tuple[2]) or 0
                if ts and duration > 0 and ts >= window.start_ts and ts < window.end_ts then
                    seconds = seconds + duration
                    local key = string.format("%d:%d", total, page_number)
                    if not seen[key] and not (db_set and db_set[key]) then
                        seen[key] = true
                        pages = pages + 1
                    end
                end
            end
        end
    end
    return pages, seconds
end

-- Database -------------------------------------------------------------------

function StatisticsProvider:_load(window)
    local result, code, message = self.db:withConnection(function(conn)
        if not self.schema_ok then
            local ok, missing = StatsDB.validateSchema(conn)
            if not ok then return { incompatible = missing } end
            self.schema_ok = true
        end
        local ids = self:_resolveBookIds(conn)
        local all_pages, all_seconds = StatsDB.countAllBooks(conn, window.start_ts, window.end_ts)
        local book_set, book_pages, book_seconds = StatsDB.bookPages(conn, ids, window.start_ts, window.end_ts)
        return {
            at = self:_now(),
            ids = ids,
            all_pages = all_pages,
            all_seconds = all_seconds,
            book_set = book_set,
            book_pages = book_pages,
            book_seconds = book_seconds,
        }
    end)
    if result and result.incompatible then
        return nil, "incompatible", result.incompatible
    end
    return result, code, message
end

function StatisticsProvider:_pruneCache(now)
    local max_age = self:_refreshInterval() * 10
    for key, entry in pairs(self.cache) do
        if now - (entry.at or 0) > max_age then self.cache[key] = nil end
    end
end

local function failure(code, window)
    return {
        ok = false,
        error = code,
        source = StatisticsProvider.source,
        period_start = window and window.start_ts or nil,
        period_end = window and window.end_ts or nil,
    }
end

--- Cached database read with refresh interval and retry backoff.
-- @return entry or nil, stale flag
function StatisticsProvider:_cached(cache_key, loader)
    local now = self:_now()
    local entry = self.cache[cache_key]
    local stale = false
    if not entry or now - entry.at >= self:_refreshInterval() then
        if now < self.retry_after then
            stale = true
        else
            local fresh, code, message = loader()
            if fresh then
                self:_pruneCache(now)
                self.cache[cache_key] = fresh
                entry = fresh
                self.retry_after = 0
                self:_setStatus("ok")
            else
                stale = true
                self:_setStatus(code or "error", message)
                local delay = code == "locked" and MIN_RETRY_DELAY or math.max(MIN_RETRY_DELAY, self:_refreshInterval() / 2)
                self.retry_after = now + delay
                if code == "locked" then
                    logInfo("database busy, retrying in", delay, "s")
                else
                    logWarn("query failed:", code, message)
                end
            end
        end
    end
    return entry, stale
end

function StatisticsProvider:_precheck(window)
    if not window or not window.start_ts or not window.end_ts then return "error" end
    if not self:isStatisticsEnabled() then
        self:_setStatus("disabled")
        return "disabled"
    end
    self:_detectFlush()
    return nil
end

--- Normalized progress for one goal period.
-- @param goal table periodic goal (scope "book" or "global")
-- @param _period table period record (unused: the database is the source of truth)
-- @param window table { start_ts, end_ts }
function StatisticsProvider:getProgress(goal, _period, window)
    local problem = self:_precheck(window)
    if problem then return failure(problem, window) end
    local entry, stale = self:_cached(window.start_ts .. ":" .. window.end_ts, function()
        return self:_load(window)
    end)
    if not entry then return failure(self.status.code ~= "ok" and self.status.code or "error", window) end

    local extra_pages, extra_seconds = self:_pendingPages(window, entry.ids, entry.book_set)
    local pages, seconds
    if goal and goal.scope == "book" then
        pages = entry.book_pages + extra_pages
        seconds = entry.book_seconds + extra_seconds
    else
        pages = entry.all_pages + extra_pages
        seconds = entry.all_seconds + extra_seconds
    end

    return {
        ok = true,
        pages_read = pages,
        time_read = seconds,
        period_start = window.start_ts,
        period_end = window.end_ts,
        source = self.source,
        observed_at = entry.at,
        stale = stale or nil,
        book_matched = #entry.ids > 0,
    }
end

--- Pages of the current book in memory (not yet flushed) inside the window.
function StatisticsProvider:_pendingKeys(window, ids)
    local keys = {}
    local stats = self:_statsPlugin()
    if not stats or type(stats.page_stat) ~= "table" or stats.is_doc_not_frozen == false then return keys end
    local id = tonumber(stats.id_curr_book)
    if not id or not idSet(ids)[id] then return keys end
    local total = math.floor(tonumber(stats.data and stats.data.pages) or 0)
    for page, tuples in pairs(stats.page_stat) do
        local page_number = tonumber(page)
        if page_number and type(tuples) == "table" then
            for _, tuple in ipairs(tuples) do
                local ts = type(tuple) == "table" and tonumber(tuple[1])
                local duration = type(tuple) == "table" and tonumber(tuple[2]) or 0
                if ts and duration > 0 and ts >= window.start_ts and ts < window.end_ts then
                    keys[string.format("%d:%d", total, page_number)] = true
                end
            end
        end
    end
    return keys
end

--- Book coverage for a daily percentage goal: which slices of the current
-- book were read inside the window, and between `window.since_ts` (when the
-- goal was set) and the window, on any synchronized device. Reading from
-- before the goal existed is ignored, so re-reading a book starts fresh.
-- @return { ok, prior = intervals, today = intervals, observed_at, stale }
function StatisticsProvider:getBookCoverage(_goal, _period, window)
    local problem = self:_precheck(window)
    if problem then return failure(problem, window) end
    local since_ts = math.min(tonumber(window.since_ts) or 0, window.start_ts)
    local entry, stale = self:_cached("coverage:" .. since_ts .. ":" .. window.start_ts .. ":" .. window.end_ts, function()
        local result, code, message = self.db:withConnection(function(conn)
            if not self.schema_ok then
                local ok, missing = StatsDB.validateSchema(conn)
                if not ok then return { incompatible = missing } end
                self.schema_ok = true
            end
            local ids = self:_resolveBookIds(conn)
            local today_set = StatsDB.bookPages(conn, ids, window.start_ts, window.end_ts)
            local prior_set = StatsDB.bookPagesBetween(conn, ids, since_ts, window.start_ts)
            return {
                at = self:_now(),
                ids = ids,
                today_set = today_set,
                prior = BookCoverage.fromPageKeys(prior_set),
            }
        end)
        if result and result.incompatible then return nil, "incompatible", result.incompatible end
        return result, code, message
    end)
    if not entry then return failure(self.status.code ~= "ok" and self.status.code or "error", window) end
    local keys = {}
    for key in pairs(entry.today_set) do keys[key] = true end
    for key in pairs(self:_pendingKeys(window, entry.ids)) do keys[key] = true end
    return {
        ok = true,
        prior = entry.prior,
        today = BookCoverage.fromPageKeys(keys),
        observed_at = entry.at,
        stale = stale or nil,
        book_matched = #entry.ids > 0,
        source = self.source,
    }
end

--- Statistics mode never adds percentage progress from page turns.
function StatisticsProvider:onBookPosition() return false end

--- Page turns never add progress in statistics mode. The position is still
-- remembered (highest position only), so switching back to page-turn
-- tracking starts from a safe baseline and does not count pages again.
function StatisticsProvider:onPosition(goal, _period, position, book_path)
    if not goal or not position then return false end
    if goal.scope == "global" then
        if not book_path then return false end
        goal.last_known_pages = goal.last_known_pages or {}
        local last = tonumber(goal.last_known_pages[book_path])
        if not last or position > last then goal.last_known_pages[book_path] = position end
    else
        local last = tonumber(goal.last_known_page)
        if not last or position > last then goal.last_known_page = position end
    end
    return false
end

--- Drop cached query results.
-- @param min_age number|nil only drop entries at least this many seconds old
function StatisticsProvider:invalidate(min_age)
    if min_age then
        local now = self:_now()
        for key, entry in pairs(self.cache) do
            if now - (entry.at or 0) >= min_age then self.cache[key] = nil end
        end
        return
    end
    self.cache = {}
    self.retry_after = 0
end

--- Full refresh requested by the user: also re-check schema and book match.
function StatisticsProvider:reset()
    self:invalidate()
    self.schema_ok = false
    self.book = nil
end

function StatisticsProvider:onDocumentChanged()
    self:invalidate()
    self.book = nil
    self.book_status = { code = "unknown" }
    self.pending_count = nil
end

function StatisticsProvider:getStatus()
    local status = {}
    for key, value in pairs(self.status or {}) do status[key] = value end
    status.book = self.book_status and self.book_status.code or "unknown"
    status.db_path = self.db and self.db.db_path
    return status
end

return StatisticsProvider
