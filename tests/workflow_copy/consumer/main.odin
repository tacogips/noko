package main

// Independent consumer of the production publisher with deterministic barriers.
//
//   consumer DESTINATION ACTION keep|overwrite [FORBIDDEN_DIR]
//   consumer DESTINATION oom:N keep|overwrite
//
// ACTION is "none" or "WHAT:POINT". The barrier runs at the named publisher
// boundary. It prints the status, the retained path and the leak count. The
// new bundle holds "NEW\n". A tree holding "OLD\n" or "NEW\n" counts as owned.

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
}

head :: proc(data: rawptr) -> wc.Evidence {
	s := (^State)(data)
	sequence: i64 = 1
	if s.stale {sequence = 2}
	return {authority = {0 = 1}, id = "one", sequence = sequence, commit = 1, revision = {0 = 2}, instance = {0 = 3}}
}

owned :: proc(data: rawptr, tree: []wc.Entry) -> bool {
	if len(tree) != 1 {return false}
	e := tree[0]
	return e.path == wc.BUNDLE_FILE && e.kind == .File && !e.executable &&
		(string(e.bytes) == "OLD\n" || string(e.bytes) == "NEW\n")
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

// Truncate the staged file, as a short write would leave it.
truncate_stage :: proc(s: ^State) {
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
			put(cpath(parent, "/", name, "/bundle/", wc.BUNDLE_FILE), "N")
			return
		}
	}
	must(false)
}

observe :: proc(data: rawptr, point: publisher.Point) -> bool {
	s := (^State)(data)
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
	case:
		must(false)
	}
	return true
}

// Fails every allocation after the first `left` ones.
Budget :: struct {
	left:    int,
	backing: mem.Allocator,
}

budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	b := (^Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if b.left <= 0 {return nil, .Out_Of_Memory}
		b.left -= 1
	}
	return b.backing.procedure(b.backing.data, mode, size, alignment, old, old_size, loc)
}

main :: proc() {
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
	fresh := "NEW\n"
	tree := [1]wc.Entry{{path = wc.BUNDLE_FILE, kind = .File, bytes = transmute([]u8)fresh}}
	request := publisher.Request {
		destination = state.destination,
		tree = tree[:],
		selected = head(&state),
		overwrite = args[3] == "overwrite",
		forbidden = forbidden[:count],
		host = {data = &state, head = head, owned = owned, observe = observe},
	}
	report := publisher.publish(&request, mem.tracking_allocator(&track))
	fmt.println(report.status)
	fmt.println(publisher.retained(&report))
	fmt.printfln("leaks=%d bad_frees=%d", len(track.allocation_map), len(track.bad_free_array))
}
