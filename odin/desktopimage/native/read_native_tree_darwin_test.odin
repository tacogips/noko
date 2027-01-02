#+test

#+build darwin
#+vet explicit-allocators

package imagenative

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import image ".."
import dd "../../desktopdelivery"

foreign import native_tree_test_libc "system:c"
foreign native_tree_test_libc {
	@(private = "file", link_name = "fsetxattr")
	native_tree_test_setxattr :: proc "c"(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
}

@(private = "file")
NATIVE_TREE_TEST_TICKET :: "org.noko.native-tree-fixture"
@(private = "file")
NATIVE_TREE_TEST_SEAL :: "synthetic seal for tree read"

@(private = "file")
Native_Tree_Fixture :: struct {
	path: string,
	root: ^os.File,
	parent: posix.FD,
	fds: [Held_Tree_Slot]posix.FD,
	pins: Held_Tree_Pins,
	prior: Held_Tree_Mount_Pins,
	stage: dd.Bundle,
	layout: image.Inventory_Layout,
	phase: Held_Tree_Phase,
	frozen: dd.Digest,
}

@(private = "file")
native_tree_fixture_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if (^Held_Metadata_Scope)(data)^ == scope else .Authority
}

@(private = "file")
native_tree_fixture_create :: proc(
	root, parent: posix.FD, scope: Held_Metadata_Scope,
) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	expected := scope
	// lifetime: only the synchronous fixture creation borrows expected.
	return held_metadata_capture_create(root, parent, scope, {&expected, native_tree_fixture_current})
}

@(private = "file")
native_tree_fixture_digest :: proc(bytes: []u8) -> (digest: dd.Digest) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, bytes)
	sha2.final(&hash, digest[:])
	return
}

@(private = "file")
native_tree_fixture_write :: proc(fd: posix.FD, bytes: []u8) -> bool {
	for offset := 0; offset < len(bytes); {
		remaining := bytes[offset:]
		n := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > len(bytes) - offset do return false
		offset += n
	}
	return true
}

