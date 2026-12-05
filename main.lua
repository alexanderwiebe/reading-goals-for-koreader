local CheckButton = require("ui/widget/checkbutton")
local ConfirmBox = require("ui/widget/confirmbox")
local Dispatcher = require("dispatcher")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local InputDialog = require("ui/widget/inputdialog")
local TextViewer = require("ui/widget/textviewer")
local _ = require("gettext")
local T = require("ffi/util").template

-- Plugin-local modules must be required while KOReader is loading the plugin,
-- because the plugin directory is only on package.path at that moment.
local PageTurnProvider = require("readinggoal/pageturnprovider")
local BookCoverage = require("readinggoal/bookcoverage")
local PeriodClock = require("readinggoal/periodclock")
local StatisticsProvider = require("readinggoal/statisticsprovider")

local HISTORY_LIMIT = 120
local MAX_PERIOD_ROLLOVER = 400
local SETTINGS_SCHEMA_VERSION = 5

local PROGRESS_SOURCE_PAGE_TURN = "page_turn"
local PROGRESS_SOURCE_STATISTICS = "statistics"
local DEFAULT_STATISTICS_REFRESH = 60
local STATISTICS_REFRESH_CHOICES = { 30, 60, 120 }
-- How many past periods are re-read from the database when they are archived
-- after a gap (for example a device that was not opened for a few days).
local STATISTICS_BACKFILL_PERIODS = 35
-- A daily % goal counts the book as finished once this much of it is covered
-- (or KOReader marks it complete), so skipped front or back matter does not
-- keep the goal open forever.
local BOOK_FINISHED_COVERAGE = 0.98

local function basename(path)
    return type(path) == "string" and (path:match("([^/\\]+)$") or path) or ""
end

local function round(value, digits)
    local factor = 10 ^ (digits or 0)
    return math.floor((tonumber(value) or 0) * factor + 0.5) / factor
end

local function parseDateKey(key)
    if type(key) ~= "string" then return nil end
    local year, month, day = key:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if not year then return nil end
    return os.time({
        year = tonumber(year), month = tonumber(month), day = tonumber(day),
        hour = 12, min = 0, sec = 0,
    })
end

local ReadingGoal = WidgetContainer:extend{
    name = "reading_goal",
    is_doc_only = true,

    goal_type = nil,
    goal_percentage = 0,
    goal_page = 0,
    goal_stable_page_idx = 0,
    last_goal_percentage = 0,

    start_percentage = 0,
    start_page = 0,
    start_stable_page_idx = 0,

    reminder_enabled = false,
    reminder_interval = 25,
    reminders_fired = {},

    goal_symbol = "\u{02691}",
    goal_letter = "G",
}

function ReadingGoal:onDispatcherRegisterActions()
    Dispatcher:registerAction("show_goal", {
        category = "none", event = "ShowGoal",
        title = _("Set reading goal"), general = true
    })
    Dispatcher:registerAction("stop_goal", {
        category = "none", event = "StopGoal",
        title = _("Stop reading goal"), general = true, separator = true
    })
end

function ReadingGoal:init()
    self:onDispatcherRegisterActions()
    self.settings = G_reader_settings:readSetting("reading_goal_settings", {})
    if type(self.settings) ~= "table" then self.settings = {} end
    if type(self.settings.history) ~= "table" then self.settings.history = {} end
    self:_migrateProgressSourceSettings()
    self.settings.schema_version = SETTINGS_SCHEMA_VERSION
    self:_persistSettings()
    self:_initializeProgressProvider()

    self:_repositionInMenu()

    self.additional_header_content_func = function()
        local txt = self:_statusBarText()
        if txt then return self.goal_symbol .. " " .. txt end
    end
    self.additional_footer_content_func = function()
        local txt = self:_statusBarText()
        if not txt then return end
        local item_prefix = self.ui.view and self.ui.view.footer.settings.item_prefix or "letters"
        if item_prefix == "icons" then
            return self.goal_symbol .. " " .. txt
        elseif item_prefix == "compact_items" then
            return self.goal_symbol .. txt
        else
            return self.goal_letter .. ": " .. txt
        end
    end

    self.ui.menu:registerToMainMenu(self)
    self:_loadGoalFromDoc()
end

function ReadingGoal:onReaderReady()
    if self.statistics_provider then self.statistics_provider:onDocumentChanged() end
    self:_loadGoalFromDoc()
    self:_normalizeAllGoals()
    self:_rollAllPeriods()
    self:_reanchorTracking()
    self:_ensureYearlyDay()
    if self.settings.show_value_in_header then self:addAdditionalHeaderContent() end
    if self.settings.show_value_in_footer then self:addAdditionalFooterContent() end
    self:_refreshStatusBars()
    UIManager:nextTick(function()
        if self.ui and self.ui.document then self:_reanchorTracking() end
    end)
    self:_scheduleStatisticsRefresh()
    return false
end

-- Progress providers ---------------------------------------------------------
--
-- The goal engine below owns goal configuration, periods, carry-over,
-- completion, notifications, and history. A provider only reports how many
-- pages were read in a period. Exactly one provider is authoritative for each
-- goal, so the two sources can never be added together.

function ReadingGoal:_migrateProgressSourceSettings()
    local source = self.settings.progress_source
    if source ~= PROGRESS_SOURCE_PAGE_TURN and source ~= PROGRESS_SOURCE_STATISTICS then
        self.settings.progress_source = PROGRESS_SOURCE_PAGE_TURN
    end
    local interval = tonumber(self.settings.statistics_refresh_interval)
    if not interval or interval < 5 then
        self.settings.statistics_refresh_interval = DEFAULT_STATISTICS_REFRESH
    end
    if self.settings.statistics_day_boundary ~= "midnight" then
        self.settings.statistics_day_boundary = "statistics"
    end
end

function ReadingGoal:_initializeProgressProvider()
    if not self._statistics_refresh_action then
        self._statistics_refresh_action = function() self:_onStatisticsRefreshTimer() end
    end
    self.page_turn_provider = self.page_turn_provider or PageTurnProvider:new(self)
    if not self.statistics_provider then
        local options = {}
        for key, value in pairs(self.statistics_options or {}) do options[key] = value end
        options.statistics_settings = options.statistics_settings or function()
            return self:_koreaderStatisticsSettings()
        end
        self.statistics_provider = StatisticsProvider:new(self, options)
    end
    if self:_progressSource() == PROGRESS_SOURCE_STATISTICS then
        self.progress_provider = self.statistics_provider
    else
        self.progress_provider = self.page_turn_provider
    end
end

function ReadingGoal:_progressSource()
    if self.settings and self.settings.progress_source == PROGRESS_SOURCE_STATISTICS then
        return PROGRESS_SOURCE_STATISTICS
    end
    return PROGRESS_SOURCE_PAGE_TURN
end

--- Source actually used by one goal. Stable-page goals stay on page-turn
-- tracking: the statistics database records normal page numbers only, so it
-- cannot be mapped reliably to stable page labels.
function ReadingGoal:_goalSource(dw)
    if dw and dw.page_mode ~= "stable" and self:_progressSource() == PROGRESS_SOURCE_STATISTICS then
        return PROGRESS_SOURCE_STATISTICS
    end
    return PROGRESS_SOURCE_PAGE_TURN
end

function ReadingGoal:_providerFor(dw)
    if self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS and self.statistics_provider then
        return self.statistics_provider
    end
    return self.page_turn_provider
end

function ReadingGoal:_koreaderStatisticsSettings()
    local stats = self.ui and self.ui.statistics
    if stats and type(stats.settings) == "table" then return stats.settings end
    if G_reader_settings and G_reader_settings.readSetting then
        local value = G_reader_settings:readSetting("statistics")
        if type(value) == "table" then return value end
    end
    return nil
end

function ReadingGoal:_statisticsRefreshInterval()
    return math.max(5, tonumber(self.settings.statistics_refresh_interval) or DEFAULT_STATISTICS_REFRESH)
end

--- Seconds after midnight at which a statistics day starts. Follows the
-- Statistics plugin's "Daily timeline starts at" setting unless the user
-- chose plain midnight.
function ReadingGoal:_statisticsDayOffset()
    if self.settings.statistics_day_boundary == "midnight" then return 0 end
    local stats = self:_koreaderStatisticsSettings()
    if type(stats) ~= "table" then return 0 end
    return PeriodClock.offsetSeconds(stats.calendar_day_start_hour, stats.calendar_day_start_minute)
end

--- Explicit [start_ts, end_ts) timestamps of a goal period.
function ReadingGoal:_periodWindow(dw, key)
    local offset = self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS and self:_statisticsDayOffset() or 0
    return PeriodClock.window(key or self:_periodKey(dw), dw and dw.mode or "daily", offset)
end

--- Replace a period's observed pages with the provider's value.
-- Only statistics-sourced goals change here; page-turn goals already hold
-- their own counter. A failed query keeps the last valid value.
-- @return true when the stored page count changed
function ReadingGoal:_applyObservedProgress(dw, period, key)
    if not dw or not period or self:_goalSource(dw) ~= PROGRESS_SOURCE_STATISTICS then return false end
    local provider = self.statistics_provider
    if not provider then return false end
    local window = self:_periodWindow(dw, key)
    local ok, progress = pcall(provider.getProgress, provider, dw, period, window)
    if not ok then
        local logger_ok, logger = pcall(require, "logger")
        if logger_ok and logger and logger.warn then logger.warn("ReadingGoal statistics:", progress) end
        return false
    end
    if type(progress) ~= "table" or not progress.ok then return false end
    local pages = math.max(0, math.floor(tonumber(progress.pages_read) or 0))
    local changed = tonumber(period.pages_read) ~= pages
    period.pages_read = pages
    period.time_read = tonumber(progress.time_read) or period.time_read
    period.source = PROGRESS_SOURCE_STATISTICS
    period.observed_at = progress.observed_at
    return changed
end

--- Normalized progress view of a goal, independent of the provider.
function ReadingGoal:_goalProgressState(dw)
    local observed = self:_getDailyWeeklyRead(dw)
    local period = self:_ensurePeriodicPeriod(dw)
    local effective = self:_effectivePeriodicTarget(dw)
    local status = self:_providerFor(dw):getStatus()
    return {
        observed_pages = observed,
        target_pages = tonumber(dw.target_pages) or 0,
        carry_in = period and math.max(0, tonumber(period.carry_in) or 0) or 0,
        effective_target = effective,
        completed = observed >= effective,
        source = self:_goalSource(dw),
        stale = status.ok == false,
        time_read = period and tonumber(period.time_read) or nil,
    }
end

function ReadingGoal:_hasStatisticsGoals()
    for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
        if self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS then return true end
    end
    if self:_percentGoalActive() and self:_goalSource(self.book_percent) == PROGRESS_SOURCE_STATISTICS then
        return true
    end
    return false
end

--- Periodic refresh: another device's statistics can arrive through sync
-- without any local page turn.
function ReadingGoal:_scheduleStatisticsRefresh()
    if not self._statistics_refresh_action then return end
    UIManager:unschedule(self._statistics_refresh_action)
    if not (self.ui and self.ui.document) or not self:_hasStatisticsGoals() then return end
    UIManager:scheduleIn(self:_statisticsRefreshInterval(), self._statistics_refresh_action)
end

function ReadingGoal:_onStatisticsRefreshTimer()
    self:_refreshStatisticsProgress(true)
    self:_scheduleStatisticsRefresh()
end

--- Re-read the database and re-evaluate goals.
-- @param force boolean drop cached results first
-- @param min_age number|nil only drop cached results at least this old
function ReadingGoal:_refreshStatisticsProgress(force, min_age)
    if not self:_hasStatisticsGoals() then return end
    if force and self.statistics_provider then self.statistics_provider:invalidate(min_age) end
    self:_rollAllPeriods()
    self:_checkDailyWeeklyReached()
    self:_refreshStatusBars()
end

function ReadingGoal:_setProgressSource(source)
    source = source == PROGRESS_SOURCE_STATISTICS and PROGRESS_SOURCE_STATISTICS or PROGRESS_SOURCE_PAGE_TURN
    if source == self:_progressSource() then return false end
    -- Close the page-turn counters at the current position first, so pages
    -- turned up to now are never counted again by either source.
    if source == PROGRESS_SOURCE_STATISTICS then self:_trackPages() end
    if source == PROGRESS_SOURCE_PAGE_TURN then self:_keepPercentCoverageForPageTurns() end
    self.settings.progress_source = source
    self:_initializeProgressProvider()
    if source == PROGRESS_SOURCE_STATISTICS then
        self.statistics_provider:reset()
        -- The current period is recalculated from statistics. Its page-turn
        -- count is replaced, not added to.
        for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
            local period = self:_ensurePeriodicPeriod(dw)
            self:_applyObservedProgress(dw, period, self:_periodKey(dw))
        end
    else
        -- Resume page-turn tracking from the current position. Pages already
        -- reflected in the period total are not counted again.
        for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
            self:_ensurePeriodicPeriod(dw)
        end
        self:_ensureTrackingBaseline()
    end
    self:_persistDailyWeeklyToDoc()
    self:_persistSettings()
    self:_scheduleStatisticsRefresh()
    self:_checkDailyWeeklyReached()
    self:update_status_bars()
    return true
end

function ReadingGoal:onCloseDocument()
    if self._statistics_refresh_action then UIManager:unschedule(self._statistics_refresh_action) end
    if self.statistics_provider then self.statistics_provider:onDocumentChanged() end
end

function ReadingGoal:onResume()
    -- The device may have slept while another device synchronized.
    if self:_hasStatisticsGoals() then
        UIManager:nextTick(function()
            if self.ui and self.ui.document then self:_refreshStatisticsProgress(true) end
        end)
    end
end

function ReadingGoal:onSyncBookStats()
    -- Best effort: KOReader may deliver this event to the Statistics plugin
    -- first, and the merge itself runs asynchronously. Refresh shortly after.
    if self:_hasStatisticsGoals() then
        UIManager:scheduleIn(15, function()
            if self.ui and self.ui.document then self:_refreshStatisticsProgress(true) end
        end)
    end
    return false
