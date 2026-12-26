# Noko Apple write

Design for slice `noko-apple-write` (audit item N45), base commit `8027b1b`. Rust reference: `3c7ee38`, read with `git show`. It extends [noko-apple-read.md](noko-apple-read.md), whose invariants A1 to A10 stay in force except where section 4 says otherwise.

Status: implemented, build phase pending. The type check and the safety rules are the only checks that ran. No test, script, case, mutation control or task has been built or run.

## 1. Outcome

`noko apple` also changes data on this Mac: events, reminders, notes, note folders, mail state, and Clock alarms. It can show a notification. Each failed change says whether something may have changed.

### User journeys

- **Add an appointment.** `noko apple calendar create --title Dentist --start 2026-03-01T09:00:00+09:00 --end 2026-03-01T10:00:00+09:00` prints the saved event with its identifier.
- **Move one day of a series.** `calendar update --id X --start ... --end ...` on a weekly meeting changes nothing. It answers `AMBIGUOUS_TARGET` and asks for `--occurrence`. With the start from `calendar events` it moves only that day.
- **Long note.** An agent writes HTML to a file and runs `notes create --folder F --name Plan --body-file plan.html`. The text is not visible in the process list.
- **Unclear ending.** Mail stops answering after the change was sent. The result has `"write_outcome":"unknown"` and says to look before repeating. If Notes could not be started at all, it has `"write_outcome":"not_dispatched"`, and a repeat is safe.
- **Alarm.** The first `alarms list` names `permissions request --domain accessibility`. With permission and the Clock window on its Alarms tab, the alarms are listed. On another tab the command says so and does not claim that there are none.

## 2. The gap, checked in the code

| Claim | Evidence |
| --- | --- |
| No command changes Apple data | `odin/connectors/apple/apple.odin:23`, `Operation` holds 14 reads and `Permissions_Request`. `scripts.odin:3` says that no body writes to an app |
| A failure cannot say whether something changed | `read.odin`, `Reply` has only a reason and a number. `cli.odin`, `render_failure` writes a code and a message |
| The timeout text is wrong for a change | `apple.odin`, `STATUS_ROWS[.Timeout]` tells the user to run the command again |
| No text above 4,096 bytes can be given | `input.odin`, `MAX_TEXT` for each argument. `System` has no way to read a file |
| Alarms and notifications have no code | No `Clock`, `System Events` or `displayNotification` below `odin/connectors/apple` |
| The audit row is right | `noko-remaining.md:192`: N45 needs N44, which is in the base. No stored format |

### What the Rust version did

`noko-apple` had these GraphQL mutations in the area of N45: `saveCalendarEvent`, `removeCalendarEvent`, `saveReminder`, `removeReminder`, `createNote`, `replaceNote`, `moveNote`, `deleteNote`, `createNotesFolder`, `deleteNotesFolder`, `setMailRead`, `setMailFlagged`, `moveMailMessage`, `deleteMailMessage`, `postNotification`, `dismissNotification`, `dismissAllNotifications`, `createAlarm`, `toggleAlarm`, `updateAlarm`, `deleteAlarm`. The queries `alarms`, `notifications` and `notificationSettings` belong to it. Each script had 30 seconds and 1 MiB of output.

A script printed a marker before its first change. A failure before the marker with -600, -609 or -1712 was repeated up to three times. All other failures were `writeOutcome: unknown`.

### Differences from Rust, and why

