#+build darwin
package topiccli

import tp "../topics"
import store "../topics/store"
import wb "../workboard"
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

// Trusted lazy lookups of the repository grammar, installed by the process. The
// parser, renderer and explicit selector form never call them. Registration
// performs no IO. Paths are written into caller buffers.
Host :: struct {
	data:            rawptr,
	permission:      proc(data: rawptr, req: Permission_Request, allocator: mem.Allocator) -> Permission_Result,
	// Open or create the private default store. The caller closes it.
	open_default:    proc(data: rawptr) -> (fd: i32, ok: bool),
	// Resolve a path against the invocation directory.
	absolute:        proc(data: rawptr, path: string, out: []u8) -> (n: int, ok: bool),
	// The worktree root of a local repository.
	repository_root: proc(data: rawptr, path: string, out: []u8) -> (n: int, ok: bool),
}

@(private)
installed_host: Host

host_install :: proc "contextless" (h: Host) {
	installed_host = h
}

ROOT_HELP :: `Usage: noko topic <action> [options]
Local topic policy for the one MainBot of a private store directory.
Local defaults, store under the trusted home
  list      noko topic list --output text|json
  show      noko topic show SLUG
  create    noko topic create SLUG [--repo PATH | --project [PATH]] [--sync-mode bundle|presynced] [POLICY]
  set-policy noko topic set-policy SLUG [--sync-mode bundle|presynced] [POLICY]
SLUG may replace --topic in a complete create, show or set-policy below.
Reads
  list      noko topic list --store DIR --bot B [--output text|json]
  show      noko topic show --store DIR --bot B --topic topic:SLUG [--output text|json]
  activity  noko topic activity --store DIR --bot B --topic topic:SLUG --cursor B/topic:SLUG/AFTER --limit N [--output text|json]
Writes, each with WRITE = --profile local --target local --operation noko.topic.ACTION --write --expected R
  create    noko topic create --store DIR --bot B --topic topic:SLUG --title TEXT --order V [POLICY] WRITE
  set-policy noko topic set-policy --store DIR --bot B --topic topic:SLUG [POLICY] WRITE
  rename    noko topic rename --store DIR --bot B --topic topic:SLUG --title TEXT WRITE
  reorder   noko topic reorder --store DIR --bot B --topic topic:SLUG --order V --index I WRITE
  pin       noko topic pin --store DIR --bot B --topic topic:SLUG --order V WRITE
  unpin     noko topic unpin --store DIR --bot B --topic topic:SLUG --order V WRITE
  pause     noko topic pause --store DIR --bot B --topic topic:SLUG WRITE
  snooze    noko topic snooze --store DIR --bot B --topic topic:SLUG --until T WRITE
  resume    noko topic resume --store DIR --bot B --topic topic:SLUG WRITE
  settle    noko topic settle --store DIR --bot B --topic topic:SLUG WRITE
  archive   noko topic archive --store DIR --bot B --topic topic:SLUG WRITE
POLICY = [--allow-delegate-tag TAG]... [--allow-node ENV]... [--local-only] [--preferred-workflow ID]...
R is the revision seen by the caller, zero for create. V is the order version
returned by the last create, reorder, pin or unpin. Nothing here launches.
Use --help after an action for its notes.
`

READ_NOTE :: "Read only. Nothing is created or repaired. Exit 0 after the whole output is written.\n"
WRITE_NOTE :: "One edit under the store lock. Exit 2 for usage or missing consent, 1 for denial or failure.\nAfter Indeterminate reopen and inspect state and activity before another edit.\n"

POLICY_NOTE :: "POLICY = [--allow-delegate-tag TAG]... [--allow-node ENV]... [--local-only] [--preferred-workflow ID]...\nUp to 8 distinct entries per list, 64 bytes each. Omitted settings return to the defaults.\nNo --allow-node and no --local-only means no node filter. --local-only excludes every remote node.\nWith --topic, --sync-mode is refused. A positional SLUG changes it on a repository topic. Settings grant no launch.\n"
LOCAL_NOTE :: "Local: noko topic ACTION SLUG uses the default store. --sync-mode bundle|presynced needs a repository.\n"

