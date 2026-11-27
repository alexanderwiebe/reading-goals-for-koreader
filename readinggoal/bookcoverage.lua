--[[
Book coverage math for daily percentage goals.

A page is the slice of the book [(page - 1) / total_pages, page / total_pages)
in the layout it was read in. Coverage is the union of the slices read, kept
as a sorted list of non-overlapping { start, end } intervals in [0, 1].

"Percent read today" is how much of the book today's reading added to what
was already covered before today. That gives the behaviour of "furthest point
reached" for normal reading, while staying correct when:
  - you re-read or flip back (already covered, adds nothing),
  - you jump to the endnotes (adds only the pages actually read there,
    not everything in between),
  - the devices use different page counts (slices are fractions of the book).
]]

local BookCoverage = {}

local EPSILON = 1e-9

--- Slice of the book covered by one page, or nil for invalid input.
function BookCoverage.pageInterval(page, total)
    page, total = tonumber(page), tonumber(total)
    if not page or not total or total <= 0 or page < 1 or page > total then return nil end
    return { (page - 1) / total, page / total }
end

--- Sort and merge a list of intervals. Returns a new list.
function BookCoverage.merge(intervals)
    local list = {}
    for _, interval in ipairs(intervals or {}) do
        local a, b = tonumber(interval[1]), tonumber(interval[2])
        if a and b and b > a then
            list[#list + 1] = { math.max(0, a), math.min(1, b) }
        end
    end
    table.sort(list, function(x, y) return x[1] < y[1] end)
    local merged = {}
    for _, interval in ipairs(list) do
        local last = merged[#merged]
        if last and interval[1] <= last[2] + EPSILON then
            if interval[2] > last[2] then last[2] = interval[2] end
        else
            merged[#merged + 1] = { interval[1], interval[2] }
        end
    end
    return merged
end

function BookCoverage.union(first, second)
    local all = {}
    for _, interval in ipairs(first or {}) do all[#all + 1] = interval end
    for _, interval in ipairs(second or {}) do all[#all + 1] = interval end
    return BookCoverage.merge(all)
end

--- Add one interval to a merged list, returning the new merged list.
function BookCoverage.add(list, a, b)
    return BookCoverage.union(list, { { a, b } })
end

--- Total fraction of the book covered (0..1).
function BookCoverage.measure(list)
    local total = 0
    for _, interval in ipairs(list or {}) do total = total + (interval[2] - interval[1]) end
    return math.max(0, math.min(1, total))
end

--- Highest point covered (0..1).
function BookCoverage.furthest(list)
    local furthest = 0
    for _, interval in ipairs(list or {}) do
        if interval[2] > furthest then furthest = interval[2] end
    end
    return furthest
end

--- Coverage from a set keyed "total:page".
function BookCoverage.fromPageKeys(keys)
    local intervals = {}
    for key in pairs(keys or {}) do
        local total, page = tostring(key):match("^(%d+):(%d+)$")
        local interval = BookCoverage.pageInterval(page, total)
        if interval then intervals[#intervals + 1] = interval end
    end
    return BookCoverage.merge(intervals)
end

--- Fraction newly covered by `today` on top of `prior`, plus the totals.
-- @return added (0..1), covered_before (0..1), covered_after (0..1)
function BookCoverage.added(prior, today)
    local before = BookCoverage.measure(prior)
    local after = BookCoverage.measure(BookCoverage.union(prior, today))
    return math.max(0, after - before), before, after
end

local function keyTime(key)
    if type(key) ~= "string" then return nil end
    local year, month, day = key:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if not year then return nil end
    return os.time({ year = tonumber(year), month = tonumber(month), day = tonumber(day), hour = 12, min = 0, sec = 0 })
end

--- Reading days from `today_key` through `deadline_key`, both included.
-- Nov 27 to Dec 17 is 21 days. Returns 0 once the deadline has passed.
function BookCoverage.daysInclusive(today_key, deadline_key)
    local from, to = keyTime(today_key), keyTime(deadline_key)
    if not from or not to then return 0 end
    local days = math.floor(os.difftime(to, from) / 86400 + 0.5) + 1
    return math.max(0, days)
end

--- Daily target in percent to finish `remaining_fraction` in `days_left` days.
function BookCoverage.dailyTarget(remaining_fraction, days_left)
    remaining_fraction = math.max(0, math.min(1, tonumber(remaining_fraction) or 0))
    days_left = tonumber(days_left) or 0
    if days_left <= 0 then return remaining_fraction * 100 end
    return remaining_fraction * 100 / days_left
end

return BookCoverage
