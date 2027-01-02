#+test
#+build darwin
package deliverylocal

import "core:sys/posix"
import "core:testing"
import dd ".."

@(private = "file")
Custody_Case :: enum {
	Invalid, Inspect, Seven, Nineteen, Signal, OutCap, ErrCap, OutOver, ErrOver,
	Flood, OutFirst, ErrFirst, Hold, Cancel, PreCancel, Refuse,
}

@(private = "file")
Custody_Fault :: enum {
	OK, Case, Version, Length, Argv, Argv_End, Env, Env_End, Cwd, Startup_FDs,
	Signals, Lineage, Payload, Count, EOF, Overflow, Guard, Tail, Launch, Status,
	Clocks, FD_Snapshot, Sentinel, Binding, Cleanup, Finality, Observe, Reap, Close, Gate,
}

@(private = "file")
CUSTODY_CAP :: 262144
#assert(IMAGE_CHILD_STREAM_MAX == CUSTODY_CAP)

@(private = "file")
Custody_ID :: [2]u64 // device, inode

@(private = "file")
Custody_Lineage :: struct {pid, parent, group: u64}

@(private = "file")
Custody_Expectations :: struct {
	program: string,
	env: [10]string,
	cwd: string,
	work_id, null_id: Custody_ID,
	driver, driver_group: u64,
}

// Version 1. All numbers are unsigned big-endian. A string is a u32 byte
// length followed by exactly that many non-NUL bytes. Vector terminators
// are separate u32 zero words. The report is:
//
// u8 version; u32 argc; argv strings; terminator; u32 envc; env strings;
// terminator; cwd string; cwd device and inode (u64); PID, PPID, PGID (u64);
// mask and control disposition (u64, zero for empty/default); u32 fd count;
// per fd: u64 number, kind (1=null character device, 2=pipe), descriptor
// flags, access mode (0=read, 1=write), device, inode; u64 stdin bytes read
// (zero for immediate EOF). No trailing data.
@(private = "file")
Custody_Wire :: struct {
	bytes: []u8,
	next: int,
	valid: bool,
}

@(private = "file")
custody_take :: proc(w: ^Custody_Wire, size: int) -> []u8 {
	if !w.valid || size < 0 || size > len(w.bytes) - w.next {
		w.valid = false
		return nil
	}
	start := w.next
	w.next += size
	return w.bytes[start:w.next]
}

@(private = "file")
custody_be :: proc(w: ^Custody_Wire, width: int) -> u64 {
	value: u64
	for octet in custody_take(w, width) do value = (value << 8) | u64(octet)
	return value
}

// The string borrows the report for the duration of validation.
@(private = "file")
custody_text :: proc(w: ^Custody_Wire) -> string {
	size := custody_be(w, 4)
	if size == 0 || size > 1023 {
		w.valid = false
		return ""
	}
	bytes := custody_take(w, int(size))
	for octet in bytes {
		if octet == 0 do w.valid = false
	}
	return string(bytes)
}

@(private = "file")
custody_lineage :: proc(w: ^Custody_Wire) -> Custody_Lineage {
	return {custody_be(w, 8), custody_be(w, 8), custody_be(w, 8)}
}

@(private = "file")
custody_pid :: proc(pid: u64) -> bool {
	return pid > 1 && pid <= u64(max(posix.pid_t))
}

@(private = "file")
custody_valid_lineage :: proc(line: Custody_Lineage, expected: Custody_Expectations) -> bool {
	return custody_pid(line.pid) && custody_pid(expected.driver) && custody_pid(expected.driver_group) &&
		line.pid != expected.driver && line.parent == expected.driver &&
		line.group == line.pid && line.group != expected.driver_group
}

@(private = "file")
custody_report :: proc(bytes: []u8, expected: Custody_Expectations, case_word: string) -> (Custody_Lineage, Custody_Fault) {
	if len(bytes) == 0 || len(bytes) > 16 * 1024 do return {}, .Length
	wire := Custody_Wire{bytes, 0, true}
	if custody_be(&wire, 1) != 1 do return {}, .Version
	if custody_be(&wire, 4) != 4 do return {}, .Argv
	for word in ([4]string{expected.program, "submit", case_word, "two words *"}) {
		got := custody_text(&wire)
		if !wire.valid do return {}, .Length
		if got != word do return {}, .Argv
	}
	if custody_be(&wire, 4) != 0 || !wire.valid do return {}, .Argv_End
	if custody_be(&wire, 4) != 10 do return {}, .Env
	for entry in expected.env {
		got := custody_text(&wire)
		if !wire.valid do return {}, .Length
		if got != entry do return {}, .Env
	}
	if custody_be(&wire, 4) != 0 || !wire.valid do return {}, .Env_End
	cwd := custody_text(&wire)
	work := Custody_ID{custody_be(&wire, 8), custody_be(&wire, 8)}
	if !wire.valid do return {}, .Length
	if cwd != expected.cwd || work != expected.work_id do return {}, .Cwd

	line := custody_lineage(&wire)
	if !wire.valid do return {}, .Length
	if !custody_valid_lineage(line, expected) do return {}, .Lineage
	mask := custody_be(&wire, 8)
	disposition := custody_be(&wire, 8)
	if !wire.valid do return {}, .Length
	if mask != 0 || disposition != 0 do return {}, .Signals

	if custody_be(&wire, 4) != 3 || !wire.valid do return {}, .Startup_FDs
	ids: [3]Custody_ID
	for i in 0..<3 {
		number := custody_be(&wire, 8)
		kind := custody_be(&wire, 8)
		flags := custody_be(&wire, 8)
		access := custody_be(&wire, 8)
		ids[i] = {custody_be(&wire, 8), custody_be(&wire, 8)}
		if !wire.valid do return {}, .Length
		if number != u64(i) || flags != 0 || ids[i][1] == 0 do return {}, .Startup_FDs
		if i == 0 {
			if kind != 1 || access != 0 || ids[i] != expected.null_id do return {}, .Startup_FDs
		} else if kind != 2 || access != 1 {
			return {}, .Startup_FDs
		}
	}
	read_count := custody_be(&wire, 8)
	if !wire.valid || wire.next != len(bytes) do return {}, .Length
	if ids[1] == ids[2] || read_count != 0 do return {}, .Startup_FDs
	return line, .OK
}