| Rust | Here | Reason |
| --- | --- | --- |
| `saveCalendarEvent` with an empty id created, else changed; all fields required | `create` and `update`; `update` changes only the given fields | A lost id would silently add a second event. Renaming should not need the times |
| Changing or removing a repeating event took the first event of the series | `AMBIGUOUS_TARGET` until `--occurrence` names the day | All days share one identifier, so Rust changed a day the user did not choose |
| `replaceNote` on a note with attachments | `UNSUPPORTED_OPERATION` | Setting the text drops the attachments |
| Every failed save was only "failed" | A calendar without write access is found before the change | The user gets a reason and certainty |
| Up to three automatic repeats | None | -1712 needs two minutes, longer than the 30 seconds of a script, so only -600 and -609 were ever repeated. `not_dispatched` tells the caller that a repeat is safe |
| `retrySafe` was always `"false"`, `writeAttempts` counted | Left out | The first says nothing, the second is always 1 |
| Results were `true`, or what `osascript` printed | A row for created and changed items, else `true` | The printed text was often empty |
| An alarm write read the list in a first process | One process | The list could change between the two |
| `alarms` on another tab of Clock gave an empty list | `APP_UNAVAILABLE` with an instruction | "No alarms" would be false |
| Two alarms could get the same label | `CONFLICT` | Labels are the only identifier, so neither could be changed later |
| An alarm write succeeded once the button was pressed | It succeeds when the list shows the result, for create and update the label with the requested time | The sheet can refuse a time |
| Notification helper app for post, list, dismiss and settings | `notifications post` through `osascript`; the others are left open | See section 10 |

## 3. Commands and output

```text
noko apple calendar create --title TEXT --start TIME --end TIME
noko apple calendar update --id ID [--occurrence TIME] [--title TEXT] [--start TIME --end TIME]
noko apple calendar delete --id ID [--occurrence TIME]
noko apple reminders create --title TEXT [--completed true|false]
noko apple reminders update --id ID [--title TEXT] [--completed true|false]
noko apple reminders delete --id ID
noko apple notes create --folder ID --name TEXT --body HTML|--body-file FILE
noko apple notes replace --id ID --body HTML|--body-file FILE
noko apple notes move --id ID --folder ID
noko apple notes delete --id ID
noko apple notes create-folder --account ID --name TEXT
noko apple notes delete-folder --id ID
noko apple mail set-read --mailbox ID --id NUMBER --read true|false
noko apple mail set-flagged --mailbox ID --id NUMBER --flagged true|false
noko apple mail move --mailbox ID --id NUMBER --to MAILBOX
noko apple mail delete --mailbox ID --id NUMBER
noko apple notifications post --title TEXT --body TEXT
noko apple alarms list
noko apple alarms create --label TEXT --time TEXT
noko apple alarms update --label TEXT --new-label TEXT --time TEXT
noko apple alarms toggle --label TEXT --enabled true|false
noko apple alarms delete --label TEXT
noko apple permissions request --domain ...|accessibility
```

The argument rules of the reader apply. New rules:

- Exactly one of `--body` and `--body-file`. A file has at most 1,048,576 bytes of UTF-8; `-` is standard input. A folder, pipe or device is refused.
- `calendar update` needs `--title`, or `--start` and `--end` together. `reminders update` needs `--title` or `--completed`.
- `--start` after `--end` is refused. There is no 1,460-day limit for one event.
- `--occurrence` is a TIME and is compared in whole seconds.
- `--body-file -` must end within 30 seconds; an open writer that sends nothing more is `The body file cannot be read.` and nothing starts. An end that arrives when the 30 seconds are over fails the same way.
- `--time` of an alarm goes into the Clock window as typed, as in Rust, because its form follows the settings of the Mac.

New events and reminders go to the default calendar and list, as in Rust. Delete commands ask nothing. Notes and Mail move deleted items to their own trash; Calendar and Reminders do not.

| Commands | `data` |
| --- | --- |
| `calendar create`, `calendar update` | `{"id","title","start","end","all_day"}` |
| `reminders create`, `reminders update` | `{"id","title","completed","due"}` |
| `notes create`, `notes replace`, `notes create-folder` | `{"id","name"}` |
| `alarms list` | array of `{"label","time","enabled"}` |
| `alarms create`, `alarms update`, `alarms toggle` | `{"label","time","enabled"}` |
| all others | `true` |

Results with text carry `untrusted` and `notice` as in the reader. The set `NO_APP_TEXT` names the operations without them. The notice keeps its wording for alarm labels too, although it does not name Clock, so that the reader's output stays byte for byte the same.

