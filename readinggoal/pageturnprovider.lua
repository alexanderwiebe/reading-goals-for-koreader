--[[
Page-turn progress provider: the original Reading Goals tracking, unchanged.

Progress is accumulated from forward movement in the document. Moving
backward never subtracts, and revisiting an already-counted position does
not count it again. Book goals keep one `last_known_page`; all-books goals
keep `last_known_pages` indexed by document path.

The counter lives in the goal's period record (`period.pages_read`), so
getProgress() simply reports it.
]]

local BookCoverage = require("readinggoal/bookcoverage")

local PageTurnProvider = {}
PageTurnProvider.__index = PageTurnProvider

PageTurnProvider.source = "page_turn"

function PageTurnProvider:new(host)
    return setmetatable({ host = host }, self)
end

--- Normalized progress for one goal period.
function PageTurnProvider:getProgress(_goal, period, window)
    return {
        ok = true,
        pages_read = math.max(0, tonumber(period and period.pages_read) or 0),
        time_read = period and tonumber(period.time_read) or nil,
        period_start = window and window.start_ts or nil,
        period_end = window and window.end_ts or nil,
        source = self.source,
    }
end

--- Record a reading position and count forward movement.
-- @return true when the period counter changed
function PageTurnProvider:onPosition(goal, period, position, book_path)
    if not goal or not period or not position then return false end
    if goal.scope == "global" then
        if not book_path then return false end
        goal.last_known_pages = goal.last_known_pages or {}
        local last = tonumber(goal.last_known_pages[book_path])
        if not last then
            goal.last_known_pages[book_path] = position
            return false
        end
        if position > last then
            period.pages_read = math.max(0, tonumber(period.pages_read) or 0) + (position - last)
            goal.last_known_pages[book_path] = position
            return true
        end
        return false
    end
    local last = tonumber(goal.last_known_page)
    if not last then
        goal.last_known_page = position
        return false
    end
    if position > last then
        period.pages_read = math.max(0, tonumber(period.pages_read) or 0) + (position - last)
        goal.last_known_page = position
        return true
    end
    return false
end

--- Pages for a daily percentage goal: pages turned onto on this device
-- today. Pages counted on earlier days are kept by the goal itself.
function PageTurnProvider:getBookCoverage(_goal, period, _window)
    return { ok = true, today_keys = period and period.pages or {}, prior_keys = {}, source = self.source }
end

--- Record the page the reader is on as read today, in its layout.
function PageTurnProvider:onBookPosition(_goal, period, page, total)
    if not period or not BookCoverage.parseKey(BookCoverage.key(tonumber(total) or 0, tonumber(page) or 0)) then
        return false
    end
    period.pages = period.pages or {}
    local key = BookCoverage.key(total, page)
    if period.pages[key] then return false end
    period.pages[key] = true
    return true
end

function PageTurnProvider:invalidate() end
function PageTurnProvider:onDocumentChanged() end

function PageTurnProvider:getStatus()
    return { ok = true, code = "ok" }
end

return PageTurnProvider