@(private = "file")
Custody_Row :: struct {
	report_word: string,
	lengths: [2]int,
	prefix_stream: int,
	overflow: [2]bool,
	primary: dd.Error,
	status, code: i32,
	paired, release, no_spawn: bool,
}

@(private = "file")
custody_row :: proc(which: Custody_Case) -> Custody_Row {
	// Literal dispositions and lengths for each row. Report rows set their
	// stdout count from the bounded report span after parsing.
	switch which {
	case .Invalid: return {}
	case .Inspect: return {report_word = "Inspect", lengths = {0, 4}}
	case .Seven: return {report_word = "Seven", lengths = {0, 4}, status = 0x0700, code = 7}
	case .Nineteen: return {report_word = "Nineteen", lengths = {0, 4}, status = 0x1300, code = 19}
	case .Signal: return {report_word = "Signal", lengths = {0, 4}, status = 15, code = -1}
	case .OutCap: return {lengths = {262144, 0}}
	case .ErrCap: return {lengths = {0, 262144}, prefix_stream = 1}
	case .OutOver: return {lengths = {262144, 0}, overflow = {true, false}, primary = .Bounds}
	case .ErrOver: return {lengths = {0, 262144}, prefix_stream = 1, overflow = {false, true}, primary = .Bounds}
	case .Flood: return {lengths = {262144, 262144}}
	case .OutFirst: return {lengths = {64, 8192}, paired = true, release = true}
	case .ErrFirst: return {lengths = {8192, 64}, prefix_stream = 1, paired = true, release = true}
	case .Hold: return {lengths = {24, 0}, primary = .Timeout, status = 9, code = -1, paired = true}
	case .Cancel: return {lengths = {24, 0}, primary = .Cancelled, status = 9, code = -1, paired = true}
	case .PreCancel: return {primary = .Cancelled, code = -1, no_spawn = true}
	case .Refuse: return {primary = .Identity, code = -1, no_spawn = true}
	}
	return {}
}

@(private = "file")
Custody_Guarded :: struct {
	before: [8]u8,
	bytes: [CUSTODY_CAP]u8,
	after: [8]u8,
}

@(private = "file")
Custody_Observe :: struct {selector, returned: posix.pid_t, errno: posix.Errno}

@(private = "file")
Custody_Reap :: struct {selector, returned: posix.pid_t, status: i32, errno: posix.Errno}

@(private = "file")
Custody_Close :: struct {incoming, outgoing: posix.FD, result: dd.Error}

@(private = "file")
Custody_Gate :: struct {
	kind: enum {Ready, Write, Receipt},
	value: u8,
	count: int,
}

@(private = "file")
Custody_Event :: struct {
	at: u64,
	fact: union {Custody_Observe, Custody_Reap, Custody_Close, Custody_Gate},
}

@(private = "file")
Custody_History :: struct {
	selector: posix.pid_t,
	observations, reaps: int,
	first_exit, ready, first_reap: u64,
}

// Events are forwarded facts, in recorder order. The first reap dispatch
// enters finishing even when it reports EINTR. No event here performs I/O.
@(private = "file")
custody_events :: proc(events: []Custody_Event, row: Custody_Row, line: Custody_Lineage,
                       r: Image_Child_Result, limit: u64, passive: bool) -> (Custody_History, Custody_Fault) {
	if passive || row.no_spawn {
		if len(events) != 0 do return {}, .Observe
		return {}, .OK
	}
	seen: Custody_History
	previous := r.started
	finishing, terminal, first_close, ready_due, write_due, released, received: bool
	closed: [2]posix.FD
	close_count: int
	for event in events {
		if event.at < previous || event.at > r.finished do return {}, .Clocks
		if ready_due || write_due {
			if _, is_gate := event.fact.(Custody_Gate); !is_gate do return {}, .Gate
		}
		previous = event.at
		switch fact in event.fact {
		case Custody_Observe:
			if finishing || seen.observations == max(int) do return {}, .Observe
			if !custody_pid(u64(fact.selector)) do return {}, .Lineage
			if seen.observations == 0 do seen.selector = fact.selector
			if fact.selector != seen.selector || u64(fact.selector) != line.pid do return {}, .Lineage
			seen.observations += 1
			#partial switch fact.errno {
			case .EINTR:
				if fact.returned != 0 do return {}, .Observe
			case .NONE:
				if fact.returned == seen.selector {
					if seen.first_exit == 0 do seen.first_exit = event.at
				} else if fact.returned != 0 || seen.first_exit != 0 {
					return {}, .Observe
				}
			case: return {}, .Observe
			}
		case Custody_Reap:
			if !finishing do seen.first_reap = event.at
			finishing = true
			if fact.selector != seen.selector || seen.selector <= 1 do return {}, .Lineage
			if terminal || seen.reaps == max(int) do return {}, .Reap
			seen.reaps += 1
			if fact.errno == .EINTR && fact.returned == -1 && fact.status == 0 do continue
			if fact.errno != .NONE || fact.returned != seen.selector || fact.status != r.status do return {}, .Reap
			terminal = true
		case Custody_Close:
			if !row.paired || fact.outgoing != -1 || fact.result != .None do return {}, .Close
			if fact.incoming < 0 do continue
			if close_count == len(closed) || (finishing && !terminal) do return {}, .Close
			if close_count == 1 && (row.release != !finishing) do return {}, .Close
			for fd in closed[:close_count] {
				if fd == fact.incoming do return {}, .Close
			}
			closed[close_count] = fact.incoming
			close_count += 1
			if !finishing && !first_close {
				first_close = true
				ready_due = true
			}
		case Custody_Gate:
			if finishing || !row.paired do return {}, .Gate
			switch fact.kind {
			case .Ready:
				if !ready_due || fact.count != 0 || fact.value != 0 || event.at >= limit do return {}, .Gate
				ready_due = false
				seen.ready = event.at
				write_due = row.release
			case .Write:
				if !write_due || fact.count != 1 || fact.value != 0x01 do return {}, .Gate
				write_due = false
				released = true
			case .Receipt:
				if !released || received || fact.count != 1 || fact.value != 0x01 ||
				   seen.first_exit != 0 || close_count != 1 {return {}, .Gate}
				received = true
			}
		case: return {}, .Observe
		}
	}
	if row.paired && (seen.ready == 0 || ready_due || write_due || received != row.release) do return {}, .Gate
	if row.paired && close_count != 2 do return {}, .Close
	if !terminal do return {}, .Reap
	exited := seen.first_exit != 0
	if exited != r.exit_observed || (row.primary == .None && !exited) ||
	   ((row.primary == .Timeout || row.primary == .Cancelled || r.status == 9) && exited) {
		return {}, .Observe
	}
	return seen, .OK
}

