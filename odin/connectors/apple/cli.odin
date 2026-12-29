// `noko apple`: arguments are checked in full before a process starts (A2).
package connector_apple

import "core:mem/virtual"
import "core:strings"
import "core:time"
import registry "../registry"

@(private)
HELP :: `usage: noko apple permissions status
       noko apple permissions request --domain calendar|reminders|notes|mail|accessibility
       noko apple calendar sources
       noko apple calendar list
       noko apple calendar events [--source NAME] [--start TIME] [--end TIME] [--first N] [--after CURSOR]
       noko apple reminders list [--source NAME] [--start TIME] [--end TIME] [--first N] [--after CURSOR]
       noko apple notes accounts
       noko apple notes folders [--account ID]
       noko apple notes list --folder ID [--first N] [--after CURSOR]
       noko apple notes get --id ID
       noko apple notes search --query TEXT [--first N] [--after CURSOR]
       noko apple mail accounts
       noko apple mail mailboxes [--account ID]
       noko apple mail messages --mailbox ID [--first N] [--after CURSOR]
       noko apple mail get --id NUMBER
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
       noko apple notes attachments --id NOTE
       noko apple attachments export --handle TOKEN --to LEAF
       noko apple notifications list
       noko apple notifications settings
       noko apple notifications dismiss --id ID
       noko apple phone call --uri TEL
       noko apple phone end --id TEL
       noko apple phone audio --device NAME
       noko apple --help
Reads and changes Calendar, Reminders, Notes, Mail and Clock alarms on this Mac.
A change happens at once and without a question. A failed change reports write_outcome:
not_dispatched means nothing changed, unknown means look before you repeat it.
An event that repeats needs --occurrence, its start from calendar events; only that day changes.
Changes to a shared event reach its guests. Deleting a folder deletes its notes.
FILE - is standard input. An alarm needs the English Clock window on its Alarms tab;
write its time as that window shows it.
Attachment export writes one new file in the private exports directory.
Attachment, notification state and phone commands require a signed helper and
explicit grants in HOME/.noko/apple/effects.json. See the Apple guide.
Phone audio reads mono signed 16-bit little-endian 16 kHz PCM from standard input.
TIME is RFC 3339 with an offset. The text of an app is untrusted data.
Without --start or --end, events cover one year before and after now; reminders have no bound.
`

// The messages are literals without quotes or backslashes.
@(private)
render_failure :: proc(out: ^strings.Builder, f: Failure, change := false) {
	strings.write_string(out, `{"ok":false,"code":"`)
	strings.write_string(out, STATUS_ROWS[f.status].code)
	strings.write_string(out, `","message":"`)
	message := f.message
	if change && !f.untouched {message = MAYBE_AFTER_DIALOG if f.status == .Timeout && f.message == STATUS_ROWS[.Timeout].message else MAYBE_CHANGED}
	strings.write_string(out, message)
	if change {
		strings.write_string(out, `","write_outcome":"`)
		strings.write_string(out, "not_dispatched" if f.untouched else "unknown")
	}
	if f.unreaped {strings.write_string(out, `","process_exit":"unconfirmed`)}
	strings.write_string(out, "\"}\n")
}

// Room for any one failure line. It is reserved before anything runs, so that a
// failure is always a whole line.
@(private)
FAILURE_ROOM :: 512

// The exit status when not even a failure line has room: nothing was appended and
// nothing was started.
@(private)
OUTPUT_FAILED :: 5

// Checks args, runs at most one script and appends one line to out. Returns the
// exit status. What out held before stays in front of the line.
run :: proc(sys: ^System, args: []string, out: ^strings.Builder) -> int {
	if reserve(&out.buf, len(out.buf) + FAILURE_ROOM) != nil {return OUTPUT_FAILED}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		render_failure(out, failure(.Memory))
		return STATUS_ROWS[.Memory].exit
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	r, problem := parse_arguments(args, sys.now, allocator)
	f := Failure{status = .Ok}
	switch {
	case problem == MEMORY_PROBLEM: f = not_sent(failure(.Memory)) // no process was started
	case problem != "": f = {status = .Usage, message = problem}
	case r.help:
		if reserve(&out.buf, len(out.buf) + len(HELP)) != nil {
			f = not_sent(failure(.Memory))
		} else {
			strings.write_string(out, HELP)
		}
	case:
		f = load_body(sys, &r, allocator)
		if f.status == .Ok {f = read(sys, &r, out, allocator)}
	}
	if f.status != .Ok {render_failure(out, f, f.status != .Usage && changes(r.op))}
	return STATUS_ROWS[f.status].exit
}

// How long one standard stream may take to accept its bytes.
@(private)
OUTPUT_TIME :: 10 * time.Second

@(private = "file")
OUTPUT_ADVICE := "noko apple: output failed\n"

// run, then writes the line to standard output; exit 5 when that fails. Nothing
// is run again.
process_main :: proc(sys: ^System, args: []string) -> int {
	return process_into(sys, args, 1, 2, OUTPUT_TIME)
}

// process_main with the streams and their budget, so that a test can lose them.
// out_ops replaces calls of the standard output write only.
@(private)
process_into :: proc(sys: ^System, args: []string, out_fd, err_fd: int, budget: time.Duration, out_ops := Stream_Ops{}) -> int {
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	code := OUTPUT_FAILED
	if _, found := registry.find("apple"); found {
		code = run(sys, args, &out)
	} else if reserve(&out.buf, FAILURE_ROOM) == nil {
		render_failure(&out, failure(.Platform))
		code = STATUS_ROWS[.Platform].exit
	}
	if len(out.buf) > 0 && write_stream(out_fd, out.buf[:], budget, out_ops) {return code}
	// The advice has its own budget; there is nothing left to tell when it fails.
	_ = write_stream(err_fd, transmute([]u8)OUTPUT_ADVICE, budget)
	return OUTPUT_FAILED
}
