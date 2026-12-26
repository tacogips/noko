package main

// Independent consumer of the production publisher with deterministic barriers.
//
//   consumer DESTINATION ACTION keep|overwrite [FORBIDDEN_DIR]
//   consumer DESTINATION oom:N keep|overwrite
//
// ACTION is "none" or "WHAT:POINT". The barrier runs at the named publisher
// boundary. It prints the status, the retained path, the leak count and the
// counters "owned=N payload=N fds=N": ownership calls, allocations of at least
// PAYLOAD_BYTES by the publisher and descriptors left open. The new bundle
// holds "NEW\n". A tree holding "OLD\n" or "NEW\n", one of them repeated to the
// definition limit, or nothing counts as owned.
//
// Three actions act before the call: "big:x" makes the new file "NEW\n" repeated
// to the limit, "big:denied" fails the allocation of those bytes and exits 3,
// "empty:x" makes it empty and "stale:now" moves the catalog head. The counters
// "fixture_*" cover only the fixture's own allocation.
// "fault:KIND@N" fails the Nth call of one publisher.Fault kind, several joined by
// "+", and needs a build with -define:WFC_FAULTS=true.
//
// "prove:NAME" supplies the checked callback answering that publisher.Proof, beside
// a Boolean callback that claims every tree ("legacy=N" counts it). "prove:Neither"
// supplies no callback. "points=N" counts publisher boundaries reached.
//
// The last line, "teardown=N bad=N", counts what stayed live after the run returned,
// the trackers' own bookkeeping included.

import publisher "../../../odin/workflowcopy/local"
import wc "../../../odin/workflowcopy"
import "core:c/libc"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

State :: struct {
	what, point, destination: string,
	stale:                    bool,
	owned_calls:              int,
	// Calls of the Boolean callback while the checked one is supplied.
	legacy_calls:             int,
	proof:                    publisher.Proof,
	points:                   int,
}

PAYLOAD_BYTES :: 256 * 1024

// `word` repeated to the definition limit, owned by the caller with `a`.
repeated :: proc(word: string, a: mem.Allocator) -> ([]u8, bool) {
	out, err := make([]u8, wc.MAX_DEFINITION_BYTES, a)
	if err != nil {return nil, false}
	for &c, i in out {c = word[i % len(word)]}
	return out, true
}

is_repeated :: proc(data: []u8, word: string) -> bool {
	if len(data) != wc.MAX_DEFINITION_BYTES {return false}
	for c, i in data {
		if c != word[i % len(word)] {return false}
	}
	return true
}

head :: proc(data: rawptr) -> wc.Evidence {
	s := (^State)(data)
	sequence: i64 = 1
	if s.stale {sequence = 2}
	return {authority = {0 = 1}, id = "one", sequence = sequence, commit = 1, revision = {0 = 2}, instance = {0 = 3}}
}

owned :: proc(data: rawptr, tree: []wc.Entry) -> bool {
	(^State)(data).owned_calls += 1
	if len(tree) != 1 {return false}
	e := tree[0]
	return e.path == wc.BUNDLE_FILE && e.kind == .File && !e.executable &&
		(len(e.bytes) == 0 || string(e.bytes) == "OLD\n" || string(e.bytes) == "NEW\n" ||
			is_repeated(e.bytes, "OLD\n") || is_repeated(e.bytes, "NEW\n"))
}

// The checked callback answers what "prove:NAME" named.
prove :: proc(data: rawptr, tree: []wc.Entry) -> publisher.Proof {
	s := (^State)(data)
	s.owned_calls += 1
	return s.proof
}

// Claims every tree. Supplied beside prove, which must win over it.
claim_all :: proc(data: rawptr, tree: []wc.Entry) -> bool {
	(^State)(data).legacy_calls += 1
	return true
}

cpath :: proc(parts: ..string) -> cstring {
	joined := strings.concatenate(parts, context.temp_allocator)
	return strings.clone_to_cstring(joined, context.temp_allocator)
}

must :: proc(ok: bool) {
	if !ok {
		fmt.eprintln("consumer barrier failed")
		os.exit(3)
	}
}

