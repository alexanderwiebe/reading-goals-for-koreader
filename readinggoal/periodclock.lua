--[[
Calendar helpers for statistics-backed goals.

KOReader stores reading statistics as Unix timestamps. Goals are keyed by
local calendar dates ("YYYY-MM-DD"). These helpers turn a local date key
plus an optional day-start time (for example 04:00, so late-night reading
still belongs to the previous evening) into explicit [start, end) Unix
timestamp windows.

Every boundary is built with os.time() from local date fields instead of
adding or subtracting a fixed number of seconds. That keeps windows correct
across daylight-saving transitions: a day can be 23 or 25 hours long and the
window still runs from one local day start to the next.
]]

local PeriodClock = {}

local function parseKey(key)
    if type(key) ~= "string" then return nil end
    local year, month, day = key:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if not year then return nil end
    return tonumber(year), tonumber(month), tonumber(day)
end

PeriodClock.parseKey = parseKey

--- Seconds after local midnight at which a statistics day starts.
-- @param hour number|nil
-- @param minute number|nil
function PeriodClock.offsetSeconds(hour, minute)
    hour = math.floor(tonumber(hour) or 0)
    minute = math.floor(tonumber(minute) or 0)
    if hour < 0 or hour > 23 then hour = 0 end
    if minute < 0 or minute > 59 then minute = 0 end
    return hour * 3600 + minute * 60
end

--- Local date key of the statistics day that contains `timestamp`.
-- Before the configured day start, the timestamp belongs to the previous date.
function PeriodClock.dayKey(timestamp, offset_seconds)
    offset_seconds = tonumber(offset_seconds) or 0
    local t = os.date("*t", timestamp)
    local since_midnight = t.hour * 3600 + t.min * 60 + t.sec
    if since_midnight < offset_seconds then
        t.day = t.day - 1
    end
    t.hour, t.min, t.sec, t.isdst = 12, 0, 0, nil
    return os.date("%Y-%m-%d", os.time(t))
end

--- Date key of the Monday that starts the week containing `day_key`.
function PeriodClock.weekKey(day_key)
    local year, month, day = parseKey(day_key)
    if not year then return nil end
    local noon = os.time({ year = year, month = month, day = day, hour = 12, min = 0, sec = 0 })
    local t = os.date("*t", noon)
    t.day = t.day - ((t.wday - 2) % 7)
    t.hour, t.min, t.sec, t.isdst = 12, 0, 0, nil
    return os.date("%Y-%m-%d", os.time(t))
end

--- Local timestamp at which the statistics day `day_key` starts.
function PeriodClock.dayStart(day_key, offset_seconds, add_days)
    local year, month, day = parseKey(day_key)
    if not year then return nil end
    offset_seconds = tonumber(offset_seconds) or 0
    return os.time({
        year = year,
        month = month,
        day = day + (add_days or 0),
        hour = math.floor(offset_seconds / 3600),
        min = math.floor((offset_seconds % 3600) / 60),
        sec = 0,
    })
end

--- Explicit [start_ts, end_ts) window for a daily or weekly period.
-- @param key string date key of the day, or of the Monday for weekly periods
-- @param mode "daily"|"weekly"
-- @param offset_seconds number statistics day start
function PeriodClock.window(key, mode, offset_seconds)
    local start_ts = PeriodClock.dayStart(key, offset_seconds, 0)
    if not start_ts then return nil end
    local end_ts = PeriodClock.dayStart(key, offset_seconds, mode == "weekly" and 7 or 1)
    return { start_ts = start_ts, end_ts = end_ts, key = key, mode = mode }
end

return PeriodClock
