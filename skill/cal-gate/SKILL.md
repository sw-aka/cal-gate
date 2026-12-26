---
name: cal-gate
description: Read, search, create, edit, move and delete the user's calendar events and reminders through the cal-gate app. Use whenever a task needs their calendar, schedule, availability, meetings or reminders on this Mac.
---

# cal-gate

cal-gate is a menu bar app on the user's Mac that holds the Calendars and
Reminders permissions. You talk to it with the `cal-gate` CLI. The user decides
per calendar and per reminder list what agents may do (in quotes: the name the
user sees in the app):

- **hidden** ("Hidden"): you cannot see it; its items are reported as not found.
- **readOnly** ("Read only"): read and search only.
- **writeWithApproval** ("Ask me first"): every change waits for the user to approve it.
- **write** ("Change without asking"): changes apply immediately.

Every change you make is logged and the user can undo it. A change that was
interrupted (cal-gate quit or crashed while making it) is logged as
incomplete: the user must confirm an undo of it, and an undo of a delete whose
item still exists is refused, because the delete never happened. Changes to events
that other people are part of (someone else is invited, or is the organizer)
always need approval, because the server may email those people. So do changes to more than one occurrence of a repeating series
(`--span future`, or several occurrences in one batch) and moves of repeating events.
A change of the repeat rule needs `--span future`; with `--span this` it is refused.
A repeating event moves only as a whole: use the `seriesId` from
`cal-gate event ID --json` as the ID, with `--span future`
(otherwise `whole_series_only`). A series with occurrences that were changed on their own cannot be moved
(`series_has_changes`): tell the user to move it in the calendar app. For an edit
or delete of the series, the same code means that you named such an occurrence:
use another one. When the message says that two dates cannot be told
apart, only the calendar app can make the change.

## If it does not run

- Command not found: use the full path, `~/.local/bin/cal-gate`.
- Exit 7: cal-gate is not running, or your sandbox does not allow its agent
  socket, `~/Library/Application Support/cal-gate/agent/agent.sock`. Ask the
  user to open cal-gate or to allow that one socket. If your tool has a normal
  way to ask for a command to run outside its sandbox, you may use it for the
  `cal-gate` command.

Never look for another way to the user's calendar, and never read or change
anything in cal-gate's data folder.

## Practice calendar

If a calendar with the ID `practice:calendar` is listed, it exists only in
memory for trying cal-gate out. Use it only when the user mentions it.

## Commands

Add `--json` to any command for structured output. Set `--agent NAME` (or the
`CAL_GATE_AGENT` environment variable) to a short name for yourself, for
example `claude-code` or `codex`; it appears in the user's approval prompts and
log.

Read:

- `cal-gate calendars`: calendars you can see, with IDs and your access level.
  IDs starting with `caldav:` are CalDAV calendars (see "Tags and other
  fields" below).
- `cal-gate lists`: reminder lists.
- `cal-gate events --from 2026-11-05 --to 2026-11-12 [--calendar ID]... [--tag TAG]...`
  (both dates required; a date-only `--to` includes that whole day; `--tag`
  keeps events with any of the tags, case-insensitive; at most four years at once)
- `cal-gate event ID`
- `cal-gate search TEXT [--from DATE --to DATE] [--reminders]` (title, notes,
  location, tags; default range one year back to one year ahead, at most four years; TEXT has at most 200 characters)
- `cal-gate reminders [--list ID]... [--open | --completed | --due-from DATE --due-to DATE]`
- `cal-gate reminder ID`

With `--json`, `events` prints `{"events": [...], "incomplete": [...]}` and
`search` also `"reminders"`. **Look at `incomplete` first** (without `--json`: lines
that start with `note: this list is incomplete`, at the top). When it is not
empty, events can be missing: a server did not answer, an event or its repeat
could not be read, or there were too many for one answer. Then never say that the user is free. Ask for
a shorter range or fewer calendars if it says so, otherwise tell the user what is missing.

Dates: `YYYY-MM-DD` is an all-day date (the end of an all-day event is its last day, not the day after); `2026-11-05T14:30` is local time;
`2026-11-05T14:30:00+01:00` has an explicit offset.

Write events:

- `cal-gate create-event --calendar ID --title T --start S --end E [--all-day]
  [--time-zone Europe/Amsterdam] [--location L] [--notes N] [--url U]
  [--alarm MINUTES_BEFORE]... [--availability busy|free|tentative|unavailable]
  [--repeat daily|weekly|monthly|yearly [--interval N] [--until DATE | --count N]]
  [--tag TAG]... [--status confirmed|tentative|cancelled]
  [--privacy public|private|confidential] [--priority 0-9] [--color #RRGGBB|NAME]`
- `cal-gate edit-event ID [same fields except --calendar; use move-event] [--span this|future]`
  (give an all-day event times with `--start` and `--end`; give a timed event dates to make it all-day)
- `cal-gate delete-event ID [--span this|future]`
- `cal-gate move-event ID --to CALENDAR_ID [--span this|future]`

In edits, omitted fields stay unchanged, an empty string (`--location ""`)
clears a text field and `--repeat none` removes repetition. Reminder start and
due dates cannot be cleared yet; `--due ""` is a usage error. For recurring events
the ID names one occurrence; `--span this` (default) changes only that
occurrence, `--span future` changes it and all later ones.

### Tags and other fields (CalDAV calendars only)

Apple Calendar (EventKit) has no tags. Calendars whose ID starts with
`caldav:` come straight from a CalDAV server (Nextcloud, Radicale, Fastmail
and others) and keep the whole iCalendar event, so they also take:

- `--tag TAG` (repeat for several; `--tag ""` on edit removes all tags; an edit
  with `--tag` replaces the whole tag list, so pass every tag to keep): stored
  as iCalendar CATEGORIES, shown as `#tag` in plain output and `tags` in JSON.
- `--status confirmed|tentative|cancelled`, `--privacy public|private|confidential`,
  `--priority 1-9` (1 is highest, 0 clears), `--color #RRGGBB` or a CSS color name.
  `""` clears status, privacy and color on edit.

On any other calendar these flags are refused with exit 4 (`unsupported_field`);
nothing is changed. Events cannot move between a CalDAV calendar and an Apple
Calendar one, or between two CalDAV accounts (exit 4, `cross_account_move`):
create a copy and delete the original instead, as one batch.

### The same calendar twice: which copy to use

A CalDAV calendar that the user also added to Apple Calendar shows up twice in
`cal-gate calendars`: once with an Apple Calendar ID and once with a `caldav:`
ID, normally with the same name. They hold the same events. Treat them as one
calendar:

- Use the Apple Calendar copy by default: reading, searching, creating,
  editing, moving and deleting. It is faster and works offline.
- Use the `caldav:` copy only when the task needs tags, status, privacy,
  priority or color: setting, changing, reading or filtering by them
  (`--tag`). Then do the whole change there, in one request, rather than
  splitting it across both copies.
- Event IDs differ between the copies. To add tags to an event you found in
  the Apple copy, find the same event (same title and start) in the
  `caldav:` copy with `cal-gate events --calendar caldav:... --from ... --to ...`
  and edit that one.
- Never make the same change through both copies, and never create an event
  in one copy because it seems missing from the other: a change made through
  one copy shows in the other only after Apple Calendar's next sync (usually
  within a few minutes). After writing through one copy, read back from that
  same copy.
- When listing events across all calendars, each event of such a calendar
  appears twice; report it once, or pass `--calendar` for one copy.
- A calendar that exists only as a `caldav:` copy is used for everything.

Write reminders:

- `cal-gate create-reminder --list ID --title T [--notes N] [--url U]
  [--start DATE] [--due DATE] [--priority 0-9] [--alarm ...] [--repeat ...]`
- `cal-gate edit-reminder ID [same fields except --list]`. To move a reminder to another list, use a batch
  `editReminder` with `"fields": {"calendarId": "LIST"}`.
- `cal-gate complete ID`, `cal-gate uncomplete ID`, `cal-gate delete-reminder ID`

Several changes at once: `cal-gate batch FILE` (or `-` for stdin), a JSON
array of operations, the same form `status ID --json` shows for requests:

```json
[
  {"op": "createEvent", "fields": {"calendarId": "CAL", "title": "Gym", "start": "2026-11-06T07:00", "end": "2026-11-06T08:00"}},
  {"op": "editEvent", "id": "EVENT_ID", "span": "this", "fields": {"location": "Room 2"}},
  {"op": "deleteEvent", "id": "EVENT_ID", "span": "future"},
  {"op": "moveEvent", "id": "EVENT_ID", "to": "CAL", "span": "this"},
  {"op": "createReminder", "fields": {"calendarId": "LIST", "title": "Call bank", "due": {"date": "2026-11-07T09:00", "allDay": false}}},
  {"op": "editReminder", "id": "REMINDER_ID", "fields": {"priority": 1}},
  {"op": "completeReminder", "id": "REMINDER_ID"},
  {"op": "uncompleteReminder", "id": "REMINDER_ID"},
  {"op": "deleteReminder", "id": "REMINDER_ID"}
]
```