@(private = "file")
native_tree_fixture_init :: proc(
	t: ^testing.T, f: ^Native_Tree_Fixture, ticket: image.App_Ticket_Layout,
	phase := Held_Tree_Phase.Final,
) -> bool {
	f.parent = -1
	for &fd in f.fds do fd = -1
	if !testing.expect(t, posix.getenv("TMPDIR") != nil, "Use the coordinator's private TMPDIR") do return false
	path, made := os.make_directory_temp("", "noko-native-tree-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.path = path
	root, opened := os.open(path)
	if !testing.expect_value(t, opened, nil) do return false
	f.root = root
	f.pins.root = posix.FD(os.fd(root))
	stat: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.pins.root, &stat), .OK) do return false
	f.pins.root_id = held_tree_identity(stat).id
	f.pins.enclosing = "fixture"
	f.pins.run[0], f.pins.attempt[0], f.pins.request[0] = 1, 2, 3
	scope := Held_Metadata_Scope{f.pins.run, f.pins.attempt, f.pins.request,
		f.pins.root_id, f.pins.root_id, f.pins.enclosing, .Directory}
	parent, pin, enclosing := native_tree_fixture_create(f.pins.root, f.pins.root, scope)
	f.parent, f.pins.enclosing_pin = parent, pin
	if !testing.expect(t, enclosing == {} && parent >= 0) do return false

	f.layout.ticket, f.phase = ticket, phase
	if ticket == .Attribute {
		f.layout.attribute_path = image.APP_SEAL_PATH
		f.layout.attribute_name = NATIVE_TREE_TEST_TICKET
	}
	// Inert arm64 loader commands, with distinct payloads for retained roles.
	mach := [?]u32le{
		0xfeedfacf, 0x0100000c, 0, 2, 3, 72, 0, 0,
		0x32, 24, 1, 0x000e0000, 0x000e0000, 0,
		0x0e, 32, 12, 0x7273752f, 0x62696c2f, 0x6c79642f, 0x64, 0,
		0x1d, 16, 104, 4, 1,
	}
	rows: [image.MAX_FINAL_MEMBERS]image.Inventory_Member
	count, stage_index := 0, 0
	for spec, slot in HELD_TREE_LAYOUT {
		if slot == .Ticket && (ticket != .Separate_File || phase != .Final) do continue
		containing := parent
		scope.parent = pin.identity.id
		if slot != .App {
			containing = f.fds[spec.parent]
			scope.parent = f.pins.members[spec.parent].identity.id
		}
		scope.kind = .Directory if spec.kind == .Directory else .File
		name, allocation := strings.concatenate({"fixture/Noko.app", "/" if spec.path != "" else "", spec.path}, context.allocator)
		if !testing.expect_value(t, allocation, nil) do return false
		scope.slot = name
		member, created, failed := native_tree_fixture_create(f.pins.root, containing, scope)
		delete(name, context.allocator)
		f.fds[slot] = member
		if !testing.expectf(t, failed == {} && member >= 0, "fixture creation at %v: %v", slot, failed) do return false
		p := &f.pins.members[slot]
		p^ = {policy = .Creation_Pin, identity = created.identity, creation = created}
		kind: dd.Member_Kind
		payload := transmute([]u8)spec.path
		switch spec.kind {
		case .Directory: kind = .Directory
		case .Plist: kind = .Plist
		case .Icon: kind = .Icon
		case .Executable:
			kind = .Executable
			mach[26] = u32le(int(slot))
			payload = mem.slice_to_bytes(mach[:])
		case .Seal: payload = transmute([]u8)string(NATIVE_TREE_TEST_SEAL)
		case .Ticket:
		case .Invalid: return false
		}
		if spec.kind != .Directory {
			if !testing.expect(t, native_tree_fixture_write(member, payload)) do return false
			if !testing.expect_value(t, posix.fchmod(member, transmute(posix.mode_t)spec.mode), .OK) do return false
			p.content = {u64(len(payload)), native_tree_fixture_digest(payload)}
		}
		rows[count] = {spec.path, spec.kind, spec.role, spec.mode, p.content.length, p.content.digest}
		count += 1
		if kind != .Invalid && slot != .App && slot != .Signature {
			f.stage.members[stage_index] = {spec.path, kind, spec.role, spec.mode, p.content.length, p.content.digest}
			stage_index += 1
		}
	}
	if !testing.expect_value(t, stage_index, dd.BUNDLE_MEMBER_COUNT) do return false
	for spec, slot in HELD_TREE_LAYOUT {
		if spec.kind == .Directory {
			if !testing.expect_value(t, posix.fchmod(f.fds[slot], transmute(posix.mode_t)spec.mode), .OK) do return false
		}
	}
	attributes: []image.Inventory_Attribute
	attr: [1]image.Inventory_Attribute
	if phase == .Final && ticket == .Attribute {
		bytes := "synthetic ticket"
		set := native_tree_test_setxattr(i32(f.fds[.Seal]), NATIVE_TREE_TEST_TICKET, raw_data(bytes), uint(len(bytes)), 0, 0)
		if !testing.expect_value(t, set, 0) do return false
		f.pins.ticket = {.Pinned, {u64(len(bytes)), native_tree_fixture_digest(transmute([]u8)bytes)}}
		attr[0] = {image.APP_SEAL_PATH, NATIVE_TREE_TEST_TICKET, f.pins.ticket.value.length, f.pins.ticket.value.digest}
		attributes = attr[:]
	}
	if phase == .Final {
		frozen, err := image.freeze_inventory(&f.stage, f.layout, rows[:count], attributes)
		if !testing.expect_value(t, err, dd.Error.None) do return false
		subject, subject_err := image.inventory_subject(&f.stage, f.layout, &frozen)
		if !testing.expect_value(t, subject_err, dd.Error.None) do return false
		f.frozen = subject
	}
	f.prior = {run = scope.run, attempt = scope.attempt, request = scope.request, frozen_digest = f.frozen}
	if !testing.expect_value(t, posix.fstat(parent, &f.prior.root), .OK) do return false
	for fd, slot in f.fds {
		if fd >= 0 && !testing.expect_value(t, posix.fstat(fd, &f.prior.members[slot]), .OK) do return false
	}
	return true
}

