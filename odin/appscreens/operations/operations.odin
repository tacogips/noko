#+build darwin
// The Operations screen of the Noko app: how many runs are active, waiting and
// failed, which need a person, and the log of the app's own background service.
// docs/migration/noko-app-runs.md, sections 5.4 and 8.
package operations_screen

import appmodel "../../appmodel"
import appshell "../../appshell"
import runs_screen "../runs"

// Test only. Empty in every shipped build.
MUTANT :: #config(OPERATIONS_SCREEN_MUTANT, "")

@(private)
ID :: "operations"

SCREEN :: appshell.Screen {
	title = "Operations",
	source = {
		id         = ID,
		open       = source_open,
		read       = source_read,
		act        = source_act,
		close      = source_close,
		visible_ms = 2000,
		hidden_ms  = 30000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
	refresh = refresh_local,
	uses = runs_screen.ID,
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
	overview_problem: appmodel.Problem,
	local: ^Local_Data, // lifetime: snapshot arena, nil for overview-only reads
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
	Replaced, // rotated away between its open and its check
}

Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

// The verified logs folder of one attempt.
Log_Folder :: struct {
	fd:     i32,
	device: u64,
}

// One attempt opens the folder once and each file at most once, so that the
// marks and the bytes of a file come from one descriptor. Nothing is kept
// between attempts. A state of Read hands over a descriptor to close.
// close gives the descriptor up even when it fails and reports that with false.
Store :: struct {
	user:   rawptr, // lifetime: the caller keeps it past reader_close
	folder: proc(user: rawptr, home: string) -> (folder: Log_Folder, state: File_State),
	open:   proc(user: rawptr, folder: Log_Folder, which: Which) -> (fd: i32, stamp: Stamp, state: File_State),
	// The last len(buf) bytes of a file of size bytes. whole: it starts at buf[0].
	tail:   proc(user: rawptr, fd: i32, size: u64, buf: []u8) -> (n: int, whole: bool, state: File_State),
	close:  proc(user: rawptr, fd: i32) -> bool,
}
