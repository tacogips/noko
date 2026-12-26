package main

// Independent reader of one run directory, used by http.py and check.py. It never
// goes through HTTP or the host.
//
//   oracle read DIR RUN_ID DEFINITION   committed journal and its replay
//   oracle hold DIR                     hold the runstore owner until stdin EOF
//   oracle fault NAME hold|read ...     the same operations with one injected
//                                       fault, for the controls of check.py
//
// Every handle is released once on every path, and the read report is printed
// only after all of them were released, the allocation tracker was destroyed and
// it had seen no live allocation and no bad free. NAME is one of
// read-interrupted, read-failed, lock-close, directory-close, replay,
// result-read, running and allocation, or several but the last joined by `+`.
// A failed close is told beside the first failure, once each. A fault mode records its releases and the
// end of the tracker on stderr. `allocation` repeats a read with every
// allocation refused in turn.

import "base:runtime"
import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import fp "../../../odin/flowplan"
import fpl "../../../odin/flowplan/local"
import rs "../../../odin/runstate"
import store "../../../odin/runstore"

Fault :: enum {
	Read_Interrupted, // the first read of the held input is interrupted, the next is the end
	Read_Failed,
	Lock_Close, // closing the runstore owner reports a failure
	Directory_Close,
	Replay, // the replay is asked for another digest and refuses
	Result_Read, // the result reader is called with every owner of a read live
	Running, // the replayed run is treated as not ended
	Allocation,
}

Control :: struct {
	faults:       bit_set[Fault],
	reads:        int,
	asked_result: bool, // the result reader was called
	// Failed cleanups. Each is reported beside the first failure.
	lock_close_failed, directory_close_failed: bool,
}

// Refuses the fail_at-th request for memory, counts every request and records
// each one that it refused.
Failing :: struct {
	backing:              mem.Allocator,
	count, fail_at, hits: int,
}