@(rodata)
ACTION_HELP := [Action]string {
	.List     = "Usage: noko topic list --store DIR --bot B [--output text|json]\nList topics in display order, pinned first, archives included.\nWith only --output, list the default store. Its first read adds topic:general.\n" + READ_NOTE,
	.Show     = "Usage: noko topic show --store DIR --bot B --topic topic:SLUG [--output text|json]\nShow one topic with its revision. Use that revision as R.\n" + LOCAL_NOTE + READ_NOTE,
	.Create   = "Usage: noko topic create --store DIR --bot B --topic topic:SLUG --title TEXT --order V WRITE\nAppend an active unpinned topic. R must be 0 and V the current order version, 0 for a new store.\nThe first create binds B to the store for good.\n" + LOCAL_NOTE + POLICY_NOTE + WRITE_NOTE,
	.Rename   = "Usage: noko topic rename --store DIR --bot B --topic topic:SLUG --title TEXT WRITE\nChange the title of an active, paused or snoozed topic. The ID stays.\n" + WRITE_NOTE,
	.Reorder  = "Usage: noko topic reorder --store DIR --bot B --topic topic:SLUG --order V --index I WRITE\nMove to zero-based index I within its pin group.\n" + WRITE_NOTE,
	.Pin      = "Usage: noko topic pin --store DIR --bot B --topic topic:SLUG --order V WRITE\nMove to the end of the pinned group.\n" + WRITE_NOTE,
	.Unpin    = "Usage: noko topic unpin --store DIR --bot B --topic topic:SLUG --order V WRITE\nMove to the end of the unpinned group.\n" + WRITE_NOTE,
	.Pause    = "Usage: noko topic pause --store DIR --bot B --topic topic:SLUG WRITE\nPause an active topic.\n" + WRITE_NOTE,
	.Snooze   = "Usage: noko topic snooze --store DIR --bot B --topic topic:SLUG --until T WRITE\nSnooze an active topic until Unix second T, 1 to 86400 seconds from trusted system time.\n" + WRITE_NOTE,
	.Resume   = "Usage: noko topic resume --store DIR --bot B --topic topic:SLUG WRITE\nResume a paused topic, or a snoozed topic at or after its deadline. Time alone changes nothing.\n" + WRITE_NOTE,
	.Settle   = "Usage: noko topic settle --store DIR --bot B --topic topic:SLUG WRITE\nSettle an active, paused or snoozed topic.\n" + WRITE_NOTE,
	.Archive  = "Usage: noko topic archive --store DIR --bot B --topic topic:SLUG WRITE\nArchive a topic permanently. The store stays bound to B.\n" + WRITE_NOTE,
	.Set_Policy = "Usage: noko topic set-policy --store DIR --bot B --topic topic:SLUG [POLICY] WRITE\nReplace all delegation settings of an active, paused or snoozed topic.\n" + LOCAL_NOTE + POLICY_NOTE + WRITE_NOTE,
	.Activity = "Usage: noko topic activity --store DIR --bot B --topic topic:SLUG --cursor B/topic:SLUG/AFTER --limit N [--output text|json]\nPrint up to N events after sequence AFTER, N from 1 to 32, AFTER 0 from the start.\nThe cursor must name the same bot and topic. After an expiry restart at the reported value.\n" + READ_NOTE,
}

