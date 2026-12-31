#+test

#+build darwin
package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import image ".."
import dd "../../desktopdelivery"

foreign import bridge_test_libc "system:c"
foreign bridge_test_libc {
	@(private = "file", link_name = "fsetxattr")
	bridge_test_setxattr :: proc "c" (fd: i32, name: cstring, value: rawptr, size: uint, position: u32, options: i32) -> i32 ---
}

@(private = "file")
BRIDGE_TEST_TICKET :: "org.noko.bridge-ticket"
@(private = "file")
BRIDGE_TEST_TICKET_BYTES :: string("inert ticket attribute")
@(private = "file")
BRIDGE_TEST_SEAL :: "fixture seal"

@(private = "file")
Bridge_Test_Fixture :: struct {
	path: string,
	root: ^os.File,
	parent: posix.FD,
	fds: [Held_Tree_Slot]posix.FD,
	pins: Held_Tree_Pins,
	stage: dd.Bundle,
	layout: image.Inventory_Layout,
}

@(private = "file")
bridge_test_digest :: proc(bytes: []u8) -> (digest: dd.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}

@(private = "file")
bridge_test_fill :: proc(fd: posix.FD, mode: u16, bytes: []u8) -> bool {
	remaining := bytes
	for len(remaining) > 0 {
		n := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > len(remaining) do return false
		remaining = remaining[n:]
	}
	return posix.fchmod(fd, transmute(posix.mode_t)mode) == .OK
}

@(private = "file")
bridge_test_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	pins := (^Held_Tree_Pins)(data)
	if scope.run != pins.run || scope.attempt != pins.attempt ||
	   scope.request != pins.request || scope.root != pins.root_id {
		return .Authority
	}
	return .None
}

@(private = "file")
bridge_test_create :: proc(
	t: ^testing.T, pins: ^Held_Tree_Pins, parent: posix.FD, id: dd.Root_ID,
	path: string, kind: Held_Metadata_Kind,
) -> (posix.FD, Held_Metadata_Pin) {
	scope := Held_Metadata_Scope{pins.run, pins.attempt, pins.request, pins.root_id, id, path, kind}
	// lifetime: metadata creation borrows the fixture's pins through its synchronous lease checks.
	fd, pin, failure := held_metadata_capture_create(pins.root, parent, scope, {pins, bridge_test_current})
	if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) do return -1, {}
	when ODIN_TEST {
		testing.expect_value(t, held_meta_test_raw_stamp(t, fd), pin.stamp)
	}
	return fd, pin
}

