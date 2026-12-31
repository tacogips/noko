#+build darwin
// The Timeline screen of the Noko app: what one run did, step by step, read
// from its journal without the owner lock. It follows default runs and exact
// instance sessions through their read-only stores.
package timeline_screen

import appmodel "../../appmodel"
import appshell "../../appshell"
import runs_screen "../runs"
import runhost "../../runhost"
import rs "../../runstate"
import runstore "../../runstore"
import runtrace "trace"
import markdown "markdown"

// Test only. Empty in every shipped build.
MUTANT :: #config(TIMELINE_SCREEN_MUTANT, "")

ID :: "timeline"

SCREEN :: appshell.Screen {
	title = "Timeline",
	source = {
		id          = ID,
		open        = source_open,
		read        = source_read,
		act         = source_act,
		desktop_act = source_desktop_act,
		close       = source_close,
		visible_ms  = 1000,
		hidden_ms   = 5000,
	},
	create = screen_create,
	destroy = screen_destroy,
	build = screen_build,
	event = screen_event,
	uses = runs_screen.ID,
}

VERB_SHOW :: u8(1)
@(private)
VERB_SHOW_INSTANCE :: u8(2)
ATTEMPT_BITS :: 13 // attempt numbers are at most 2*(4096-1) = 8190
MAX_RUN :: u64(1) << 43 - 1

@(private)
ATTEMPT_MASK :: u64(1) << ATTEMPT_BITS - 1

// 0 means nothing. attempt 0: no step selected.
show_key :: proc "contextless" (run, attempt: u64) -> (key: u64, ok: bool) {
	if run == 0 {return 0, true}
	if run > MAX_RUN || attempt > ATTEMPT_MASK {return 0, false}
	return run << ATTEMPT_BITS | attempt, true
}

show_parts :: proc "contextless" (key: u64) -> (run, attempt: u64) {
	return key >> ATTEMPT_BITS, key & ATTEMPT_MASK
}

Output_State :: enum u8 {
	None, // no step is selected
	Pending, // the step has not ended
	Not_Stored, // literal and pass steps, or a step without output
	Shown,
	Damaged, // size, digest, mode or encoding is wrong
	Unreadable,
	Withheld, // the verified bytes could not be safely redacted
}

Event_Line :: struct {
	row:  runhost.Event_Row,
	at:   u64, // ms from the start
	step: u32, // valid when row.has_key
}

Step_Row :: struct {
	using entry: runtrace.Attempt,
	ordinal:     u32, // 1 for the first shown attempt of its ticket
}

// One immutable snapshot, all in the arena of the draft.
Data :: struct {
	instance: appmodel.Instance_Run, // zero for a default run
	stamp: appmodel.Desktop_Stamp, // scope of an instance open
	run:      u64, // 0: nothing is followed yet
	attempt:  u64, // the step whose output this is
	recorded: bool, // false: the run has no journal yet
	revision: u64,
	ending:   rs.Cause,
	open:     bool, // runtrace.trace_open
	now:      u64, // offset: the clock while open, else the last event
	attempts: []Step_Row, // lifetime: snapshot arena; in order of issue
	omitted:  int,
	step_count: int, // rows of attempts with ordinal 1, counted when published
	steps:    []string, // lifetime: snapshot arena; by step index, empty when unknown
	events:   []Event_Line, // lifetime: snapshot arena; oldest first
	output:   Output_State,
	lines:    []string, // lifetime: snapshot arena; Shown: wrapped output
	styles:   []markdown.Style, // parallel to lines, owned by the snapshot
	output_ticket: u64, // action observed by the reader when it published
	output_key: Output_Key, // full identity of this output observation
}

File_State :: enum u8 {
	Read,
	Missing,
	Refused,
	Failed,
}

// Identity of a journal file: a change means new content.
Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

// The effects of the reader. Production binds runstore and the run folders.
Store :: struct {
	user:    rawptr, // lifetime: the caller keeps it past reader_close
	stamp:   proc(user: rawptr, home: string, run: u64) -> (Stamp, File_State),
	journal: proc(user: rawptr, home: string, run: u64, observe: runstore.Observer, ctx: rawptr) -> (rs.Header, runstore.Reason),
	file:    proc(user: rawptr, home: string, run: u64, name: string, buf: []u8) -> (int, File_State),
	now_ms:  proc(user: rawptr) -> u64, // the clock of the journal
}
