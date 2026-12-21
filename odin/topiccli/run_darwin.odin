#+build darwin
package topiccli

import tp "../topics"
import store "../topics/store"
import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Process streams are borrowed through run and never closed by it.
Streams :: struct {
	out_fd: i32,
	err_fd: i32,
}

// Source of trusted Unix seconds. The public commands use trusted_clock. Only
// a separate test driver passes another one to run_clock.
Clock :: struct {
	data:   rawptr,
	sample: proc(data: rawptr) -> (secs: u64, ok: bool),
}

system_seconds :: proc(data: rawptr) -> (secs: u64, ok: bool) {
	ns := time.to_unix_nanoseconds(time.now())
	if ns < 0 {return 0, false}
	return u64(ns / 1_000_000_000), true
}

trusted_clock :: proc() -> Clock {
	return Clock{sample = system_seconds}
}

ROOT_HELP :: `Usage: noko topic <action> [options]
Local topic policy for the one MainBot of a private store directory.
Reads
  list      noko topic list --store DIR --bot B [--output text|json]
  show      noko topic show --store DIR --bot B --topic topic:SLUG [--output text|json]
  activity  noko topic activity --store DIR --bot B --topic topic:SLUG --cursor B/topic:SLUG/AFTER --limit N [--output text|json]
Writes, each with WRITE = --profile local --target local --operation noko.topic.ACTION --write --expected R
  create    noko topic create --store DIR --bot B --topic topic:SLUG --title TEXT --order V WRITE
  rename    noko topic rename --store DIR --bot B --topic topic:SLUG --title TEXT WRITE
  reorder   noko topic reorder --store DIR --bot B --topic topic:SLUG --order V --index I WRITE
  pin       noko topic pin --store DIR --bot B --topic topic:SLUG --order V WRITE
  unpin     noko topic unpin --store DIR --bot B --topic topic:SLUG --order V WRITE
  pause     noko topic pause --store DIR --bot B --topic topic:SLUG WRITE
  snooze    noko topic snooze --store DIR --bot B --topic topic:SLUG --until T WRITE
  resume    noko topic resume --store DIR --bot B --topic topic:SLUG WRITE
  settle    noko topic settle --store DIR --bot B --topic topic:SLUG WRITE
  archive   noko topic archive --store DIR --bot B --topic topic:SLUG WRITE
R is the revision seen by the caller, zero for create. V is the order version
returned by the last create, reorder, pin or unpin. Nothing here launches.
Use --help after an action for its notes.
`

READ_NOTE :: "Read only. Nothing is created or repaired. Exit 0 after the whole output is written.\n"
WRITE_NOTE :: "One edit under the store lock. Exit 2 for usage or missing consent, 1 for denial or failure.\nAfter Indeterminate reopen and inspect state and activity before another edit.\n"

@(rodata)
ACTION_HELP := [Action]string {
	.List     = "Usage: noko topic list --store DIR --bot B [--output text|json]\nList topics in display order, pinned first, archives included.\n" + READ_NOTE,
	.Show     = "Usage: noko topic show --store DIR --bot B --topic topic:SLUG [--output text|json]\nShow one topic with its revision. Use that revision as R.\n" + READ_NOTE,
	.Create   = "Usage: noko topic create --store DIR --bot B --topic topic:SLUG --title TEXT --order V WRITE\nAppend an active unpinned topic. R must be 0 and V the current order version, 0 for a new store.\nThe first create binds B to the store for good.\n" + WRITE_NOTE,
	.Rename   = "Usage: noko topic rename --store DIR --bot B --topic topic:SLUG --title TEXT WRITE\nChange the title of an active, paused or snoozed topic. The ID stays.\n" + WRITE_NOTE,
	.Reorder  = "Usage: noko topic reorder --store DIR --bot B --topic topic:SLUG --order V --index I WRITE\nMove to zero-based index I within its pin group.\n" + WRITE_NOTE,
	.Pin      = "Usage: noko topic pin --store DIR --bot B --topic topic:SLUG --order V WRITE\nMove to the end of the pinned group.\n" + WRITE_NOTE,
	.Unpin    = "Usage: noko topic unpin --store DIR --bot B --topic topic:SLUG --order V WRITE\nMove to the end of the unpinned group.\n" + WRITE_NOTE,
	.Pause    = "Usage: noko topic pause --store DIR --bot B --topic topic:SLUG WRITE\nPause an active topic.\n" + WRITE_NOTE,
	.Snooze   = "Usage: noko topic snooze --store DIR --bot B --topic topic:SLUG --until T WRITE\nSnooze an active topic until Unix second T, 1 to 86400 seconds from trusted system time.\n" + WRITE_NOTE,
	.Resume   = "Usage: noko topic resume --store DIR --bot B --topic topic:SLUG WRITE\nResume a paused topic, or a snoozed topic at or after its deadline. Time alone changes nothing.\n" + WRITE_NOTE,
	.Settle   = "Usage: noko topic settle --store DIR --bot B --topic topic:SLUG WRITE\nSettle an active, paused or snoozed topic.\n" + WRITE_NOTE,
	.Archive  = "Usage: noko topic archive --store DIR --bot B --topic topic:SLUG WRITE\nArchive a topic permanently. The store stays bound to B.\n" + WRITE_NOTE,
	.Activity = "Usage: noko topic activity --store DIR --bot B --topic topic:SLUG --cursor B/topic:SLUG/AFTER --limit N [--output text|json]\nPrint up to N events after sequence AFTER, N from 1 to 32, AFTER 0 from the start.\nThe cursor must name the same bot and topic. After an expiry restart at the reported value.\n" + READ_NOTE,
}