USAGE_ERROR :: "noko: error: invalid topic arguments, see noko topic --help\n"
REPOSITORY_ERROR :: "noko: error: --sync-mode requires a repository topic, repository topics are not supported\n"
WRITE_ERROR :: "noko: error: writing the result failed, a committed edit may be hidden, reopen and inspect\n"
CLOCK_ERROR :: "noko: error: trusted system time is unavailable or out of range\n"
OPEN_ERROR :: "noko: error: topic store directory could not be opened\n"
REMOTE_REF_ERROR :: "noko: error: remote-ref sync mode is unsupported in this build\n"
NOT_REPOSITORY_ERROR :: "noko: error: sync mode requires a repository topic\n"
HOST_ERROR :: "noko: error: local topic support is unavailable\n"
DEFAULT_STORE_ERROR :: "noko: error: default topic store needs a private directory under an absolute HOME\n"
PATH_ERROR :: "noko: error: project path could not be resolved\n"
REPOSITORY_PATH_ERROR :: "noko: error: path is not a git repository\n"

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
	case .Not_Repository:
		return NOT_REPOSITORY_ERROR
	case .Remote_Ref_Unsupported:
		return REMOTE_REF_ERROR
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

// A pristine default store gains General on its first list or show of General.
@(private)
seed_on_read :: proc(req: ^Request, dir: i32, allocator: mem.Allocator) -> tp.Reason {
	if !req.local {return .None}
	if req.action == .Show {
		general, ok := wb.topic_make(tp.GENERAL_ID)
		if !ok || req.topic != general {return .None}
	}
	// A bound store needs no writer lock.
	views: [tp.MAX_TOPICS]tp.View
	n, why := store.list(dir, req.bot, &views, allocator)
	if why != .None || n > 0 {return why}
	return store.seed_default(dir, req.bot, allocator)
}