@(private = "file")
Custody_Clock :: struct {
	start_after, engine_clock, deadline, request_deadline, grant, returned, cancelled: u64,
	callbacks: []u64,
	request_limits_hold: bool,
}

@(private = "file")
custody_clock :: proc(which: Custody_Case, clock: Custody_Clock, r: Image_Child_Result, history: Custody_History) -> bool {
	ready := history.ready
	start := clock.start_after
	if start == 0 || start > max(u64) - 6_000_000_000 do return false
	if clock.request_limits_hold && which != .Hold do return false
	allowance := u64(5_000_000_000) if clock.request_limits_hold else u64(4_000_000_000)
	request := u64(4_000_000_000) if clock.request_limits_hold else u64(5_000_000_000)
	if clock.grant != start + 6_000_000_000 ||
	   clock.deadline != min(clock.grant, start + allowance) || clock.request_deadline != start + request ||
	   clock.engine_clock < start || clock.returned < clock.engine_clock {return false}
	previous := clock.engine_clock
	for tick in clock.callbacks {
		if tick < previous || tick > clock.returned do return false
		previous = tick
	}
	if which == .PreCancel || which == .Refuse {
		return r.started == 0 && r.finished == 0 && ready == 0 && clock.cancelled == 0
	}
	limit := min(clock.deadline, clock.request_deadline)
	if r.started < clock.engine_clock || r.started >= limit ||
	   r.finished < r.started || r.finished > clock.returned || previous > r.finished {return false}
	if which == .Hold {
		return ready >= r.started && ready < limit && history.first_reap >= limit && r.finished >= limit && clock.cancelled == 0
	}
	if which == .Cancel {
		if ready < r.started || ready > clock.cancelled ||
		   clock.cancelled >= limit || clock.cancelled > history.first_reap {return false}
		for tick in clock.callbacks {
			if tick >= ready do return tick == clock.cancelled
		}
		return false
	}
	return r.finished < limit && clock.cancelled == 0
}

@(private = "file")
Custody_FD :: struct {
	number: int,
	id: Custody_ID,
	fd_flags, file_flags: u32,
	offset: i64, // -1 denotes an inapplicable offset
}

@(private = "file")
Custody_Sentinel :: struct {
	fd: int,
	name: string,
	id: Custody_ID,
	mode: u32,
	bytes: [8]u8,
}

@(private = "file")
Custody_Snapshot :: struct {
	ceiling: int,
	fds: []Custody_FD,
	sentinels: []Custody_Sentinel,
}

@(private = "file")
custody_snapshot :: proc(before, after: Custody_Snapshot) -> Custody_Fault {
	if before.ceiling <= 0 || before.ceiling > 4096 || before.ceiling != after.ceiling ||
	   len(before.fds) < 3 || len(before.fds) != len(after.fds) {return .FD_Snapshot}
	prior := -1
	for fd, i in before.fds {
		if fd.number <= prior || fd.number >= before.ceiling || fd != after.fds[i] ||
		   (i < 3 && fd.number != i) {return .FD_Snapshot}
		prior = fd.number
	}
	if len(before.sentinels) == 0 || len(before.sentinels) != len(after.sentinels) do return .Sentinel
	prior = 2
	inherited_low: [6]bool
	high, cloexec: bool
	for sentinel, i in before.sentinels {
		if sentinel != after.sentinels[i] || sentinel.fd <= prior || sentinel.name == "" do return .Sentinel
		prior = sentinel.fd
		found := false
		for fd in before.fds {
			if fd.number != sentinel.fd || fd.id != sentinel.id do continue
			found = true
			if fd.fd_flags & 1 != 0 {
				cloexec = true
			} else if fd.number >= 9 {
				high = true
			} else {
				inherited_low[fd.number - 3] = true
			}
			break
		}
		if !found do return .Sentinel
	}
	if !high || !cloexec do return .Sentinel
	for inherited in inherited_low {
		if !inherited do return .Sentinel
	}
	return .OK
}