`span` defaults to `this`. Dates accept the same forms as the flags, but in a
batch a date without a time does not make an event all-day: also send
`"allDay": true`, or `false` to give an all-day event times. Field
names are those in `cal-gate event ID --json` (`"tags": ["a", "b"]`,
`"status"`, `"privacy"`, `"priority"`, `"color"` for CalDAV calendars);
`"clearRecurrence": true` removes repetition. On `caldav:` calendars
`recurrence.count` of an occurrence counts that occurrence and the later ones,
so send `recurrence` only when you mean to change the repeat rule; echoing it
back from an occurrence can shorten the series. Repeating CalDAV events with
extra dates or complex rules (for example from Outlook) take only whole-series
changes of the other fields (title, notes, tags and so on, by series ID with
`--span future`) and whole-series deletes. If their first date was deleted on its
own, only the whole-series delete is left; if it was changed on its own, ask the user to
change the series in their calendar app. Changes to their dates, times,
repetition or single occurrences fail with the reason and change nothing (exit 1, or 4
when cal-gate can tell before asking the user), and so do changes to a date that
stands for all later ones. A date that was already changed on its own can be
edited again. An event with extra dates but no
repeat rule lists each date as an occurrence and cannot be changed by agents. If `timeZone` of a CalDAV
event is not a normal zone name such as `Europe/Berlin`, cal-gate does not know
that zone: the times shown can be wrong (say so), and changes to its times,
repetition or single occurrences are refused. Prefer one
batch over many separate requests when you plan several related changes: the user
approves a batch once and can untick single items. On server (CalDAV) calendars
put at most 20 changes in one request: checking it may take 10 seconds, and
changes without approval stop starting after 10 more, or sooner while the user
waits for the app. Then the request is partly
applied (exit 1): send only the items again whose error starts with `not applied`,
never the whole batch. To change a series
(`--span future`) and one of its occurrences on its own, change the series first,
read the occurrence again (its ID can change) and change it in a second request;
a batch that does both, or changes one series as a whole twice, is refused (exit 4).
Name single occurrences by their own ID, not by the series ID, and put all changes
to one event into one edit; a second edit of it in the same request is refused.

Requests:

- `cal-gate status ID [--wait]`, `cal-gate pending`, `cal-gate cancel ID`

`pending` lists the waiting requests of all agents, not only yours; cancel only
your own. `status` says not found for a request that touches a calendar hidden from
you, and for a refused one that names an item that cannot be found. A command that
was already waiting when the user hid the calendar still gets the answer.

## Approvals

Writes that need approval wait for the user's decision, up to the approval wait
in cal-gate's settings (30 minutes by default). That is longer than most agent
tools let a command run, so use `--no-wait` on every write. If it exits 8 it
printed the request ID: tell the user, then run
`cal-gate status ID --wait-seconds 90`, and repeat while it exits 8. If a command
was stopped before you saw an ID, run `cal-gate pending` first and never submit
the same change again blindly.

With `--json`, a write or status prints `{"request": ..., "edits": [...]}`:
`request` is the stored record, `request.finalOperations` holds what was
applied when the user changed it, and `edits` lists the indexes of items they
changed. Use the applied values, not your proposal.

## Exit codes

- 0: done.
- 1: error, or partly applied (some items failed). Read the message and the
  per-item lines; check the items before trying again.
  Code `unavailable` on a read means that you cannot see any calendar or list of
  that kind. It does not mean that the user is free: say so and stop.
- 2: usage error.
- With `--json`, every failure (usage, local, or from the app) prints
  `{"error":{"code":...,"message":...},"request":...}` on stdout with the same
  exit code. `request` is null unless a stored request is involved; for
  denied, expired, refused and failed requests it is the stored record.
- 3: denied by the user. Respect the reason. Do not resubmit or work around it.
- 4: refused by policy (read-only or not modifiable calendar, a missing
  calendar ID, tags or other CalDAV-only fields on a non-CalDAV calendar, an
  invalid field value (`invalid_field`), or a move between accounts). Do not try another calendar to get around it; ask the user.
  Code `unavailable` is different: an item could not be read, for example because its
  server is away, or reading the items took too long. Nothing was changed and the item is
  not gone. Try later, or send fewer changes in one request.
- 5: not found, or a calendar you cannot see (hidden calendars look missing).
- 6: expired before the user decided. Ask them before submitting again.
- 7: cal-gate not running or socket not reachable.
  With `--json` the error is `{"error":{"code":"not_running","message":...},"request":null}`.
- 8: still pending. Run `cal-gate status ID --wait` on the same ID; never
  submit a duplicate. `cal-gate pending` lists open requests to resume. This
  also happens when the connection drops while a submit or `status ID --wait`
  waits (for example cal-gate quit); the CLI prints the request ID first. With
  `--json` that error is `{"error":{"code":"connection_lost","message":...},"request":"ID"}`.

If the output has a `note:` line (`request.notice` in `--json`), the changes
were applied but cal-gate could not save the request record. Check the items
with `event` or `reminder` before doing anything else; never resubmit blindly.