// Perform exactly one store call for a parsed request and render a success
// into out. dir is a borrowed private directory descriptor. A first default
// read may publish General before its call.
execute :: proc(req: ^Request, dir: i32, now: tp.Tick, out: ^Out, allocator: mem.Allocator, repository := tp.Repository_Request{}) -> (o: Outcome) {
	switch req.action {
	case .List:
		views: [tp.MAX_TOPICS]tp.View
		if o.reason = seed_on_read(req, dir, allocator); o.reason != .None {break}
		n, why := store.list(dir, req.bot, &views, allocator)
		o.calls, o.reason = 1, why
		if why != .None {break}
		if req.local {
			render_local_list(out, &views, n, req.json)
		} else {
			render_list(out, req.bot, &views, n, req.json)
		}
	case .Show:
		if o.reason = seed_on_read(req, dir, allocator); o.reason != .None {break}
		v, why := store.get(dir, req.bot, req.topic, allocator)
		o.calls, o.reason, o.view = 1, why, v
		if why != .None {break}
		if req.local {
			render_local_show(out, &o.view)
		} else {
			render_show(out, req.bot, &o.view, req.json)
		}
	case .Activity:
		o.page = store.history(dir, req.topic, req.cursor, req.limit, allocator)
		o.calls, o.reason = 1, o.page.reason
		if o.reason == .None {render_page(out, req, &o.page)}
	case .Create, .Rename, .Reorder, .Pin, .Unpin, .Pause, .Snooze, .Resume, .Settle, .Archive, .Set_Policy:
		op: tp.Op
		switch req.action {
		case .Create: op = tp.Create{title = req.title, policy = req.policy, repository = repository}
		case .Set_Policy: op = tp.Set_Policy{policy = req.policy, sync = req.sync}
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
		if req.local {
			r := store.apply_default(dir, req.bot, req.topic, op, allocator)
			o.calls, o.reason, o.view, o.order = 1, r.reason, r.view, r.order
			if r.reason == .None && req.action == .Create {render_local_created(out, &o.view)}
			break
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

// Resolve the repository metadata of a positional create before any store
// access. An empty error means success.
@(private)
resolve_repository :: proc(req: ^Request, host: Host) -> (q: tp.Repository_Request, error: string) {
	q.sync = req.sync
	if !req.positional || req.action != .Create {return}
	q.kind = req.variant == .Repo ? tp.Topic_Kind.Git_Repo : tp.Topic_Kind.Project
	if req.path == "" {return}
	resolve := req.variant == .Repo ? host.repository_root : host.absolute
	if resolve == nil {return {}, HOST_ERROR}
	buf: [tp.MAX_ROOT]u8
	n, ok := resolve(host.data, req.path, buf[:])
	failure := req.variant == .Repo ? REPOSITORY_PATH_ERROR : PATH_ERROR
	if !ok || n < 1 || n > len(buf) {return {}, failure}
	q.root, ok = tp.root_make(string(buf[:n]))
	if !ok {return {}, failure}
	return
}

// Run one topic command with an explicit clock and report the outcome.
run_clock :: proc(args: []string, s: Streams, clock: Clock, allocator := context.allocator) -> (o: Outcome) {
	return run_host(args, s, clock, installed_host, allocator)
}

// Run one topic command with explicit trusted lookups.
run_host :: proc(args: []string, s: Streams, clock: Clock, host: Host, allocator := context.allocator) -> (o: Outcome) {
	if len(args) > 0 && args[0] == "permission" {
		return Outcome{code = run_permission(args[1:], s, host, allocator)}
	}
	req, usage := parse(args)
	switch usage {
	case .Bad:
		_ = write_str(s.err_fd, USAGE_ERROR)
		o.code = 2
		return
	case .Repository_Required:
		_ = write_str(s.err_fd, REPOSITORY_ERROR)
		o.code = 2
		return
	case .Unsupported_Mode:
		_ = write_str(s.err_fd, REMOTE_REF_ERROR)
		o.code, o.reason = 1, .Remote_Ref_Unsupported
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
	repository, resolve_error := resolve_repository(&req, host)
	if resolve_error != "" {
		_ = write_str(s.err_fd, resolve_error)
		o.code = 1
		return
	}
	fd: i32 = -1
	if req.local {
		if host.open_default == nil {
			_ = write_str(s.err_fd, HOST_ERROR)
			o.code = 1
			return
		}
		opened, ok := host.open_default(host.data)
		if !ok {
			_ = write_str(s.err_fd, DEFAULT_STORE_ERROR)
			o.code = 1
			return
		}
		fd = opened
	} else {
		path, perr := strings.clone_to_cstring(req.store, allocator)
		if perr != nil {
			o.code, o.reason = 1, .Out_Of_Memory
			fail(s, o.reason, &o)
			return
		}
		defer delete(path, allocator)
		fd = i32(posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		if fd < 0 {
			_ = write_str(s.err_fd, OPEN_ERROR)
			o.code = 1
			return
		}
	}
	defer posix.close(posix.FD(fd))

	out := Out{data = buf}
	o = execute(&req, fd, now, &out, allocator, repository)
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

@(private)
run_permission :: proc(args: []string, streams: Streams, host: Host, a: mem.Allocator) -> int {
	if len(args) == 1 && args[0] == "--help" {
		return 0 if write_str(streams.out_fd, PERMISSION_HELP) else 1
	}
	req, parsed := parse_permission(args)
	result := Permission_Result{}
	if !parsed {
		result.code = .Usage
	} else if host.permission != nil {
		result = host.permission(host.data, req, a)
	}
	if result.code == .Ok {
		buf: [128]u8
		out := Out{data = buf[:]}
		out_str(&out, `{"sequence":`)
		out_u64(&out, u64(result.sequence))
		out_str(&out, "}\n")
		if write_all(streams.out_fd, out_bytes(&out)) {return 0}
		result.code = .Indeterminate
	}
	names := [Permission_Code]string{
		.Ok = "ok", .Unavailable = "unavailable", .Usage = "usage", .Scope = "scope",
		.Stale = "stale", .Expired = "expired", .Superseded = "superseded",
		.Cancelled = "cancelled", .Duplicate = "duplicate",
		.Indeterminate = "indeterminate", .Busy = "busy",
	}
	_ = write_str(streams.err_fd, "noko: topic permission ")
	_ = write_str(streams.err_fd, names[result.code])
	_ = write_str(streams.err_fd, "\n")
	return 2 if result.code == .Usage else 1
}