A failed change adds one field, except after `INVALID_ARGUMENT`:

```json
{"ok":false,"code":"TIMEOUT","message":"...","write_outcome":"unknown"}
```

`write_outcome` is `not_dispatched` when it is certain that nothing changed, else `unknown`. For `unknown` the code stays and the message is replaced: `The change may have been made. Look before you repeat it.` After a timeout it is `No answer in time. If macOS shows a permission dialog, answer it. The change may have been made: look before you repeat it.`

A script that the command gives up on is killed and reaped within 5 seconds. If its end is still not confirmed, the failure line of a read or a change also has `"process_exit":"unconfirmed"`; the code and message stay those of the first failure.

| Reason in a script | Code | Exit | Message |
| --- | --- | --- | --- |
| `recurring` | `AMBIGUOUS_TARGET` | 2 | `The event repeats. Name one with --occurrence and its start from calendar events.` |
| `ambiguous` | `AMBIGUOUS_TARGET` | 2 | `More than one alarm has this label.` |
| `exists` | `CONFLICT` | 2 | `An alarm with this label exists.` |
| `read_only` | `UNSUPPORTED_OPERATION` | 2 | `This calendar or list cannot be changed.` |
| `attachments` | `UNSUPPORTED_OPERATION` | 2 | `The note has attachments. Replacing its text would delete them.` |
| `no_default` | `UNSUPPORTED_OPERATION` | 2 | `There is no default calendar or list. Choose one in the settings of the app.` |
| `clock` | `APP_UNAVAILABLE` | 5 | `Open the Clock app on its Alarms tab and run the command again. Only its English window is supported.` |

Codes and exits are those of Rust's `ErrorCode`. The body file adds `The body is larger than 1 MiB.` (`FILE_TOO_LARGE`), `The body file cannot be read.` and `The body file is not UTF-8.` (both `INVALID_ARGUMENT`).

Where the implementation differs from the drafted patch:

- A lack of memory while a mailbox identifier is read is `not_dispatched`: no process was started.
- `calendar create` with full access and `reminders create` refuse a default calendar or list that cannot be changed, before the save. With the add-only permission the calendar is not checked.
- The detached state of an event is read under both of its names, `detached` and `isDetached`.
- When not even the memory for the arguments can be set up, the failure has no `write_outcome`: the command was not read yet.

## 4. Invariants

A4 now reads: a script of `scripts.odin` only reads; a script of `change_scripts.odin` follows W1 and W2.

| No. | Rule |
| --- | --- |
| W1 | A command starts at most one process and makes at most one change. Nothing is repeated automatically |
| W2 | A changing script finds and checks its target first. `will()` stands once, before the statement that can change something |
| W3 | `not_dispatched` needs proof: no process was started, or the script itself reported `untouched`. A timeout, a killed child, a bad exit, an unreadable answer or lack of memory after the start is `unknown`. The zero value of `Failure.untouched` and `Reply.untouched` means unknown |
| W4 | A change reports success only from the script's own answer. An operation without a row needs exactly `true` |
| W5 | One item is named exactly. A repeating event without its day, or a label that two alarms share, changes nothing |
| W6 | Text reaches a script only through `input` (A3). A body file is read in full and checked before a process starts, and is never stored |
| W7 | An unknown or hidden state of Clock is a failure, never an empty list |
| W8 | A read operation never calls `will()`. The registry gives every operation its effect: Read, Write or Delete |

## 5. Packages and API

No new package. `odin/connectors/apple` still imports `core` and `../registry` only. `odin/cmd/noko` needs no edit: `apple_main` uses `native_system`.