@(private = "file")
bridge_test_init :: proc(t: ^testing.T, f: ^Bridge_Test_Fixture, layout: image.Inventory_Layout, stapled := true) -> bool {
	f.parent = -1
	for &fd in f.fds do fd = -1
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp("", "noko-held-bridge-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	root, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	f.root = root
	fd := posix.FD(os.fd(root))
	stat: posix.stat_t
	if !testing.expect_value(t, posix.fstat(fd, &stat), .OK) do return false
	f.pins = {root = fd, root_id = held_tree_identity(stat).id, enclosing = "enclosing"}
	f.pins.run[0], f.pins.attempt[0], f.pins.request[0] = 10, 20, 30
	parent, enclosing := bridge_test_create(t, &f.pins, fd, f.pins.root_id, "enclosing", .Directory)
	if parent < 0 do return false
	f.parent, f.pins.enclosing_pin, f.layout = parent, enclosing, layout

	// Inert arm64 executable with a fixture signature command. The three
	// distinct payloads permit checking ownership across callback reuse.
	mach := [?]u32le{
		0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
		0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
		0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
		0x1d, 16, 104, 4, 1,
	}
	at := 0
	for spec, slot in HELD_TREE_LAYOUT {
		if slot == .Ticket && (!stapled || layout.ticket != .Separate_File) do continue
		containing, id := f.parent, enclosing.identity.id
		if slot != .App {
			containing, id = f.fds[spec.parent], f.pins.members[spec.parent].identity.id
		}
		slot_path, allocation := strings.concatenate({"enclosing/Noko.app", "/" if spec.path != "" else "", spec.path}, context.allocator)
		if !testing.expect_value(t, allocation, nil) do return false
		dir := spec.kind == .Directory
		member, creation := bridge_test_create(t, &f.pins, containing, id, slot_path, .Directory if dir else .File)
		delete(slot_path, context.allocator)
		if member < 0 do return false
		f.fds[slot] = member

		payload: []u8
		kind: dd.Member_Kind
		switch spec.kind {
		case .Directory: kind = .Directory
		case .Executable:
			kind = .Executable
			mach[len(mach)-1] = u32le(100 + int(spec.role))
			payload = mem.slice_to_bytes(mach[:])
		case .Plist:
			kind = .Plist
			payload = transmute([]u8)string("inert plist")
		case .Icon:
			kind = .Icon
			payload = transmute([]u8)string("inert icon")
		case .Seal: payload = transmute([]u8)string(BRIDGE_TEST_SEAL)
		case .Ticket: payload = transmute([]u8)string("separate fixture ticket")
		case .Invalid: return false
		}
		content: Held_Tree_Content_Pin
		if !dir {
			content = {u64(len(payload)), bridge_test_digest(payload)}
			if !testing.expect(t, bridge_test_fill(member, spec.mode, payload)) do return false
		}
		f.pins.members[slot] = {.Creation_Pin, creation.identity, creation, content}
		if kind != .Invalid && slot != .App && slot != .Signature {
			f.stage.members[at] = {spec.path, kind, spec.role, spec.mode, content.length, content.digest}
			at += 1
		}
	}
	if !testing.expect_value(t, at, dd.BUNDLE_MEMBER_COUNT) do return false
	for spec, slot in HELD_TREE_LAYOUT {
		if spec.kind == .Directory &&
		   !testing.expect_value(t, posix.fchmod(f.fds[slot], transmute(posix.mode_t)spec.mode), .OK) {
			return false
		}
	}
	if stapled && layout.ticket == .Attribute {
		host := f.fds[.Seal] if layout.attribute_path == image.APP_SEAL_PATH else f.fds[.App]
		set := bridge_test_setxattr(i32(host), BRIDGE_TEST_TICKET, raw_data(BRIDGE_TEST_TICKET_BYTES), len(BRIDGE_TEST_TICKET_BYTES), 0, 0)
		if !testing.expect_value(t, set, 0) do return false
		f.pins.ticket = {mode = .Pinned, value = {len(BRIDGE_TEST_TICKET_BYTES), bridge_test_digest(transmute([]u8)string(BRIDGE_TEST_TICKET_BYTES))}}
	}
	return true
}

@(private = "file")
bridge_test_destroy :: proc(t: ^testing.T, f: ^Bridge_Test_Fixture) {
	for fd in f.fds {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	if f.parent >= 0 do testing.expect_value(t, posix.close(f.parent), .OK)
	if f.root != nil do testing.expect_value(t, os.close(f.root), nil)
	if f.path != "" {
		testing.expect_value(t, os.remove_all(f.path), nil)
		delete(f.path, context.allocator)
	}
}

@(private = "file")
bridge_test_walk :: proc(f: ^Bridge_Test_Fixture, phase := Held_Tree_Phase.Final, allocator := context.allocator) -> (Held_Tree, Held_Tree_Failure) {
	return observe_native_held_app_tree(f.parent, f.pins.enclosing_pin.identity.id, f.pins.members[.App].identity.id,
		&f.stage, f.layout, phase, &f.pins, allocator)
}

@(private = "file")
bridge_test_denied :: proc(t: ^testing.T, tree: ^Held_Tree, failure, expected: Held_Tree_Failure) {
	testing.expect_value(t, failure, expected)
	testing.expect_value(t, tree.phase, .Invalid)
	testing.expect(t, tree.count == 0 && tree.final_digest == {} && tree.final.attribute.name == "")
	for bytes in tree.executables do testing.expect(t, bytes == nil)
	held_tree_destroy(tree)
}

@(test)
held_observer_retains_real_app_bytes_for_both_ticket_layouts :: proc(t: ^testing.T) {
	for layout in ([?]image.Inventory_Layout{
		{ticket = .Separate_File},
		{.Attribute, image.APP_SEAL_PATH, BRIDGE_TEST_TICKET},
		{.Attribute, "", BRIDGE_TEST_TICKET},
	}) {
		f: Bridge_Test_Fixture
		if !bridge_test_init(t, &f, layout) {
			bridge_test_destroy(t, &f)
			return
		}
		pins := f.pins
		probe := posix.off_t(0)
		testing.expect_value(t, posix.lseek(f.parent, probe, .SET), probe)
		out, failure := bridge_test_walk(&f)
		testing.expect_value(t, posix.lseek(f.parent, 0, .CUR), probe)
		testing.expect_value(t, f.pins, pins)
		bridge_test_destroy(t, &f)

		testing.expect_value(t, failure, Held_Tree_Failure{})
		testing.expect(t, out.phase == .Final && out.final_digest != {})
		testing.expect_value(t, out.count, 12 if layout.ticket == .Separate_File else 11)
		for slot in ([?]Held_Tree_Slot{.CLI, .Main, .Storage}) {
			spec := held_tree_spec(slot)
			bytes := out.executables[spec.role]
			testing.expect_value(t, u64(len(bytes)), pins.members[slot].content.length)
			testing.expect_value(t, bridge_test_digest(bytes), pins.members[slot].content.digest)
		}
		if layout.ticket == .Attribute {
			testing.expect_value(t, out.final.attribute.name, BRIDGE_TEST_TICKET)
			testing.expect_value(t, out.final.attribute.digest, pins.ticket.value.digest)
		}
		held_tree_destroy(&out)
	}
}

@(test)
held_observer_refuses_unpinned_and_tampered_app_inputs :: proc(t: ^testing.T) {
	layout := image.Inventory_Layout{.Attribute, image.APP_SEAL_PATH, BRIDGE_TEST_TICKET}
	f: Bridge_Test_Fixture
	defer bridge_test_destroy(t, &f)
	if !bridge_test_init(t, &f, layout, stapled = false) do return
	pre, pre_err := bridge_test_walk(&f, .Pre_Ticket)
	testing.expect(t, pre_err == {} && pre.phase == .Pre_Ticket && pre.final_digest == {})
	held_tree_destroy(&pre)

	pin := &f.pins.members[.Seal]
	trusted := pin^
	pin.creation = {}
	missing, miss_err := bridge_test_walk(&f, .Pre_Ticket)
	bridge_test_denied(t, &missing, miss_err, {primary = .Pin})
	pin^ = trusted
	pin.content = {}
	zero, zero_err := bridge_test_walk(&f, .Pre_Ticket)
	bridge_test_denied(t, &zero, zero_err, {primary = .Pin})
	pin^ = trusted

	// One changed byte on the same inode, with its original stamp and pin.
	changed: u8 = 'X'
	fd := f.fds[.Seal]
	if !testing.expect_value(t, posix.pwrite(fd, &changed, 1, 0), 1) do return
	tampered, tamper_err := bridge_test_walk(&f, .Pre_Ticket)
	bridge_test_denied(t, &tampered, tamper_err, {primary = .Pin})
	testing.expect_value(t, pin^, trusted)

	original: u8 = BRIDGE_TEST_SEAL[0]
	if !testing.expect_value(t, posix.pwrite(fd, &original, 1, 0), 1) do return
	set := bridge_test_setxattr(i32(fd), BRIDGE_TEST_TICKET, raw_data(BRIDGE_TEST_TICKET_BYTES), len(BRIDGE_TEST_TICKET_BYTES), 0, 0)
	if !testing.expect_value(t, set, 0) do return
	early, early_err := bridge_test_walk(&f, .Pre_Ticket)
	bridge_test_denied(t, &early, early_err, {primary = .Metadata})
	f.pins.ticket = {mode = .Pinned, value = {len(BRIDGE_TEST_TICKET_BYTES), trusted.content.digest}}
	wrong, wrong_err := bridge_test_walk(&f)
	bridge_test_denied(t, &wrong, wrong_err, {primary = .Metadata})
}

@(test)
held_observer_refuses_same_byte_descriptor_substitution :: proc(t: ^testing.T) {
	f: Bridge_Test_Fixture
	defer bridge_test_destroy(t, &f)
	if !bridge_test_init(t, &f, {ticket = .Separate_File}) do return
	original, original_err := bridge_test_walk(&f)
	digest := original.final_digest
	held_tree_destroy(&original)
	if !testing.expect(t, original_err == {} && digest != {}) do return

	spec := held_tree_spec(.Seal)
	pin := f.pins.members[.Seal]
	parent_slot := spec.parent
	parent := f.fds[parent_slot]
	parent_id := f.pins.members[parent_slot].identity.id
	request := Held_Tree_File_Request{
		parent = parent, leaf = spec.leaf, id = pin.identity.id, identity = pin.identity,
		kind = spec.kind, role = spec.role, mode = spec.mode, max_bytes = dd.MAX_RECORD_BYTES,
		content = pin.content, policy = pin.policy, creation = pin.creation, ticket = {mode = .No_Ticket},
		scope = {f.pins.run, f.pins.attempt, f.pins.request, f.pins.root_id, parent_id,
		         "enclosing/Noko.app/" + image.APP_SEAL_PATH, .File},
	}
	working := Held_Observer{allocator = context.allocator}
	defer testing.expect_value(t, destroy_held_file(&working.retained), .None)
	borrowed, observed := held_observer_file(&working, request)
	if !testing.expect(t, observed == {} && string(borrowed.bytes) == BRIDGE_TEST_SEAL) do return

	// Supply the right name under the wrong live descriptor.
	substituted := request
	substituted.parent = f.fds[.Contents]
	rejected, why := held_observer_file(&working, substituted)
	testing.expect_value(t, why, Held_Tree_Failure{primary = .Identity})
	testing.expect(t, rejected.bytes == nil && working.retained.bytes == nil)
	testing.expect_value(t, posix.lseek(parent, 0, .CUR), 0)

	// Keep the original inode held. Exclusive creation requires a private
	// parent, so restore its final mode before either observer sees the swap.
	if !testing.expect_value(t, posix.unlinkat(parent, spec.leaf, {}), .OK) do return
	if !testing.expect_value(t, posix.fchmod(parent, transmute(posix.mode_t)u16(0o700)), .OK) do return
	fd, replacement := bridge_test_create(t, &f.pins, parent, parent_id, request.scope.slot, .File)
	defer if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	parent_mode := transmute(posix.mode_t)held_tree_spec(parent_slot).mode
	if !testing.expect_value(t, posix.fchmod(parent, parent_mode), .OK) || fd < 0 do return
	if !testing.expect(t, bridge_test_fill(fd, spec.mode, transmute([]u8)string(BRIDGE_TEST_SEAL))) do return
	if !testing.expect(t, replacement.identity.id != request.id) do return
	new_file, new_err := held_observer_file(&working, request)
	testing.expect_value(t, new_err, Held_Tree_Failure{primary = .Identity})
	testing.expect(t, new_file.bytes == nil && working.retained.bytes == nil)
	walk, walk_err := bridge_test_walk(&f)
	bridge_test_denied(t, &walk, walk_err, {primary = .Pin})

	// Admit the independently created inode with its own pin and the original
	// content pin. The public walk must produce the same content subject.
	f.pins.members[.Seal] = {pin.policy, replacement.identity, replacement, pin.content}
	fresh, fresh_err := bridge_test_walk(&f)
	defer held_tree_destroy(&fresh)
	testing.expect_value(t, fresh_err, Held_Tree_Failure{})
	testing.expect_value(t, fresh.final_digest, digest)
}

@(private = "file")
Bridge_Test_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at, live, fail_free_size, free_failures: int,
}

@(private = "file")
bridge_test_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Bridge_Test_Allocator)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		state.calls += 1
		if state.calls == state.fail_at do return nil, .Out_Of_Memory
	}
	bytes, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, location)
	if err != .None do return bytes, err
	if allocating do state.live += 1
	if mode == .Free && old != nil {
		state.live -= 1
		// Odin's typed free reports an unknown size as zero. Zero also
		// disables injection, but these releases still drop a live allocation.
		if state.fail_free_size > 0 && old_size == state.fail_free_size {
			// Free with the backing allocator exactly once, then report uncertainty.
			state.free_failures += 1
			return nil, .Invalid_Argument
		}
	}
	return bytes, err
}

