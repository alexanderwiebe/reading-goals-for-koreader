--[[
Book progress math for daily percentage goals.

Each page read is worth 1 / total_pages of the book, where total_pages is the
page count of the layout it was read in. Sixty pages read zoomed in on a
4,600-page layout and forty-five pages zoomed out on a 3,441-page layout are
each about 1.3% of the book, so font size, zoom, orientation, and device do
not change the percentage.

Pages are only ever compared with pages of the *same* layout. A page counts
once per goal: re-reading it in the same layout adds nothing. Earlier versions
mapped every layout onto one line of book positions and compared across
layouts; small shifts between layouts made real reading look "already read",
so that approach was dropped.

A page set records pages already counted, per layout, as merged ranges:
  { ["3441"] = { { 1, 300 }, { 310, 320 } }, ["4600"] = { { 405, 470 } } }
]]

local BookCoverage = {}

--- Parse a "total:page" key. Returns total, page or nil for invalid keys.
function BookCoverage.parseKey(key)
    local total, page = tostring(key):match("^(%d+):(%d+)$")
    total, page = tonumber(total), tonumber(page)
    if not total or not page or total <= 0 or page < 1 or page > total then return nil end
    return total, page
end

function BookCoverage.key(total, page)
    return string.format("%d:%d", total, page)
end

--- Share of the book (0..1) one page is worth in its layout.
function BookCoverage.pageShare(total)
    total = tonumber(total)
    if not total or total <= 0 then return 0 end
    return 1 / total
end

local function ranges(set, total)
    local name = tostring(math.floor(total))
    set[name] = set[name] or {}
    return set[name]
end

--- Is this page of this layout in the set?
function BookCoverage.pageSetHas(set, total, page)
    local list = set and set[tostring(math.floor(total))]
    if not list then return false end
    for _, range in ipairs(list) do
        if page >= range[1] and page <= range[2] then return true end
    end
    return false
end

--- Add pages first..last of one layout to the set, keeping ranges merged.
function BookCoverage.pageSetAddRange(set, total, first, last)
    total, first, last = tonumber(total), tonumber(first), tonumber(last)
    if not total or total <= 0 or not first or not last then return set end
    first, last = math.max(1, math.floor(first)), math.min(math.floor(total), math.floor(last))
    if last < first then return set end
    local list = ranges(set, total)
    list[#list + 1] = { first, last }
    table.sort(list, function(a, b) return a[1] < b[1] end)
    local merged = {}
    for _, range in ipairs(list) do
        local previous = merged[#merged]
        if previous and range[1] <= previous[2] + 1 then
            if range[2] > previous[2] then previous[2] = range[2] end
        else
            merged[#merged + 1] = { range[1], range[2] }
        end
    end
    set[tostring(math.floor(total))] = merged
    return set
end

--- Add every "total:page" key of a key set to the page set.
function BookCoverage.pageSetAddKeys(set, keys)
    for key in pairs(keys or {}) do
        local total, page = BookCoverage.parseKey(key)
        if total then BookCoverage.pageSetAddRange(set, total, page, page) end
    end
    return set
end

--- Share of the book (0..1) newly read: keys not in `prior_keys` and not in
-- `page_set`, each worth 1 / its layout's page count.
function BookCoverage.newShare(today_keys, prior_keys, page_set)
    local share = 0
    for key in pairs(today_keys or {}) do
        local total, page = BookCoverage.parseKey(key)
        if total and not (prior_keys and prior_keys[key]) and not BookCoverage.pageSetHas(page_set, total, page) then
            share = share + BookCoverage.pageShare(total)
        end
    end
    return share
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