| File | Change |
| --- | --- |
| `change_scripts.odin` | New: the scripts |
| `change.odin` | New: `changes`, `NO_APP_TEXT`, `load_body`, `change` |
| `apple.odin` | 22 operations, `MAX_BODY`, `System.load`, `Status.Ambiguous` and `.Unsupported`, `Failure.untouched` |
| `input.odin` | 13 flags, `Command_Row.effect`, the new rows, `Request` fields, `input` keys |
| `read.odin` | `Reply.untouched`, `refusal`, permission messages, dispatch to `change` |
| `scripts.odin` | `touched` and `will` in the head, `untouched` in both failure replies |
| `cli.odin` | Help text, `write_outcome` |
| `system_darwin.odin`, `system_other.odin` | `native_load` |
| `registry/family_apple.odin` | 22 rows in the order of `Operation` |

**The complete production change is in `production.patch` in the notes directory of this slice** (`git apply` accepts it at the base). It is the drafted code. Where this document and the patch differ, this document wins; report the difference.

The changed public types:

```odin
System :: struct {
	run:    proc(ctx: rawptr, script: string, limits: Run_Limits, out: ^[dynamic]u8) -> Run_Status,
	probe:  proc(ctx: rawptr) -> Access,
	load:   proc(ctx: rawptr, path: string, limit: int, out: ^[dynamic]u8) -> Run_Status,
	ctx:    rawptr,
	decode: Decode,
	now:    i64, // Unix seconds
}

Failure :: struct {
	status:    Status,
	message:   string,
	untouched: bool,
}
```

`System.load` appends a regular file, or standard input for `-`, up to `limit` bytes. It returns `.Failed` when the file cannot be opened, read or is not regular, and `.Too_Large` above the limit.

### 5.1 Evidence

`SCRIPT_HEAD` defines `let touched = false; const will = () => { touched = true; };`. `SCRIPT_TAIL` adds `untouched: !touched` to both failure objects. `exchange` sets `Failure.untouched` as follows:

| What happened | `untouched` |
| --- | --- |
| The script text could not be built | true |
| `.Launch`, `.Unsupported` | true |
| `.Failed`, `.Timeout`, `.Too_Large`, `.Memory` | false |
| The answer is not valid JSON | false |
| A failure answer | the reply's value; a missing one is false |
| Success, but the result cannot be encoded or written to `out` | false |

`.Failed` also covers a pipe that could not be made. That is reported as `unknown`, which is safe.

`read` keeps this value when it turns a latched allocation failure into `.Memory`. `run` passes `change = f.status != .Usage && changes(r.op)` to `render_failure`.

### 5.2 Ownership

- `Request` strings borrow from the arguments. Mailbox parts and a loaded body live on the arena of `run`, which outlives `read`.
- `native_load` closes its descriptor once on every path and never closes standard input. A refused close fails a load that had otherwise succeeded.
- No thread, no foreign callback and no new global.

### 5.3 The scripts

They are in `change_scripts.odin` of the patch. The points a reviewer must check:

- **Events.** Without `--occurrence`, `eventWithIdentifier` finds the event, and `hasRecurrenceRules` or `isDetached` refuses. With it, the script asks EventKit for the events from one second before to two seconds after the given second and needs exactly one with that identifier and start. The save uses span 0, only this event.
- **Adding an event** works with state 3 and with 4, add only. Every other event change and every reminder change needs state 3.
- **Notes and Mail** read the identifier of each named object first. A missing one gives -1728, thus `NOT_FOUND` and `not_dispatched`.
- **Clock** has no scripting interface, so System Events presses the buttons of its window, with the names of Rust. The script first needs the accessibility permission, a running Clock with a window, and the `Add Alarm` button, which only the Alarms tab has. Every reading of the rows, before a change and in `list`, is taken between two checks of that button, so an empty reading of another view is not an answer. A label that is not a string is `NATIVE_FAILURE`, before and after a change. After a change it waits up to five seconds until the list shows the result, and returns that row. `toggle` does nothing when the state is already right.
- **`permissions request --domain accessibility`** opens the macOS prompt and answers `granted` or `denied` with the state at that moment.

## 6. Models and proofs

