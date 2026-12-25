#+build darwin
// The Operations screen of the Noko app: how many runs are active, waiting and
// failed, which need a person, and the log of the app's own background service.
// docs/migration/noko-app-runs.md, sections 5.4 and 8.
package operations_screen

import appshell "../../appshell"

// Test only. Empty in every shipped build.
MUTANT :: #config(OPERATIONS_SCREEN_MUTANT, "")

@(private)
ID :: "operations"
@(private)
RUNS_ID :: "runs" // the source of the Runs screen

SCREEN :: appshell.Screen {
	title = "Operations",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		close      = source_close,
		visible_ms = 2000,
		hidden_ms  = 30000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
}

MAX_TAIL :: 64 * 1024
MAX_ENTRIES :: 512
MAX_SERVICES :: 16

Text :: struct {
	bytes: [64]u8,
	n:     u8,
}

Entry :: struct {
	name, event, detail: Text, // detail.n 0: null
}

Service :: struct {
	last:     Entry,
	restarts: int, // in the shown tail
}

Data :: struct {
	entries:  []Entry, // lifetime: snapshot arena; newest first
	services: []Service, // lifetime: snapshot arena; ordered by name
	skipped:  int, // lines that are not in the format
	cut:      bool, // older lines exist that are not shown
	absent:   bool, // no log yet
}

text_of :: proc "contextless" (t: ^Text) -> string {
	return string(t.bytes[:t.n])
}

Which :: enum u8 {
	Current,
	Rotated,
}

File_State :: enum u8 {
	Read,
	Missing,
	Refused,
	Failed,
}

Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

Store :: struct {
	user:  rawptr, // lifetime: the caller keeps it past reader_close
	stamp: proc(user: rawptr, home: string, which: Which) -> (Stamp, File_State),
	// The last len(buf) bytes. whole: the file starts at buf[0].
	tail:  proc(user: rawptr, home: string, which: Which, buf: []u8) -> (n: int, whole: bool, state: File_State),
}