USAGE_ERROR :: "noko: error: invalid topic arguments, see noko topic --help\n"
WRITE_ERROR :: "noko: error: writing the result failed, a committed edit may be hidden, reopen and inspect\n"
CLOCK_ERROR :: "noko: error: trusted system time is unavailable or out of range\n"
OPEN_ERROR :: "noko: error: topic store directory could not be opened\n"

diagnostic :: proc(r: tp.Reason) -> string {
	switch r {
	case .None:
		return ""
	case .Invalid, .Invalid_Topic, .Invalid_Title:
		return "noko: error: topic request is invalid\n"
	case .Wrong_Bot:
		return "noko: error: topic store belongs to another main bot\n"
	case .Missing:
		return "noko: error: topic or topic policy not found\n"
	case .Duplicate:
		return "noko: error: topic id or title already exists\n"
	case .Stale:
		return "noko: error: topic revision is stale\n"
	case .Stale_Order:
		return "noko: error: topic order version is stale\n"
	case .Scope_Mismatch:
		return "noko: error: topic scope does not match\n"
	case .No_Op:
		return "noko: error: the edit would change nothing\n"
	case .Illegal_Transition:
		return "noko: error: the topic lifecycle does not allow this edit\n"
	case .Not_Active:
		return "noko: error: topic is not active\n"
	case .Not_Due:
		return "noko: error: snooze deadline has not been reached\n"
	case .Bad_Deadline:
		return "noko: error: snooze deadline is outside 1 to 86400 seconds\n"
	case .Clock_Regressed:
		return "noko: error: trusted time is before the last timed edit\n"
	case .Conflict:
		return "noko: error: request id is bound elsewhere\n"
	case .Limit:
		return "noko: error: topic limit reached\n"
	case .Admission_Full:
		return "noko: error: admission receipt table is full\n"
	case .Overflow:
		return "noko: error: a version counter is at its limit\n"
	case .Cursor_Future:
		return "noko: error: cursor is ahead of the topic history\n"
	case .Cursor_Expired:
		return "noko: error: cursor history has expired\n"
	case .Busy:
		return "noko: error: topic store is locked\n"
	case .Unsafe:
		return "noko: error: topic store directory or files are not private\n"
	case .Unsupported:
		return "noko: error: topic store durability or version is unsupported\n"
	case .Corrupt:
		return "noko: error: topic store data is invalid\n"
	case .Out_Of_Memory:
		return "noko: error: out of memory\n"
	case .IO:
		return "noko: error: topic store io failed\n"
	case .Indeterminate:
		return "noko: error: the edit may be committed, reopen and inspect state and activity before another edit\n"
	}
	return "noko: error: topic store io failed\n"
}

// Write all bytes, retrying interrupted and short writes.
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	retries := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 {
			if posix.errno() == .EINTR && retries < 16 {
				retries += 1
				continue
			}
			return false
		}
		if n == 0 {
			return false
		}
		done += int(n)
	}
	return true
}

write_str :: proc(fd: i32, s: string) -> bool {
	return write_all(fd, transmute([]u8)s)
}

// Result of one run, for the process exit and for typed replay.
Outcome :: struct {
	code:   int, // process exit status
	reason: tp.Reason,
	calls:  int, // store calls issued, zero for every denial before IO
	order:  tp.Order_Version,
	view:   tp.View,
	page:   tp.Page,
}

