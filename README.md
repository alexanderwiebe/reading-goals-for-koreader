# reading goals for koreader

set reading goals by percentage, normal page, or stable page. run daily and weekly goals together, combine progress across books, review past results, and turn a yearly books target into a daily reading pace.

## installation

1. download `ReadingGoal.koplugin.zip` from this repository.
2. extract the `ReadingGoal.koplugin` folder into koreader's `plugins` directory:
   - kobo: `.adds/koreader/plugins/`
   - kindle: `koreader/plugins/`
   - android: `koreader/plugins/`
3. restart koreader.
4. open a book and choose **tools → reading goal**.

no koreader system file needs to be edited.

## position goals

set a target at a specific point in the current book:

- percentage
- normal page
- stable page

or set a target relative to the current position:

- read x% more
- read x more normal pages
- read x more stable pages

stable-page options appear only when the current document has koreader stable page numbers available.

## progress reminders

enable reminders while setting a position goal, then choose the interval. a 25% interval reports 25%, 50%, and 75% of the distance between the position where the goal was created and its target.

## daily and weekly goals

daily and weekly goals occupy separate slots. creating one no longer overwrites the other, so you can run 10 pages per day and 70 pages per week at the same time.

each period can track either:

- **this book** — progress in the current document
- **all books** — combined progress from every document opened in koreader

all four combinations can run together. each one can use normal pages or stable pages. stable-page counting is useful for reflowable books because changing the font, margins, or screen layout does not change the target.

the plugin reads the page number delivered by koreader's page-turn event, then reconciles stable-page data on the next ui cycle. this prevents the counter from staying at `0/70` because of stale document state. reading backward never subtracts progress, and moving forward over already-counted pages does not count them twice.

if a target is missed, only the shortfall carries into the next period. once that effective target is met, the following period returns to the normal target.

## yearly books goal

set the number of book-equivalents you want to read by december 31. the plugin converts the remaining total into a daily percentage target:

`remaining book-equivalent percentage ÷ days left in the year`

the day's target is fixed for that day and recalculated the next day from actual progress and remaining time. positive percentage progress from multiple books is combined. reading 8% of one book and 7% of another contributes 15% to the same daily target. stable-page progress is used when available; otherwise normal document progress is used.

previously counted pages are not counted again after reading backward or reopening a book. a separate completed-books count is shown for reference.

## progress history

choose **recurring goals → view progress and history** to see:

- every active daily and weekly target
- carried shortfall and the effective target
- current yearly pace
- recent reached, missed, stopped, and replaced goals

up to 120 history records are retained, with the most recent 40 shown in the viewer.

## status bars

goals can appear in the status bar, the alternate status bar, or both. multiple active goals are shown together instead of hiding one another.

examples:

- `⚑ 15% left`
- `⚑ 6/10pg book/day | 38/70pg book/wk`
- `⚑ 8.0/15.0% yr`

`pg` means normal pages and `sp` means stable pages.

## daily % goal (this book)

choose **recurring goals → set daily % goal (this book)** and either:

- type a percentage to read each day, for example `5`, or
- tap **finish by date…** and pick a date. the plugin works out the daily percentage from what is left of the book and the days left, counting today and the finish date. for example, at 50% with a finish date 7 days away (today included), the target is 7.1% a day.

how it works:

- progress is the share of the book in pages newly read today. each page is worth 1 / the page count of the layout you read it in, so zoom, font size, rotation, and device do not change the percentage.
- everything before your position when you set the goal counts as already read.
- re-reading pages adds nothing (in the same layout). jumping to the endnotes adds only the pages you actually read there.
- with a finish date, the daily target is fixed for the day and recalculated each morning from what is left. a missed day spreads over the remaining days instead of piling onto tomorrow.
- with a fixed percentage, a missed day's shortfall carries over to the next day, like the page goals.
- percentages match across devices with different screens and fonts. with **koreader reading statistics** as the progress source, reading on every synced device counts toward the goal.
- the goal finishes when 98% of the book is covered or koreader marks the book finished. if the finish date passes first, the goal ends and the result goes into history.
- the goal is stored with the book on each device, so set it on each device you read on.

status bar example: `⚑ 3.4/7.1% book/day`

## progress tracking source

choose **recurring goals → progress tracking source**:

- **page-turn events** (default): progress comes from page turns on this device, exactly as before.
- **koreader reading statistics**: progress comes from koreader's statistics database (`statistics.sqlite3`).

with reading statistics as the source, reading on every device whose statistics you synchronize (tools → reading statistics → sync now, over webdav or dropbox) counts toward the same daily and weekly goals. reading 20 pages on a kindle and 29 pages on a phone shows `49/45pg` on both devices once both have synchronized.

how it counts:

- a page counts once per day, however many times it was read that day. the same page read on another day counts again.
- each device's pages count in the layout they were read in, so totals match across devices with different screens and fonts.
- this-book goals match the book by its file fingerprint (the same partial md5 koreader's statistics use), not by file name or path, so the same book under different paths on two devices is one book.
- pages this device has read but koreader has not saved to the database yet are included right away.
- page turns never add to a statistics-based goal, so the two sources are never counted twice.
- the database is only read, never written.

settings that appear with this source:

- **refresh interval**: how often the database is read again (30, 60, or 120 seconds). progress also refreshes when a book opens, when the device wakes, and when you open the reading goal menu.
- **day starts at statistics timeline start**: uses the time set in reading statistics → settings → daily timeline starts at (for example 04:00, so late-night reading counts for the previous evening). uncheck to use midnight.
- **sync statistics now**: runs koreader's own statistics sync (reading statistics → sync now) and refreshes your goals. koreader never syncs statistics on its own, so sync on the device you read on, then on the other device.
- **refresh now** and **statistics status**: read the database immediately and show whether it was found, compatible, and matched to the current book, and how many pages today came from this device versus other devices.
- the same book counts as one even if its file differs between devices (for example after calibre writes metadata into it), as long as the title and author match.

notes:

- stable-page goals keep using page turns, because the statistics database records normal page numbers only.
- the yearly books goal keeps using page turns.
- progress from another device appears only after that device has synchronized and this device has synchronized after it. if the database cannot be read, the last known value stays on screen and the status bar shows `?` next to it, for example `25?/45pg all/day`.
- switching sources keeps every goal, target, and history entry. the current period is recalculated from the new source; nothing is added twice.

design notes are in [docs/statistics-progress-tracking.md](docs/statistics-progress-tracking.md).

## data and upgrades

- existing percentage, page, stable-page, daily, and weekly goals migrate automatically.
- per-book goals stay in that document's koreader settings.
- all-books goals, yearly progress, and history are stored in koreader's global settings.
- replacing or stopping a goal archives its current result before clearing it.
- the progress tracking source is stored in global settings and defaults to page turns, so existing installations behave exactly as before.

## compatibility

- koreader v2025.10 and later
- kobo, kindle, android, pocketbook, and other koreader-supported devices
- stable-page tracking requires koreader stable page numbers for the current document

## license

agpl-3.0, matching koreader.