@(private = "file")
native_tree_fixture_destroy :: proc(t: ^testing.T, f: ^Native_Tree_Fixture) {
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
Native_Tree_Test_Checks :: struct {
	latch, veto: Engine_Outcome,
	high_water: u64,
	samples, polls, stop_at: int,
	expire, deny_poll, free_fault_after_stop: bool,
	backing: mem.Allocator,
	allocs, frees, live, fail_at, failed_frees: int,
	fail_free_size: Maybe(int),
	first_alloc_sample, first_unsized_free_sample, last_fault_sample, fault_free_index: int,
}

@(private = "file")
native_tree_test_local :: proc(data: rawptr, b: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Native_Tree_Test_Checks)(data)
	s.samples += 1
	if s.samples == s.stop_at {
		if s.expire do return b.grant.deadline, engine_ok()
		return 1, s.veto
	}
	return 1, engine_ok()
}

@(private = "file")
native_tree_test_poll :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Native_Tree_Test_Checks)(data)
	s.polls += 1
	if s.deny_poll do return {}, 1, s.veto
	return b.grant, 1, engine_ok()
}

@(private = "file")
native_tree_test_checks :: proc(s: ^Native_Tree_Test_Checks, c: ^Read_Checks) {
	s^ = {latch = engine_ok(), veto = {.Unknown, .Authority, .None}, high_water = 1, backing = context.allocator}
	b := Engine_Boundary{grant = {operation = .Verify, namespace = .Fixture, deadline = 1000}, step = .Observe_Candidate}
	b.grant.nonce[0] = 1
	// lifetime: the single stationary test adapter owns the clock and latch until return.
	c^ = {data = s, boundary = b, local = native_tree_test_local, poll = native_tree_test_poll,
		high_water = &s.high_water, sampled = 1, failure = &s.latch}
}

@(private = "file")
native_tree_test_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Native_Tree_Test_Checks)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		s.allocs += 1
		if s.allocs == 1 do s.first_alloc_sample = s.samples
		if s.allocs == s.fail_at {
			s.last_fault_sample = s.samples
			return nil, .Out_Of_Memory
		}
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, location)
	if err != nil do return bytes, err
	if allocating do s.live += 1
	if mode == .Free && old != nil {
		s.frees += 1
		s.live -= 1
		// Pointer-only frees pass no size hint. Zero can be injected explicitly.
		if old_size == 0 && s.first_unsized_free_sample == 0 {
			s.first_unsized_free_sample = s.samples
		}
		if fault_size, armed := s.fail_free_size.?; armed && old_size == fault_size &&
		   (!s.free_fault_after_stop || engine_bad(s.latch)) {
			s.last_fault_sample = s.samples
			s.fault_free_index = s.frees
			s.failed_frees += 1
			// Return a release error after freeing the private allocation exactly once.
			return nil, .Invalid_Argument
		}
	}
	return bytes, nil
}

@(private = "file")
native_tree_test_app :: proc(
	f: ^Native_Tree_Fixture, c: ^Read_Checks, s: ^Native_Tree_Test_Checks,
) -> (Held_Tree, Held_Tree_Failure) {
	return read_native_app_tree(c, f.parent, held_tree_identity(f.prior.root).id,
		held_tree_identity(f.prior.members[.App]).id, &f.stage, f.layout, f.phase, &f.pins,
		{native_tree_test_allocator, s})
}

@(private = "file")
native_tree_test_mount :: proc(
	f: ^Native_Tree_Fixture, c: ^Read_Checks, s: ^Native_Tree_Test_Checks, frozen: dd.Digest,
	prior: ^Held_Tree_Mount_Pins,
) -> (Held_Tree, Held_Tree_Failure) {
	request := Held_Tree_Mount_Request{f.prior.run, f.prior.attempt, f.prior.request, prior}
	return read_native_mount_tree(c, f.parent, held_tree_identity(f.prior.root).id,
		held_tree_identity(f.prior.members[.App]).id, &f.stage, f.layout, frozen, request,
		{native_tree_test_allocator, s})
}

@(private = "file")
native_tree_test_denied :: proc(t: ^testing.T, tree: ^Held_Tree, got, expected: Held_Tree_Failure) {
	testing.expect_value(t, got, expected)
	testing.expect(t, tree.phase == .Invalid && tree.count == 0 && tree.final_digest == {} &&
		tree.final.attribute.name == "" && tree.mount_pins.frozen_digest == {})
	for bytes in tree.executables do testing.expect(t, bytes == nil)
	testing.expect_value(t, held_tree_release(tree), .None)
}