failing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		f.count += 1
		if f.count == f.fail_at {
			f.hits += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

recording :: proc(c: ^Control) -> bool {
	return c.faults != {} && .Allocation not_in c.faults
}

released :: proc(c: ^Control, what: string) {
	if recording(c) {fmt.eprintln("release", what)}
}

// name is owned by the caller on success. Nothing is owned on failure.
open_directory :: proc(path: string) -> (fd: i32, name: cstring, failure: string) {
	text, err := strings.clone_to_cstring(path)
	if err != nil {return -1, nil, "allocation"}
	opened := i32(posix.open(text, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if opened < 0 {
		delete(text)
		return -1, nil, "open"
	}
	return opened, text, ""
}

// Releases the descriptor and then the name. The descriptor is never closed twice.
close_directory :: proc(c: ^Control, fd: i32, name: cstring) {
	closed := posix.close(posix.FD(fd)) == .OK
	released(c, "directory")
	delete(name)
	released(c, "name")
	if !closed || .Directory_Close in c.faults {c.directory_close_failed = true}
}

read_input :: proc(c: ^Control, buffer: []u8) -> (int, posix.Errno) {
	c.reads += 1
	if .Read_Interrupted in c.faults {
		if c.reads == 1 {return -1, .EINTR}
		return 0, .NONE
	}
	if .Read_Failed in c.faults {return -1, .EIO}
	n := posix.read(posix.FD(0), raw_data(buffer), uint(len(buffer)))
	if n < 0 {return -1, posix.errno()}
	return int(n), .NONE
}

// Only the end of input ends the hold. An interrupted read is retried.
wait_for_end :: proc(c: ^Control) -> (failure: string) {
	buffer: [16]u8
	for {
		n, err := read_input(c, buffer[:])
		if n > 0 {continue}
		if n == 0 {break}
		if err != .EINTR {
			failure = "read"
			break
		}
	}
	if recording(c) {fmt.eprintln("reads", c.reads)}
	return
}

hold_lock :: proc(c: ^Control, fd: i32) -> (failure: string) {
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {return "stat"}
	owner: store.Owner
	token, status := store.acquire(&owner, fd, u64(u32(info.st_dev)), u64(info.st_ino))
	if status.reason != .None {return "acquire"}
	fmt.println("held")
	failure = wait_for_end(c)
	closed := store.close(&owner, token)
	released(c, "lock")
	if closed.reason != .None || .Lock_Close in c.faults {c.lock_close_failed = true}
	return
}

hold :: proc(c: ^Control, path: string) -> string {
	fd, name, failure := open_directory(path)
	if failure != "" {return failure}
	held := hold_lock(c, fd)
	close_directory(c, fd, name)
	return held
}

// A compute run stores no result, so replay must never ask for one. The refusal
// is returned, not fatal, so that every owner of the read is still released.
no_results :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, store.Reason) {
	// lifetime: ctx is the caller's Control, which outlives the replay that borrows it.
	(^Control)(ctx).asked_result = true
	return 0, .Missing_Result
}

print_hex :: proc(out: ^strings.Builder, label: string, data: []u8) {
	fmt.sbprintf(out, "%s=", label)
	for value in data {fmt.sbprintf(out, "%02x", value)}
	fmt.sbprintln(out)
}

// Writes the report into out, whose bytes the caller prints only on success.
read_run :: proc(c: ^Control, fd: i32, id: u64, definition: string, out: ^strings.Builder) -> string {
	header, summary, status := store.committed(fd, id)
	if status.reason == .Missing {
		fmt.sbprintln(out, "missing")
		return ""
	}
	if status.reason != .None {return "committed"}

	// Deferred releases run last first: workspaces, owner, plan, source.
	source, err := os.read_entire_file(definition, context.allocator)
	if err != nil {return "definition"}
	defer {
		delete(source)
		released(c, "source")
	}
	plan, diagnostic := fp.compile(source, nil, context.allocator)
	if plan == nil || diagnostic.code != .None {return "compile"}
	defer {
		fp.release(&plan)
		released(c, "plan")
	}
	owner, code := fpl.open_owner(&plan, {roles = {.Compute}}, context.allocator)
	if code != .None {return "owner"}
	defer {
		fpl.release_owner(&owner)
		released(c, "owner")
	}
	a, a_err := new(rs.Workspace)
	b, b_err := new(rs.Workspace)
	defer {
		free(a)
		released(c, "workspace")
		free(b)
		released(c, "workspace")
	}
	if a_err != nil || b_err != nil {return "allocation"}
	digest := summary.digest
	if .Replay in c.faults {digest[0] ~= 0xff}
	if .Result_Read in c.faults {
		_, _ = no_results(c, {}, {}, nil)
	}
	// head borrows a or b. Its values are copied into out before they are freed.
	head, _, replayed := store.committed_replay(fd, header, fpl.owner_plan(&owner), summary.revision, digest, no_results, c, a, b)
	if c.asked_result {return "result read"}
	if replayed.reason != .None {return "replay"}
	terminal, ended := rs.terminal_view(head)
	if !ended || .Running in c.faults {
		fmt.sbprintln(out, "running")
		return ""
	}
	fmt.sbprintf(out, "cause=%v\n", terminal.cause)
	fmt.sbprintf(out, "sink_size=%d\n", terminal.sink.size)
	print_hex(out, "sink", terminal.sink.hash[:])
	view, viewed := fp.summary(&plan)
	if !viewed {return "summary"}
	fmt.sbprintf(out, "definition_matches=%v\n", header.identity.definition == view.instance)
	expected_policy: [32]u8
	policy := "noko-web-compute-1"
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)policy)
	sha2.final(&hash, expected_policy[:])
	fmt.sbprintf(out, "policy_matches=%v\n", header.identity.policy == expected_policy)
	return ""
}

read :: proc(c: ^Control, path, id_text, definition: string, out: ^strings.Builder) -> string {
	id, ok := strconv.parse_u64_maybe_prefixed(id_text)
	if !ok {return "run id"}
	fd, name, failure := open_directory(path)
	if failure != "" {return failure}
	done := read_run(c, fd, id, definition, out)
	close_directory(c, fd, name)
	return done
}

