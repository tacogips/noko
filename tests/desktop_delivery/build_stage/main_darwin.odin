#+build darwin
package main

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"

Gate :: struct {
	id: dd.Root_ID,
	request: dd.Request,
	used: bool,
	calls, cancellation_checks, cancel_at: int,
}

consume_fixture :: proc(data: rawptr, id: dd.Root_ID, request: dd.Request) -> dd.Error {
	gate := (^Gate)(data)
	if gate == nil do return .Authority
	gate.calls += 1
	if gate.used || gate.id != id || gate.request != request do return .Authority
	gate.used = true
	return .None
}

cancel_fixture :: proc(data: rawptr) -> bool {
	gate := (^Gate)(data)
	gate.cancellation_checks += 1
	return gate.cancellation_checks == gate.cancel_at
}

open_dir :: proc(path: string) -> (posix.FD, dd.Root_ID, bool) {
	name, err := strings.clone_to_cstring(path)
	if err != nil || name == nil do return -1, {}, false
	defer delete(name)
	fd := posix.open(name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 do return -1, {}, false
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK {
		_ = posix.close(fd)
		return -1, {}, false
	}
	return fd, {u64(u32(s.st_dev)), u64(s.st_ino)}, true
}

parse_pin :: proc(generation, digest: string) -> (dd.Bundle_Pin, bool) {
	pin: dd.Bundle_Pin
	if !decode(generation, pin.generation[:]) || !decode(digest, pin.digest[:]) do return {}, false
	return pin, true
}

decode :: proc(s: string, into: []u8) -> bool {
	if len(s) != 2*len(into) do return false
	_, ok := hex.decode_into_buffer(transmute([]u8)s, into)
	return ok
}

print_hex :: proc(bytes: []u8) {
	for b in bytes do fmt.printf("%02x", b)
}

print_pin :: proc(id: dd.ID, digest: dd.Digest) {
	id := id
	digest := digest
	print_hex(id[:])
	fmt.print(" ")
	print_hex(digest[:])
	fmt.println()
}

done :: proc(outcome: dd.Outcome) -> bool {
	if outcome.decision == .Allow && outcome.primary == .None && outcome.cleanup == .None do return true
	fmt.eprintfln("%v %v %v %v", outcome.decision, outcome.primary, outcome.cleanup, outcome.publication)
	return false
}

read_image :: proc(path: string) -> ([]u8, bool) {
	file, opened := os.open(path)
	if opened != nil do return nil, false
	size, measured := os.file_size(file)
	if measured != nil || size <= 0 || size > dd.MAX_ICON_BYTES {
		_ = os.close(file)
		return nil, false
	}
	bytes, read := os.read_entire_file(file, context.allocator)
	closed := os.close(file)
	if read != nil || closed != nil {
		delete(bytes)
		return nil, false
	}
	return bytes, true
}

build_case :: proc(w: ^local.Workspace, id: dd.Root_ID, arguments: []string, mode: dd.Build_Mode, granted: bool) -> int {
	if len(arguments) != 7 do return 2
	source, sid, fs := open_dir(arguments[0])
	if !fs do return 2
	defer posix.close(source)
	compiler, cid, fc := open_dir(arguments[1])
	if !fc do return 2
	defer posix.close(compiler)
	inputs := local.Build_Inputs{
		source_fd = source, toolchain_fd = compiler, source_id = sid, toolchain_id = cid,
		mode = mode, minimum_build_number = 1, allow_test_version = mode == .Check,
	}
	if len(arguments[2]) != len(inputs.revision) do return 2
	copy(inputs.revision[:], arguments[2])
	copy(inputs.soko_revision[:], local.SOKO_BUILD_REVISION)
	if !decode(arguments[3], inputs.source_digest[:]) || !decode(arguments[4], inputs.toolchain_digest[:]) do return 2
	n, numeric := strconv.parse_u64_of_base(arguments[6], 10)
	if !numeric do return 2
	request := dd.Build_Request{version = arguments[5], build_number = n}
	gate := Gate{id = id, request = {verb = .Build, build_request = request}}
	if input_error := local.workspace_build_inputs(w, inputs); input_error != .None do return 2
	// lifetime: both the synchronous operation and its callback end before gate.
	if granted && local.workspace_authorize(w, {data = rawptr(&gate), consume = consume_fixture}) != .None do return 2
	defer local.workspace_clear_authority(w)
	pin, outcome := local.build(w, request)
	if !done(outcome) do return 1
	if !gate.used || outcome.publication != .Committed do return 2
	print_pin(pin.generation, pin.digest)
	return 0
}

stage_case :: proc(w: ^local.Workspace, id: dd.Root_ID, arguments: []string, granted: bool, observation: ^Stage_Observation = nil) -> int {
	if len(arguments) != 4 do return 2
	pin, parsed := parse_pin(arguments[0], arguments[1])
	if !parsed do return 2
	icon, read := read_image(arguments[2])
	if !read do return 2
	defer delete(icon)
	metadata := dd.Metadata{icon = icon}
	if !decode(arguments[3], metadata.icon_digest[:]) do return 2
	build_pin := dd.Build_Pin{pin.generation, pin.digest}
	gate := Gate{id = id, request = {verb = .Stage, build = build_pin}}
	authority := local.Workspace_Authority{data = rawptr(&gate), consume = consume_fixture}
	if observation != nil {
		gate.cancel_at = observation.cancel_at
		authority.cancelled = cancel_fixture
		if observation.deny do gate.request = {}
	}
	// lifetime: both the synchronous operation and its callback end before gate.
	if granted && local.workspace_authorize(w, authority) != .None do return 2
	defer local.workspace_clear_authority(w)
	staged: dd.Bundle_Pin
	outcome: dd.Outcome
	if observation == nil {
		staged, outcome = local.stage(w, build_pin, metadata)
	} else {
		staged, outcome = observe_stage(w, build_pin, metadata, &gate, observation)
	}
	if !done(outcome) do return 1 if staged == {} else 2
	if !gate.used || outcome.publication != .Committed do return 2
	print_pin(staged.generation, staged.digest)
	return 0
}

inspect_case :: proc(w: ^local.Workspace, arguments: []string, deny_allocation: bool) -> int {
	if len(arguments) != 2 && len(arguments) != 3 do return 2
	pin, parsed := parse_pin(arguments[0], arguments[1])
	if !parsed do return 2
	if len(arguments) == 2 {
		allocator := mem.nil_allocator() if deny_allocation else context.allocator
		bundle, observed := local.inspect_staged(w, pin, allocator)
		if !done(observed) do return 1
		defer delete(bundle.version)
		fmt.printfln("%s %d", bundle.version, bundle.build_number)
		return 0
	}
	fd, rid, ok := open_dir(arguments[2])
	if !ok do return 2
	defer posix.close(fd)
	root, opened := local.root_open(fd, rid, w)
	if opened != .None {
		fmt.eprintfln("%v", opened)
		return 1
	}
	bundle, observed := local.inspect(&root, .Current, pin, context.allocator)
	closed := local.root_close(&root)
	if !done(observed) || closed != .None do return 1
	defer delete(bundle.version)
	fmt.printfln("%s %d", bundle.version, bundle.build_number)
	return 0
}

run_case :: proc(args: []string) -> int {
	if len(args) < 2 do return 2
	fd, id, ok := open_dir(args[1])
	if !ok do return 2
	defer posix.close(fd)
	if args[0] == "snapshot" {
		digest, err := local.snapshot_digest(fd, id)
		if err != .None || len(args) != 2 do return 1
		print_hex(digest[:])
		fmt.println()
		return 0
	}
	if args[0] == "wrong-root" {
		wrong := id
		wrong.inode = 2 if wrong.inode == 1 else 1
		w, err := local.workspace_open(fd, wrong)
		if local.workspace_close(&w) != .None do return 2
		return 0 if err == .Identity else 1
	}
	workspace, opened := local.workspace_open(fd, id)
	if opened != .None do return 2
	code := 2
	switch args[0] {
	case "build", "build-ungranted": code = build_case(&workspace, id, args[2:], .Check, args[0] == "build")
	case "build-release": code = build_case(&workspace, id, args[2:], .Release, true)
	case "stage", "stage-ungranted": code = stage_case(&workspace, id, args[2:], args[0] == "stage")
	case "stage-observe", "stage-observe-ungranted", "stage-observe-denied":
		code = stage_observation_case(&workspace, id, args[2:], args[0] != "stage-observe-ungranted", args[0] == "stage-observe-denied")
	case "inspect", "inspect-deny-allocation": code = inspect_case(&workspace, args[2:], args[0] == "inspect-deny-allocation")
	}
	closed := local.workspace_close(&workspace)
	if closed != .None || local.workspace_close(&workspace) != .None do return 2
	return code
}

main :: proc() {
	os.exit(run_case(os.args[1:]))
}
