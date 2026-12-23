package main

// Independent reader of one run directory, used by http.py. It never goes
// through HTTP or the host.
//
//   oracle read DIR RUN_ID DEFINITION   committed journal and its replay
//   oracle hold DIR                     hold the runstore owner until stdin EOF

import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import fp "../../../odin/flowplan"
import fpl "../../../odin/flowplan/local"
import rs "../../../odin/runstate"
import store "../../../odin/runstore"

fail :: proc(what: string) -> ! {
	fmt.eprintln("oracle:", what)
	os.exit(1)
}

open_directory :: proc(path: string) -> i32 {
	name := strings.clone_to_cstring(path)
	fd := i32(posix.open(name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {fail("open")}
	return fd
}

hold :: proc(path: string) {
	fd := open_directory(path)
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {fail("stat")}
	owner: store.Owner
	token, status := store.acquire(&owner, fd, u64(u32(info.st_dev)), u64(info.st_ino))
	if status.reason != .None {fail("acquire")}
	fmt.println("held")
	buffer: [16]u8
	for posix.read(posix.FD(0), raw_data(buffer[:]), len(buffer)) > 0 {}
	_ = store.close(&owner, token)
}

no_results :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, store.Reason) {
	// A compute run stores no result, so replay must never ask for one.
	fail("result read")
}

print_hex :: proc(label: string, data: []u8) {
	fmt.printf("%s=", label)
	for value in data {fmt.printf("%02x", value)}
	fmt.println()
}

read :: proc(path, id_text, definition: string) {
	id, ok := strconv.parse_u64_maybe_prefixed(id_text)
	if !ok {fail("run id")}
	fd := open_directory(path)
	header, summary, status := store.committed(fd, id)
	if status.reason == .Missing {
		fmt.println("missing")
		return
	}
	if status.reason != .None {fail("committed")}

	source, err := os.read_entire_file(definition, context.allocator)
	if err != nil {fail("definition")}
	plan, diagnostic := fp.compile(source, nil, context.allocator)
	if plan == nil || diagnostic.code != .None {fail("compile")}
	owner, code := fpl.open_owner(&plan, {roles = {.Compute}}, context.allocator)
	if code != .None {fail("owner")}
	a, b := new(rs.Workspace), new(rs.Workspace)
	head, _, replayed := store.committed_replay(fd, header, fpl.owner_plan(&owner), summary.revision, summary.digest, no_results, nil, a, b)
	if replayed.reason != .None {fail("replay")}
	terminal, ended := rs.terminal_view(head)
	if !ended {
		fmt.println("running")
		return
	}
	fmt.printf("cause=%v\n", terminal.cause)
	fmt.printf("sink_size=%d\n", terminal.sink.size)
	print_hex("sink", terminal.sink.hash[:])
	view, viewed := fp.summary(&plan)
	if !viewed {fail("summary")}
	fmt.printf("definition_matches=%v\n", header.identity.definition == view.instance)
	expected_policy: [32]u8
	name := "noko-web-compute-1"
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)name)
	sha2.final(&hash, expected_policy[:])
	fmt.printf("policy_matches=%v\n", header.identity.policy == expected_policy)
}

main :: proc() {
	switch {
	case len(os.args) == 3 && os.args[1] == "hold": hold(os.args[2])
	case len(os.args) == 5 && os.args[1] == "read": read(os.args[2], os.args[3], os.args[4])
	case: fail("usage")
	}
}