// One clean read counts the requests for memory. Each of them is then refused
// in a run of its own, which must fail or give the clean report. A row tells how
// often its request was in fact refused. A failed close is not a refusal: it
// stays in c and fails the whole run.
sweep :: proc(c: ^Control, args: []string, failing: ^Failing, track: ^mem.Tracking_Allocator) -> string {
	clean_data, data: [512]u8
	clean := strings.builder_from_bytes(clean_data[:])
	failing.count, failing.fail_at, failing.hits = 0, 0, 0
	if failure := read(c, args[0], args[1], args[2], &clean); failure != "" {return failure}
	if len(track.allocation_map) != 0 {return "outstanding allocations"}
	if len(track.bad_free_array) != 0 {return "bad free"}
	total := failing.count
	fmt.println("allocations", total)
	for at in 1 ..= total {
		out := strings.builder_from_bytes(data[:])
		failing.count, failing.fail_at, failing.hits = 0, at, 0
		failure := read(c, args[0], args[1], args[2], &out)
		failing.fail_at = 0
		outcome := "refused"
		if failure == "" {
			outcome = "reported" if strings.to_string(out) == strings.to_string(clean) else "differs"
		}
		fmt.println("allocation", at, outcome, "hits", failing.hits, "outstanding", len(track.allocation_map), "bad", len(track.bad_free_array))
	}
	return ""
}

fault_named :: proc(name: string) -> (Fault, bool) {
	switch name {
	case "read-interrupted": return .Read_Interrupted, true
	case "read-failed": return .Read_Failed, true
	case "lock-close": return .Lock_Close, true
	case "directory-close": return .Directory_Close, true
	case "replay": return .Replay, true
	case "result-read": return .Result_Read, true
	case "running": return .Running, true
	case "allocation": return .Allocation, true
	}
	return nil, false
}

// The `+` separated names, or nothing when one is unknown or the allocation
// sweep is combined with another.
faults_named :: proc(names: string) -> (faults: bit_set[Fault], ok: bool) {
	rest := names
	for {
		name, separator, tail := strings.partition(rest, "+")
		fault := fault_named(name) or_return
		faults += {fault}
		if separator == "" {break}
		rest = tail
	}
	if .Allocation in faults && card(faults) != 1 {return {}, false}
	return faults, true
}

// Runs the command that the arguments name. A read report is left in out.
command :: proc(c: ^Control, failing: ^Failing, track: ^mem.Tracking_Allocator, out: ^strings.Builder) -> string {
	args := os.args[1:]
	if len(args) >= 2 && args[0] == "fault" {
		named: bool
		c.faults, named = faults_named(args[1])
		args = args[2:] if named else nil
	}
	switch {
	case .Allocation in c.faults && len(args) == 4 && args[0] == "read":
		return sweep(c, args[1:], failing, track)
	case .Allocation not_in c.faults && len(args) == 2 && args[0] == "hold":
		return hold(c, args[1])
	case .Allocation not_in c.faults && len(args) == 4 && args[0] == "read":
		return read(c, args[1], args[2], args[3], out)
	}
	return "usage"
}

// The tracker is destroyed once, on every path, before anything is reported. The
// report in out may be published only when this returns true.
run :: proc(out: ^strings.Builder) -> bool {
	original := context.allocator
	// lifetime: track, failing and control live in this frame. context.allocator
	// is restored before track is destroyed.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, runtime.heap_allocator(), runtime.heap_allocator())
	track.bad_free_callback = mem.tracking_allocator_bad_free_callback_add_to_array
	failing := Failing{backing = mem.tracking_allocator(&track)}
	context.allocator = mem.Allocator{failing_proc, &failing}

	control: Control
	failure := command(&control, &failing, &track, out)

	outstanding := len(track.allocation_map)
	bad := len(track.bad_free_array)
	context.allocator = original
	mem.tracking_allocator_destroy(&track)
	if recording(&control) {
		fmt.eprintln("outstanding", outstanding, "bad", bad)
		fmt.eprintln("tracker destroyed")
	}
	// The first failure stays, and each failed cleanup is reported beside it.
	if failure != "" {fmt.eprintln("oracle:", failure)}
	if control.lock_close_failed {fmt.eprintln("oracle: lock close")}
	if control.directory_close_failed {fmt.eprintln("oracle: directory close")}
	if outstanding != 0 {fmt.eprintln("oracle: outstanding allocations", outstanding)}
	if bad != 0 {fmt.eprintln("oracle: bad frees", bad)}
	closed := !control.lock_close_failed && !control.directory_close_failed
	return failure == "" && closed && outstanding == 0 && bad == 0
}

main :: proc() {
	data: [512]u8
	out := strings.builder_from_bytes(data[:])
	if !run(&out) {os.exit(1)}
	fmt.print(strings.to_string(out))
}