@(private = "file")
Custody_Record :: struct {
	which: Custody_Case,
	passive: bool,
	result: Image_Child_Result,
	captures: ^[2]Custody_Guarded,
	expectations: Custody_Expectations,
	events: []Custody_Event,
	clock: Custody_Clock,
	before, after, baseline, restored: Custody_Snapshot,
	bindings_intact, teardown_clean, ownership_qualified: bool,
}

@(private = "file")
Custody_Probe_Targets :: struct {leader, group: posix.pid_t}

@(private = "file")
custody_validate :: proc(record: Custody_Record) -> (Custody_Probe_Targets, Custody_Fault) {
	which, r := record.which, record.result
	row := custody_row(which)
	if which < .Inspect || which > .Refuse || (record.passive && which != .Inspect) do return {}, .Case
	if r.cleanup != .None || !record.teardown_clean do return {}, .Cleanup
	if !record.bindings_intact do return {}, .Binding
	if r.primary != row.primary do return {}, .Status
	if r.no_spawn != row.no_spawn || r.spawn_attempted == row.no_spawn ||
	   r.launched == row.no_spawn || r.exact_launch == row.no_spawn {return {}, .Launch}
	if r.lost_custody || r.wait_error != .NONE do return {}, .Finality

	want_status, want_code := row.status, row.code
	if row.primary == .Bounds && r.status == 9 do want_status, want_code = 9, -1
	if r.status != want_status || r.exit_code != want_code do return {}, .Status

	if row.no_spawn {
		if r.exit_observed || r.exact_reap || r.group_absent || r.group_signalled || r.leader_signalled ||
		   r.group_signal_error != .NONE || r.leader_signal_error != .NONE ||
		   r.group_probe_error != .NONE {return {}, .Finality}
	} else {
		if !r.exact_reap || !r.group_absent || !r.group_signalled || r.group_probe_error != .ESRCH ||
		   (record.passive && !r.exit_observed) {return {}, .Finality}
		if r.group_signal_error != .NONE && r.group_signal_error != .ESRCH &&
		   !(r.group_signal_error == .EPERM && r.exit_observed) {return {}, .Finality}
		direct := row.primary != .None && !r.exit_observed
		if r.leader_signalled != direct ||
		   (r.leader_signal_error != .NONE && !(direct && r.leader_signal_error == .ESRCH)) {return {}, .Finality}
	}

	if record.captures == nil do return {}, .Guard
	streams := [2]Image_Child_Stream{r.stdout, r.stderr}
	for stream, i in streams {
		capture := &record.captures[i]
		if capture.before != ([8]u8{0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98}) ||
		   capture.after != ([8]u8{0x19, 0x29, 0x39, 0x49, 0x59, 0x69, 0x79, 0x89}) {return {}, .Guard}
		if stream.count < 0 || stream.count > CUSTODY_CAP do return {}, .Count
		if !(i == 0 && row.report_word != "") && stream.count != row.lengths[i] do return {}, .Count
		if stream.eof == row.no_spawn do return {}, .EOF
		want_discard := 1 if row.overflow[i] else 0
		if stream.overflow != row.overflow[i] || stream.discarded != want_discard do return {}, .Overflow
		for octet in capture.bytes[stream.count:] {
			if octet != 0xa7 do return {}, .Tail
		}
	}

	line: Custody_Lineage
	if row.report_word != "" {
		fault: Custody_Fault
		line, fault = custody_report(record.captures[0].bytes[:r.stdout.count], record.expectations, row.report_word)
		if fault != .OK do return {}, fault
		if string(record.captures[1].bytes[:4]) != "ERR!" do return {}, .Payload
	} else if !row.no_spawn {
		for stream, i in streams {
			payload := record.captures[i].bytes[:stream.count]
			offset := 0
			if i == row.prefix_stream {
				if len(payload) < 24 do return {}, .Length
				wire := Custody_Wire{payload, 0, true}
				line = custody_lineage(&wire)
				if !custody_valid_lineage(line, record.expectations) do return {}, .Lineage
				offset = 24
			}
			mask := u8(0x35) if i == 0 else u8(0xca)
			for j in offset..<len(payload) {
				if payload[j] != (u8(j & 255) ~ mask) do return {}, .Payload
			}
		}
	}

	history, event_fault := custody_events(record.events, row, line, r,
		min(record.clock.deadline, record.clock.request_deadline), record.passive)
	if event_fault != .OK do return {}, event_fault
	if !custody_clock(which, record.clock, r, history) do return {}, .Clocks
	for pair in ([2][2]Custody_Snapshot{{record.before, record.after}, {record.baseline, record.restored}}) {
		fault := custody_snapshot(pair[0], pair[1])
		if fault != .OK do return {}, fault
	}
	if len(record.before.sentinels) != len(record.baseline.sentinels) do return {}, .Sentinel
	for sentinel, i in record.baseline.sentinels {
		if sentinel != record.before.sentinels[i] do return {}, .Sentinel
	}
	if row.no_spawn || record.passive do return {}, .OK
	if !record.ownership_qualified do return {}, .Lineage
	// Only the consistent custody selector can propose targets. These values
	// never reach a process API in this overlay.
	return {history.selector, -history.selector}, .OK
}
// Fixed test vector split only at the encoded case word.
@(private = "file")
CUSTODY_WIRE_HEAD ::
	"\x01\x00\x00\x00\x04" +
	"\x00\x00\x00\x17/fixture bin/notarytool" +
	"\x00\x00\x00\x06submit"

