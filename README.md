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

## data and upgrades

- existing percentage, page, stable-page, daily, and weekly goals migrate automatically.
- per-book goals stay in that document's koreader settings.
- all-books goals, yearly progress, and history are stored in koreader's global settings.
- replacing or stopping a goal archives its current result before clearing it.

## compatibility

- koreader v2025.10 and later
- kobo, kindle, android, pocketbook, and other koreader-supported devices
- stable-page tracking requires koreader stable page numbers for the current document

## license

agpl-3.0, matching koreader.
