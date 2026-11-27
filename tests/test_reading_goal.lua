local root = arg[1] or "."
package.path = root .. "/?.lua;" .. package.path

local function stub(name, value)
    package.preload[name] = function() return value end
end

local shown = {}
local next_ticks = {}
local scheduled = {}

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
stub("ui/event", {
    new = function(_, name, ...) return { name = name, args = { ... } } end,
})
stub("ui/uimanager", {
    show = function(_, widget) shown[#shown + 1] = widget end,
    close = function() end,
    broadcastEvent = function() end,
    scheduleIn = function(_, _seconds, callback, owner)
        scheduled[#scheduled + 1] = { callback = callback, owner = owner }
    end,
    unschedule = function() end,
    nextTick = function(_, callback) next_ticks[#next_ticks + 1] = callback end,
})
stub("ui/widget/container/widgetcontainer", {
    extend = function(_, value) return value end,
})
stub("gettext", function(value) return value end)
stub("ffi/util", {
    template = function(value, ...)
        local values = { ... }
        return (value:gsub("%%(%d+)", function(index)
            return tostring(values[tonumber(index)] or "")
        end))
    end,
})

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

local failures = 0
local assertions = 0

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

local function near(name, actual, expected, tolerance)
    assertions = assertions + 1
    if math.abs(actual - expected) > tolerance then
        fail(string.format("%s: got %.6f, expected %.6f", name, actual, expected))
    end
end

local function truthy(name, value)
    assertions = assertions + 1
    if not value then fail(name .. ": expected a truthy value") end
end

local function contains(name, value, fragment)
    assertions = assertions + 1
    if not value or not value:find(fragment, 1, true) then
        fail(string.format("%s: %q does not contain %q", name, tostring(value), fragment))
    end
end

local function flushNextTicks()
    local pending = next_ticks
    next_ticks = {}
    for _, callback in ipairs(pending) do callback() end
end

local function timestamp(year, month, day)
    return os.time({ year = year, month = month, day = day, hour = 12, min = 0, sec = 0 })
end

local function resetEnvironment()
    setting_store = {}
    shown = {}
    next_ticks = {}
    scheduled = {}
end

local function makeInstance(options)
    options = options or {}
    local state = {
        current = options.current or 10,
        total = options.total or 100,
        stable = options.stable or 10,
        stable_count = options.stable_count or 100,
        file = options.file or "/books/first.epub",
        stable_enabled = options.stable_enabled ~= false,
    }
    local doc_store = options.doc_store or {}
    local doc_settings = {
        readSetting = function(_, key) return doc_store[key] end,
        saveSetting = function(_, key, value) doc_store[key] = value end,
        delSetting = function(_, key) doc_store[key] = nil end,
    }
    local footer = {
        settings = { item_prefix = "letters" },
        addAdditionalFooterContent = function() end,
        removeAdditionalFooterContent = function() end,
    }
    local instance = setmetatable({
        ui = {
            getCurrentPage = function() return state.current end,
            document = {
                file = state.file,
                getCurrentPage = function() return state.current end,
                getPageCount = function() return state.total end,
            },
            pagemap = {
                wantsPageLabels = function() return state.stable_enabled end,
                getCurrentPageLabel = function()
                    return tostring(state.stable), state.stable, state.stable_count
                end,
            },
            doc_settings = doc_settings,
            view = { footer = footer },
            crelistener = {
                addAdditionalHeaderContent = function() end,
                removeAdditionalHeaderContent = function() end,
            },
            menu = { registerToMainMenu = function() end },
        },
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
    }, { __index = ReadingGoal })
    instance:init()
    if options.now then instance._now = function() return options.now.value end end
    return instance, state, doc_store
end

local function testConcurrentDailyWeeklyUsesEventPage()
    resetEnvironment()
    local goal, state = makeInstance({ current = 10 })
    truthy("daily set", goal:_setPeriodicGoal("book", "daily", 10, "normal"))
    truthy("weekly set", goal:_setPeriodicGoal("book", "weekly", 70, "normal"))
    equal("daily survives weekly creation", goal.book_daily.target_pages, 10)
    equal("weekly survives daily creation", goal.book_weekly.target_pages, 70)
    equal("daily keeps its period", goal.book_daily.mode, "daily")
    equal("weekly keeps its period", goal.book_weekly.mode, "weekly")
    equal("page event is not consumed", goal:onPageUpdate(15), false)
    equal("daily event delta", goal:_getDailyWeeklyRead(goal.book_daily), 5)
    equal("weekly event delta", goal:_getDailyWeeklyRead(goal.book_weekly), 5)
    contains("both goals in status daily", goal:_statusBarText(), "5/10pg")
    contains("both goals in status weekly", goal:_statusBarText(), "5/70pg")
    state.current = 15
    flushNextTicks()
    equal("reconcile does not double count", goal:_getDailyWeeklyRead(goal.book_daily), 5)
end

local function testStablePageTracking()
    resetEnvironment()
    local goal, state = makeInstance({ current = 100, total = 1000, stable = 20, stable_count = 200 })
    truthy("stable daily set", goal:_setPeriodicGoal("book", "daily", 12, "stable"))
    state.current = 101
    goal:onPageUpdate(101)
    equal("normal page does not inflate stable goal", goal:_getDailyWeeklyRead(goal.book_daily), 0)
    state.stable = 21
    flushNextTicks()
    equal("stable page reconcile counts", goal:_getDailyWeeklyRead(goal.book_daily), 1)
    equal("stable mode stored", goal.book_daily.page_mode, "stable")
end

local function testGlobalGoalAcrossBooksAndPersistence()
    resetEnvironment()
    local goal, state = makeInstance({ current = 10 })
    truthy("global daily set", goal:_setPeriodicGoal("global", "daily", 20, "normal"))
    goal:onPageUpdate(15)
    state.current = 15
    state.file = "/books/second.epub"
    goal.ui.document.file = state.file
    state.current = 50
    goal:_reanchorTracking()
    goal:onPageUpdate(57)
    state.current = 57
    equal("global sum across books", goal:_getDailyWeeklyRead(goal.settings.global_daily), 12)
    truthy("global settings saved", setting_store.reading_goal_settings.global_daily)
    local second = makeInstance({ current = 3, file = "/books/third.epub" })
    equal("global goal restored", second.settings.global_daily.target_pages, 20)
end

local function testRolloverCarryAndHistory()
    resetEnvironment()
    local now = { value = timestamp(2026, 1, 5) }
    local goal, state = makeInstance({ current = 10, now = now })
    goal:_setPeriodicGoal("book", "daily", 10, "normal")
    goal:onPageUpdate(14)
    state.current = 14
    now.value = timestamp(2026, 1, 6)
    equal("first carry target", goal:_effectivePeriodicTarget(goal.book_daily), 16)
    goal:onPageUpdate(30)
    state.current = 30
    equal("carried target can be reached", goal:_getDailyWeeklyRead(goal.book_daily), 16)
    now.value = timestamp(2026, 1, 7)
    equal("carry clears after catch-up", goal:_effectivePeriodicTarget(goal.book_daily), 10)
    local history = goal:_historyEntries()
    equal("two archived daily periods", #history, 2)
    equal("missed period archived", history[1].status, "missed")
    equal("caught-up period archived", history[2].status, "reached")
end

local function testYearlyDynamicMultiBookProgress()
    resetEnvironment()
    local now = { value = timestamp(2026, 8, 20) }
    local goal, state = makeInstance({ current = 10, total = 100, stable = 10, stable_count = 100, now = now })
    goal:_setYearlyChallenge(2)
    local first_target = goal.settings.yearly_challenge.daily_log["2026-08-20"].target_points
    state.current = 20
    state.stable = 20
    goal:onPageUpdate(20)
    state.file = "/books/second.epub"
    goal.ui.document.file = state.file
    state.current = 30
    state.total = 200
    state.stable = 30
    state.stable_count = 200
    goal:_reanchorTracking()
    state.current = 50
    state.stable = 50
    goal:onPageUpdate(50)
    near("progress combines books", goal.settings.yearly_challenge.total_points, 20, 0.001)
    near("today combines books", goal.settings.yearly_challenge.daily_log["2026-08-20"].points, 20, 0.001)
    now.value = timestamp(2026, 8, 21)
    local next_day = goal:_ensureYearlyDay()
    truthy("next day target exists", next_day)
    near("next day recalculates remaining pace", next_day.target_points,
        180 / goal:_daysRemainingInYear(2026), 0.001)
    truthy("daily target changed dynamically", math.abs(first_target - next_day.target_points) > 0.001)
    equal("yearly day entered history", goal:_historyEntries()[1].kind, "yearly-day")
end

local function testLegacyMigrationAndReplacementHistory()
    resetEnvironment()
    local old_data = {
        reading_goal = {
            daily_weekly = {
                mode = "daily",
                target_pages = 8,
                last_known_page = 10,
                tracking = { ["2026-01-05"] = { start_page = 10, end_page = 13 } },
            },
        },
    }
    local now = { value = timestamp(2026, 1, 5) }
    local goal = makeInstance({ current = 13, doc_store = old_data, now = now })
    goal:onReaderReady()
    truthy("legacy goal migrated", goal.book_daily)
    equal("legacy target kept", goal.book_daily.target_pages, 8)
    equal("legacy period converted", goal.book_daily.log["2026-01-05"].pages_read, 3)
    goal:_setPeriodicGoal("book", "daily", 12, "normal")
    equal("replacement target set", goal.book_daily.target_pages, 12)
    equal("replacement archived", goal:_historyEntries()[1].status, "replaced")
end

local function testSparseSlotsAndNoDoubleCounting()
    resetEnvironment()
    local goal, state = makeInstance({ current = 10 })
    goal:_setPeriodicGoal("book", "weekly", 70, "normal")
    equal("weekly-only slot is active", #goal:_getAllActiveDailyWeekly(), 1)
    goal:onPageUpdate(15)
    state.current = 15
    goal:onPageUpdate(12)
    state.current = 12
    goal:onPageUpdate(15)
    state.current = 15
    equal("backtracking does not count twice", goal:_getDailyWeeklyRead(goal.book_weekly), 5)
    goal:onPageUpdate(16)
    equal("new forward page resumes counting", goal:_getDailyWeeklyRead(goal.book_weekly), 6)

    resetEnvironment()
    local global = makeInstance({ current = 40 })
    global:_setPeriodicGoal("global", "weekly", 70, "normal")
    equal("global-weekly-only slot is active", #global:_getAllActiveDailyWeekly(), 1)
    global:onPageUpdate(44)
    equal("global-weekly-only slot counts", global:_getDailyWeeklyRead(global.settings.global_weekly), 4)
end

local function testPositionAndRecurringGoalsCoexist()
    resetEnvironment()
    local goal = makeInstance({ current = 10, total = 100 })
    goal:_setPeriodicGoal("book", "daily", 10, "normal")
    goal:setGoal(50, "percentage")
    local status = goal:_statusBarText()
    contains("position goal remains visible", status, "40% left")
    contains("recurring goal remains visible", status, "0/10pg")
end

local function testStoppingAndUnavailableStableMode()
    resetEnvironment()
    local goal = makeInstance({ current = 10, stable_enabled = false })
    equal("stable recurring goal rejected without page map",
        goal:_setPeriodicGoal("book", "daily", 10, "stable"), false)
    goal:_setPeriodicGoal("book", "daily", 10, "normal")
    goal:_setPeriodicGoal("book", "weekly", 70, "normal")
    goal:_setYearlyChallenge(3)
    equal("two recurring goals active before stop", #goal:_getAllActiveDailyWeekly(), 2)
    goal:_stopDailyWeekly()
    equal("daily goal stopped", goal.book_daily, nil)
    equal("weekly goal stopped", goal.book_weekly, nil)
    truthy("yearly goal survives recurring stop", goal:_yearlyActive())
    local history = goal:_historyEntries()
    equal("both stopped goals archived", #history, 2)
    equal("first stopped history status", history[1] and history[1].status, "stopped")
    equal("second stopped history status", history[2] and history[2].status, "stopped")
end

local function testYearlyGoalCountsAWholeNewBook()
    resetEnvironment()
    local now = { value = timestamp(2026, 2, 1) }
    local goal, state = makeInstance({ current = 1, total = 100, stable = 1, stable_count = 100, now = now })
    goal:_setYearlyChallenge(1)
    state.current = 100
    state.stable = 100
    goal:onPageUpdate(100)
    near("new book contributes full equivalent", goal.settings.yearly_challenge.total_points, 100, 0.001)
    equal("new book completion counted", goal.settings.yearly_challenge.books_finished, 1)
    equal("yearly goal completes", goal.settings.yearly_challenge.active, false)
    local history = goal:_historyEntries()
    equal("completion archives current day", history[1].kind, "yearly-day")
    equal("completion archives yearly result", history[2].kind, "yearly")
    equal("yearly result reached", history[2].status, "reached")
end

testConcurrentDailyWeeklyUsesEventPage()
testStablePageTracking()
testGlobalGoalAcrossBooksAndPersistence()
testRolloverCarryAndHistory()
testYearlyDynamicMultiBookProgress()
testLegacyMigrationAndReplacementHistory()
testSparseSlotsAndNoDoubleCounting()
testPositionAndRecurringGoalsCoexist()
testStoppingAndUnavailableStableMode()
testYearlyGoalCountsAWholeNewBook()

if failures > 0 then
    io.stderr:write(string.format("%d/%d assertions failed\n", failures, assertions))
    os.exit(1)
end

print(string.format("PASS  %d assertions", assertions))