put :: proc(path: cstring, data: string) {
	fd := posix.open(path, {.CREAT, .TRUNC, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	must(fd >= 0)
	defer posix.close(fd)
	bytes := transmute([]u8)data
	if len(bytes) > 0 {must(int(posix.write(fd, raw_data(bytes), uint(len(bytes)))) == len(bytes))}
}

private_dir :: proc(path: cstring) {
	must(posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK)
}

move :: proc(from, to: cstring) {
	must(libc.rename(from, to) == 0)
}

foreign_leaf :: proc(s: ^State) {
	private_dir(cpath(s.destination))
	put(cpath(s.destination, "/foreign"), "X")
}

// The file of the bundle inside the one stage beside the destination.
staged_file :: proc(s: ^State) -> cstring {
	cut := strings.last_index_byte(s.destination, '/')
	parent := s.destination[:cut]
	stream := posix.opendir(cpath(parent))
	must(stream != nil)
	defer posix.closedir(stream)
	for {
		item := posix.readdir(stream)
		if item == nil {break}
		name := string(cstring(rawptr(&item.d_name[0])))
		if strings.has_prefix(name, ".noko-copy-") {
			return cpath(parent, "/", name, "/bundle/", wc.BUNDLE_FILE)
		}
	}
	must(false)
	return nil
}

// Truncate the staged file, as a short write would leave it.
truncate_stage :: proc(s: ^State) {
	put(staged_file(s), "N")
}

// Changes the first or last byte in place: identity, size and mode stay.
flip :: proc(path: cstring, last: bool) {
	fd := posix.open(path, {.RDWR})
	must(fd >= 0)
	defer posix.close(fd)
	st: posix.stat_t
	must(posix.fstat(fd, &st) == .OK && st.st_size > 0)
	at := st.st_size - 1 if last else 0
	byte: [1]u8
	must(posix.lseek(fd, at, .SET) == at && posix.read(fd, &byte[0], 1) == 1)
	byte[0] ~= 0x20
	must(posix.lseek(fd, at, .SET) == at && posix.write(fd, &byte[0], 1) == 1)
}

// The published file after the exchange, the staged one before it.
new_file :: proc(s: ^State, point: publisher.Point) -> cstring {
	if point == .Published {return cpath(s.destination, "/", wc.BUNDLE_FILE)}
	return staged_file(s)
}

observe :: proc(data: rawptr, point: publisher.Point) -> bool {
	s := (^State)(data)
	s.points += 1
	if fmt.tprint(point) != s.point {return true}
	switch s.what {
	case "fail":
		return false
	case "kill":
		posix.kill(posix.getpid(), .SIGKILL)
	case "race":
		foreign_leaf(s)
	case "edit":
		put(cpath(s.destination, "/stale"), "keep")
	case "leaf":
		move(cpath(s.destination), cpath(s.destination, ".moved"))
		foreign_leaf(s)
	case "block":
		move(cpath(s.destination), cpath(s.destination, ".moved"))
		foreign_leaf(s)
		return false
	case "parent":
		parent := s.destination[:strings.last_index_byte(s.destination, '/')]
		move(cpath(parent), cpath(parent, ".moved"))
		private_dir(cpath(parent))
	case "stale":
		s.stale = true
	case "truncate":
		truncate_stage(s)
	case "flipfirst":
		flip(new_file(s, point), false)
	case "fliplast":
		flip(new_file(s, point), true)
	case "flipold":
		// After the exchange the stage holds the displaced old bundle.
		flip(staged_file(s), true)
	case "strand":
		// A stranger's file in the destination parent, then a failure.
		put(cpath(s.destination[:strings.last_index_byte(s.destination, '/')], "/unexpected"), "x")
		return false
	case:
		must(false)
	}
	return true
}

// Fails every allocation after the first `left` ones.
Budget :: struct {
	left:     int,
	payloads: int,
	backing:  mem.Allocator,
}

budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size >= PAYLOAD_BYTES {b.payloads += 1}
		if b.left <= 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, loc)
}

open_descriptors :: proc() -> int {
	count := 0
	for fd in 0 ..< 256 {
		if posix.fcntl(posix.FD(fd), .GETFD) != -1 {count += 1}
	}
	return count
}

// One or more "KIND@N" joined by "+".
set_fault :: proc(specs: string) {
	when publisher.FAULTS {
		rest := specs
		for spec in strings.split_iterator(&rest, "+") {
			at := strings.index_byte(spec, '@')
			must(at > 0)
			n, ok := strconv.parse_int(spec[at + 1:])
			must(ok && n > 0)
			found := false
			for kind in publisher.Fault {
				if fmt.tprint(kind) == spec[:at] {
					publisher.fault_at[kind] = n
					found = true
				}
			}
			must(found)
		}
		return
	}
	must(false)
}