@(test)
read_native_tree_app_retains_independently_pinned_bytes :: proc(t: ^testing.T) {
	for config in ([?]struct{ticket: image.App_Ticket_Layout, phase: Held_Tree_Phase}{
		{.Separate_File, .Final}, {.Attribute, .Final}, {.Attribute, .Pre_Ticket},
	}) {
		f: Native_Tree_Fixture
		if !native_tree_fixture_init(t, &f, config.ticket, config.phase) {
			native_tree_fixture_destroy(t, &f)
			return
		}
		s: Native_Tree_Test_Checks
		c: Read_Checks
		native_tree_test_checks(&s, &c)
		c.units = 4096
		saved := f.pins
		tree, failure := native_tree_test_app(&f, &c, &s)
		for spec, slot in HELD_TREE_LAYOUT {
			if spec.kind == .Directory || f.fds[slot] < 0 do continue
			n := posix.lseek(f.fds[slot], 0, .CUR)
			testing.expect_value(t, n, posix.off_t(saved.members[slot].content.length))
		}
		testing.expect_value(t, f.pins, saved)
		native_tree_fixture_destroy(t, &f)
		testing.expect_value(t, failure, Held_Tree_Failure{})
		testing.expect_value(t, tree.phase, config.phase)
		testing.expect_value(t, tree.final_digest, f.frozen)
		testing.expect_value(t, tree.count, 12 if config.ticket == .Separate_File else 11)
		testing.expect(t, s.polls > 0 && !c.stopped && s.latch == engine_ok())
		testing.expect_value(t, s.live, 4 if config.ticket == .Attribute && config.phase == .Final else 3)
		for slot in ([?]Held_Tree_Slot{.CLI, .Main, .Storage}) {
			spec := held_tree_spec(slot)
			bytes := tree.executables[spec.role]
			testing.expect_value(t, u64(len(bytes)), saved.members[slot].content.length)
			testing.expect_value(t, native_tree_fixture_digest(bytes), saved.members[slot].content.digest)
		}
		if config.ticket == .Attribute && config.phase == .Final {
			testing.expect_value(t, tree.final.attribute.name, NATIVE_TREE_TEST_TICKET)
			testing.expect_value(t, tree.final.attribute.digest, saved.ticket.value.digest)
		}
		testing.expect_value(t, held_tree_release(&tree), .None)
		testing.expect_value(t, s.live, 0)
	}
}

@(test)
read_native_tree_app_veto_matrix :: proc(t: ^testing.T) {
	f: Native_Tree_Fixture
	defer native_tree_fixture_destroy(t, &f)
	if !native_tree_fixture_init(t, &f, .Separate_File) do return
	s: Native_Tree_Test_Checks
	c: Read_Checks
	native_tree_test_checks(&s, &c)
	tree, failure := native_tree_test_app(&f, &c, &s)
	first, last := s.first_alloc_sample, s.samples
	testing.expect_value(t, held_tree_release(&tree), .None)
	if !testing.expect(t, failure == {} && first > 1 && last > first + 1) do return
	for cut in ([?]int{1, first, first + 1, last - 1, last}) {
		for reason in ([?]Engine_Outcome{{.Unknown, .Authority, .Metadata}, {.Refused, .Cancelled, .None}, engine_refuse(.Timeout)}) {
			native_tree_test_checks(&s, &c)
			s.stop_at, s.veto = cut, reason
			s.expire = reason.primary == .Timeout
			tree, failure = native_tree_test_app(&f, &c, &s)
			native_tree_test_denied(t, &tree, failure, {reason.primary, reason.cleanup})
			testing.expect_value(t, s.latch, reason)
			testing.expect(t, c.stopped && s.samples == cut && s.live == 0)
		}
	}
	native_tree_test_checks(&s, &c)
	c.units = 4096
	s.deny_poll = true
	tree, failure = native_tree_test_app(&f, &c, &s)
	native_tree_test_denied(t, &tree, failure, {primary = .Authority})
	testing.expect(t, c.stopped && s.latch == s.veto && s.polls == 1 && s.samples == 1 && s.allocs == 0)
}