end

function ReadingGoal:_statisticsStatusText(include_book_details)
    local provider = self.statistics_provider
    if not provider then return _("Statistics provider unavailable.") end
    local status = provider:getStatus()
    local code = status.code
    local lines = {}
    if code == "ok" then
        local when = status.updated_at and os.date("%H:%M", status.updated_at) or "?"
        lines[#lines + 1] = T(_("Statistics database read at %1."), when)
    elseif code == "missing" then
        lines[#lines + 1] = _("Statistics database not found. Turn on Reading statistics and read a few pages to create it.")
    elseif code == "disabled" then
        lines[#lines + 1] = _("Reading statistics are turned off. Turn them on in Tools → Reading statistics to use this source.")
    elseif code == "incompatible" then
        lines[#lines + 1] = T(_("Statistics database is not compatible (missing: %1)."), status.detail or "?")
    elseif code == "locked" then
        lines[#lines + 1] = _("Statistics database is busy. Retrying shortly.")
    elseif code == "unknown" then
        lines[#lines + 1] = _("Statistics database not read yet.")
    else
        lines[#lines + 1] = _("Could not read the statistics database. Showing the last known progress.")
    end
    if code ~= "ok" and status.updated_at then
        lines[#lines + 1] = T(_("Last successful read: %1."), os.date("%H:%M", status.updated_at))
    end
    if status.book == "not_found" then
        lines[#lines + 1] = _("This book has no reading statistics yet, so this-book goals show 0.")
    end
    if include_book_details and self.ui and self.ui.document then
        local window = PeriodClock.window(self:_todayPercentKey(), "daily", self:_statisticsDayOffset())
        local ok, info = pcall(provider.diagnoseBook, provider, window)
        if ok and info then
            lines[#lines + 1] = ""
            lines[#lines + 1] = T(_("This book has %1 statistics record(s)."), info.records)
            if info.by_title > 0 then
                lines[#lines + 1] = T(_("%1 of them matched by title and author: the file differs on another device."), info.by_title)
            end
            lines[#lines + 1] = T(_("Today on this device's layout (%1 pages): %2 pages read."), info.local_total or "?", info.local_pages)
            lines[#lines + 1] = T(_("Today on other layouts (another device, or a font, zoom, or rotation change): %1 pages read."), info.other_pages)
            if info.other_pages == 0 then
                lines[#lines + 1] = _("No reading from other devices yet. Run Sync now on the other device first, then on this one.")
            end
        end
    end
    return table.concat(lines, "\n")
end

--- Run KOReader's own statistics sync (the same as Reading statistics → Sync
-- now), then re-read the database once the merge has had time to finish.
function ReadingGoal:_syncStatisticsNow()
    local stats = self.ui and self.ui.statistics
    if not stats or not stats.onSyncBookStats then
        UIManager:show(InfoMessage:new{ text = _("Reading statistics are not available.") })
        return
    end
    if stats.canSync and not stats:canSync() then
        UIManager:show(InfoMessage:new{
            text = _("Set a cloud sync server first: Reading statistics → Settings → Cloud sync."),
        })
        return
    end
    stats:onSyncBookStats(true)
    for _, delay in ipairs({ 5, 20 }) do
        UIManager:scheduleIn(delay, function()
            if self.ui and self.ui.document and self.statistics_provider then
                self.statistics_provider:reset()
                self:_refreshStatisticsProgress(true)
            end
        end)
    end
end

function ReadingGoal:_progressSourceMenu()
    local function intervalItem(seconds)
        return {
            text = T(_("Every %1 seconds"), seconds),
            radio = true,
            checked_func = function() return self:_statisticsRefreshInterval() == seconds end,
            callback = function()
                self.settings.statistics_refresh_interval = seconds
                self:_persistSettings()
                self:_scheduleStatisticsRefresh()
            end,
        }
    end
    local intervals = {}
    for _, seconds in ipairs(STATISTICS_REFRESH_CHOICES) do intervals[#intervals + 1] = intervalItem(seconds) end

    return {
        {
            text = _("Page-turn events (this device)"),
            radio = true,
            checked_func = function() return self:_progressSource() == PROGRESS_SOURCE_PAGE_TURN end,
            callback = function(tmi)
                if self:_setProgressSource(PROGRESS_SOURCE_PAGE_TURN) then
                    UIManager:show(InfoMessage:new{
                        text = _("Progress now comes from page turns on this device. Your goals and targets are unchanged."),
                        timeout = 6,
                    })
                end
                if tmi then tmi:updateItems() end
            end,
        },
        {
            text = _("KOReader reading statistics"),
            radio = true,
            checked_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            callback = function(tmi)
                if self:_setProgressSource(PROGRESS_SOURCE_STATISTICS) then
                    local text = _("Reading progress will be calculated from KOReader's statistics database. If you synchronize reading statistics between devices, reading activity from those devices will contribute to the same daily and weekly goals.")
                        .. "\n\n" .. _("Your goals and targets are unchanged. Stable-page goals keep using page turns.")
                    local status = self.statistics_provider:getStatus()
                    if status.code ~= "ok" then text = text .. "\n\n" .. self:_statisticsStatusText() end
                    UIManager:show(InfoMessage:new{ text = text })
                end
                if tmi then tmi:updateItems() end
            end,
            separator = true,
        },
        {
            text_func = function()
                return T(_("Refresh interval: %1 s"), self:_statisticsRefreshInterval())
            end,
            enabled_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            sub_item_table = intervals,
        },
        {
            text_func = function()
                local offset = self:_statisticsDayOffset()
                local start = string.format("%02d:%02d", math.floor(offset / 3600), math.floor((offset % 3600) / 60))
                return T(_("Day starts at statistics timeline start (%1)"), start)
            end,
            checked_func = function() return self.settings.statistics_day_boundary ~= "midnight" end,
            enabled_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            help_text = _("When checked, a reading day starts at the time set in Reading statistics → Settings → Daily timeline starts at. When unchecked, days start at midnight."),
            callback = function()
                self.settings.statistics_day_boundary =
                    self.settings.statistics_day_boundary == "midnight" and "statistics" or "midnight"
                self:_persistSettings()
                self:_refreshStatisticsProgress(true)
            end,
        },
        {
            text = _("Sync statistics now"),
            keep_menu_open = true,
            enabled_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            help_text = _("Runs KOReader's reading statistics sync (the same as Reading statistics → Sync now), then refreshes your goals. Sync on the device you read on first, then on the other one."),
            callback = function() self:_syncStatisticsNow() end,
        },
        {
            text = _("Refresh now"),
            keep_menu_open = true,
            enabled_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            callback = function(tmi)
                if self.statistics_provider then self.statistics_provider:reset() end
                self:_refreshStatisticsProgress(true)
                UIManager:show(InfoMessage:new{ text = self:_statisticsStatusText(), timeout = 5 })
                if tmi then tmi:updateItems() end
            end,
        },
        {
            text = _("Statistics status"),
            keep_menu_open = true,
            enabled_func = function() return self:_progressSource() == PROGRESS_SOURCE_STATISTICS end,
            callback = function()
                if self.statistics_provider then self.statistics_provider:reset() end
                self:_refreshStatisticsProgress(true)
                UIManager:show(InfoMessage:new{ text = self:_statisticsStatusText(true) })
            end,
        },
    }
end

function ReadingGoal:_persistSettings()
    if self.settings then
        G_reader_settings:saveSetting("reading_goal_settings", self.settings)
    end
end

function ReadingGoal:onFlushSettings()
    self:_persistSettings()
    self:_persistDailyWeeklyToDoc()
end

function ReadingGoal:_now()
    return os.time()
end

function ReadingGoal:_today(timestamp)
    return os.date("%Y-%m-%d", timestamp or self:_now())
end

function ReadingGoal:_getWeekStartDate(timestamp)
    local t = os.date("*t", timestamp or self:_now())
    local days_since_monday = (t.wday - 2) % 7
    t.day = t.day - days_since_monday
    t.hour, t.min, t.sec = 12, 0, 0
    return os.date("%Y-%m-%d", os.time(t))
end

function ReadingGoal:_advanceDateKey(key, days)
    local timestamp = parseDateKey(key)
    if not timestamp then return nil end
    local t = os.date("*t", timestamp)
    t.day = t.day + days
    t.hour, t.min, t.sec = 12, 0, 0
    return os.date("%Y-%m-%d", os.time(t))
end

function ReadingGoal:_nextGoalId(prefix)
    self.settings.next_goal_id = (tonumber(self.settings.next_goal_id) or 0) + 1
    return string.format("%s:%d:%d", prefix or "goal", self:_now(), self.settings.next_goal_id)
end

function ReadingGoal:_historyEntries()
    if type(self.settings.history) ~= "table" then self.settings.history = {} end
    return self.settings.history
end

function ReadingGoal:_recordHistory(entry)
    if type(entry) ~= "table" or not entry.id then return end
    local history = self:_historyEntries()
    for _, saved in ipairs(history) do
        if saved.id == entry.id then return end
    end
    entry.recorded_at = entry.recorded_at or self:_now()
    history[#history + 1] = entry
    while #history > HISTORY_LIMIT do table.remove(history, 1) end
    self:_persistSettings()
end

function ReadingGoal:_repositionInMenu()
    local function inject(order_path)
        local ok, order = pcall(require, order_path)
        if not ok or not order or not order.tools then return end
        for _, v in ipairs(order.tools) do
            if v == "reading_goal" then return end
        end
        for i, v in ipairs(order.tools) do
            if v == "read_timer" then
                table.insert(order.tools, i + 1, "reading_goal")
                return
            end
        end
    end
    inject("ui/elements/reader_menu_order")
    inject("ui/elements/filemanager_menu_order")
end

function ReadingGoal:_statusBarText()
    self:_rollAllPeriods()
    self:_ensureYearlyDay()
    local parts = {}
    if self:goalActive() then
        table.insert(parts, self:remainingProgress())
    end
    for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
        local read = self:_getDailyWeeklyRead(dw)
        local effective = self:_effectivePeriodicTarget(dw)
        local suffix = dw.mode == "weekly" and "wk" or "day"
        if dw.scope == "book" then suffix = "book/" .. suffix end
        if dw.scope == "global" then suffix = "all/" .. suffix end
        local unit = dw.page_mode == "stable" and "sp" or "pg"
        -- "?" marks statistics progress that could not be refreshed, so a
        -- stale value is never shown as if it were current.
        local mark = ""
        if self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS and not self:_providerFor(dw):getStatus().ok then
            mark = "?"
        end
        if read >= effective then
            table.insert(parts, string.format("✓ %d%s/%d%s %s", read, mark, effective, unit, suffix))
        else
            table.insert(parts, string.format("%d%s/%d%s %s", read, mark, effective, unit, suffix))
        end
    end
    local percent = self:_percentStatusText()
    if percent then table.insert(parts, percent) end
    local yearly = self:_yearlyStatusText()
    if yearly then table.insert(parts, yearly) end
    if #parts > 0 then
        return table.concat(parts, " | ")
    end
    return nil
end

function ReadingGoal:addAdditionalHeaderContent()
    if self.ui and self.ui.crelistener then
        if not self._header_registered then
            self.ui.crelistener:addAdditionalHeaderContent(self.additional_header_content_func)
            self._header_registered = true
        end
        self:update_status_bars(-1)
    end
end

function ReadingGoal:addAdditionalFooterContent()
    if self.ui and self.ui.view and self.ui.view.footer then
        if not self._footer_registered then
            self.ui.view.footer:addAdditionalFooterContent(self.additional_footer_content_func)
            self._footer_registered = true
        end
        self:update_status_bars(-1)
    end
end

function ReadingGoal:removeAdditionalHeaderContent()
    if self.ui and self.ui.crelistener then
        self.ui.crelistener:removeAdditionalHeaderContent(self.additional_header_content_func)
        self._header_registered = false
        self:update_status_bars(-1)
        UIManager:broadcastEvent(Event:new("UpdateHeader"))
    end
end

function ReadingGoal:removeAdditionalFooterContent()
    if self.ui and self.ui.view and self.ui.view.footer then
        self.ui.view.footer:removeAdditionalFooterContent(self.additional_footer_content_func)
        self._footer_registered = false
        self:update_status_bars(-1)
        UIManager:broadcastEvent(Event:new("UpdateFooter", true))
    end
end

function ReadingGoal:_ensureFooterEnabled()
    if not self.settings.show_value_in_footer then
        self.settings.show_value_in_footer = true
        self:_persistSettings()
        self:addAdditionalFooterContent()
    end
end

function ReadingGoal:_refreshStatusBars()
    if self.settings.show_value_in_header then
        UIManager:broadcastEvent(Event:new("UpdateHeader"))
    end
    if self.settings.show_value_in_footer then
        UIManager:broadcastEvent(Event:new("RefreshAdditionalContent"))
    end
end

function ReadingGoal:update_status_bars(seconds)
    self:_refreshStatusBars()
    UIManager:unschedule(self.update_status_bars)
    if seconds and seconds >= 0 then
        UIManager:scheduleIn(math.max(math.floor(seconds) % 60, 0.001), self.update_status_bars, self)
    else
        UIManager:scheduleIn(60, self.update_status_bars, self)
    end
end

function ReadingGoal:_hasStablePages()
    return self.ui.pagemap
        and self.ui.pagemap.wantsPageLabels
        and self.ui.pagemap:wantsPageLabels()
end

function ReadingGoal:_getPages(observed_page)
    if not self.ui then return nil, nil, nil, nil, nil end
    local curr = tonumber(observed_page)
    if curr and curr <= 0 then curr = nil end
    local total
    if not curr and self.ui.getCurrentPage then
        local ok, v = pcall(function() return self.ui:getCurrentPage() end)
        if ok and type(v) == "number" and v > 0 then curr = v end
    end
    if (not curr) and self.ui.document and self.ui.document.getCurrentPage then
        local ok, v = pcall(function() return self.ui.document:getCurrentPage() end)
        if ok and type(v) == "number" and v > 0 then curr = v end
    end
    if self.ui.document and self.ui.document.getPageCount then
        local ok, v = pcall(function() return self.ui.document:getPageCount() end)
        if ok and type(v) == "number" and v > 0 then total = v end
    end
    local stable_label, stable_idx, stable_count
    if self:_hasStablePages() then
        local ok, l, i, c = pcall(function()
            return self.ui.pagemap:getCurrentPageLabel(true)
        end)
        if ok then
            stable_label, stable_idx, stable_count = l, i, c
        end
    end
    return curr, total, stable_label, stable_idx, stable_count
end

function ReadingGoal:currentProgress()
    local curr, total = self:_getPages()
    if not curr or not total or total == 0 then return 0 end
    return (curr / total) * 100
end

function ReadingGoal:goalActive()
    return self.goal_percentage > 0 or self.goal_page > 0 or self.goal_stable_page_idx > 0
end

function ReadingGoal:remainingProgress()
    if not self:goalActive() then return "" end
    local curr, total, _sl, stable_idx, _sc = self:_getPages()

    if self.goal_type == "percentage" then
        if not (curr and total and total > 0) then return _("Calculating…") end
        local remaining = self.goal_percentage - (curr / total) * 100
        return string.format("%.0f%% left", math.max(remaining, 0))
    elseif self.goal_type == "stable_page" then
        if not stable_idx then return _("Calculating…") end
        local remaining = self.goal_stable_page_idx - stable_idx
        return string.format("%d sp left", math.max(remaining, 0))
    else
        if not curr then return _("Calculating…") end
        local remaining = self.goal_page - curr
        return string.format("%d pg left", math.max(remaining, 0))
    end
end

function ReadingGoal:_computeGoalProgress()
    local curr, total, _sl, stable_idx, _sc = self:_getPages()
    if self.goal_type == "percentage" then
        if not (curr and total and total > 0) then return 0 end
        local curr_pct = (curr / total) * 100
        local span = self.goal_percentage - self.start_percentage
        if span <= 0 then return 100 end
        return math.min(100, ((curr_pct - self.start_percentage) / span) * 100)
    elseif self.goal_type == "page" then
        if not curr then return 0 end
        local span = self.goal_page - self.start_page
        if span <= 0 then return 100 end
        return math.min(100, ((curr - self.start_page) / span) * 100)
    elseif self.goal_type == "stable_page" then
        if not stable_idx then return 0 end
        local span = self.goal_stable_page_idx - self.start_stable_page_idx
        if span <= 0 then return 100 end
        return math.min(100, ((stable_idx - self.start_stable_page_idx) / span) * 100)
    end
    return 0
end

function ReadingGoal:_checkReminders()
    if not self.reminder_enabled or not self.reminder_interval then return end
    if self.reminder_interval <= 0 then return end

    local progress = self:_computeGoalProgress()
    local milestone_count = math.floor(progress / self.reminder_interval)

    for i = 1, milestone_count do
        if not self.reminders_fired[i] then
            self.reminders_fired[i] = true
            local pct_of_goal = i * self.reminder_interval
            if pct_of_goal < 100 then
                UIManager:show(InfoMessage:new{
                    text = T(_("Goal progress: %1%"), pct_of_goal),
                    timeout = 5,
                })
            end
            self:_persistGoalToDoc()
        end
    end
end

function ReadingGoal:_recordPositionGoal(status)
    if not self:goalActive() then return end
    local target
    if self.goal_type == "percentage" then
        target = string.format("%d%%", self.goal_percentage)
    elseif self.goal_type == "stable_page" then
        target = string.format("%d sp", self.goal_stable_page_idx)
    else
        target = string.format("%d pg", self.goal_page)
    end
    self:_recordHistory({
        id = self:_nextGoalId("position-history"),
        kind = "position",
        status = status,
        date = self:_today(),
        target = target,
        progress = round(self:_computeGoalProgress(), 1),
        book = basename(self.ui and self.ui.document and self.ui.document.file),
    })
end

function ReadingGoal:_maybeFireGoal(observed_page)
    if not self:goalActive() then
        self:_trackPages(observed_page)
        self:_checkDailyWeeklyReached()
        self:_refreshStatusBars()
        return false
    end
    local curr, total, _sl, stable_idx, _sc = self:_getPages(observed_page)
    self:_trackPages(observed_page)
    self:_checkReminders()
    self:_checkDailyWeeklyReached()

    local reached = false
    if self.goal_type == "percentage" then
        if curr and total and total > 0 then
            reached = (curr / total) * 100 >= self.goal_percentage
        end
    elseif self.goal_type == "stable_page" then
        if stable_idx then
            reached = stable_idx >= self.goal_stable_page_idx
        end
    else
        if curr then
            reached = curr >= self.goal_page
        end
    end

    if reached then
        self:goal_callback()
        return true
    end
    self:_refreshStatusBars()
    return false
end

function ReadingGoal:checkGoal()
    if not self:goalActive() then return end
    local curr, total, _sl, stable_idx, _sc = self:_getPages()
    self:_checkReminders()

    local reached = false
    if self.goal_type == "percentage" then
        if curr and total and total > 0 then
            reached = (curr / total) * 100 >= self.goal_percentage
        end
    elseif self.goal_type == "stable_page" then
        if stable_idx then
            reached = stable_idx >= self.goal_stable_page_idx
        end
    else
        if curr then
            reached = curr >= self.goal_page
        end
    end

    if reached then
        self:goal_callback()
    else
        UIManager:scheduleIn(30, self.checkGoal, self)
    end
end

function ReadingGoal:setGoal(value, goal_type)
    if self:goalActive() then self:_recordPositionGoal("replaced") end
    local curr, total, _sl, stable_idx, _sc = self:_getPages()

    self.goal_type = goal_type
    self.reminder_enabled = false
    self.reminders_fired = {}

    if goal_type == "percentage" then
        self.goal_percentage = value
        self.goal_page = 0
        self.goal_stable_page_idx = 0
        self.last_goal_percentage = value
        self.start_percentage = (curr and total and total > 0) and (curr / total) * 100 or 0
        self.start_page = 0
        self.start_stable_page_idx = 0
    elseif goal_type == "stable_page" then
        self.goal_percentage = 0
        self.goal_page = 0
        self.goal_stable_page_idx = value
        self.last_goal_percentage = 0
        self.start_percentage = 0
        self.start_page = 0
        self.start_stable_page_idx = stable_idx or 0
    else
        self.goal_percentage = 0
        self.goal_page = value
        self.goal_stable_page_idx = 0
        self.last_goal_percentage = 0
        self.start_percentage = 0
        self.start_page = curr or 0
        self.start_stable_page_idx = 0
    end

    self:_persistGoalToDoc()
    self:update_status_bars()
    UIManager:show(InfoMessage:new{
        text = T(_("Goal set: %1"), self:remainingProgress()),
        timeout = 5,
    })
    UIManager:scheduleIn(30, self.checkGoal, self)
end

function ReadingGoal:setGoalWithReminder(value, goal_type, reminder_interval)
    self:setGoal(value, goal_type)
    if reminder_interval and reminder_interval > 0 then
        self.reminder_enabled = true
        self.reminder_interval = reminder_interval
        self.reminders_fired = {}
        self:_persistGoalToDoc()
    end
end

function ReadingGoal:unscheduleGoal()
    self.goal_type = nil
    self.goal_percentage = 0
    self.goal_page = 0
    self.goal_stable_page_idx = 0
    self.last_goal_percentage = 0
    self.start_percentage = 0
    self.start_page = 0
    self.start_stable_page_idx = 0
    self.reminder_enabled = false
    self.reminders_fired = {}
    UIManager:unschedule(self.checkGoal, self)
    self:_persistGoalToDoc()
    self:update_status_bars()
end

function ReadingGoal:_persistGoalToDoc()
    if not (self.ui and self.ui.doc_settings) then return end
    local existing = self.ui.doc_settings:readSetting("reading_goal") or {}

    if self:goalActive() then
        existing.goal_type = self.goal_type
        existing.goal_percentage = self.goal_percentage
        existing.goal_page = self.goal_page
        existing.goal_stable_page_idx = self.goal_stable_page_idx
        existing.last_goal_percentage = self.last_goal_percentage
        existing.start_percentage = self.start_percentage
        existing.start_page = self.start_page
        existing.start_stable_page_idx = self.start_stable_page_idx
        existing.reminder_enabled = self.reminder_enabled
        existing.reminder_interval = self.reminder_interval
        existing.reminders_fired = self.reminders_fired
        self.ui.doc_settings:saveSetting("reading_goal", existing)
    else
        existing.goal_type = nil
        existing.goal_percentage = nil
        existing.goal_page = nil
        existing.goal_stable_page_idx = nil
        existing.last_goal_percentage = nil
        existing.start_percentage = nil
        existing.start_page = nil
        existing.start_stable_page_idx = nil
        existing.reminder_enabled = nil
        existing.reminder_interval = nil
        existing.reminders_fired = nil
        if not existing.book_daily and not existing.book_weekly and not existing.book_percent then
            if self.ui.doc_settings.delSetting then
                self.ui.doc_settings:delSetting("reading_goal")
            else
                self.ui.doc_settings:saveSetting("reading_goal", nil)
            end
        else
            self.ui.doc_settings:saveSetting("reading_goal", existing)
        end
    end
end

function ReadingGoal:_loadGoalFromDoc()
    if not (self.ui and self.ui.doc_settings) then return end
    local data = self.ui.doc_settings:readSetting("reading_goal")
    if type(data) ~= "table" then
        self:_resetGoalState()
        self.book_daily = nil
        self.book_weekly = nil
        self.book_percent = nil
        return
    end

    UIManager:unschedule(self.checkGoal, self)

    if not data.goal_type then
        if data.use_percentage ~= false and data.goal_percentage and data.goal_percentage > 0 then
            data.goal_type = "percentage"
        elseif data.goal_page and data.goal_page > 0 then
            data.goal_type = "page"
        end
    end

    self.goal_type = data.goal_type
    self.goal_percentage = tonumber(data.goal_percentage) or 0
    self.goal_page = tonumber(data.goal_page) or 0
    self.goal_stable_page_idx = tonumber(data.goal_stable_page_idx) or 0
    self.last_goal_percentage = tonumber(data.last_goal_percentage) or 0
    self.start_percentage = tonumber(data.start_percentage) or 0
    self.start_page = tonumber(data.start_page) or 0
    self.start_stable_page_idx = tonumber(data.start_stable_page_idx) or 0
    self.reminder_enabled = data.reminder_enabled or false
    self.reminder_interval = tonumber(data.reminder_interval) or 25
    self.reminders_fired = data.reminders_fired or {}

    self.book_daily = data.book_daily
    self.book_percent = data.book_percent
    self.book_weekly = data.book_weekly
    if data.daily_weekly then
        if data.daily_weekly.mode == "weekly" and not self.book_weekly then
            self.book_weekly = data.daily_weekly
        elseif data.daily_weekly.mode ~= "weekly" and not self.book_daily then
            self.book_daily = data.daily_weekly
        end
    end

    if self:goalActive() then
        UIManager:scheduleIn(30, self.checkGoal, self)
        self:update_status_bars(-1)
    else
        self:update_status_bars()
    end
end

function ReadingGoal:_resetGoalState()
    self.goal_type = nil
    self.goal_percentage = 0
    self.goal_page = 0
    self.goal_stable_page_idx = 0
    self.last_goal_percentage = 0
    self.start_percentage = 0
    self.start_page = 0
    self.start_stable_page_idx = 0
    self.reminder_enabled = false
    self.reminders_fired = {}
    UIManager:unschedule(self.checkGoal, self)
end

function ReadingGoal:_periodKey(dw)
    if dw and self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS then
        -- Same day definition as the statistics queries, including a
        -- configured non-midnight day start.
        local day = PeriodClock.dayKey(self:_now(), self:_statisticsDayOffset())
        if dw.mode == "weekly" then return PeriodClock.weekKey(day) end
        return day
    end
    return dw and dw.mode == "weekly" and self:_getWeekStartDate() or self:_today()
end

function ReadingGoal:_scheduleProgressReconcile()
    if self._progress_reconcile_scheduled then return end
    self._progress_reconcile_scheduled = true
    UIManager:nextTick(function()
        self._progress_reconcile_scheduled = false
        if self.ui and self.ui.document then self:_maybeFireGoal() end
    end)
end

function ReadingGoal:_normalizePeriodicGoal(dw, scope, mode)
    if type(dw) ~= "table" or (tonumber(dw.target_pages) or 0) <= 0 then return nil end
    dw.scope = scope
    dw.mode = mode
    dw.target_pages = math.max(1, math.floor(tonumber(dw.target_pages) + 0.5))
    dw.page_mode = (dw.page_mode == "stable" or dw.use_stable_pages) and "stable" or "normal"
    if type(dw.log) ~= "table" then
        dw.log = type(dw.tracking) == "table" and dw.tracking or {}
    end
    for _, period in pairs(dw.log) do
        if type(period) == "table" then
            if period.pages_read == nil and period.start_page and period.end_page then
                period.pages_read = math.max(0, period.end_page - period.start_page)
            end
            period.pages_read = math.max(0, tonumber(period.pages_read) or 0)
        end
    end
    if not dw.goal_id then dw.goal_id = self:_nextGoalId(scope .. "-" .. mode) end
    if type(dw.archived_periods) ~= "table" then dw.archived_periods = {} end
    if scope == "global" and type(dw.last_known_pages) ~= "table" then
        dw.last_known_pages = {}
    end
    return dw
end

function ReadingGoal:_normalizeAllGoals()
    self.book_daily = self:_normalizePeriodicGoal(self.book_daily, "book", "daily")
    self.book_weekly = self:_normalizePeriodicGoal(self.book_weekly, "book", "weekly")
    self.settings.global_daily = self:_normalizePeriodicGoal(self.settings.global_daily, "global", "daily")
    self.settings.global_weekly = self:_normalizePeriodicGoal(self.settings.global_weekly, "global", "weekly")
    self:_normalizeYearlyChallenge()
    self:_persistDailyWeeklyToDoc()
    self:_persistSettings()
end

function ReadingGoal:_getAllActiveDailyWeekly()
    local result = {}
    local function add(dw)
        if dw and (tonumber(dw.target_pages) or 0) > 0 then result[#result + 1] = dw end
    end
    add(self.book_daily)
    add(self.book_weekly)
    add(self.settings.global_daily)
    add(self.settings.global_weekly)
    return result
end

function ReadingGoal:_getActiveDailyWeekly()
    return self:_getAllActiveDailyWeekly()[1]
end

function ReadingGoal:_dailyWeeklyActive()
    return #self:_getAllActiveDailyWeekly() > 0
end

function ReadingGoal:_hasAnyGoal()
    return self:goalActive() or self:_dailyWeeklyActive() or self:_yearlyActive() or self:_percentGoalActive()
end

function ReadingGoal:_periodStepCount(from_key, to_key, mode)
    local from_time, to_time = parseDateKey(from_key), parseDateKey(to_key)
    if not from_time or not to_time or to_time <= from_time then return 0 end
    local days = math.floor(os.difftime(to_time, from_time) / 86400 + 0.5)
    return mode == "weekly" and math.floor(days / 7) or days
end

function ReadingGoal:_archivePeriodicPeriod(dw, key, status_override)
    if not dw or not key or not dw.log or not dw.log[key] then return end
    dw.archived_periods = dw.archived_periods or {}
    local archive_key = key .. (status_override and (":" .. status_override) or "")
    if dw.archived_periods[archive_key] then return end
    local period = dw.log[key]
    local read = math.max(0, tonumber(period.pages_read) or 0)
    local effective = math.max(1, tonumber(period.effective_target) or tonumber(dw.target_pages) or 1)
    self:_recordHistory({
        id = "period:" .. tostring(dw.goal_id) .. ":" .. archive_key,
        kind = "periodic",
        status = status_override or (read >= effective and "reached" or "missed"),
        date = key,
        scope = dw.scope,
        mode = dw.mode,
        page_mode = dw.page_mode,
        target = tonumber(dw.target_pages) or 0,
        effective_target = effective,
        read = read,
        source = period.source or PROGRESS_SOURCE_PAGE_TURN,
        book = dw.book_name or basename(dw.book_path),
    })
    dw.archived_periods[archive_key] = true
end

function ReadingGoal:_ensurePeriodicPeriod(dw)
    if not dw then return nil, false end
    dw.log = dw.log or {}
    local current_key = self:_periodKey(dw)
    local current = dw.log[current_key]
    if current then
        current.pages_read = math.max(0, tonumber(current.pages_read) or 0)
        current.carry_in = math.max(0, tonumber(current.carry_in) or tonumber(dw.deficit) or 0)
        current.effective_target = math.max(1,
            tonumber(current.effective_target) or ((tonumber(dw.target_pages) or 0) + current.carry_in))
        dw.deficit = current.carry_in
        return current, false
    end

    local latest_key
    for key in pairs(dw.log) do
        if parseDateKey(key) and key < current_key and (not latest_key or key > latest_key) then
            latest_key = key
        end
    end

    local carry = math.max(0, tonumber(dw.deficit) or 0)
    if latest_key then
        local steps = self:_periodStepCount(latest_key, current_key, dw.mode)
        local function finalizeFromStatistics(key, period)
            -- In statistics mode, re-read a closing period from the database
            -- so pages synchronized from other devices are counted before
            -- the period is archived and its shortfall carried over.
            if self:_goalSource(dw) ~= PROGRESS_SOURCE_STATISTICS then return end
            if self:_periodStepCount(key, current_key, dw.mode) > STATISTICS_BACKFILL_PERIODS then return end
            self:_applyObservedProgress(dw, period, key)
        end
        if steps > MAX_PERIOD_ROLLOVER then
            local previous = dw.log[latest_key]
            finalizeFromStatistics(latest_key, previous)
            previous.pages_read = math.max(0, tonumber(previous.pages_read) or 0)
            previous.effective_target = math.max(1,
                tonumber(previous.effective_target) or ((tonumber(dw.target_pages) or 0) + carry))
            self:_archivePeriodicPeriod(dw, latest_key)
            carry = math.max(0, previous.effective_target - previous.pages_read)
                + (tonumber(dw.target_pages) or 0) * (steps - 1)
        else
            local key = latest_key
            while key and key < current_key do
                local previous = dw.log[key] or {
                    pages_read = 0,
                    carry_in = carry,
                    effective_target = (tonumber(dw.target_pages) or 0) + carry,
                }
                dw.log[key] = previous
                finalizeFromStatistics(key, previous)
                previous.pages_read = math.max(0, tonumber(previous.pages_read) or 0)
                previous.carry_in = math.max(0, tonumber(previous.carry_in) or carry)
                previous.effective_target = math.max(1,
                    tonumber(previous.effective_target) or ((tonumber(dw.target_pages) or 0) + previous.carry_in))
                self:_archivePeriodicPeriod(dw, key)
                carry = math.max(0, previous.effective_target - previous.pages_read)
                local next_key = self:_advanceDateKey(key, dw.mode == "weekly" and 7 or 1)
                if not next_key or next_key > current_key then break end
                key = next_key
                if key < current_key and not dw.log[key] then
                    dw.log[key] = {
                        pages_read = 0,
                        carry_in = carry,
                        effective_target = (tonumber(dw.target_pages) or 0) + carry,
                    }
                end
            end
        end
    end

    current = {
        pages_read = 0,
        carry_in = carry,
        effective_target = math.max(1, (tonumber(dw.target_pages) or 0) + carry),
    }
    dw.log[current_key] = current
    dw.deficit = carry
    self:_pruneLogs(dw)
    return current, true
end

function ReadingGoal:_rollAllPeriods()
    local changed = false
    for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
        local _, rolled = self:_ensurePeriodicPeriod(dw)
        changed = changed or rolled
    end
    if self:_percentGoalActive() then
        local _, rolled = self:_ensurePercentPeriod(self.book_percent)
        changed = changed or rolled
    end
    if changed then
        self:_persistDailyWeeklyToDoc()
        self:_persistSettings()
    end
end

function ReadingGoal:_getDailyWeeklyRead(dw)
    if not dw then return 0 end
    local period, changed = self:_ensurePeriodicPeriod(dw)
    if period and self:_applyObservedProgress(dw, period, self:_periodKey(dw)) then
        changed = true
    end
    if changed then
        self:_persistDailyWeeklyToDoc()
        self:_persistSettings()
    end
    return period and math.max(0, tonumber(period.pages_read) or 0) or 0
end

function ReadingGoal:_effectivePeriodicTarget(dw)
    local period = dw and self:_ensurePeriodicPeriod(dw)
    return period and math.max(1, tonumber(period.effective_target) or tonumber(dw.target_pages) or 1) or 0
end

function ReadingGoal:_trackingPosition(dw, normal_page, stable_page)
    if not dw then return nil end
    if dw.page_mode == "stable" then return tonumber(stable_page) end
    return tonumber(normal_page)
end

function ReadingGoal:_reanchorTracking()
    local curr, _total, _label, stable_idx, _stable_count = self:_getPages()
    local book_path = self.ui and self.ui.document and self.ui.document.file
    local function reanchorBook(dw)
        local position = self:_trackingPosition(dw, curr, stable_idx)
        if dw and position then dw.last_known_page = position end
    end
    reanchorBook(self.book_daily)
    reanchorBook(self.book_weekly)
    if book_path then
        local function reanchorGlobal(dw)
            local position = self:_trackingPosition(dw, curr, stable_idx)
            if dw and position then
                dw.last_known_pages = dw.last_known_pages or {}
                dw.last_known_pages[book_path] = position
            end
        end
        reanchorGlobal(self.settings.global_daily)
        reanchorGlobal(self.settings.global_weekly)
    end
    self:_reanchorYearlyBook(curr, _total, stable_idx, _stable_count)
    self:_persistDailyWeeklyToDoc()
    self:_persistSettings()
end

--- Make sure every recurring goal has a baseline at or beyond the current
-- position, without moving an existing baseline backward.
function ReadingGoal:_ensureTrackingBaseline()
    local curr, _total, _label, stable_idx = self:_getPages()
    local book_path = self.ui and self.ui.document and self.ui.document.file
    for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
        local position = self:_trackingPosition(dw, curr, stable_idx)
        if position then
            if dw.scope == "global" then
                if book_path then
                    dw.last_known_pages = dw.last_known_pages or {}
                    local last = tonumber(dw.last_known_pages[book_path])
                    if not last or position > last then dw.last_known_pages[book_path] = position end
                end
            else
                local last = tonumber(dw.last_known_page)
                if not last or position > last then dw.last_known_page = position end
            end
        end
    end
end

function ReadingGoal:_initGlobalTrackingForBook()
    self:_reanchorTracking()
end

function ReadingGoal:_trackPages(observed_page)
    local has_book_goal = self.book_daily ~= nil or self.book_weekly ~= nil
    local has_global_goal = self.settings.global_daily ~= nil or self.settings.global_weekly ~= nil
    local has_yearly_goal = self:_yearlyActive()
    local has_percent_goal = self:_percentGoalActive()
    if has_percent_goal then has_book_goal = true end
    if not has_book_goal and not has_global_goal and not has_yearly_goal then return end
    local curr, total, _label, stable_idx, stable_count = self:_getPages(observed_page)
    if not curr then return end
    local book_path = self.ui.document and self.ui.document.file
    self:_trackBookGoal(self.book_daily, curr, stable_idx)
    self:_trackBookGoal(self.book_weekly, curr, stable_idx)
    self:_trackGlobalGoal(self.settings.global_daily, curr, stable_idx, book_path)
    self:_trackGlobalGoal(self.settings.global_weekly, curr, stable_idx, book_path)
    self:_trackYearlyChallenge(curr, total, stable_idx, stable_count, book_path)
    if has_percent_goal then self:_trackPercentGoal(curr, total) end
    if has_book_goal then self:_persistDailyWeeklyToDoc() end
    if has_global_goal or has_yearly_goal then self:_persistSettings() end
end

-- Page positions are always handed to the goal's provider. The page-turn
-- provider counts forward movement; the statistics provider only remembers
-- the position as a baseline and never adds pages.
function ReadingGoal:_trackBookGoal(dw, curr, stable_idx)
    if not dw then return end
    local position = self:_trackingPosition(dw, curr, stable_idx)
    if not position then return end
    local period = self:_ensurePeriodicPeriod(dw)
    self:_providerFor(dw):onPosition(dw, period, position, nil)
end

function ReadingGoal:_trackGlobalGoal(dw, curr, stable_idx, book_path)
    if not dw or not book_path then return end
    local position = self:_trackingPosition(dw, curr, stable_idx)
    if not position then return end
    local period = self:_ensurePeriodicPeriod(dw)
    self:_providerFor(dw):onPosition(dw, period, position, book_path)
end

function ReadingGoal:_checkDailyWeeklyReached()
    local changed = false
    local goals = self:_getAllActiveDailyWeekly()
    for goal_index = 1, #goals do
        local dw = goals[goal_index]
        local read = self:_getDailyWeeklyRead(dw)
        local effective = self:_effectivePeriodicTarget(dw)
        local key = self:_periodKey(dw)
        if read >= effective and dw.reached_shown ~= key then
            dw.reached_shown = key
            changed = true
            local period_label = dw.mode == "weekly" and _("Weekly") or _("Daily")
            local unit = dw.page_mode == "stable" and _("stable pages") or _("pages")
            UIManager:show(InfoMessage:new{
                text = T(_("%1 goal reached! (%2/%3 %4)"), period_label, read, effective, unit),
                timeout = 5,
            })
        end
    end
    if changed then
        self:_persistDailyWeeklyToDoc()
        self:_persistSettings()
    end
    self:_checkPercentGoal()
end

function ReadingGoal:_computeDeficit(dw)
    local period = dw and self:_ensurePeriodicPeriod(dw)
    if period then dw.deficit = math.max(0, tonumber(period.carry_in) or 0) end
end

function ReadingGoal:_pruneLogs(dw)
    local cutoff = os.date("%Y-%m-%d", self:_now() - (dw.mode == "weekly" and 364 or 90) * 86400)
    for key in pairs(dw.log or {}) do
        if key < cutoff and dw.archived_periods and dw.archived_periods[key] then
            dw.log[key] = nil
        end
    end
end

function ReadingGoal:_persistDailyWeeklyToDoc()
    if not (self.ui and self.ui.doc_settings) then return end
    local existing = self.ui.doc_settings:readSetting("reading_goal") or {}
    existing.book_daily = self.book_daily
    existing.book_percent = self.book_percent
    existing.book_weekly = self.book_weekly
    existing.daily_weekly = nil
    self.ui.doc_settings:saveSetting("reading_goal", existing)
end

-- Daily percentage goal (this book) ----------------------------------------
--
-- Progress is the share of the book in pages newly read today. Each page is
-- worth 1 / the page count of the layout it was read in, so font size, zoom,
-- orientation, and device do not change the percentage. A page counts once
-- per goal; re-reading it in the same layout adds nothing. Different layouts
-- are never compared with each other.
--
-- Share of the book completed = position when the goal was set + everything
-- counted since. The finish-by pace is worked out from that.
--
-- Two paces:
--   fixed     X% per day; a missed day's shortfall carries over, like the
--             daily and weekly page goals.
--   deadline  finish by a date. Each day's target is the remaining share
--             divided by the days left, counting today and the finish date.
--             It is fixed for the day and recalculated the next morning.

function ReadingGoal:_percentGoalActive()
    local goal = self.book_percent
    return type(goal) == "table" and goal.active ~= false
end

function ReadingGoal:_currentFraction()
    local curr, total = self:_getPages()
    if curr and total and total > 0 then return math.max(0, math.min(1, curr / total)) end
    return nil
end

function ReadingGoal:_bookMarkedComplete()
    local doc_settings = self.ui and self.ui.doc_settings
    if not doc_settings then return false end
    local summary = doc_settings:readSetting("summary")
    return type(summary) == "table" and summary.status == "complete"
end

local function prettyDate(key)
    local time = parseDateKey(key)
    if not time then return tostring(key) end
    return os.date("%a %b %d", time)
end

--- Share of the book completed (0..1): starting position plus counted progress.
function ReadingGoal:_percentCompleted(goal)
    return math.max(0, math.min(1, (tonumber(goal.start_fraction) or 0) + (tonumber(goal.progress_total) or 0)))
end

--- Goals created before per-layout counting stored a covered-interval list.
function ReadingGoal:_migratePercentGoal(goal)
    if goal.start_fraction ~= nil then return end
    local covered = 0
    for _, interval in ipairs(goal.covered or {}) do
        covered = covered + math.max(0, (tonumber(interval[2]) or 0) - (tonumber(interval[1]) or 0))
    end
    goal.start_fraction = math.max(0, math.min(1, covered))
    goal.progress_total = 0
    goal.read_pages = goal.read_pages or {}
    goal.covered = nil
    for _, period in pairs(goal.log or {}) do
        period.intervals = nil
        period.observed = nil
        if not period.closed then period.pages = period.pages or {} end
    end
end

--- Pages for one day of a percentage goal, from the goal's provider.
function ReadingGoal:_percentResult(goal, period, key)
    local provider = self:_providerFor(goal)
    local window = self:_periodWindow(goal, key)
    if window then window.since_ts = goal.created_at end
    local ok, coverage = pcall(provider.getBookCoverage, provider, goal, period, window)
    if not ok then
        local logger_ok, logger = pcall(require, "logger")
        if logger_ok and logger and logger.warn then logger.warn("ReadingGoal percent:", coverage) end
        return nil
    end
    if type(coverage) ~= "table" or not coverage.ok then return nil end
    local share = BookCoverage.newShare(coverage.today_keys, coverage.prior_keys, goal.read_pages)
    local before = self:_percentCompleted(goal)
    return {
        percent_read = share * 100,
        before = before,
        after = math.min(1, before + share),
        today_keys = coverage.today_keys,
        prior_keys = coverage.prior_keys,
        observed_at = coverage.observed_at,
    }
end

--- @return changed boolean, result table|nil
function ReadingGoal:_applyPercentResult(goal, period, key)
    if not period or period.closed then return false end
    local result = self:_percentResult(goal, period, key)
    if not result then return false end
    local read = round(result.percent_read, 2)
    local changed = tonumber(period.percent_read) ~= read
    period.percent_read = read
    period.covered_after = result.after
    period.source = self:_goalSource(goal)
    period.observed_at = result.observed_at
    return changed, result
end

function ReadingGoal:_newPercentPeriod(goal, key, carry)
    carry = math.max(0, tonumber(carry) or 0)
    local period = { percent_read = 0, carry_in = carry, pages = {} }
    goal.log[key] = period
    local before = self:_percentCompleted(goal)
    local remaining = math.max(0, 1 - before)
    local target
    if goal.pace == "deadline" then
        target = BookCoverage.dailyTarget(remaining, BookCoverage.daysInclusive(key, goal.deadline))
        period.carry_in = 0
    else
        target = (tonumber(goal.percent_per_day) or 0) + carry
    end
    period.covered_before = before
    period.target_percent = goal.pace == "deadline" and target or tonumber(goal.percent_per_day)
    -- Never ask for more than is left of the book.
    period.effective_target = math.max(0.1, math.min(target, remaining * 100))
    self:_applyPercentResult(goal, period, key)
    return period
end

--- Close a day: refresh it, add its pages and progress to the goal, and
-- archive it. @return shortfall in percent
function ReadingGoal:_closePercentPeriod(goal, key, status_override)
    local period = goal.log and goal.log[key]
    if not period or period.closed then return 0 end
    local _changed, result = self:_applyPercentResult(goal, period, key)
    goal.read_pages = goal.read_pages or {}
    BookCoverage.pageSetAddKeys(goal.read_pages, result and result.today_keys or period.pages)
    local read = tonumber(period.percent_read) or 0
    goal.progress_total = (tonumber(goal.progress_total) or 0) + read / 100
    local effective = tonumber(period.effective_target) or 0
    goal.archived_periods = goal.archived_periods or {}
    local archive_key = key .. (status_override and (":" .. status_override) or "")
    if not goal.archived_periods[archive_key] then
        self:_recordHistory({
            id = "percent:" .. tostring(goal.goal_id) .. ":" .. archive_key,
            kind = "percent",
            status = status_override or (round(read, 1) >= round(effective, 1) and "reached" or "missed"),
            date = key,
            read = round(read, 1),
            target = round(effective, 1),
            source = period.source or PROGRESS_SOURCE_PAGE_TURN,
            book = goal.book_name,
        })
        goal.archived_periods[archive_key] = true
    end
    period.closed = true
    period.pages = nil
    return math.max(0, effective - read)
end

function ReadingGoal:_finishPercentGoal(goal, status, key)
    self:_recordHistory({
        id = "percent-goal:" .. tostring(goal.goal_id) .. ":" .. tostring(status),
        kind = "percent-goal",
        status = status,
        date = key or self:_today(),
        covered = round(self:_percentCompleted(goal) * 100, 1),
        deadline = goal.deadline,
        book = goal.book_name,
    })
    goal.active = false
    if self.book_percent == goal then self.book_percent = nil end
    self:_persistDailyWeeklyToDoc()
end

function ReadingGoal:_prunePercentLog(goal)
    local cutoff = os.date("%Y-%m-%d", self:_now() - 90 * 86400)
    for key, period in pairs(goal.log or {}) do
        if key < cutoff and period.closed then goal.log[key] = nil end
    end
end

--- Current day of the goal, rolling over (and archiving) earlier days.
-- @return period|nil, changed
function ReadingGoal:_ensurePercentPeriod(goal)
    if not goal or goal.active == false then return nil, false end
    goal.log = goal.log or {}
    self:_migratePercentGoal(goal)
    local key = self:_periodKey(goal)
    if goal.log[key] then return goal.log[key], false end

    local latest
    for log_key in pairs(goal.log) do
        if parseDateKey(log_key) and log_key < key and (not latest or log_key > latest) then latest = log_key end
    end
    local carry = 0
    if latest then
        local shortfall = self:_closePercentPeriod(goal, latest)
        carry = goal.pace == "fixed" and shortfall or 0
        -- Days this device was not opened. With statistics as the source,
        -- reading done on another device on those days is counted.
        local gap_key = self:_advanceDateKey(latest, 1)
        local steps = 0
        while gap_key and gap_key < key do
            if goal.pace == "deadline" and gap_key > goal.deadline then break end
            steps = steps + 1
            if steps > STATISTICS_BACKFILL_PERIODS then break end
            self:_newPercentPeriod(goal, gap_key, carry)
            local gap_shortfall = self:_closePercentPeriod(goal, gap_key)
            carry = goal.pace == "fixed" and gap_shortfall or 0
            gap_key = self:_advanceDateKey(gap_key, 1)
        end
    end

    if goal.pace == "deadline" and goal.deadline and key > goal.deadline then
        local completed = round(self:_percentCompleted(goal) * 100, 1)
        self:_finishPercentGoal(goal, "expired", goal.deadline)
        UIManager:show(InfoMessage:new{
            text = T(_("Your finish-by goal for this book ended on %1 with %2% read."), prettyDate(goal.deadline), completed),
            timeout = 8,
        })
        return nil, true
    end

    local period = self:_newPercentPeriod(goal, key, carry)
    self:_prunePercentLog(goal)
    return period, true
end

function ReadingGoal:_trackPercentGoal(curr, total)
    if not self:_percentGoalActive() then return end
    local goal = self.book_percent
    local period = self:_ensurePercentPeriod(goal)
    if not period then return end
    self:_providerFor(goal):onBookPosition(goal, period, curr, total)
end

--- Normalized view of today's percentage goal.
function ReadingGoal:_percentGoalState()
    if not self:_percentGoalActive() then return nil end
    local goal = self.book_percent
    local period, rolled = self:_ensurePercentPeriod(goal)
    if not period then
        if rolled then self:_persistDailyWeeklyToDoc() end
        return nil
    end
    local key = self:_periodKey(goal)
    local changed = self:_applyPercentResult(goal, period, key)
    if changed or rolled then self:_persistDailyWeeklyToDoc() end
    local stale = self:_goalSource(goal) == PROGRESS_SOURCE_STATISTICS
        and not self:_providerFor(goal):getStatus().ok
    return {
        goal = goal,
        period = period,
        key = key,
        read = tonumber(period.percent_read) or 0,
        target = tonumber(period.effective_target) or 0,
        covered = tonumber(period.covered_after) or self:_percentCompleted(goal),
        days_left = goal.pace == "deadline" and BookCoverage.daysInclusive(key, goal.deadline) or nil,
        stale = stale,
    }
end

function ReadingGoal:_percentStatusText()
    local state = self:_percentGoalState()
    if not state then return nil end
    local read, target = round(state.read, 1), round(state.target, 1)
    local mark = state.stale and "?" or ""
    if read >= target then
        return string.format("✓ %.1f%s/%.1f%% book/day", read, mark, target)
    end
    return string.format("%.1f%s/%.1f%% book/day", read, mark, target)
end

function ReadingGoal:_checkPercentGoal()
    local state = self:_percentGoalState()
    if not state then return end
    local goal = state.goal
    local marked_complete = self:_bookMarkedComplete() and goal.initial_status ~= "complete"
    if state.covered >= BOOK_FINISHED_COVERAGE or marked_complete then
        self:_closePercentPeriod(goal, state.key)
        self:_finishPercentGoal(goal, "finished", state.key)
        UIManager:show(InfoMessage:new{ text = _("Book finished. Daily % goal complete!"), timeout = 6 })
        self:_scheduleStatisticsRefresh()
        self:_refreshStatusBars()
        return
    end
    if round(state.read, 1) >= round(state.target, 1) and goal.reached_shown ~= state.key then
        goal.reached_shown = state.key
        self:_persistDailyWeeklyToDoc()
        UIManager:show(InfoMessage:new{
            text = T(_("Daily % goal reached! (%1/%2%)"),
                string.format("%.1f", state.read), string.format("%.1f", state.target)),
            timeout = 5,
        })
    end
end

--- Create or replace this book's percentage goal.
-- @param options { pace = "fixed", percent_per_day = n } or { pace = "deadline", deadline = "YYYY-MM-DD" }
function ReadingGoal:_setPercentGoal(options)
    options = options or {}
    local pace = options.pace == "deadline" and "deadline" or "fixed"
    local percent = tonumber(options.percent_per_day)
    if pace == "fixed" and (not percent or percent <= 0 or percent > 100) then return false end
    if pace == "deadline" and not parseDateKey(options.deadline) then return false end

    local goal = {
        goal_id = self:_nextGoalId("book-percent"),
        kind = "percent",
        scope = "book",
        mode = "daily",
        page_mode = "normal",
        pace = pace,
        percent_per_day = pace == "fixed" and percent or nil,
        deadline = pace == "deadline" and options.deadline or nil,
        start_date = self:_today(),
        created_at = self:_now(),
        initial_status = self:_bookMarkedComplete() and "complete" or nil,
        start_fraction = 0,
        progress_total = 0,
        read_pages = {},
        log = {},
        archived_periods = {},
        active = true,
    }
    if pace == "deadline" and options.deadline < self:_periodKey(goal) then return false end

    if self:_percentGoalActive() then
        local previous = self.book_percent
        local previous_key = self:_periodKey(previous)
        if previous.log and previous.log[previous_key] then
            self:_closePercentPeriod(previous, previous_key, "replaced")
        end
        self:_finishPercentGoal(previous, "replaced", previous_key)
    end

    -- Everything before the current position counts as already read.
    local curr, total = self:_getPages()
    if curr and total and total > 0 then
        goal.start_fraction = math.max(0, math.min(1, curr / total))
        BookCoverage.pageSetAddRange(goal.read_pages, total, 1, curr)
    end
    local book_path = self.ui and self.ui.document and self.ui.document.file
    goal.book_path = book_path
    goal.book_name = basename(book_path)

    self.book_percent = goal
    self:_ensurePercentPeriod(goal)
    self:_persistDailyWeeklyToDoc()
    self:_ensureFooterEnabled()
    self:_scheduleStatisticsRefresh()
    self:update_status_bars()
    return true
end

function ReadingGoal:_stopPercentGoal(touchmenu_instance)
    if self:_percentGoalActive() then
        local goal = self.book_percent
        local key = self:_periodKey(goal)
        if goal.log and goal.log[key] then self:_closePercentPeriod(goal, key, "stopped") end
        self:_finishPercentGoal(goal, "stopped", key)
    end
    self.book_percent = nil
    self:_persistDailyWeeklyToDoc()
    self:_scheduleStatisticsRefresh()
    self:update_status_bars()
    UIManager:show(InfoMessage:new{ text = _("Daily % goal stopped") })
    if touchmenu_instance then touchmenu_instance:updateItems() end
end

--- Before leaving statistics mode, copy the pages statistics know about for
-- this goal (today, and earlier days on other devices) into the goal itself,
-- so page-turn tracking continues without counting them again.
function ReadingGoal:_keepPercentCoverageForPageTurns()
    if not self:_percentGoalActive() then return end
    local goal = self.book_percent
    local period = self:_ensurePercentPeriod(goal)
    if not period then return end
    local _changed, result = self:_applyPercentResult(goal, period, self:_periodKey(goal))
    if result then
        -- Pages from earlier days are already in progress_total; remember
        -- them so they are not counted again, and carry today's pages over.
        goal.read_pages = goal.read_pages or {}
        BookCoverage.pageSetAddKeys(goal.read_pages, result.prior_keys)
        period.pages = period.pages or {}
        for page_key in pairs(result.today_keys or {}) do period.pages[page_key] = true end
    end
end

function ReadingGoal:_showPercentGoalDialog(touchmenu_instance)
    local goal = self:_percentGoalActive() and self.book_percent or nil
    local fraction = self:_currentFraction()
    local description = T(_("You are %1% through this book."), fraction and string.format("%.1f", fraction * 100) or "?")
        .. " " .. _("Enter a percentage to read each day, or pick a date to finish by and the daily percentage is worked out for you.")
    local dlg
    dlg = InputDialog:new{
        title = _("Daily % goal (this book)"),
        description = description,
        input = goal and goal.pace == "fixed" and tostring(goal.percent_per_day) or "",
        input_hint = _("Percent per day (e.g. 5)"),
        input_type = "number",
        buttons = {
            {
                { text = _("Cancel"), id = "close", callback = function() UIManager:close(dlg) end },
                {
                    text = _("Finish by date…"),
                    callback = function()
                        UIManager:close(dlg)
                        self:_showFinishByDatePicker(touchmenu_instance)
                    end,
                },
                {
                    text = _("Set"),
                    is_enter_default = true,
                    callback = function()
                        local value = tonumber(dlg:getInputText())
                        UIManager:close(dlg)
                        if not value or value <= 0 or value > 100 then return end
                        if self:_setPercentGoal({ pace = "fixed", percent_per_day = value }) then
                            UIManager:show(InfoMessage:new{
                                text = T(_("Goal set: %1% of this book per day"), value),
                                timeout = 5,
                            })
                        end
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                    end,
                },
            },
        },
    }
    self:addCheckboxes(dlg)
    UIManager:show(dlg)
end

function ReadingGoal:_todayPercentKey()
    return self:_periodKey({ scope = "book", mode = "daily", page_mode = "normal" })
end

function ReadingGoal:_showFinishByDatePicker(touchmenu_instance)
    local ok, DateTimeWidget = pcall(require, "ui/widget/datetimewidget")
    if not ok or not DateTimeWidget then
        UIManager:show(InfoMessage:new{ text = _("Date picker is not available in this KOReader version.") })
        return
    end
    local today_key = self:_todayPercentKey()
    local goal = self:_percentGoalActive() and self.book_percent or nil
    local default_key = (goal and goal.deadline and goal.deadline >= today_key and goal.deadline)
        or self:_advanceDateKey(today_key, 14) or today_key
    local year, month, day = default_key:match("^(%d+)%-(%d+)%-(%d+)$")
    UIManager:show(DateTimeWidget:new{
        year = tonumber(year),
        month = tonumber(month),
        day = tonumber(day),
        year_min = tonumber(today_key:sub(1, 4)),
        ok_text = _("Set date"),
        title_text = _("Finish this book by"),
        info_text = _("The finish date counts as a reading day."),
        callback = function(time)
            local key = string.format("%04d-%02d-%02d", time.year, time.month, time.day)
            self:_confirmFinishBy(key, touchmenu_instance)
        end,
    })
end

--- Preview of a finish-by goal: days left and the daily percentage.
function ReadingGoal:_finishByPreview(key)
    local today_key = self:_todayPercentKey()
    if not parseDateKey(key) or key < today_key then return nil end
    local fraction = self:_currentFraction() or 0
    local days = BookCoverage.daysInclusive(today_key, key)
    return {
        days = days,
        remaining = (1 - fraction) * 100,
        daily = BookCoverage.dailyTarget(1 - fraction, days),
    }
end

function ReadingGoal:_confirmFinishBy(key, touchmenu_instance)
    local preview = self:_finishByPreview(key)
    if not preview then
        UIManager:show(InfoMessage:new{ text = _("Pick today or a later date.") })
        return
    end
    local box
    box = ConfirmBox:new{
        text = T(_("Finish by %1\n%2 days, counting today and the finish date\n%3% of the book left\n\nThat is %4% per day. The daily target is recalculated each morning from what is left."),
            prettyDate(key), preview.days, string.format("%.1f", preview.remaining), string.format("%.1f", preview.daily)),
        ok_text = _("Set goal"),
        ok_callback = function()
            if self:_setPercentGoal({ pace = "deadline", deadline = key }) then
                UIManager:show(InfoMessage:new{
                    text = T(_("Goal set: finish by %1 (%2% today)"), prettyDate(key), string.format("%.1f", preview.daily)),
                    timeout = 5,
                })
            end
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    }
    UIManager:show(box)
end

function ReadingGoal:_appendPercentProgress(lines)
    local state = self:_percentGoalState()
    if not state then return end
    local goal, period = state.goal, state.period
    table.insert(lines, _("── This book (daily %) ──"))
    if goal.pace == "deadline" then
        table.insert(lines, T(_("Finish by %1 · %2 days left counting today"), prettyDate(goal.deadline), state.days_left or 0))
        table.insert(lines, _("Today's target is recalculated each morning."))
    else
        table.insert(lines, T(_("Goal: %1% of the book per day"), goal.percent_per_day or 0))
        local carry = tonumber(period.carry_in) or 0
        if carry > 0 then table.insert(lines, T(_("Carry-over: +%1%"), string.format("%.1f", carry))) end
    end
    table.insert(lines, T(_("Read today: %1/%2%"), string.format("%.1f", state.read), string.format("%.1f", state.target)))
    table.insert(lines, T(_("Book read: %1% · %2% left"),
        string.format("%.1f", state.covered * 100), string.format("%.1f", math.max(0, 100 - state.covered * 100))))
    if self:_goalSource(goal) == PROGRESS_SOURCE_STATISTICS then
        table.insert(lines, _("Source: reading statistics"))
    end
    table.insert(lines, "")
end

function ReadingGoal:_normalizeYearlyChallenge()
    local challenge = self.settings.yearly_challenge
    if type(challenge) ~= "table" or (tonumber(challenge.target_books) or 0) <= 0 then
        self.settings.yearly_challenge = nil
        return nil
    end
    challenge.target_books = math.max(1, math.floor(tonumber(challenge.target_books) + 0.5))
    challenge.year = tonumber(challenge.year) or tonumber(os.date("%Y", self:_now()))
    challenge.total_points = math.max(0, tonumber(challenge.total_points) or 0)
    challenge.books_finished = math.max(0, tonumber(challenge.books_finished) or 0)
    challenge.books = type(challenge.books) == "table" and challenge.books or {}
    challenge.daily_log = type(challenge.daily_log) == "table" and challenge.daily_log or {}
    challenge.archived_days = type(challenge.archived_days) == "table" and challenge.archived_days or {}
    if not challenge.goal_id then challenge.goal_id = self:_nextGoalId("yearly") end
    return challenge
end

function ReadingGoal:_yearlyActive()
    local challenge = self:_normalizeYearlyChallenge()
    return challenge ~= nil and challenge.active ~= false
end

function ReadingGoal:_daysRemainingInYear(year)
    local now = self:_now()
    local today = os.date("*t", now)
    today.hour, today.min, today.sec = 12, 0, 0
    local today_time = os.time(today)
    local end_time = os.time({ year = year, month = 12, day = 31, hour = 12, min = 0, sec = 0 })
    if end_time < today_time then return 0 end
    return math.floor(os.difftime(end_time, today_time) / 86400 + 0.5) + 1
end

function ReadingGoal:_archiveYearlyDay(challenge, key)
    local day = challenge and challenge.daily_log and challenge.daily_log[key]
    if not day or challenge.archived_days[key] then return end
    local read = math.max(0, tonumber(day.points) or 0)
    local target = math.max(0, tonumber(day.target_points) or 0)
    self:_recordHistory({
        id = "yearly-day:" .. tostring(challenge.goal_id) .. ":" .. key,
        kind = "yearly-day",
        status = read >= target and "reached" or "missed",
        date = key,
        read = round(read, 1),
        target = round(target, 1),
        target_books = challenge.target_books,
    })
    challenge.archived_days[key] = true
end

function ReadingGoal:_archiveYearlySummary(status)
    local challenge = self:_normalizeYearlyChallenge()
    if not challenge then return end
    self:_recordHistory({
        id = "yearly:" .. tostring(challenge.goal_id) .. ":" .. tostring(status),
        kind = "yearly",
        status = status,
        date = self:_today(),
        target_books = challenge.target_books,
        read = round((tonumber(challenge.total_points) or 0) / 100, 2),
        books_finished = tonumber(challenge.books_finished) or 0,
    })
end

function ReadingGoal:_ensureYearlyDay()
    local challenge = self:_normalizeYearlyChallenge()
    if not challenge or challenge.active == false then return nil end
    local current_year = tonumber(os.date("%Y", self:_now()))
    for key in pairs(challenge.daily_log) do
        if key < self:_today() then self:_archiveYearlyDay(challenge, key) end
    end
    if current_year > challenge.year then
        self:_archiveYearlySummary("expired")
        challenge.active = false
        self:_persistSettings()
        return nil
    end
    if current_year < challenge.year then return nil end
    local key = self:_today()
    if not challenge.daily_log[key] then
        local remaining = math.max(0, challenge.target_books * 100 - challenge.total_points)
        local days_left = math.max(1, self:_daysRemainingInYear(challenge.year))
        challenge.daily_log[key] = {
            points = 0,
            target_points = remaining / days_left,
        }
        self:_persistSettings()
    end
    return challenge.daily_log[key]
end

function ReadingGoal:_yearlyFraction(curr, total, stable_idx, stable_count)
    if stable_idx and stable_count and stable_count > 0 then
        return math.max(0, math.min(1, stable_idx / stable_count)), "stable"
    end
    if curr and total and total > 0 then
        return math.max(0, math.min(1, curr / total)), "normal"
    end
    return nil, nil
end

function ReadingGoal:_yearlyInitialBaseline(curr, stable_idx, mode, fraction)
    local position = mode == "stable" and tonumber(stable_idx) or tonumber(curr)
    if position and position <= 1 then return 0 end
    return fraction
end

function ReadingGoal:_reanchorYearlyBook(curr, total, stable_idx, stable_count)
    if not self:_yearlyActive() then return end
    local book_path = self.ui and self.ui.document and self.ui.document.file
    if not book_path then return end
    local fraction, mode = self:_yearlyFraction(curr, total, stable_idx, stable_count)
    if not fraction then return end
    local challenge = self.settings.yearly_challenge
    local state = challenge.books[book_path]
    if not state then
        local baseline = self:_yearlyInitialBaseline(curr, stable_idx, mode, fraction)
        challenge.books[book_path] = {
            baseline_fraction = baseline,
            max_fraction = baseline,
            mode = mode,
            completed = baseline > 0 and fraction >= 0.999,
        }
    else
        state.mode = mode
        state.max_fraction = math.max(tonumber(state.max_fraction) or fraction, fraction)
        state.baseline_fraction = tonumber(state.baseline_fraction) or fraction
    end
end

function ReadingGoal:_trackYearlyChallenge(curr, total, stable_idx, stable_count, book_path)
    if not self:_yearlyActive() or not book_path then return end
    local day = self:_ensureYearlyDay()
    if not day then return end
    local fraction, mode = self:_yearlyFraction(curr, total, stable_idx, stable_count)
    if not fraction then return end
    local challenge = self.settings.yearly_challenge
    local state = challenge.books[book_path]
    if not state then
        local baseline = self:_yearlyInitialBaseline(curr, stable_idx, mode, fraction)
        state = {
            baseline_fraction = baseline,
            max_fraction = baseline,
            mode = mode,
            completed = baseline > 0 and fraction >= 0.999,
        }
        challenge.books[book_path] = state
    end
    if state.mode ~= mode then
        state.mode = mode
        state.baseline_fraction = fraction
        state.max_fraction = fraction
        return
    end
    local previous_max = tonumber(state.max_fraction) or fraction
    if fraction > previous_max then
        local points = (fraction - previous_max) * 100
        state.max_fraction = fraction
        state.credited_points = (tonumber(state.credited_points) or 0) + points
        day.points = (tonumber(day.points) or 0) + points
        challenge.total_points = (tonumber(challenge.total_points) or 0) + points
    end
    if fraction >= 0.999 and not state.completed then
        state.completed = true
        challenge.books_finished = (tonumber(challenge.books_finished) or 0) + 1
    end
    if challenge.total_points >= challenge.target_books * 100 and challenge.active ~= false then
        self:_archiveYearlyDay(challenge, self:_today())
        challenge.active = false
        challenge.completed_at = self:_now()
        self:_archiveYearlySummary("reached")
        UIManager:show(InfoMessage:new{
            text = _("Yearly books goal reached!"),
            timeout = 5,
        })
    end
end

function ReadingGoal:_yearlyStatusText()
    if not self:_yearlyActive() then return nil end
    local day = self:_ensureYearlyDay()
    if not day then return nil end
    local read = round(tonumber(day.points) or 0, 1)
    local target = round(tonumber(day.target_points) or 0, 1)
    if read >= target then
        return string.format("✓ %.1f/%.1f%% yr", read, target)
    end
    return string.format("%.1f/%.1f%% yr", read, target)
end

function ReadingGoal:_setYearlyChallenge(target_books)
    target_books = tonumber(target_books)
    if not target_books or target_books <= 0 then return false end
    if self:_yearlyActive() then
        self:_archiveYearlyDay(self.settings.yearly_challenge, self:_today())
        self:_archiveYearlySummary("replaced")
    end
    local year = tonumber(os.date("%Y", self:_now()))
    self.settings.yearly_challenge = {
        goal_id = self:_nextGoalId("yearly"),
        target_books = math.max(1, math.floor(target_books + 0.5)),
        year = year,
        active = true,
        started_at = self:_now(),
        total_points = 0,
        books_finished = 0,
        books = {},
        daily_log = {},
        archived_days = {},
    }
    self:_ensureYearlyDay()
    local curr, total, _label, stable_idx, stable_count = self:_getPages()
    self:_reanchorYearlyBook(curr, total, stable_idx, stable_count)
    self:_ensureFooterEnabled()
    self:_persistSettings()
    self:update_status_bars()
    return true
end

function ReadingGoal:_stopYearlyChallenge(touchmenu_instance)
    if self:_yearlyActive() then
        self:_archiveYearlyDay(self.settings.yearly_challenge, self:_today())
        self:_archiveYearlySummary("stopped")
        self.settings.yearly_challenge.active = false
        self:_persistSettings()
        self:update_status_bars()
        UIManager:show(InfoMessage:new{ text = _("Yearly books goal stopped") })
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
end

function ReadingGoal:onPageUpdate(pageno)
    if not self:_hasAnyGoal() then return false end
    self:_maybeFireGoal(pageno)
    self:_scheduleProgressReconcile()
    return false
end

function ReadingGoal:onGotoPage(pageno)
    if not self:_hasAnyGoal() then return false end
    self:_maybeFireGoal(pageno)
    self:_scheduleProgressReconcile()
    return false
end

function ReadingGoal:onPosUpdate(_pos, pageno)
    if not self:_hasAnyGoal() then return false end
    self:_maybeFireGoal(pageno)
    self:_scheduleProgressReconcile()
    return false
end

function ReadingGoal:onUpdatePos()
    if not self:_hasAnyGoal() then return false end
    self:_scheduleProgressReconcile()
    return false
end

function ReadingGoal:addCheckboxes(widget)
    widget:addWidget(CheckButton:new{
        text = _("Show goal in alt status bar"),
        checked = self.settings.show_value_in_header,
        parent = widget,
        callback = function()
            self.settings.show_value_in_header = not self.settings.show_value_in_header or nil
            self:_persistSettings()
            if self.settings.show_value_in_header then self:addAdditionalHeaderContent()
            else self:removeAdditionalHeaderContent() end
        end,
    })
    widget:addWidget(CheckButton:new{
        text = _("Show goal in status bar"),
        checked = self.settings.show_value_in_footer,
        parent = widget,
        callback = function()
            self.settings.show_value_in_footer = not self.settings.show_value_in_footer or nil
            self:_persistSettings()
            if self.settings.show_value_in_footer then self:addAdditionalFooterContent()
            else self:removeAdditionalFooterContent() end
        end,
    })
end

function ReadingGoal:addToMainMenu(menu_items)
    menu_items.reading_goal = {
        sorting_hint = "tools",
        text = _("Reading goal"),
        checked_func = function()
            return self:goalActive() or self:_dailyWeeklyActive() or self:_yearlyActive() or self:_percentGoalActive()
        end,
        sub_item_table = {
            {
                text_func = function()
                    local pct = self:currentProgress()
                    local cur = (pct and pct > 0) and string.format(" (current: %d%%)", math.floor(pct + 0.5)) or ""
                    return _("Set percentage goal") .. cur
                end,
                keep_menu_open = true,
                callback = function(tmi) self:_showAbsoluteGoalDialog("percentage", tmi) end,
            },
            {
                text_func = function()
                    local curr = self:_getPages()
                    local cur = (curr and curr > 0) and string.format(" (current: %d)", curr) or ""
                    return _("Set page goal") .. cur
                end,
                keep_menu_open = true,
                callback = function(tmi) self:_showAbsoluteGoalDialog("page", tmi) end,
            },
            {
                text_func = function()
                    if self:_hasStablePages() then
                        local _c, _t, _sl, idx = self:_getPages()
                        local cur = idx and string.format(" (current: %d)", idx) or ""
                        return _("Set stable page goal") .. cur
                    else
                        return _("Set stable page goal (N/A)")
                    end
                end,
                enabled_func = function() return self:_hasStablePages() end,
                keep_menu_open = true,
                callback = function(tmi) self:_showAbsoluteGoalDialog("stable_page", tmi) end,
                separator = true,
            },
            {
                text = _("Read X% more"),
                keep_menu_open = true,
                callback = function(tmi) self:_showRelativeGoalDialog("percentage", tmi) end,
            },
            {
                text = _("Read X more pages"),
                keep_menu_open = true,
                callback = function(tmi) self:_showRelativeGoalDialog("page", tmi) end,
            },
            {
                text_func = function()
                    if self:_hasStablePages() then
                        return _("Read X more stable pages")
                    else
                        return _("Read X more stable pages (N/A)")
                    end
                end,
                enabled_func = function() return self:_hasStablePages() end,
                keep_menu_open = true,
                callback = function(tmi) self:_showRelativeGoalDialog("stable_page", tmi) end,
                separator = true,
            },
            {
                text = _("Stop goal"),
                keep_menu_open = true,
                enabled_func = function() return self:goalActive() end,
                callback = function(tmi) self:onStopGoal(tmi) end,
                separator = true,
            },
            {
                text_func = function()
                    -- Opening the menu refreshes statistics results older than a few seconds.
                    self:_refreshStatisticsProgress(true, 5)
                    local all = self:_getAllActiveDailyWeekly()
                    if #all > 0 then
                        local parts = {}
                        for _, dw in ipairs(all) do
                            local read = self:_getDailyWeeklyRead(dw)
                            table.insert(parts, string.format("%d/%d", read, dw.target_pages))
                        end
                        return T(_("Recurring goals (%1)"), table.concat(parts, ", "))
                    end
                    if self:_yearlyActive() then return _("Recurring goals (yearly active)") end
                    return _("Recurring goals")
                end,
                sub_item_table = {
                    {
                        text_func = function()
                            if self.book_daily
                                and self.book_daily.target_pages
                                and self.book_daily.target_pages > 0
                            then
                                local read = self:_getDailyWeeklyRead(self.book_daily)
                                return T(_("Set daily goal (this book) (%1/%2)"), read, self.book_daily.target_pages)
                            end
                            return _("Set daily goal (this book)")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showSetDailyWeeklyDialog("book", "daily", tmi) end,
                    },
                    {
                        text_func = function()
                            if self.book_weekly
                                and self.book_weekly.target_pages
                                and self.book_weekly.target_pages > 0
                            then
                                local read = self:_getDailyWeeklyRead(self.book_weekly)
                                return T(_("Set weekly goal (this book) (%1/%2)"), read, self.book_weekly.target_pages)
                            end
                            return _("Set weekly goal (this book)")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showSetDailyWeeklyDialog("book", "weekly", tmi) end,
                    },
                    {
                        text_func = function()
                            if self:_percentGoalActive() then
                                local state = self:_percentGoalState()
                                if state then
                                    return T(_("Set daily % goal (this book) (%1/%2%)"),
                                        string.format("%.1f", state.read), string.format("%.1f", state.target))
                                end
                            end
                            return _("Set daily % goal (this book)")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showPercentGoalDialog(tmi) end,
                        separator = true,
                    },
                    {
                        text_func = function()
                            local gd = self.settings.global_daily
                            if gd and gd.target_pages and gd.target_pages > 0 then
                                local read = self:_getDailyWeeklyRead(gd)
                                return T(_("Set daily goal (all books) (%1/%2)"), read, gd.target_pages)
                            end
                            return _("Set daily goal (all books)")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showSetDailyWeeklyDialog("global", "daily", tmi) end,
                    },
                    {
                        text_func = function()
                            local gw = self.settings.global_weekly
                            if gw and gw.target_pages and gw.target_pages > 0 then
                                local read = self:_getDailyWeeklyRead(gw)
                                return T(_("Set weekly goal (all books) (%1/%2)"), read, gw.target_pages)
                            end
                            return _("Set weekly goal (all books)")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showSetDailyWeeklyDialog("global", "weekly", tmi) end,
                        separator = true,
                    },
                    {
                        text_func = function()
                            if self:_progressSource() == PROGRESS_SOURCE_STATISTICS then
                                return _("Progress tracking source: reading statistics")
                            end
                            return _("Progress tracking source: page turns")
                        end,
                        sub_item_table_func = function() return self:_progressSourceMenu() end,
                        separator = true,
                    },
                    {
                        text = _("View progress and history"),
                        keep_menu_open = true,
                        callback = function() self:_showDailyWeeklyProgress() end,
                    },
                    {
                        text_func = function()
                            local challenge = self:_normalizeYearlyChallenge()
                            if challenge and challenge.active ~= false then
                                local day = self:_ensureYearlyDay()
                                local current = round((challenge.total_points or 0) / 100, 2)
                                local daily = day and round(day.target_points or 0, 1) or 0
                                return T(_("Set yearly books goal (%1/%2 books · %3% today)"),
                                    current, challenge.target_books, daily)
                            end
                            return _("Set yearly books goal")
                        end,
                        keep_menu_open = true,
                        callback = function(tmi) self:_showYearlyChallengeDialog(tmi) end,
                        separator = true,
                    },
                    {
                        text = _("Stop yearly books goal"),
                        keep_menu_open = true,
                        enabled_func = function() return self:_yearlyActive() end,
                        callback = function(tmi) self:_stopYearlyChallenge(tmi) end,
                    },
                    {
                        text = _("Stop daily % goal (this book)"),
                        keep_menu_open = true,
                        enabled_func = function() return self:_percentGoalActive() end,
                        callback = function(tmi) self:_stopPercentGoal(tmi) end,
                    },
                    {
                        text = _("Stop daily/weekly goals"),
                        keep_menu_open = true,
                        enabled_func = function() return self:_dailyWeeklyActive() end,
                        callback = function(tmi) self:_stopDailyWeekly(tmi) end,
                    },
                },
            },
        },
    }
end

function ReadingGoal:_showAbsoluteGoalDialog(goal_type, touchmenu_instance)
    local title, hint
    if goal_type == "percentage" then
        title = _("Set percentage goal (0-100)")
        hint = _("Enter target percentage")
    elseif goal_type == "stable_page" then
        title = _("Set stable page goal")
        local _c, _t, _sl, _si, count = self:_getPages()
        hint = count and T(_("Enter target stable page (1-%1)"), count) or _("Enter target stable page")
    else
        title = _("Set page goal")
        local _c, total = self:_getPages()
        hint = total and T(_("Enter target page (1-%1)"), total) or _("Enter target page")
    end

    local reminder_enabled = false
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = "",
        input_hint = hint,
        input_type = "number",
        buttons = { { { text = _("Cancel") }, { text = _("Set") } } },
    }

    dlg.buttons[1][1].callback = function() UIManager:close(dlg) end
    dlg.buttons[1][2].callback = function()
        local value = tonumber(dlg:getInputText())
        if not value or value <= 0 then
            UIManager:close(dlg)
            return
        end

        local already_past = false
        if goal_type == "percentage" then
            local currPct = self:currentProgress() or 0
            if value <= currPct then already_past = true end
        elseif goal_type == "stable_page" then
            local _c, _t, _sl, idx = self:_getPages()
            if idx and value <= idx then already_past = true end
        else
            local curr = self:_getPages()
            if curr and value <= curr then already_past = true end
        end

        if already_past then
            UIManager:show(InfoMessage:new{ text = _("You are already past that goal") })
            UIManager:close(dlg)
            return
        end

        UIManager:close(dlg)

        if reminder_enabled then
            self:_showReminderIntervalDialog(value, goal_type, touchmenu_instance)
        else
            self:setGoal(value, goal_type)
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end
    end

    self:addCheckboxes(dlg)

    dlg:addWidget(CheckButton:new{
        text = _("Enable progress reminders"),
        checked = false,
        parent = dlg,
        callback = function()
            reminder_enabled = not reminder_enabled
        end,
    })

    UIManager:show(dlg)
    return true
end

function ReadingGoal:_showReminderIntervalDialog(goal_value, goal_type, touchmenu_instance)
    local title
    if goal_type == "page" then
        title = _("Remind every X pages into goal")
    else
        title = _("Remind every X% of goal progress")
    end

    local dlg
    dlg = InputDialog:new{
        title = title,
        input = "25",
        input_hint = goal_type == "page" and _("e.g. 50 pages") or _("e.g. 25%"),
        input_type = "number",
        buttons = { { { text = _("Skip") }, { text = _("Set") } } },
    }

    dlg.buttons[1][1].callback = function()
        UIManager:close(dlg)
        self:setGoal(goal_value, goal_type)
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end

    dlg.buttons[1][2].callback = function()
        local interval = tonumber(dlg:getInputText())
        UIManager:close(dlg)
        if interval and interval > 0 then
            self:setGoalWithReminder(goal_value, goal_type, interval)
        else
            self:setGoal(goal_value, goal_type)
        end
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end

    UIManager:show(dlg)
end

function ReadingGoal:_showRelativeGoalDialog(goal_type, touchmenu_instance)
    local title, hint
    if goal_type == "percentage" then
        title = _("Read X% more")
        hint = _("e.g. 10 to read 10% more")
    elseif goal_type == "stable_page" then
        title = _("Read X more stable pages")
        hint = _("e.g. 50 to read 50 more stable pages")
    else
        title = _("Read X more pages")
        hint = _("e.g. 100 to read 100 more pages")
    end

    local reminder_enabled = false
    local dlg
    dlg = InputDialog:new{
        title = title,
        input = "",
        input_hint = hint,
        input_type = "number",
        buttons = { { { text = _("Cancel") }, { text = _("Set") } } },
    }

    dlg.buttons[1][1].callback = function() UIManager:close(dlg) end
    dlg.buttons[1][2].callback = function()
        local amount = tonumber(dlg:getInputText())
        if not amount or amount <= 0 then
            UIManager:close(dlg)
            return
        end

        local target
        if goal_type == "percentage" then
            local currPct = self:currentProgress() or 0
            target = currPct + amount
            if target > 100 then target = 100 end
        elseif goal_type == "stable_page" then
            local _c, _t, _sl, idx = self:_getPages()
            if not idx then
                UIManager:show(InfoMessage:new{ text = _("Cannot determine current stable page") })
                UIManager:close(dlg)
                return
            end
            target = idx + amount
        else
            local curr = self:_getPages()
            if not curr then
                UIManager:show(InfoMessage:new{ text = _("Cannot determine current page") })
                UIManager:close(dlg)
                return
            end
            target = curr + amount
        end

        UIManager:close(dlg)

        if reminder_enabled then
            self:_showReminderIntervalDialog(target, goal_type, touchmenu_instance)
        else
            self:setGoal(target, goal_type)
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end
    end

    self:addCheckboxes(dlg)
    dlg:addWidget(CheckButton:new{
        text = _("Enable progress reminders"),
        checked = false,
        parent = dlg,
        callback = function()
            reminder_enabled = not reminder_enabled
        end,
    })

    UIManager:show(dlg)
    return true
end

function ReadingGoal:onShowGoal()
    self:_showAbsoluteGoalDialog("percentage", nil)
    return true
end

function ReadingGoal:onStopGoal(touchmenu_instance)
    if self:goalActive() then
        self:_recordPositionGoal("stopped")
        self.last_goal_percentage = 0
        self:unscheduleGoal()
        if touchmenu_instance then
            touchmenu_instance:updateItems()
        else
            UIManager:show(InfoMessage:new{ text = _("Goal stopped") })
        end
    end
    return true
end

ReadingGoal.goal_callback = function(self)
    if not self:goalActive() then return end
    local repeat_percentage = self.last_goal_percentage
    self:_recordPositionGoal("reached")
    local tip_text = _("Goal reached!")
    if repeat_percentage > 0 then
        local box
        box = ConfirmBox:new{
            text = tip_text,
            ok_text = _("Repeat"),
            ok_callback = function()
                UIManager:close(box)
                self:setGoal(repeat_percentage, "percentage")
            end,
            cancel_text = _("Done"),
            cancel_callback = function()
                self.last_goal_percentage = 0
                self:_persistGoalToDoc()
            end,
        }
        UIManager:show(box)
    else
        UIManager:show(InfoMessage:new{ text = tip_text })
    end
    self:unscheduleGoal()
end

function ReadingGoal:_getPeriodicGoal(scope, period)
    if scope == "book" then
        if period == "weekly" then return self.book_weekly end
        return self.book_daily
    end
    if period == "weekly" then return self.settings.global_weekly end
    return self.settings.global_daily
end

function ReadingGoal:_assignPeriodicGoal(scope, period, value)
    if scope == "book" then
        if period == "weekly" then self.book_weekly = value
        else self.book_daily = value end
    else
        if period == "weekly" then self.settings.global_weekly = value
        else self.settings.global_daily = value end
    end
end

function ReadingGoal:_setPeriodicGoal(scope, period, target, page_mode)
    target = tonumber(target)
    if not target or target <= 0 then return false end
    target = math.max(1, math.floor(target + 0.5))
    page_mode = page_mode == "stable" and "stable" or "normal"
    if page_mode == "stable" and not self:_hasStablePages() then return false end

    local previous = self:_getPeriodicGoal(scope, period)
    if previous then
        self:_normalizePeriodicGoal(previous, scope, period)
        self:_archivePeriodicPeriod(previous, self:_periodKey(previous), "replaced")
    end

    local curr, _total, _label, stable_idx = self:_getPages()
    local position = curr
    if page_mode == "stable" then position = stable_idx end
    local dw = {
        goal_id = self:_nextGoalId(scope .. "-" .. period),
        scope = scope,
        mode = period,
        page_mode = page_mode,
        target_pages = target,
        start_date = self:_today(),
        deficit = 0,
        log = {},
        archived_periods = {},
    }
    dw.log[self:_periodKey(dw)] = {
        pages_read = 0,
        carry_in = 0,
        effective_target = target,
    }

    local book_path = self.ui and self.ui.document and self.ui.document.file
    if scope == "book" then
        dw.book_path = book_path
        dw.book_name = basename(book_path)
        dw.last_known_page = position
    else
        dw.last_known_pages = {}
        if book_path and position then dw.last_known_pages[book_path] = position end
    end

    self:_assignPeriodicGoal(scope, period, dw)
    self:_persistDailyWeeklyToDoc()
    self:_persistSettings()
    self:_ensureFooterEnabled()
    self:_scheduleStatisticsRefresh()
    self:update_status_bars()
    return true
end

function ReadingGoal:_showSetDailyWeeklyDialog(scope, period, touchmenu_instance)
    local title
    if scope == "book" then
        title = period == "weekly"
            and _("Set weekly page goal (this book)")
            or _("Set daily page goal (this book)")
    else
        title = period == "weekly"
            and _("Set weekly page goal (all books)")
            or _("Set daily page goal (all books)")
    end

    local hint = period == "weekly"
        and _("Pages per week (e.g. 210)")
        or _("Pages per day (e.g. 30)")

    local current = self:_getPeriodicGoal(scope, period)
    local use_stable = current and current.page_mode == "stable" or false
    local dlg
    dlg = InputDialog:new{
        title = title,
        description = _("Daily and weekly goals can run at the same time.") .. " "
            .. _("Choose stable pages when you want reflow/font changes to keep the count consistent."),
        input = current and tostring(current.target_pages or "") or "",
        input_hint = hint,
        input_type = "number",
        buttons = { { { text = _("Cancel") }, { text = _("Set") } } },
    }

    dlg.buttons[1][1].callback = function() UIManager:close(dlg) end
    dlg.buttons[1][2].callback = function()
        local target = tonumber(dlg:getInputText())
        UIManager:close(dlg)
        if not target or target <= 0 then return end
        local page_mode = use_stable and "stable" or "normal"
        if not self:_setPeriodicGoal(scope, period, target, page_mode) then return end
        local period_label = period == "weekly" and _("week") or _("day")
        local unit = page_mode == "stable" and _("stable pages") or _("pages")
        UIManager:show(InfoMessage:new{
            text = T(_("Goal set: %1 %2 per %3"), target, unit, period_label),
            timeout = 5,
        })
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end

    if self:_hasStablePages() then
        dlg:addWidget(CheckButton:new{
            text = _("Use stable page numbers"),
            checked = use_stable,
            parent = dlg,
            callback = function() use_stable = not use_stable end,
        })
    end

    UIManager:show(dlg)
end

function ReadingGoal:_showYearlyChallengeDialog(touchmenu_instance)
    local challenge = self:_normalizeYearlyChallenge()
    local dlg
    dlg = InputDialog:new{
        title = _("Set yearly books goal"),
        description = _("Enter how many book-equivalents you want to read by the end of this year.") .. " "
            .. _("The remaining total becomes a fresh daily percentage target, combining every book read that day."),
        input = challenge and tostring(challenge.target_books or "") or "",
        input_hint = _("Books to read by year end (e.g. 23)"),
        input_type = "number",
        buttons = { { { text = _("Cancel") }, { text = _("Set") } } },
    }
    dlg.buttons[1][1].callback = function() UIManager:close(dlg) end
    dlg.buttons[1][2].callback = function()
        local target = tonumber(dlg:getInputText())
        UIManager:close(dlg)
        if not target or target <= 0 then return end
        self:_setYearlyChallenge(target)
        local day = self:_ensureYearlyDay()
        UIManager:show(InfoMessage:new{
            text = T(_("Yearly goal set: %1 books · today's target: %2%"),
                math.floor(target + 0.5), round(day and day.target_points or 0, 1)),
            timeout = 6,
        })
        if touchmenu_instance then touchmenu_instance:updateItems() end
    end
    UIManager:show(dlg)
end

function ReadingGoal:_appendProgressLines(lines, dw, header)
    if not dw or not dw.target_pages or dw.target_pages <= 0 then return end
    local read = self:_getDailyWeeklyRead(dw)
    local period = self:_ensurePeriodicPeriod(dw)
    local deficit = period and (period.carry_in or 0) or 0
    local effective = self:_effectivePeriodicTarget(dw)
    local remaining = math.max(0, effective - read)
    local period_label = dw.mode == "weekly" and _("Weekly") or _("Daily")
    local unit = dw.page_mode == "stable" and _("stable pages") or _("pages")

    table.insert(lines, header)
    table.insert(lines, T(_("%1 goal: %2 %3"), period_label, dw.target_pages, unit))
    table.insert(lines, T(_("Read: %1/%2 %3"), read, effective, unit))
    if self:_goalSource(dw) == PROGRESS_SOURCE_STATISTICS then
        local seconds = period and tonumber(period.time_read)
        if seconds and seconds > 0 then
            table.insert(lines, T(_("Source: reading statistics · %1 min read"), math.floor(seconds / 60 + 0.5)))
        else
            table.insert(lines, _("Source: reading statistics"))
        end
    elseif self:_progressSource() == PROGRESS_SOURCE_STATISTICS then
        table.insert(lines, _("Source: page turns (stable pages are not in reading statistics)"))
    end
    if deficit > 0 then
        table.insert(lines, T(_("Carry-over: +%1 %2"), deficit, unit))
        table.insert(lines, T(_("Effective target: %1 %2 (%3 remaining)"), effective, unit, remaining))
    else
        table.insert(lines, T(_("Remaining: %1 %2"), remaining, unit))
    end
    table.insert(lines, "")
end

function ReadingGoal:_appendYearlyProgress(lines)
    local challenge = self:_normalizeYearlyChallenge()
    if not challenge then return end
    local day = self:_ensureYearlyDay()
    table.insert(lines, _("── Yearly books goal ──"))
    table.insert(lines, T(_("Year: %1 · target: %2 books"), challenge.year, challenge.target_books))
    table.insert(lines, T(_("Book-equivalent progress: %1/%2"),
        round((challenge.total_points or 0) / 100, 2), challenge.target_books))
    table.insert(lines, T(_("Books completed while tracking: %1"), challenge.books_finished or 0))
    if day then
        table.insert(lines, T(_("Today: %1/%2%"),
            round(day.points or 0, 1), round(day.target_points or 0, 1)))
    end
    table.insert(lines, "")
end

function ReadingGoal:_historyLine(entry)
    local status_names = {
        reached = _("reached"), missed = _("missed"), stopped = _("stopped"),
        replaced = _("replaced"), expired = _("expired"), finished = _("finished"),
    }
    local status = status_names[entry.status] or tostring(entry.status or "")
    if entry.kind == "periodic" then
        local scope = entry.scope == "global" and _("all books") or _("this book")
        local period = entry.mode == "weekly" and _("weekly") or _("daily")
        local unit = entry.page_mode == "stable" and _("stable pages") or _("pages")
        local line = T(_("%1 · %2 %3 · %4/%5 %6 · %7"),
            entry.date or "", scope, period, entry.read or 0,
            entry.effective_target or entry.target or 0, unit, status)
        if entry.source == PROGRESS_SOURCE_STATISTICS then line = line .. " · " .. _("stats") end
        return line
    elseif entry.kind == "percent" then
        local line = T(_("%1 · this book daily % · %2/%3% · %4"),
            entry.date or "", entry.read or 0, entry.target or 0, status)
        if entry.source == PROGRESS_SOURCE_STATISTICS then line = line .. " · " .. _("stats") end
        return line
    elseif entry.kind == "percent-goal" then
        return T(_("%1 · %2 · daily % goal · %3% covered · %4"),
            entry.date or "", entry.book or _("book"), entry.covered or 0, status)
    elseif entry.kind == "yearly-day" then
        return T(_("%1 · yearly pace · %2/%3% · %4"),
            entry.date or "", entry.read or 0, entry.target or 0, status)
    elseif entry.kind == "yearly" then
        return T(_("%1 · yearly goal · %2/%3 books · %4"),
            entry.date or "", entry.read or 0, entry.target_books or 0, status)
    elseif entry.kind == "position" then
        return T(_("%1 · %2 · %3 · %4"),
            entry.date or "", entry.book or _("book"), entry.target or "", status)
    end
end

function ReadingGoal:_appendHistory(lines)
    local history = self:_historyEntries()
    if #history == 0 then return end
    table.insert(lines, _("── Recent goal history ──"))
    local first = math.max(1, #history - 39)
    for index = #history, first, -1 do
        local line = self:_historyLine(history[index])
        if line then table.insert(lines, line) end
    end
    table.insert(lines, "")
end

function ReadingGoal:_showDailyWeeklyProgress()
    local lines = {}

    if self:_hasStatisticsGoals() and self.statistics_provider then
        self.statistics_provider:invalidate(5)
    end
    self:_rollAllPeriods()
    self:_ensureYearlyDay()

    if self:_hasStatisticsGoals() then
        -- Read goals first so the status reflects this refresh.
        for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do self:_getDailyWeeklyRead(dw) end
        table.insert(lines, _("── Reading statistics ──"))
        table.insert(lines, self:_statisticsStatusText())
        table.insert(lines, _("Pages from other devices appear after their statistics are synchronized."))
        table.insert(lines, "")
    end

    self:_appendProgressLines(lines, self.book_daily, _("── This book (daily) ──"))
    self:_appendProgressLines(lines, self.book_weekly, _("── This book (weekly) ──"))
    self:_appendProgressLines(lines, self.settings.global_daily, _("── All books (daily) ──"))
    self:_appendProgressLines(lines, self.settings.global_weekly, _("── All books (weekly) ──"))
    self:_appendPercentProgress(lines)
    self:_appendYearlyProgress(lines)
    self:_appendHistory(lines)

    if #lines == 0 then
        table.insert(lines, _("No goal or goal history yet."))
    end

    UIManager:show(TextViewer:new{
        title = _("Reading goal progress"),
        text = table.concat(lines, "\n"),
    })
end

function ReadingGoal:_stopDailyWeekly(touchmenu_instance)
    for _, dw in ipairs(self:_getAllActiveDailyWeekly()) do
        self:_archivePeriodicPeriod(dw, self:_periodKey(dw), "stopped")
    end
    self.book_daily = nil
    self.book_weekly = nil
    self.settings.global_daily = nil
    self.settings.global_weekly = nil
    self:_persistDailyWeeklyToDoc()
    self:_persistSettings()
    self:update_status_bars()
    UIManager:show(InfoMessage:new{ text = _("Daily/weekly goals stopped") })
    if touchmenu_instance then touchmenu_instance:updateItems() end
end

return ReadingGoal