// The observer under both trackers of one returning run: their bookkeeping and
// anything else still live afterwards is counted.
main :: proc() {
	observer: mem.Tracking_Allocator
	mem.tracking_allocator_init(&observer, context.allocator)
	defer mem.tracking_allocator_destroy(&observer)
	{
		context.allocator = mem.tracking_allocator(&observer)
		consume()
	}
	fmt.printfln("teardown=%d bad=%d", len(observer.allocation_map), len(observer.bad_free_array))
}

consume :: proc() {
	args := os.args
	if len(args) != 4 && len(args) != 5 {os.exit(2)}
	state := State{destination = args[1]}
	budget := Budget{left = max(int), backing = context.allocator}
	action := args[2]
	if action != "none" {
		colon := strings.index_byte(action, ':')
		must(colon > 0)
		state.what, state.point = action[:colon], action[colon + 1:]
		if state.what == "oom" {
			n, ok := strconv.parse_int(state.point)
			must(ok)
			budget.left, state.what, state.point = n, "", ""
		}
		if state.what == "fault" {set_fault(state.point)}
	}
	forbidden: [1]publisher.Identity
	count := 0
	if len(args) == 5 {
		st: posix.stat_t
		must(posix.stat(cpath(args[4]), &st) == .OK)
		forbidden[0] = {u64(st.st_dev), u64(st.st_ino)}
		count = 1
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, mem.Allocator{budget_proc, &budget})
	defer mem.tracking_allocator_destroy(&track)
	small := "NEW\n"
	fresh := transmute([]u8)small
	// The fixture has its own tracker, outside the publisher's budget and counts.
	fixture: mem.Tracking_Allocator
	mem.tracking_allocator_init(&fixture, context.allocator)
	defer mem.tracking_allocator_destroy(&fixture)
	// lifetime: main owns `large`, nil unless "big". The request borrows it until
	// publish returns. A literal and an empty view are never released.
	large: []u8
	switch state.what {
	case "big":
		deny := Budget{left = 0, backing = mem.tracking_allocator(&fixture)}
		a := mem.Allocator{budget_proc, &deny} if state.point == "denied" else mem.tracking_allocator(&fixture)
		ok: bool
		large, ok = repeated(small, a)
		must(ok)
		fresh = large
	case "empty":
		fresh = nil
	}
	checked := state.what == "prove"
	tree := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = fresh}}
	request := publisher.Request {
		destination = state.destination,
		tree = tree[:],
		selected = head(&state),
		overwrite = args[3] == "overwrite",
		forbidden = forbidden[:count],
		host = {data = &state, head = head, owned = owned, observe = observe},
	}
	if checked {
		request.host.owned = claim_all
		request.host.prove = prove
		if state.point == "Neither" {
			request.host.owned, request.host.prove = nil, nil
		} else {
			found := false
			for proof in publisher.Proof {
				if fmt.tprint(proof) == state.point {
					state.proof, found = proof, true
				}
			}
			must(found)
		}
	}
	// The selected evidence is taken above; the head moves after it.
	if state.what == "stale" && state.point == "now" {state.stale = true}
	open_before := open_descriptors()
	report := publisher.publish(&request, mem.tracking_allocator(&track))
	left_open := open_descriptors() - open_before
	if large != nil {delete(large, mem.tracking_allocator(&fixture))}
	fmt.println(report.status)
	fmt.println(publisher.retained(&report))
	fmt.printfln("leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
	seen: [publisher.Fault]int
	when publisher.FAULTS {seen = publisher.fault_seen}
	fmt.printfln("owned=%d payload=%d fds=%d fixture_allocs=%d fixture_frees=%d fixture_live=%d fixture_bad=%d" +
		" legacy=%d points=%d read=%d stream=%d dir=%d walk=%d retire=%d held=%d",
		state.owned_calls, budget.payloads, left_open, fixture.total_allocation_count, fixture.total_free_count,
		len(fixture.allocation_map), len(fixture.bad_free_array), state.legacy_calls, state.points,
		seen[.Read_Close], seen[.Stream_Close], seen[.Dir_Close], seen[.Walk_Close], seen[.Retire_Close], seen[.Held_Close])
}