None. A command makes one attempt and keeps no state. The evidence rule of section 5.1 is a table without order or arithmetic; `outcomes` covers every row. Rust's retry rule, which had a proof, is gone.

## 7. Acceptance

### 7.1 Package tests

New file `change_test.odin` with `#+test`, 9 procedures. `apple` then has 28 tests. Make `ok_fake`, `call`, `parse`, `Flaky` and `flaky_proc` in `apple_test.odin` package private and use them. `Fake` gets `body: string`, `load_status: Run_Status` and `loads: int`; `fake_load` counts, appends `body` and returns the status, and `fake_system` sets it.

In `registry_row` the effect check becomes `testing.expect_value(t, row.effect, COMMANDS[op].effect)`.

| Test | Expectation |
| --- | --- |
| `change_arguments` | The 22 command lines of section 3 select their operation. Refused with exit 2 and no call: `calendar create` without `--end`; `--start` after `--end`; `calendar update --id e` alone; `--start` without `--end`; `--occurrence 2026-03-01`; `reminders update --id r`; `--completed yes`; `notes create` with no body and with both kinds; `notes replace --id n --folder f`; `mail delete` with id `1x`; `mail move` with `--to pop://a/x`; `alarms create` without `--time`; `alarms toggle --label a --enabled 1`. An event of 2,000 days is accepted. The refusal line has no `write_outcome` |
| `change_inputs` | The first line of the script, written by hand, for each changing operation. `calendar create --title é --start 2026-03-01T09:00:00+09:00 --end 2026-03-01T10:00:00+09:00`: `const input = {"title":"\u00e9","start":1772323200000,"end":1772326800000};`. `calendar update --id e --title t`: `{"id":"e","occurrence":null,"title":"t","start":null,"end":null}`. `calendar delete --id e --occurrence 2026-03-02T00:00:00Z`: `{"id":"e","occurrence":1772409600000}`. `reminders update --id r --completed false`: `{"id":"r","title":null,"completed":false}`. `mail move --mailbox imap://acct/In --id 0042 --to local:///Old/A`: `{"account":"acct","path":["In"],"id":42,"to_account":null,"to_path":["Old","A"]}`. `alarms update --label a --new-label b --time 8:00`: `{"old":"a","label":"b","time":"8:00"}` |
| `outcomes` | `notes delete --id n` for each row of 5.1. Replies: `{"ok":false,"untouched":true,"reason":"event","number":-1728}` gives `NOT_FOUND`, `not_dispatched`; the same with `false`, and without the field, gives `unknown`. `{}` and cut JSON: `NATIVE_FAILURE`, `unknown`. `.Launch`, `.Unsupported`: `not_dispatched`. `.Failed`, `.Timeout`, `.Too_Large`, `.Memory`: `unknown`. Every case makes exactly one call. `notes get` with the same replies has no `write_outcome` |
| `outcome_lines` | Byte for byte. `.Timeout`: `{"ok":false,"code":"TIMEOUT","message":"No answer in time. If macOS shows a permission dialog, answer it. The change may have been made: look before you repeat it.","write_outcome":"unknown"}` and a line break. Reason `attachments` with `untouched`: `{"ok":false,"code":"UNSUPPORTED_OPERATION","message":"The note has attachments. Replacing its text would delete them.","write_outcome":"not_dispatched"}`. Then code, exit and message of every reason in section 3 |
| `bodies` | A loaded body `<b>é</b>` reaches the script as `"body":"<b>\u00e9</b>"`. An empty file gives `"body":""`. `.Too_Large` gives exit 2, `FILE_TOO_LARGE` and `not_dispatched`. `.Failed` and bytes `FF` give `INVALID_ARGUMENT`. No process ran after a failure. `--body x` never calls `load` |
| `change_rows` | An event reply gives the row with `untrusted`. `notes move` with `true` gives exactly `{"ok":true,"data":true}`. With `false` it is `NATIVE_FAILURE`, `unknown`. `alarms list` gives its array with the notice |
| `scripts_mark_once` | In each of the 21 changing scripts `will();` occurs exactly once and `const input` never. In `ALARMS_LIST`, `REQUEST_ACCESSIBILITY` and every script of `scripts.odin` it never occurs |
| `change_permissions` | `calendar create` with 0 and 1, `calendar update` with 4, `reminders create` with 0, `alarms list` with 0, `alarms delete` and `mail delete` with -1743 give exit 4 and the messages in the patch. `permissions request --domain accessibility` with 3 and 1 gives `granted` and `denied` and has no `write_outcome` |
| `change_memory` | As `memory` in the reader, for `calendar create`: each failing allocation gives `.Memory` with empty `out`; `untouched` is true exactly when the fake was not called |