@(test)
held_observer_mount_refuses_writable_root_and_pin_substitutions :: proc(t: ^testing.T) {
	f: Bridge_Test_Fixture
	defer bridge_test_destroy(t, &f)
	if !bridge_test_init(t, &f, {ticket = .Separate_File}) do return
	app, app_failure := bridge_test_walk(&f)
	defer held_tree_destroy(&app)
	if !testing.expect(t, app_failure == {} && app.final_digest != {}) do return
	state := Bridge_Test_Allocator{backing = context.allocator}
	allocator := mem.Allocator{bridge_test_allocator, &state}
	request := Held_Tree_Mount_Request{f.pins.run, f.pins.attempt, f.pins.request, nil}

	zero, zero_err := observe_native_held_mount_tree(f.parent, app.parent_id, app.app_id,
		&f.stage, f.layout, {}, request, allocator)
	bridge_test_denied(t, &zero, zero_err, {primary = .Pin})
	writable, write_err := observe_native_held_mount_tree(f.parent, app.parent_id, app.app_id,
		&f.stage, f.layout, app.final_digest, request, allocator)
	bridge_test_denied(t, &writable, write_err, {primary = .Metadata})
	substituted, substitute_err := observe_native_held_mount_tree(f.parent, f.pins.root_id, app.app_id,
		&f.stage, f.layout, app.final_digest, request, allocator)
	bridge_test_denied(t, &substituted, substitute_err, {primary = .Identity})
	prior := Held_Tree_Mount_Pins{run = request.run, attempt = request.attempt, request = request.request}
	request.prior = &prior
	stale, stale_err := observe_native_held_mount_tree(f.parent, app.parent_id, app.app_id,
		&f.stage, f.layout, app.final_digest, request, allocator)
	bridge_test_denied(t, &stale, stale_err, {primary = .Pin})
	prior.frozen_digest = app.final_digest
	drift, drift_err := observe_native_held_mount_tree(f.parent, app.parent_id, app.app_id,
		&f.stage, f.layout, app.final_digest, request, allocator)
	bridge_test_denied(t, &drift, drift_err, {primary = .Identity})
	testing.expect_value(t, state.calls, 0)
}