@(private = "file")
CUSTODY_WIRE_TAIL ::
	"\x00\x00\x00\x0btwo words *" +
	"\x00\x00\x00\x00\x00\x00\x00\x0a" +
	"\x00\x00\x00\x0eHOME=/run/home" +
	"\x00\x00\x00\x1bXDG_CONFIG_HOME=/run/config" +
	"\x00\x00\x00\x17XDG_DATA_HOME=/run/data" +
	"\x00\x00\x00\x19XDG_STATE_HOME=/run/state" +
	"\x00\x00\x00\x19XDG_CACHE_HOME=/run/cache" +
	"\x00\x00\x00\x13TMPDIR=/run/scratch" +
	"\x00\x00\x00\x10TMP=/run/scratch" +
	"\x00\x00\x00\x11TEMP=/run/scratch" +
	"\x00\x00\x00\x08LC_ALL=C" +
	"\x00\x00\x00\x05PATH=" +
	"\x00\x00\x00\x00" +
	"\x00\x00\x00\x0d/run/work dir" +
	"\x00\x00\x00\x00\x00\x00\x00\x11\x00\x00\x00\x00\x00\x00\x00!" +
	"\x00\x00\x00\x00\x00\x00\x01-\x00\x00\x00\x00\x00\x00\x00\xc9\x00\x00\x00\x00\x00\x00\x01-" +
	"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03" +
	"\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x11\x00\x00\x00\x00\x00\x00\x00\x15" +
	"\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x11\x00\x00\x00\x00\x00\x00\x00\x16" +
	"\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00\x11\x00\x00\x00\x00\x00\x00\x00\x17" +
	"\x00\x00\x00\x00\x00\x00\x00\x00"


@(private = "file")
CUSTODY_EXPECTED :: Custody_Expectations{
	program = "/fixture bin/notarytool",
	env = {"HOME=/run/home", "XDG_CONFIG_HOME=/run/config", "XDG_DATA_HOME=/run/data",
	       "XDG_STATE_HOME=/run/state", "XDG_CACHE_HOME=/run/cache", "TMPDIR=/run/scratch",
	       "TMP=/run/scratch", "TEMP=/run/scratch", "LC_ALL=C", "PATH="},
	cwd = "/run/work dir", work_id = {17, 33}, null_id = {17, 21}, driver = 201, driver_group = 202,
}

@(private = "file")
CUSTODY_PREFIX :: "\x00\x00\x00\x00\x00\x00\x01\x2d\x00\x00\x00\x00\x00\x00\x00\xc9\x00\x00\x00\x00\x00\x00\x01\x2d"

@(private = "file")
custody_report_vector :: proc(capture: []u8, which: Custody_Case) -> int {
	case_field: string
	#partial switch which {
	case .Inspect: case_field = "\x00\x00\x00\x07Inspect"
	case .Seven: case_field = "\x00\x00\x00\x05Seven"
	case .Nineteen: case_field = "\x00\x00\x00\x08Nineteen"
	case .Signal: case_field = "\x00\x00\x00\x06Signal"
	case: return 0
	}
	n := copy(capture, CUSTODY_WIRE_HEAD)
	n += copy(capture[n:], case_field)
	n += copy(capture[n:], CUSTODY_WIRE_TAIL)
	return n
}

// Offsets in the fixed Inspect vector, from the first version byte.
@(private = "file")
CUSTODY_WIRE_LAST_ARG :: 53
@(private = "file")
CUSTODY_WIRE_ARGV_END :: 68
@(private = "file")
CUSTODY_WIRE_ENVC :: 72
@(private = "file")
CUSTODY_WIRE_ENV_HOME :: 76
@(private = "file")
CUSTODY_WIRE_ENV_PATH :: 286
@(private = "file")
CUSTODY_WIRE_ENV_END :: 295
@(private = "file")
CUSTODY_WIRE_CWD :: 299
@(private = "file")
CUSTODY_WIRE_WORK_ID :: 316
@(private = "file")
CUSTODY_WIRE_LINEAGE :: 332
@(private = "file")
CUSTODY_WIRE_MASK :: 356
@(private = "file")
CUSTODY_WIRE_DISPOSITION :: 364
@(private = "file")
CUSTODY_WIRE_FD_COUNT :: 372
@(private = "file")
CUSTODY_WIRE_FD0 :: 376
@(private = "file")
CUSTODY_WIRE_FD1 :: 424
@(private = "file")
CUSTODY_WIRE_FD2 :: 472
@(private = "file")
CUSTODY_WIRE_STDIN_COUNT :: 520

@(private = "file")
Custody_Synthetic_History :: [12]Custody_Event

