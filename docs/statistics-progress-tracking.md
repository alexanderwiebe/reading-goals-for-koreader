# Statistics-backed progress tracking: design notes

This records the decisions behind the "KOReader reading statistics" progress source, what was found while investigating KOReader's Statistics plugin (schema 20221111), and the known limits.

## Architecture

```
ReadingGoal (main.lua): goal engine
    owns goals, periods, carry-over, completion, notifications, history, status bar
    |
    +-- PageTurnProvider       readinggoal/pageturnprovider.lua
    |       original forward-movement counting, moved here unchanged
    |
    +-- StatisticsProvider     readinggoal/statisticsprovider.lua
            +-- StatsDB        readinggoal/statsdb.lua      read-only SQLite access, schema check, queries
            +-- PeriodClock    readinggoal/periodclock.lua  day/week keys and [start, end) windows
            +-- book identity resolver, result cache, unflushed-page overlay
```

Both providers expose `getProgress(goal, period, window)`, `onPosition(goal, period, position, book_path)`, `invalidate()`, and `getStatus()`. `getProgress` returns a normalized object:

```lua
{ ok = true, pages_read = 49, time_read = 1470, period_start = ..., period_end = ...,
  source = "statistics", observed_at = ..., stale = nil }
```

The engine copies `pages_read` into the period's `pages_read` (the observed pages). Carry-in, effective target, and completion are still computed by the engine, so history, carry-over, and notifications behave exactly as before. `_goalProgressState(dw)` exposes the split as `observed_pages`, `target_pages`, `carry_in`, `effective_target`, `completed`.

## Decisions

### One authoritative source per goal

`_goalSource(dw)` decides the source for each goal. Page positions are always handed to that goal's provider:

- PageTurnProvider counts forward movement.
- StatisticsProvider never adds pages. It only remembers the highest position, so switching back to page turns resumes from a safe baseline.

This makes the double-counting case in the spec (20 + 29 + 29 = 78) structurally impossible.

### Page identity: (book, total_pages, page) from `page_stat_data`

Findings:

- `page_stat_data` is unique on `(id_book, page, start_time)`. A page read several times in a day has several rows.
- Every row stores `total_pages`, the page count of the layout it was read in.
- The `page_stat` view rescales every row to `book.pages`, which is the page count on the *local* device. Sync inserts books it does not have yet but does not update `pages`, so each device rescales the same synchronized rows to its own layout.

Consequences of using the view: the Oasis and the Palma would report different totals for the same data, and a single page read in a small layout can expand to two pages after rescaling.

Decision: count distinct `(book, total_pages, page)` from `page_stat_data`. Each device's pages count in its own layout, so 20 Oasis pages plus 29 Palma pages is 49 on both devices. Repeated rows for one page on one day collapse into one page; the same page on another day counts again.

Trade-off: if you change the font mid-day and then re-read a passage you already read that day, the re-read pages count again, because they are different page numbers in a different layout. Page-turn tracking has a larger version of this problem (a font change moves the position and can add phantom pages).

### Logical book across devices and metadata edits

The Statistics plugin keys books by `(title, authors, md5)` where md5 is KOReader's partial MD5 of the file. File paths differ between devices, and titles collide, so neither is used. The resolver:

1. reads `partial_md5_checksum` from the document settings (or the Statistics plugin's `doc_md5`, or computes `util.partialMD5`),
2. takes every `book.id` with that md5 (editing metadata on one device can leave two rows for the same file after sync),
3. adds the Statistics plugin's own `id_curr_book` if present,
4. caches the result for the open document and drops it when the document changes.

All-books totals group by md5 as well, so two rows for the same file are one book there too.

Update after testing on two devices: the same book can have *different* fingerprints on two devices, for example when Calibre writes metadata into the file it sends to one device. KOReader's sync then keeps two separate book records, and matching by fingerprint alone ignored the other device's reading. The resolver now also adds every record with the same title and authors (ignoring case and surrounding spaces) as the matched records or the open document. A book with the same title by a different author stays separate. Book ids are resolved again on every database read, so records added by a sync count without reopening the book.

Reading statistics → Sync now is manual in KOReader. The plugin's "Sync statistics now" item runs that same sync and refreshes afterwards; "Statistics status" shows how many records matched the book and how many pages today came from this device's layout versus other layouts, which tells you whether the other device's reading has arrived.

### Unflushed local pages

The Statistics plugin keeps page timings in memory and writes them to the database only every 50 page turns, when the book closes, and on some other events. Without help, local progress would lag by up to 50 pages. The provider adds pages from `ui.statistics.page_stat` that have a positive duration, fall in the window, and are not already in the database result. When the in-memory list shrinks (a flush happened) the cached query is dropped, so pages never disappear between the two.

The database is never written by this plugin, and it never asks the Statistics plugin to flush.

### Day and week boundaries

Findings: the Statistics plugin is not consistent with itself. Its "today" numbers use midnight. Its daily timeline uses "Daily timeline starts at" (`calendar_day_start_hour` and `_minute`), and its calendar uses that time only when "Also use in calendar view" is on.

Decision: follow "Daily timeline starts at" by default (midnight when it is not set, which is the common case), with a checkbox to force midnight. Statistics-sourced goals key their periods with the same day definition as their queries (`PeriodClock.dayKey`), so a session at 02:00 with a 04:00 day start belongs to the previous day in both the key and the query.

Windows are explicit `[start, end)` Unix timestamps built with `os.time()` from local date fields, so 23-hour and 25-hour DST days are handled. Weeks start on Monday, as before.

Both devices must use the same day-start setting to get identical results. It is a Statistics plugin setting stored per device.

### Refresh

Progress is recalculated on: book open, page turn, device resume, opening the reading goal menu (results older than 5 s), the progress viewer, "Refresh now", and a periodic timer (30, 60, or 120 s; default 60). Database results are cached for the refresh interval; the unflushed overlay is recomputed on every call, so local page turns show immediately without a query.

The plugin also listens for `SyncBookStats` and refreshes 15 s later. This is best effort: KOReader may deliver the event to the Statistics plugin first, and the "Sync now" menu item calls the sync directly without an event. The periodic refresh covers both cases. Hooking the Statistics plugin's sync callback would be more immediate but would mean patching another plugin, so it was left out.

### Rollover and late data

When a period closes, a statistics-sourced goal re-reads that period from the database before archiving it, so pages synced overnight are counted. Gap periods (days the device was not opened) are filled from the database the same way, for up to 35 periods back. Older gaps keep the existing behaviour.

Limit: once a period is archived to history it is not rewritten. Pages for that period that arrive through a later sync change the database but not the archived history entry.

### Stable pages and the yearly goal

The statistics database stores normal page numbers only, so there is no reliable mapping to stable page labels. Stable-page goals keep page-turn tracking even when statistics are selected, and the UI says so. The yearly books goal is percentage-based and also keeps page-turn tracking.

### Compatibility and errors

The schema check prepares `SELECT` statements over exactly the columns used (`book.id, title, authors, md5, pages` and `page_stat_data.id_book, page, start_time, duration, total_pages`) rather than trusting `PRAGMA user_version`. Connections are opened read-only, statements and connections are closed in every path, and every call into the provider is protected.

| Condition | Behaviour |
| --- | --- |
| Database missing | status "not found", last value kept, `?` in status bar |
| Statistics turned off | status explains how to turn them on |
| Schema incompatible | status names the missing table or column |
| Book not found | this-book goals show 0; all-books goals still work |
| Database locked or busy | retried after 10 s |
| Query fails | last valid value kept, error logged, retried after half the interval |
| Not synchronized yet | locally available data is shown |
| Records with timestamps outside a period | never match that period's window |

## Daily percentage goal (this book)

Added for multi-device reading, where page counts differ between screens.

### Decisions

| Question | Decision |
| --- | --- |
| What counts as progress | Pages newly read today, each worth 1 / its layout's page count (see below). |
| Missed day, finish-by goal | Re-pace: today's target = remaining share ÷ days left. Fixed for the day, recalculated each morning. |
| Missed day, fixed % goal | Carry the shortfall over, like the page goals. |
| Day count for a finish date | Today and the finish date both count. Nov 27 to Dec 17 is 21 days. |
| Where the goal is stored | Per book in the document settings (`reading_goal.book_percent`), like the other this-book goals. |

### Counting: pages per layout, never compared across layouts

Each page read is worth `1 / total_pages` of the book, where `total_pages` is the page count of the layout it was read in (`readinggoal/bookcoverage.lua`). Today's progress is the sum over the pages read today that this goal has not already counted *in the same layout*.

- Zoom, font size, orientation, status bar height, and device do not change the percentage: 60 pages of a 4,600-page layout and 45 pages of a 3,441-page layout are both about 1.3%.
- Re-reading in the same layout adds nothing. Jumping to the endnotes adds only the pages read there.
- Trade-off: re-reading the same passage after changing layout counts again. That is rare, and much better than losing real reading.

Share of the book completed = position when the goal was set + every day's counted progress. The finish-by pace is worked out from that. Pages before the starting position count as already read in the layout in use when the goal was set.

History: the first version mapped every layout onto one line of book positions and counted only "not yet covered" positions. Different layouts do not line up exactly (chapter breaks, font metrics), so reading on one layout could fall inside positions another layout had already covered, and real reading disappeared. On Dec 4 this lost an hour of reading done zoomed in before zooming out. The test `testZoomDoesNotChangePercentage` reproduces the problem with a cross-device day: the old method lost most of a day's Oasis pages, and the new one counts them. Existing goals are migrated: their covered share becomes the starting point.

### Sources

- Page turns: each page turned onto is added to today's pages on this device.
- Reading statistics: today's pages come from `page_stat_data` in the day's window (plus unflushed pages from memory), and pages from earlier days since the goal was set come from the database too, so reading on other devices counts and is not counted twice. Switching from statistics to page turns copies those pages into the goal so page-turn tracking continues without counting them again.

### Ending

- Finished: 98% of the book completed, or KOReader marks the book complete (unless it was already complete when the goal was set, which means a re-read).
- Expired: the finish date passed first.
- Stopped or replaced by the user.

Each day goes into history as `percent` with read and target; the end of the goal goes in as `percent-goal` with the share covered.

## Settings

Stored in `reading_goal_settings` (settings schema 5):

- `progress_source`: `"page_turn"` (default) or `"statistics"`. Missing or unknown values migrate to `"page_turn"`.
- `statistics_refresh_interval`: seconds, default 60.
- `statistics_day_boundary`: `"statistics"` (default) or `"midnight"`.

Period records gain optional `source`, `time_read`, and `observed_at`. Periodic history entries gain `source`. Nothing is moved into the statistics database, and switching sources deletes nothing.

## Tests

`tests/test_statistics_provider.lua` builds real SQLite databases with KOReader's schema (through a small LuaJIT FFI binding in `tests/support/sqlite_ffi.lua`) and covers spec tests 1 to 10, the primary two-device scenario, unflushed pages, caching and flush detection, read-only access and connection cleanup, missing, disabled, incompatible, and corrupt databases, the full goal lifecycle with notification, history, and carry-over, gap backfill, and settings migration. CI runs it under `TZ=America/New_York` (DST transitions) and `TZ=UTC`.

## Manual two-device check

1. On both devices: turn on Reading statistics, set the same cloud sync server, and set the same "Daily timeline starts at".
2. On both devices: Reading goal → Recurring goals → Progress tracking source → KOReader reading statistics. Set an all-books daily goal of 45 pages on one device (the goal itself is stored per device, so set it on both).
3. Read 20 pages on the Oasis, then Reading statistics → Sync now.
4. On the Palma: Sync now, then read 29 pages and Sync now again.
5. On the Oasis: Sync now, then Recurring goals → Progress tracking source → Refresh now. Both devices should show `✓ 49/45pg all/day`.
6. Next day: check View progress and history shows yesterday as reached with `stats`, and that a shortfall carries over.