@(test)
read_native_tree_app_failure_and_cleanup_matrix :: proc(t: ^testing.T) {
	f: Native_Tree_Fixture
	defer native_tree_fixture_destroy(t, &f)
	if !native_tree_fixture_init(t, &f, .Separate_File) do return
	s: Native_Tree_Test_Checks
	c: Read_Checks
	native_tree_test_checks(&s, &c)
	tree, failure := native_tree_test_app(&f, &c, &s)
	allocations, first, last := s.allocs, s.first_alloc_sample, s.samples
	testing.expect_value(t, held_tree_release(&tree), .None)
	if !testing.expect(t, failure == {} && allocations > 3) do return

	native_tree_test_checks(&s, &c)
	s.stop_at = 1
	tree, failure = read_native_app_tree(&c, -1, {}, {}, nil, {}, .Invalid, nil, {})
	native_tree_test_denied(t, &tree, failure, {primary = .Pin})
	testing.expect(t, !c.stopped && s.samples == 0)
	tree, failure = read_native_app_tree(&c, -1, {}, {}, nil, {}, .Invalid, &f.pins, {})
	native_tree_test_denied(t, &tree, failure, {primary = .Invalid})
	testing.expect(t, !c.stopped && s.samples == 0)

	for at in 1..=allocations {
		native_tree_test_checks(&s, &c)
		s.fail_at = at
		tree, failure = native_tree_test_app(&f, &c, &s)
		native_tree_test_denied(t, &tree, failure, {primary = .Allocation})
		testing.expect(t, !c.stopped && s.latch == engine_ok() && s.live == 0 &&
			s.allocs == at && s.samples == s.last_fault_sample)
	}
	native_tree_test_checks(&s, &c)
	s.fail_free_size, s.stop_at = len(NATIVE_TREE_TEST_SEAL), last
	tree, failure = native_tree_test_app(&f, &c, &s)
	native_tree_test_denied(t, &tree, failure, {cleanup = .IO})
	testing.expect(t, !c.stopped && s.latch == engine_ok() && s.live == 0 &&
		s.failed_frees == 1 && s.samples == s.last_fault_sample && s.samples == last - 1)

	native_tree_test_checks(&s, &c)
	s.fail_free_size = int(f.pins.members[.Ticket].content.length)
	s.stop_at, s.expire = first + 1, true
	tree, failure = native_tree_test_app(&f, &c, &s)
	native_tree_test_denied(t, &tree, failure, {.Timeout, .IO})
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Timeout, .IO})
	testing.expect(t, c.stopped && s.samples == first + 1 && s.failed_frees == 1 && s.live == 0)

	native_tree_test_checks(&s, &c)
	f.pins.members[.Seal].content.digest[0] ~= 1
	s.fail_free_size = len(NATIVE_TREE_TEST_SEAL)
	tree, failure = native_tree_test_app(&f, &c, &s)
	native_tree_test_denied(t, &tree, failure, {.Pin, .IO})
	testing.expect(t, !c.stopped && s.latch == engine_ok() && s.failed_frees == 1 && s.live == 0 &&
		s.samples == s.last_fault_sample)
}

@(test)
read_native_tree_attribute_scratch_cleanup_is_opt_in :: proc(t: ^testing.T) {
	f: Native_Tree_Fixture
	defer native_tree_fixture_destroy(t, &f)
	if !native_tree_fixture_init(t, &f, .Attribute) do return
	s: Native_Tree_Test_Checks
	c: Read_Checks
	native_tree_test_checks(&s, &c)
	tree, failure := native_tree_test_app(&f, &c, &s)
	cut := s.first_unsized_free_sample
	clean := testing.expect_value(t, failure, Held_Tree_Failure{})
	testing.expect_value(t, s.failed_frees, 0)
	testing.expect_value(t, held_tree_release(&tree), .None)
	testing.expect_value(t, s.live, 0)
	if !testing.expect(t, cut > 0 && cut < s.samples) || !clean do return

	native_tree_test_checks(&s, &c)
	s.fail_free_size = 0
	s.stop_at = cut + 1
	tree, failure = native_tree_test_app(&f, &c, &s)
	native_tree_test_denied(t, &tree, failure, {cleanup = .IO})
	testing.expect_value(t, s.latch, engine_ok())
	testing.expect(t, !c.stopped && s.samples == cut && s.last_fault_sample == cut)
	testing.expect(t, s.failed_frees == 1 && s.live == 0 && s.allocs == s.frees)
}