@(private = "file")
custody_synthetic_record :: proc(which: Custody_Case, captures: ^[2]Custody_Guarded,
                                 events: ^Custody_Synthetic_History, passive, request_limits, killed: bool) -> Custody_Record {
	for &capture in captures^ {
		capture.before = {0x91, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98}
		capture.after = {0x19, 0x29, 0x39, 0x49, 0x59, 0x69, 0x79, 0x89}
		for &octet in capture.bytes do octet = 0xa7
	}
	r := Custody_Record{
		which = which, passive = passive, captures = captures, expectations = CUSTODY_EXPECTED,
		bindings_intact = true, teardown_clean = true, ownership_qualified = !passive,
		clock = {start_after = 100, engine_clock = 200, deadline = 4_000_000_100,
		         request_deadline = 5_000_000_100, grant = 6_000_000_100, returned = 5_000_000_200},
	}
	if request_limits {
		r.clock.request_limits_hold = true
		r.clock.deadline, r.clock.request_deadline = 5_000_000_100, 4_000_000_100
	}
	r.result = {spawn_attempted = true, launched = true, exact_launch = true,
	            started = 220, finished = 900, exit_observed = true, exact_reap = true,
	            group_absent = true, group_signalled = true, group_probe_error = .ESRCH,
	            stdout = {eof = true}, stderr = {eof = true}}
	// Input facts are authored independently of custody_row and its checks.
	switch which {
	case .Inspect, .Seven, .Nineteen, .Signal:
		r.result.stdout.count = custody_report_vector(captures[0].bytes[:], which)
		r.result.stderr.count = copy(captures[1].bytes[:], "ERR!")
		if which == .Seven do r.result.status, r.result.exit_code = 1792, 7
		if which == .Nineteen do r.result.status, r.result.exit_code = 4864, 19
		if which == .Signal do r.result.status, r.result.exit_code = 15, -1
	case .OutCap:
		r.result.stdout.count = 262144
	case .ErrCap:
		r.result.stderr.count = 262144
	case .OutOver:
		r.result.primary, r.result.stdout = .Bounds, {262144, 1, true, true}
	case .ErrOver:
		r.result.primary, r.result.stderr = .Bounds, {262144, 1, true, true}
	case .Flood:
		r.result.stdout.count, r.result.stderr.count = 262144, 262144
	case .OutFirst:
		r.result.stdout.count, r.result.stderr.count = 64, 8192
	case .ErrFirst:
		r.result.stdout.count, r.result.stderr.count = 8192, 64
	case .Hold:
		r.result.primary, r.result.stdout.count = .Timeout, 24
		r.result.finished = 4_000_000_101
	case .Cancel:
		r.result.primary, r.result.stdout.count = .Cancelled, 24
		r.clock.cancelled = 340
	case .PreCancel:
		r.result = {primary = .Cancelled, no_spawn = true, exit_code = -1}
	case .Refuse:
		r.result = {primary = .Identity, no_spawn = true, exit_code = -1}
	case .Invalid:
		return r
	}
	if killed || which == .Hold || which == .Cancel {
		r.result.exit_observed, r.result.leader_signalled = false, true
		r.result.status, r.result.exit_code = 9, -1
	}
	if which >= .OutCap && which <= .Cancel {
		first := 1 if which == .ErrCap || which == .ErrOver || which == .ErrFirst else 0
		copy(captures[first].bytes[:], CUSTODY_PREFIX)
		for count, stream in ([2]int{r.result.stdout.count, r.result.stderr.count}) {
			// Derive the repeating test vector bit by bit, independently
			// of the checker's byte-wide XOR.
			mask := 53 if stream == 0 else 202
			for j in 0..<count {
				if stream == first && j < 24 do continue
				value := 0
				for bit in 0..<8 {
					weight := 1 << uint(bit)
					if (j / weight) % 2 != (mask / weight) % 2 do value += weight
				}
				captures[stream].bytes[j] = u8(value)
			}
		}
	}
	if passive || r.result.no_spawn do return r

	events[0] = {230, Custody_Observe{301, 0, .NONE}}
	if which == .OutFirst || which == .ErrFirst {
		events[1] = {300, Custody_Close{-1, -1, .None}}
		events[2] = {310, Custody_Close{11, -1, .None}}
		events[3] = {320, Custody_Gate{.Ready, 0, 0}}
		events[4] = {330, Custody_Gate{.Write, 1, 1}}
		events[5] = {360, Custody_Gate{.Receipt, 1, 1}}
		events[6] = {400, Custody_Close{12, -1, .None}}
		events[7] = {450, Custody_Observe{301, 301, .NONE}}
		events[8] = {500, Custody_Reap{301, -1, 0, .EINTR}}
		events[9] = {510, Custody_Reap{301, 301, 0, .NONE}}
		events[10] = {520, Custody_Close{-1, -1, .None}}
		r.events = events[:11]
	} else if which == .Hold || which == .Cancel {
		reap_at := 4_000_000_100 if which == .Hold else u64(500)
		events[1] = {310, Custody_Close{11, -1, .None}}
		events[2] = {320, Custody_Gate{.Ready, 0, 0}}
		events[3] = {reap_at, Custody_Reap{301, -1, 0, .EINTR}}
		events[4] = {reap_at, Custody_Reap{301, 301, 9, .NONE}}
		events[5] = {reap_at, Custody_Close{12, -1, .None}}
		r.events = events[:6]
	} else {
		observed := posix.pid_t(301) if r.result.exit_observed else 0
		events[1] = {450, Custody_Observe{301, observed, .NONE}}
		events[2] = {510, Custody_Reap{301, 301, r.result.status, .NONE}}
		r.events = events[:3]
	}
	return r
}

@(private = "file")
custody_want :: proc(t: ^testing.T, record: Custody_Record, issue: Custody_Fault, label: string) {
	targets, fault := custody_validate(record)
	if !testing.expect(t, fault == issue, label) do testing.expect_value(t, fault, issue)
	expected := Custody_Probe_Targets{}
	if issue == .OK && !record.passive && !record.result.no_spawn do expected = {301, -301}
	testing.expect(t, targets == expected, label)
}