// Perform exactly one store call for a parsed request and render a success
// into out. dir is a borrowed private directory descriptor.
execute :: proc(req: ^Request, dir: i32, now: tp.Tick, out: ^Out, allocator: mem.Allocator) -> (o: Outcome) {
	switch req.action {
	case .List:
		views: [tp.MAX_TOPICS]tp.View
		n, why := store.list(dir, req.bot, &views, allocator)
		o.calls, o.reason = 1, why
		if why == .None {render_list(out, req.bot, &views, n, req.json)}
	case .Show:
		v, why := store.get(dir, req.bot, req.topic, allocator)
		o.calls, o.reason, o.view = 1, why, v
		if why == .None {render_show(out, req.bot, &o.view, req.json)}
	case .Activity:
		o.page = store.history(dir, req.topic, req.cursor, req.limit, allocator)
		o.calls, o.reason = 1, o.page.reason
		if o.reason == .None {render_page(out, req, &o.page)}
	case .Create, .Rename, .Reorder, .Pin, .Unpin, .Pause, .Snooze, .Resume, .Settle, .Archive:
		op: tp.Op
		switch req.action {
		case .Create: op = tp.Create{req.title}
		case .Rename: op = tp.Rename{req.title}
		case .Reorder: op = tp.Reorder{req.index}
		case .Pin: op = tp.Pin{}
		case .Unpin: op = tp.Unpin{}
		case .Pause: op = tp.Pause{}
		case .Snooze: op = tp.Snooze{now = now, until = req.until}
		case .Resume: op = tp.Resume{now = now}
		case .Settle: op = tp.Settle{}
		case .Archive: op = tp.Archive{}
		case .List, .Show, .Activity: return Outcome{code = 1, reason = .Invalid}
		}
		key := tp.Key{req.bot, req.topic, req.expected}
		when MUTANT == "drop_expected" {
			if seen, why := store.get(dir, req.bot, req.topic, allocator); why == .None {key.revision = seen.revision}
		}
		r := store.apply(dir, tp.Command{bot = req.bot, target = req.topic, key = key, order = req.order, op = op}, allocator)
		o.calls, o.reason, o.view, o.order = 1, r.reason, r.view, r.order
		if r.reason == .None {render_write(out, req.bot, &o.view, o.order)}
	}
	o.code = 0 if o.reason == .None else 1
	if out.over && o.code == 0 {o.code, o.reason = 1, .IO}
	return
}

fail :: proc(s: Streams, r: tp.Reason, o: ^Outcome) {
	_ = write_str(s.err_fd, diagnostic(r))
	#partial switch r {
	case .Stale_Order:
		line: [64]u8
		w := Out{data = line[:]}
		out_str(&w, "noko: current order version ")
		out_u64(&w, u64(o.order))
		out_str(&w, "\n")
		_ = write_all(s.err_fd, out_bytes(&w))
	case .Cursor_Expired:
		line: [64]u8
		w := Out{data = line[:]}
		out_str(&w, "noko: restart after ")
		out_u64(&w, u64(o.page.oldest) - 1)
		out_str(&w, "\n")
		_ = write_all(s.err_fd, out_bytes(&w))
	}
}

// Run one topic command with an explicit clock and report the outcome.
run_clock :: proc(args: []string, s: Streams, clock: Clock, allocator := context.allocator) -> (o: Outcome) {
	req, usage := parse(args)
	switch usage {
	case .Bad:
		_ = write_str(s.err_fd, USAGE_ERROR)
		o.code = 2
		return
	case .Help_Root:
		if !write_str(s.out_fd, ROOT_HELP) {
			_ = write_str(s.err_fd, WRITE_ERROR)
			o.code = 1
		}
		return
	case .Help_Action:
		if !write_str(s.out_fd, ACTION_HELP[req.action]) {
			_ = write_str(s.err_fd, WRITE_ERROR)
			o.code = 1
		}
		return
	case .None:
	}

	// Time is sampled only for the two timed edits, after the whole request
	// was admitted and before storage is opened.
	now: tp.Tick
	if req.action == .Snooze || req.action == .Resume {
		secs, ok := clock.sample(clock.data)
		if !ok || secs > u64(tp.MAX_TICK) {
			_ = write_str(s.err_fd, CLOCK_ERROR)
			o.code = 1
			return
		}
		now = tp.Tick(secs)
	}

	buf, aerr := make([]u8, OUT_CAP, allocator)
	if aerr != nil {
		o.code, o.reason = 1, .Out_Of_Memory
		fail(s, o.reason, &o)
		return
	}
	defer delete(buf, allocator)
	path, perr := strings.clone_to_cstring(req.store, allocator)
	if perr != nil {
		o.code, o.reason = 1, .Out_Of_Memory
		fail(s, o.reason, &o)
		return
	}
	defer delete(path, allocator)
	fd := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		_ = write_str(s.err_fd, OPEN_ERROR)
		o.code = 1
		return
	}
	defer posix.close(fd)

	out := Out{data = buf}
	o = execute(&req, i32(fd), now, &out, allocator)
	if o.code != 0 {
		fail(s, o.reason, &o)
		return
	}
	if !write_all(s.out_fd, out_bytes(&out)) {
		_ = write_str(s.err_fd, WRITE_ERROR)
		o.code = 1
	}
	return
}

// Run one topic command against the trusted system clock. Exit 0 on success,
// 2 for usage or missing consent and 1 for denial or failure.
run :: proc(args: []string, s: Streams, allocator := context.allocator) -> int {
	return run_clock(args, s, trusted_clock(), allocator).code
}

process_main :: proc(args: []string) -> int {
	return run(args, Streams{out_fd = 1, err_fd = 2})
}