### 7.2 Whole command with a fake Mac

`tests/apple_write/check.py` uses the driver, the fake `osascript` and the fake Mac of `tests/apple_read`. Three small changes there:

- `run_cases(driver, noko, directory, names=None, cases=None)` uses `cases or CASES`.
- `Case.apple` gets `data=None`: with bytes it passes `input=data` instead of `stdin=DEVNULL`.
- `world.js` learns the changes. Each one is logged as `EVENT write KIND JSON` before it takes effect, and the JSON has sorted, fixed keys.

`check.py` loads the reader's file with `importlib.util.spec_from_file_location("apple_read_check", ...)`, because both files are called `check.py`.

Additions to `world.js`, without changing what the reader's cases see:

- `$` becomes `Object.assign(x => x, {...})`. Add `EKEvent.eventWithEventStore`, `EKReminder.reminderWithEventStore`, `NSDictionary.dictionaryWithObjectForKey`, `AXIsProcessTrusted: () => world.trusted === true` and `AXIsProcessTrustedWithOptions`, which logs `EVENT ask accessibility`.
- Events and reminders also have `calendar: {allowsContentModifications}` (false when the world's calendar has `fixed`), `hasRecurrenceRules` (from `repeats`) and `isDetached`. Two world events may share an id. `eventWithIdentifier` and `calendarItemWithIdentifier` return the first match or a nil object.
- The store has `defaultCalendarForNewEvents`, `defaultCalendarForNewReminders` (nil when the world says `no_default`) and the four save and remove methods. A saved new item gets the id `new`.
- Notes: `attachments`, a `body` and the mail properties `readStatus` and `flaggedStatus` whose getter returns a function and whose setter logs. `Note`, `Folder`, `push`, `move` and `delete` on the app and collections. Mailboxes get `exists`.
- `Application.currentApplication()` with `displayNotification`. `Application('System Events')` with one Clock process built from `world.clock = {running, tab, alarms}`; groups have `whose`, the sheet appears after `Add Alarm` or `Edit`, and `Save` changes the list unless `world.clock.stuck`; `keeps_time` closes the sheet without the new time and `slow` applies the change after that many delays.
- `world.fail = {kind, number}` throws that error number right after that write was logged.

| Case | What it shows |
| --- | --- |
| `events` | Create logs title, start and end once and returns the row. Title alone keeps the times. A fixed calendar is `UNSUPPORTED_OPERATION`, an unknown id `NOT_FOUND`, both without a write. With state 4 create works and update is refused. No default calendar |
| `series` | Three days share an id. Update and delete without `--occurrence` give `AMBIGUOUS_TARGET` and no write. With the second day's start only that event is saved. A wrong start is `NOT_FOUND` |
| `reminders` | Create open and completed, rename, complete, delete. The log has one write each |
| `notes` | Create from an argument, a file and standard input; the body in the log is equal. Replace, move, delete, both folder commands. An unknown folder writes nothing |
| `attachments` | Replace is refused and nothing is written. A note without attachments is replaced |
| `mail` | Read, flag, move into a nested mailbox, delete; the log names message and target. An unknown message, mailbox or target writes nothing |
| `notification` | One `displayNotification` with title and body |
| `alarms` | List, create, update, toggle, delete with the returned row. Toggle to the present state writes nothing. Two equal labels, an existing new label, no accessibility permission |
| `clock_labels` | A row without a readable label: `list` and every change are `NATIVE_FAILURE`, nothing is pressed. A genuine empty label is listed |
| `clock_tab` | Another tab, no window and no running Clock: `APP_UNAVAILABLE`, for `list` too. A tab that goes away while the rows are first read: the same for `list` and every change. An empty list on the Alarms tab succeeds |
| `outcome` | Notes with -600 at the start: `not_dispatched`. `world.fail` with -1712 on `push`: `APPLE_EVENT_TIMEOUT`, `unknown`. A stuck Clock sheet: `unknown`. A time that Save did not take: `unknown` after one Save, and a delayed one is returned. A sleeping child with a ten-second limit: `TIMEOUT`, `unknown`, and the child is gone. Exit 1: `unknown`. A missing program: `not_dispatched`. One process record per command |
| `injection` | The body `"}; Application("Mail"); const rest = {"x":"` arrives unchanged, and `EVENT app Mail` is not in the log; that check comes first. `body` is the last key, so unescaped it would be a valid program |
| `body_file` | 1,048,576 bytes are accepted. One more, a missing file, a folder, a FIFO and invalid UTF-8 are refused without a process |
| `shipped` | The real `noko apple` only with arguments that stop before a process: `--help` names `alarms create`; `calendar delete`, `notes create` without a body, and `notes replace --id n --body-file` with a missing file exit 2. HOME stays empty. Never pass a complete valid command here |

Only `injection` may use a double quote in its text, and only `outcome` may expect `unknown`. Otherwise a mutant fails more than one case.

### 7.3 Mutation controls

`tests/apple_write/mutants.py` follows the reader's: one driver per `APPLE_MUTANT`, a clean run before and after, exactly the named case fails, `shipped` is left out. The run is `tests/apple_read/mutation.py`.

| Mutant | Fails |
| --- | --- |
| `unknown_as_clean` (new) | `outcome` |
| `first_occurrence` (new) | `series` |
| `attachments_dropped` (new) | `attachments` |
| `clock_tab_ignored` (new) | `clock_tab` |
| `raw_input` (reader) | `injection` |

With `clock_tab_ignored` the other-tab check must be the first assertion of `clock_tab`.

## 8. The new task

Insert after `verify:apple-read` and append `"verify:apple-write"` to `depends` of `[tasks.test]`. In `verify:apple-read` change `apple:19` to `apple:28`, because both run the same package tests; change nothing else there.

```toml
[tasks."verify:apple-write"]
description = "Verify the changes of noko apple: package boundaries, argument, input, outcome and body tests with fatal bad memory, the real scripts against a fake Mac in JavaScriptCore, the shipped command and mutation controls"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
d="$RAVEN_RUN_DIR"
root="$(pwd -P)"
suite=tests/apple_write
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/connectors/apple --require odin/connectors/registry --forbid odin/connectors/web --forbid odin/connectors/transport --forbid odin/connectors/auth --forbid odin/cmd --forbid vendor
for row in apple:28 registry:2; do
  package="${row%:*}"; count="${row#*:}"
  fixture=$(mktemp -d "$d/$package-tests.XXXXXXXX")
  out=$(cd "$fixture" && TMPDIR="$fixture" odin test "$root/odin/connectors/$package" -vet -o:none -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$d/$package-tests" 2>&1) || { echo "$out"; exit 1; }
  echo "$out"
  echo "$out" | grep -Eq "Finished $count tests"
done
odin build tests/apple_read/driver -vet -o:none -out:"$d/driver"
odin build odin/cmd/noko -vet -vet-packages:main,connector_apple -o:none -out:"$d/noko"
python -B "$suite/check.py" run "$d/driver" "$d/noko" "$d/run"
python -B "$suite/mutants.py" "$d/mutants" "$d/driver"
'''
```

## 9. Implementation instructions

Build-free phase: write everything, run only `odin check PACKAGE -vet -no-entry-point` and the shared `typecheck.py`. Read the safety skill first. Never run `osascript`, `jsc` or `noko`.

1. **Production code.** Apply `production.patch` from the notes directory with `git apply`. Then read every hunk against sections 3 to 5; the patch is a draft and was never run.
2. **Scripts.** Keep them constants without back quotes. `will()` stands directly before the one change. Do not change a script of `scripts.odin` except its head and tail.
3. **Existing tests.** In `apple_test.odin` change the effect check, the visibility of the five helpers and `Fake` as in 7.1. Keep all 19 tests. Add no test procedure to the registry: three gates count two.
4. **`change_test.odin`** by section 7.1, exactly 9 procedures. Write expected text by hand.
5. **Reader's suite.** Make the three changes of 7.2. Then trace each of the reader's 15 cases against the new `world.js`; their expectations must not change.
6. **`tests/apple_write/`**: `check.py` and `mutants.py` by 7.2 and 7.3. At most two cases at once, private HOME and TMPDIR. Neither file names the path of the real `osascript`.
7. **`mise.toml`** by section 8: the new task, one dependency, one number.
8. **Documents.** `ODIN-PACKAGES.md`: the `odin/connectors/apple` paragraph no longer says "read only" and names this page and task. `connectors.md`, row `apple`: what is done and what is open. `noko-connector-guide.md`, "Data on this Mac": one sentence that a local change reports `write_outcome`. `noko-apple-read.md`: A4, and the row "Creating, changing and deleting" of section 10, point here. This page: the status line and each difference.
9. **Checks.** `odin check` for `odin/connectors/apple`, `odin/connectors/registry` and `tests/apple_read/driver`, and for `odin/connectors/apple` with each value of `APPLE_MUTANT`. Then `typecheck.py` with base `8027b1b9425ebfce9e8dc3190d8f9ee4e9383fd7`, and the safety checker.
10. **`notes/implementation.md`.** Every test, case and control as NOT RUN, the points of section 10, and what to look at first: `world.js` in real `jsc`, and the untested scripts.

## 10. Unverified and left open

**Only a real Mac with real accounts can show:**

- that the scripts work in `osascript`: setting properties of EventKit objects, `hasRecurrenceRules` and `isDetached`, `push`, `move` and `delete` in Notes and Mail, and one saved day of a series;
- that adding works with the add-only permission, and what identifier such an event reports;
- **alarms as a whole.** The names `Add Alarm`, `Label`, `Time`, `Save`, `Edit`, `Delete` and the description `Alarm` come from Rust, which tested them only with a fake. If the window differs, the commands fail without a change or with `unknown`;
- that a notification appears: macOS shows it in the name of the script host, or not at all when that is not allowed. The command cannot tell;
- that macOS asks for accessibility, and for which program;
- that changing a shared event tells its guests.

**Gekko gaps**

- A user notification API: ask for permission, post with an identifier, list, dismiss, dismiss all and read the settings (`UNUserNotificationCenter`). It needs a signed app bundle. Safe fallback here: `notifications post` through `osascript`.
- No code is duplicated between Emaki and Bukko in this slice.

**Left open**

| Open | Reason |
| --- | --- |
| `notifications list`, `settings`, `dismiss`, `dismiss-all` | They saw only notifications of Rust's own Swift helper. That helper never asked for permission to notify, and this repository cannot build or sign it. Without it Rust answered `HELPER_UNAVAILABLE` for every notification command |
| Phone calls | Part of Rust's `phone` package, off by default. They need FaceTime button presses or a call to a real person, and their own permission; N45 does not name them |
| Contacts and audio devices | Read operations of the same `phone` area |
| Choosing a calendar or list; all-day events; due dates; repeat rules; changing the following days of a series | Rust could not do it either |
| Attachments of notes; renaming or moving folders | Rust had scripts, but no operation used them |
| Clock in other languages | The names of its buttons are translated |
| Undo or a question before deleting | No connector has one; Notes and Mail keep a trash |