@(test)
child_custody_offline_oracle :: proc(t: ^testing.T) {
	captures, allocation := new([2]Custody_Guarded)
	if !testing.expect(t, allocation == nil && captures != nil) do return
	defer free(captures)
	event_storage: Custody_Synthetic_History
	callback_times := [3]u64{250, 340, 350}
	fds := [?]Custody_FD{
		{0, {17, 21}, 0, 0, -1}, {1, {17, 61}, 0, 1, -1}, {2, {17, 62}, 0, 1, -1},
		{3, {17, 41}, 0, 2, 4}, {4, {17, 42}, 0, 2, 4}, {5, {17, 43}, 0, 2, 4},
		{6, {17, 44}, 0, 2, 4}, {7, {17, 45}, 0, 2, 4}, {8, {17, 46}, 0, 2, 4},
		{9, {17, 47}, 1, 2, 8}, {127, {17, 48}, 0, 2, 8},
	}
	after_fds := fds
	sentinels := [?]Custody_Sentinel{
		{3, "sentinel-3", {17, 41}, 0o600, {1, 2, 3, 0, 0, 0, 0, 0}},
		{4, "sentinel-4", {17, 42}, 0o600, {1, 2, 4, 0, 0, 0, 0, 0}},
		{5, "sentinel-5", {17, 43}, 0o600, {1, 2, 5, 0, 0, 0, 0, 0}},
		{6, "sentinel-6", {17, 44}, 0o600, {1, 2, 6, 0, 0, 0, 0, 0}},
		{7, "sentinel-7", {17, 45}, 0o600, {1, 2, 7, 0, 0, 0, 0, 0}},
		{8, "sentinel-8", {17, 46}, 0o600, {1, 2, 8, 0, 0, 0, 0, 0}},
		{9, "cloexec", {17, 47}, 0o600, {4, 5, 9, 0, 0, 0, 0, 0}},
		{127, "sentinel-high", {17, 48}, 0o600, {4, 5, 127, 0, 0, 0, 0, 0}},
	}
	after_sentinels := sentinels
	before := Custody_Snapshot{128, fds[:], sentinels[:]}
	after := Custody_Snapshot{128, after_fds[:], after_sentinels[:]}
	for which in Custody_Case {
		if which == .Invalid do continue
		record := custody_synthetic_record(which, captures, &event_storage, false, false, false)
		record.clock.callbacks = callback_times[:]
		record.before, record.after, record.baseline, record.restored = before, after, before, after
		custody_want(t, record, .OK, "recorded row")
	}
	for which in ([2]Custody_Case{.OutOver, .ErrOver}) {
		record := custody_synthetic_record(which, captures, &event_storage, false, false, true)
		custody_want(t, record, .FD_Snapshot, "snapshot evidence required")
		record.before, record.after, record.baseline, record.restored = before, after, before, after
		custody_want(t, record, .OK, "overflow race")
	}
	hold := custody_synthetic_record(.Hold, captures, &event_storage, false, true, false)
	hold.before, hold.after, hold.baseline, hold.restored = before, after, before, after
	custody_want(t, hold, .OK, "request-limited hold")
	hold.clock.request_deadline += 1
	custody_want(t, hold, .Clocks, "restarted deadline")

	passive := custody_synthetic_record(.Inspect, captures, &event_storage, true, false, false)
	passive.before, passive.after, passive.baseline, passive.restored = before, after, before, after
	custody_want(t, passive, .OK, "passive report with zero targets")
	captures[0].bytes[CUSTODY_WIRE_LINEAGE + 15] = 0xca
	custody_want(t, passive, .Lineage, "passive wrong parent with zero targets")
	captures[0].bytes[CUSTODY_WIRE_LINEAGE + 15] = 0xc9
	passive.events = event_storage[:1]
	custody_want(t, passive, .Observe, "passive extra event")

	record := custody_synthetic_record(.Inspect, captures, &event_storage, false, false, false)
	record.clock.callbacks = callback_times[:]
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	wire := captures[0].bytes[:record.result.stdout.count]
	// Each change modifies one field of the same fixed Inspect record.
	edits := [?]struct {offset: int, value: u8, fault: Custody_Fault, label: string}{
		{0, 2, .Version, "wire version"},
		{4, 3, .Argv, "missing argv word"},
		{CUSTODY_WIRE_LAST_ARG + 3, 10, .Argv, "argv word boundary"},
		{CUSTODY_WIRE_LAST_ARG + 4, 0, .Length, "embedded NUL"},
		{CUSTODY_WIRE_ARGV_END + 3, 1, .Argv_End, "argv terminator"},
		{CUSTODY_WIRE_ENVC + 3, 11, .Env, "extra environment slot"},
		{CUSTODY_WIRE_ENV_HOME + 4, 'T', .Env, "literal environment"},
		{CUSTODY_WIRE_ENV_PATH + 8, 'x', .Env, "empty PATH"},
		{CUSTODY_WIRE_ENV_END + 3, 1, .Env_End, "environment terminator"},
		{CUSTODY_WIRE_CWD + 4, '!', .Cwd, "cwd bytes"},
		{CUSTODY_WIRE_WORK_ID + 15, 34, .Cwd, "cwd dot identity"},
		{CUSTODY_WIRE_LINEAGE, 0xff, .Lineage, "unrepresentable PID"},
		{CUSTODY_WIRE_LINEAGE + 15, 0xca, .Lineage, "wrong parent"},
		{CUSTODY_WIRE_LINEAGE + 23, 0x2e, .Lineage, "wrong group"},
		{CUSTODY_WIRE_MASK + 7, 1, .Signals, "blocked signal"},
		{CUSTODY_WIRE_DISPOSITION + 7, 1, .Signals, "ignored signal"},
		{CUSTODY_WIRE_FD_COUNT + 3, 4, .Startup_FDs, "inherited descriptor"},
		{CUSTODY_WIRE_FD0 + 31, 1, .Startup_FDs, "writable stdin"},
		{CUSTODY_WIRE_FD1 + 7, 2, .Startup_FDs, "duplicate descriptor"},
		{CUSTODY_WIRE_FD2 + 47, 22, .Startup_FDs, "aliased output pipes"},
		{CUSTODY_WIRE_STDIN_COUNT + 7, 1, .Startup_FDs, "stdin without EOF"},
	}
	for edit in edits {
		original := wire[edit.offset]
		wire[edit.offset] = edit.value
		custody_want(t, record, edit.fault, edit.label)
		wire[edit.offset] = original
	}
	_, short := custody_report(wire[:len(wire)-1], CUSTODY_EXPECTED, "Inspect")
	testing.expect(t, short == .Length, "truncated report")
	_, surplus := custody_report(captures[0].bytes[:len(wire)+1], CUSTODY_EXPECTED, "Inspect")
	testing.expect(t, surplus == .Length, "surplus report byte")
	_, oversized := custody_report(captures[0].bytes[:16385], CUSTODY_EXPECTED, "Inspect")
	testing.expect(t, oversized == .Length, "report bound")

	bad := record
	bad.result.stdout.eof = false
	custody_want(t, bad, .EOF, "early completion")
	bad = record
	bad.result.exit_code = 7
	custody_want(t, bad, .Status, "wrong exit")
	bad = record
	bad.result.group_absent = false
	custody_want(t, bad, .Finality, "missing group finality")
	bad = record
	bad.result.leader_signal_error = .ESRCH
	custody_want(t, bad, .Finality, "errno with absent attempt")
	bad = record
	bad.result.exact_launch = false
	custody_want(t, bad, .Launch, "launch without final check")
	bad = record
	bad.bindings_intact = false
	custody_want(t, bad, .Binding, "binding drift")
	bad = record
	bad.result.cleanup = .IO
	custody_want(t, bad, .Cleanup, "cleanup error")
	bad = record
	bad.teardown_clean = false
	custody_want(t, bad, .Cleanup, "fixture teardown")
	bad = record
	bad.clock.returned = 899
	custody_want(t, bad, .Clocks, "finished after return")
	bad = record
	bad.ownership_qualified = false
	custody_want(t, bad, .Lineage, "unqualified selector")
	after_fds[3].offset += 1
	custody_want(t, record, .FD_Snapshot, "driver fd offset drift")
	after_fds[3] = fds[3]
	after_sentinels[0].bytes[1] ~= 1
	custody_want(t, record, .Sentinel, "sentinel bytes changed")
	after_sentinels[0] = sentinels[0]
	event_storage[1] = {450, Custody_Observe{302, 301, .NONE}}
	custody_want(t, record, .Lineage, "report disagrees with custody selector")
	event_storage[1] = {450, Custody_Observe{301, 0, .NONE}}
	custody_want(t, record, .Observe, "missing exact exit observation")
	event_storage[1] = {450, Custody_Observe{301, 301, .NONE}}
	event_storage[2] = {510, Custody_Reap{301, 301, 7, .NONE}}
	custody_want(t, record, .Reap, "terminal wait disagrees")
	event_storage[2] = {510, Custody_Reap{301, 301, 0, .NONE}}
	captures[0].after[0] = 0
	custody_want(t, record, .Guard, "outer guard touched")
	captures[0].after[0] = 0x19
	captures[1].bytes[4] = 0
	custody_want(t, record, .Tail, "poisoned tail touched")

	record = custody_synthetic_record(.OutCap, captures, &event_storage, false, false, false)
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	bad = record
	bad.result.stdout.count -= 1
	custody_want(t, bad, .Count, "cap off by one")
	captures[0].bytes[255] = 255 ~ 0xca
	custody_want(t, record, .Payload, "stderr pattern on stdout")

	record = custody_synthetic_record(.OutOver, captures, &event_storage, false, false, false)
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	bad = record
	bad.result.stdout.discarded = 0
	custody_want(t, bad, .Overflow, "overflow discard missing")

	record = custody_synthetic_record(.OutFirst, captures, &event_storage, false, false, false)
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	event_storage[1] = {300, Custody_Close{-1, 0, .None}}
	custody_want(t, record, .Close, "negative close must preserve invalidation")
	event_storage[1] = {300, Custody_Close{-1, -1, .None}}
	event_storage[2] = {310, Custody_Close{11, -1, .IO}}
	custody_want(t, record, .Close, "failed first close never substituted")
	event_storage[2] = {310, Custody_Close{11, -1, .None}}
	event_storage[4] = {330, Custody_Gate{.Write, 1, 0}}
	custody_want(t, record, .Gate, "failed one-byte release")
	event_storage[4] = {330, Custody_Gate{.Write, 1, 1}}
	bad = record
	bad.events = record.events[:10]
	custody_want(t, bad, .OK, "post-reap negative close is inert")
	event_storage[10] = {520, Custody_Gate{.Write, 1, 1}}
	custody_want(t, record, .Gate, "post-reap gate action")
	event_storage[10] = {520, Custody_Close{-1, -1, .None}}
	event_storage[5] = {360, Custody_Gate{.Write, 1, 1}}
	custody_want(t, record, .Gate, "extra gate write")
	event_storage[5] = {360, Custody_Gate{.Receipt, 2, 1}}
	custody_want(t, record, .Gate, "wrong received gate byte")
	event_storage[5] = {360, Custody_Gate{.Receipt, 1, 1}}
	event_storage[4] = {330, Custody_Observe{301, 0, .NONE}}
	custody_want(t, record, .Gate, "missing gate write")

	record = custody_synthetic_record(.Hold, captures, &event_storage, false, false, false)
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	event_storage[4] = {4_000_000_100, Custody_Gate{.Write, 1, 1}}
	custody_want(t, record, .Gate, "gate write after first reap dispatch returned EINTR")

	record = custody_synthetic_record(.PreCancel, captures, &event_storage, false, false, false)
	record.before, record.after, record.baseline, record.restored = before, after, before, after
	bad = record
	bad.result.spawn_attempted = true
	custody_want(t, bad, .Launch, "attempted pre-cancelled launch")
	bad = record
	bad.events = event_storage[:1]
	custody_want(t, bad, .Observe, "observation without a launch")
	bad = record
	bad.which = .Invalid
	custody_want(t, bad, .Case, "invalid case sentinel")
}