@(test)
read_native_tree_app_publication_veto_merges_tree_release :: proc(t: ^testing.T) {
	f: Native_Tree_Fixture
	defer native_tree_fixture_destroy(t, &f)
	if !native_tree_fixture_init(t, &f, .Attribute) do return
	s: Native_Tree_Test_Checks
	c: Read_Checks
	native_tree_test_checks(&s, &c)
	tree, failure := native_tree_test_app(&f, &c, &s)
	last := s.samples
	before_release := s.frees
	testing.expect_value(t, held_tree_release(&tree), .None)
	testing.expect_value(t, s.frees - before_release, 4)
	if !testing.expect(t, failure == {} && last > 1) do return

	for prior_cleanup in ([?]dd.Error{.None, .Metadata}) {
		native_tree_test_checks(&s, &c)
		s.stop_at = last
		s.veto = {.Unknown, .Authority, prior_cleanup}
		s.fail_free_size, s.free_fault_after_stop = len(NATIVE_TREE_TEST_TICKET), true
		tree, failure = native_tree_test_app(&f, &c, &s)
		cleanup := .IO if prior_cleanup == .None else prior_cleanup
		native_tree_test_denied(t, &tree, failure, {.Authority, cleanup})
		testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, cleanup})
		testing.expect(t, c.stopped && s.samples == last && s.failed_frees == 1 && s.live == 0)
		testing.expect_value(t, s.fault_free_index, before_release + 1)
		testing.expect_value(t, s.frees, before_release + 4)
	}
}

@(test)
read_native_tree_mount_refusal_and_veto_matrix :: proc(t: ^testing.T) {
	// A private writable tree exercises real mount-reader refusals. A
	// qualified read-only fixture is required to exercise mounted success.
	f: Native_Tree_Fixture
	defer native_tree_fixture_destroy(t, &f)
	if !native_tree_fixture_init(t, &f, .Separate_File) do return
	s: Native_Tree_Test_Checks
	c: Read_Checks
	native_tree_test_checks(&s, &c)
	tree, failure := native_tree_test_mount(&f, &c, &s, f.frozen, &f.prior)
	last := s.samples
	native_tree_test_denied(t, &tree, failure, {primary = .Metadata})
	if !testing.expect(t, s.allocs == 0 && !c.stopped && last > 1) do return
	for cut in 1..=last {
		native_tree_test_checks(&s, &c)
		s.stop_at = cut
		s.expire = cut == last
		expected := engine_refuse(.Timeout) if s.expire else s.veto
		tree, failure = native_tree_test_mount(&f, &c, &s, f.frozen, &f.prior)
		native_tree_test_denied(t, &tree, failure, {primary = expected.primary})
		testing.expect_value(t, s.latch, expected)
		testing.expect(t, c.stopped && s.samples == cut && s.allocs == 0)
	}
	wrong := f.frozen
	wrong[0] ~= 1
	for subject in ([?]dd.Digest{{}, wrong}) {
		native_tree_test_checks(&s, &c)
		s.stop_at = 1
		tree, failure = native_tree_test_mount(&f, &c, &s, subject, &f.prior)
		native_tree_test_denied(t, &tree, failure, {primary = .Pin})
		testing.expect(t, !c.stopped && s.samples == 0 && s.allocs == 0)
	}
	stale := f.prior
	stale.root.st_ino += 1
	native_tree_test_checks(&s, &c)
	tree, failure = native_tree_test_mount(&f, &c, &s, f.frozen, &stale)
	native_tree_test_denied(t, &tree, failure, {primary = .Identity})
	testing.expect(t, !c.stopped && s.samples < last && s.allocs == 0)
	testing.expect_value(t, posix.fstat(f.parent, &stale.root), .OK)

	closed := posix.dup(f.parent)
	if !testing.expect(t, closed >= 0) || !testing.expect_value(t, posix.close(closed), .OK) do return
	native_tree_test_checks(&s, &c)
	s.stop_at = 2
	request := Held_Tree_Mount_Request{f.prior.run, f.prior.attempt, f.prior.request, &f.prior}
	tree, failure = read_native_mount_tree(&c, closed, held_tree_identity(f.prior.root).id,
		held_tree_identity(f.prior.members[.App]).id, &f.stage, f.layout, f.frozen, request,
		{native_tree_test_allocator, &s})
	native_tree_test_denied(t, &tree, failure, {primary = .IO})
	testing.expect(t, !c.stopped && s.latch == engine_ok() && s.samples == 1 && s.allocs == 0)
}