@(test)
held_observer_reports_cleanup_and_releases_partial_owners :: proc(t: ^testing.T) {
	f: Bridge_Test_Fixture
	defer bridge_test_destroy(t, &f)
	if !bridge_test_init(t, &f, {.Attribute, image.APP_SEAL_PATH, BRIDGE_TEST_TICKET}) do return
	state := Bridge_Test_Allocator{backing = context.allocator}
	// lifetime: the allocator state outlives each walk and each owned tree.
	allocator := mem.Allocator{bridge_test_allocator, &state}
	out, failure := bridge_test_walk(&f, allocator = allocator)
	held_tree_destroy(&out)
	if !testing.expect(t, failure == {} && state.calls > 10 && state.live == 0) do return
	testing.expect_value(t, state.free_failures, 0)
	baseline := state.calls
	for i in 1..=baseline {
		state.calls, state.fail_at = 0, i
		refused, why := bridge_test_walk(&f, allocator = allocator)
		bridge_test_denied(t, &refused, why, {primary = .Allocation})
		testing.expect_value(t, state.live, 0)
		testing.expect_value(t, state.free_failures, 0)
	}
	state.fail_at, state.fail_free_size = 0, len(BRIDGE_TEST_SEAL)
	refused, why := bridge_test_walk(&f, allocator = allocator)
	bridge_test_denied(t, &refused, why, {cleanup = .IO})
	testing.expect_value(t, state.free_failures, 1)
	testing.expect_value(t, state.live, 0)

	// The reader hashes the complete data fork before finding this mismatch,
	// so the failure path must release both its retained bytes and scratch.
	f.pins.members[.Seal].content.digest[0] ~= 1
	both, both_err := bridge_test_walk(&f, allocator = allocator)
	bridge_test_denied(t, &both, both_err, {primary = .Pin, cleanup = .IO})
	testing.expect_value(t, state.free_failures, 2)
	testing.expect_value(t, state.live, 0)

	f.pins.members[.Seal].content.digest[0] ~= 1
	state.fail_free_size = size_of(Held_Metadata_Scratch)
	scratch, scratch_err := bridge_test_walk(&f, allocator = allocator)
	bridge_test_denied(t, &scratch, scratch_err, {cleanup = .IO})
	testing.expect_value(t, state.free_failures, 3)
	testing.expect_value(t, state.live, 0)
}
