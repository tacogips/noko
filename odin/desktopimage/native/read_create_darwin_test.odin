#+test

package imagenative

import "base:runtime"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(private)
Create_Test_Fixture :: struct {
	path: [1024]u8,
	root, ancestor, parent: posix.FD,
	scope: Held_Metadata_Scope,
}

@(private)
create_test_open :: proc(t: ^testing.T, f: ^Create_Test_Fixture) -> bool {
	f.root, f.ancestor, f.parent = -1, -1, -1
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return false
	prefix := string(base)
	suffix :: "/noko create progress.XXXXXXXX"
	if !testing.expect(t, len(prefix) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], prefix)
	copy(f.path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, made != nil) {
		f.path[0] = 0
		return false
	}
	f.root = posix.open(made, HELD_METADATA_OPEN_DIR)
	if !testing.expect(t, f.root >= 0) do return false
	if !testing.expect_value(t, posix.mkdirat(f.root, "ancestor", transmute(posix.mode_t)u16(0o700)), .OK) do return false
	f.ancestor = posix.openat(f.root, "ancestor", HELD_METADATA_OPEN_DIR)
	if !testing.expect(t, f.ancestor >= 0) do return false
	if !testing.expect_value(t, posix.mkdirat(f.ancestor, "parent", transmute(posix.mode_t)u16(0o700)), .OK) do return false
	f.parent = posix.openat(f.ancestor, "parent", HELD_METADATA_OPEN_DIR)
	if !testing.expect(t, f.parent >= 0) do return false
	root, parent: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.root, &root), .OK) ||
	   !testing.expect_value(t, posix.fstat(f.parent, &parent), .OK) {
		return false
	}
	f.scope = {root = held_metadata_identity(root).id, parent = held_metadata_identity(parent).id,
	           slot = "ancestor/parent/target", kind = .File}
	f.scope.run[0], f.scope.attempt[0], f.scope.request[0] = 1, 2, 3
	// These are deliberately unrelated to the requested slot. Neither scan
	// nor route validation should open them, including the FIFO sibling.
	for fd in ([3]posix.FD{f.root, f.ancestor, f.parent}) {
		if !testing.expect_value(t, posix.mkfifoat(fd, "z-fifo", transmute(posix.mode_t)u16(0o600)), .OK) do return false
	}
	return testing.expect_value(t, posix.mkdirat(f.parent, "A-dir", transmute(posix.mode_t)u16(0o700)), .OK)
}

@(private)
create_test_close :: proc(t: ^testing.T, f: ^Create_Test_Fixture) {
	for fd in ([3]posix.FD{f.parent, f.ancestor, f.root}) {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	if f.path[0] != 0 do testing.expect_value(t, os.remove_all(string(cstring(raw_data(f.path[:])))), nil)
}

@(private)
Create_Test_Script :: struct {
	scope: Held_Metadata_Scope,
	parent: posix.FD,
	clock, high_water: u64,
	latch: Engine_Outcome,
	samples, polls, custody, stop_at, deny_at: int,
	poll_denial: bool,
}

@(private = "file")
create_test_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	s := (^Create_Test_Script)(data)
	s.custody += 1
	if scope != s.scope || s.custody == s.deny_at do return .Authority
	return .None
}

@(private = "file")
create_test_sample :: proc(data: rawptr, _: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Create_Test_Script)(data)
	s.samples += 1
	if s.samples == s.stop_at do return s.clock, {.Unknown, .Authority, .None}
	return s.clock, engine_ok()
}

@(private = "file")
create_test_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Create_Test_Script)(data)
	s.polls += 1
	if s.poll_denial do return {}, s.clock, {.Unknown, .Authority, .None}
	return boundary.grant, s.clock, engine_ok()
}

@(private)
create_test_init :: proc(f: ^Create_Test_Fixture, s: ^Create_Test_Script, c: ^Read_Checks) {
	s^ = {scope = f.scope, clock = 1, high_water = 1, latch = engine_ok()}
	boundary := Engine_Boundary{
		grant = {operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
		step = .Source_Recheck,
	}
	boundary.grant.nonce[0] = 1
	// lifetime: checks borrow the stationary script until the creator returns.
	c^ = {data = s, boundary = boundary, local = create_test_sample, poll = create_test_poll,
	      high_water = &s.high_water, failure = &s.latch, sampled = s.clock}
}

@(private = "file")
create_test_remove_target :: proc(t: ^testing.T, f: ^Create_Test_Fixture) {
	flags: posix.AT_Flags = {.REMOVEDIR} if f.scope.kind == .Directory else {}
	testing.expect_value(t, posix.unlinkat(f.parent, "target", flags), .OK)
}

@(private = "file")
create_test_target :: proc(t: ^testing.T, f: ^Create_Test_Fixture, exists: bool) {
	named: posix.stat_t
	result := posix.fstatat(f.parent, "target", &named, {.SYMLINK_NOFOLLOW})
	why := posix.errno()
	if exists {
		testing.expect_value(t, result, .OK)
		testing.expect(t, held_metadata_type_valid(named, f.scope.kind))
	} else {
		testing.expect_value(t, result, .FAIL)
		testing.expect_value(t, why, .ENOENT)
	}
}

@(test)
read_create_native_veto_at_every_sample :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	for kind in ([2]Held_Metadata_Kind{.File, .Directory}) {
		f.scope.kind = kind
		s: Create_Test_Script
		c: Read_Checks
		create_test_init(&f, &s, &c)
		fd, pin, failure := held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, {&s, create_test_current})
		if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) || !testing.expect(t, fd >= 0) do return
		total := s.samples
		testing.expect_value(t, s.custody, 3)
		testing.expect_value(t, s.polls, 0)
		testing.expect_value(t, s.latch, engine_ok())
		st: posix.stat_t
		testing.expect_value(t, posix.fstat(fd, &st), .OK)
		testing.expect_value(t, pin.identity, held_metadata_identity(st))
		binding, bound := held_metadata_binding(f.scope)
		testing.expect_value(t, bound, .None)
		testing.expect_value(t, pin.binding, binding)
		observed, metadata := held_metadata_reobserve_checked(&c, fd, f.scope, {mode = .No_Ticket}, nil)
		testing.expect_value(t, metadata, Held_Metadata_Failure{})
		testing.expect_value(t, observed.stamp, pin.stamp)
		testing.expect_value(t, posix.close(fd), .OK)
		create_test_remove_target(t, &f)

		first_effect := 0
		for cut in 1..=total {
			create_test_init(&f, &s, &c)
			s.stop_at = cut
			cut_fd, empty, veto := held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, {&s, create_test_current})
			named: posix.stat_t
			risk := posix.fstatat(f.parent, "target", &named, {.SYMLINK_NOFOLLOW}) == .OK
			if risk && first_effect == 0 do first_effect = cut
			testing.expect_value(t, risk, first_effect != 0)
			if risk do testing.expect(t, s.custody >= 2)
			testing.expect_value(t, cut_fd, posix.FD(-1))
			if cut_fd >= 0 do testing.expect_value(t, posix.close(cut_fd), .OK)
			testing.expect_value(t, empty, Held_Metadata_Pin{})
			testing.expect_value(t, veto, Held_Metadata_Create_Failure{primary = .Invalid, entry_may_exist = risk})
			testing.expect_value(t, c.stopped, true)
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
			testing.expect_value(t, s.samples, cut)
			testing.expect_value(t, s.polls, 0)
			create_test_target(t, &f, risk)
			if risk do create_test_remove_target(t, &f)

			// Re-entry with the same stopped borrow cannot call local, poll
			// or custody again, or create the now-vacant test slot.
			custody_calls := s.custody
			again, _, latched := held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, {&s, create_test_current})
			testing.expect_value(t, again, posix.FD(-1))
			testing.expect_value(t, latched, Held_Metadata_Create_Failure{primary = .Invalid})
			testing.expect_value(t, s.samples, cut)
			testing.expect_value(t, s.custody, custody_calls)
		}
		testing.expect(t, first_effect > 1 && first_effect < total)
	}
}

@(test)
read_create_native_local_errors_and_legacy_parity :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	s: Create_Test_Script
	c: Read_Checks
	for kind in ([2]Held_Metadata_Kind{.File, .Directory}) {
		f.scope.kind = kind
		for denial in 0..=3 {
			legacy_stamp: Held_Metadata_Stamp
			for checked in ([2]bool{false, true}) {
				create_test_init(&f, &s, &c)
				s.deny_at = denial
				fd: posix.FD
				pin: Held_Metadata_Pin
				failure: Held_Metadata_Create_Failure
				custody := Held_Metadata_Custody{&s, create_test_current}
				if checked {
					fd, pin, failure = held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, custody)
				} else {
					fd, pin, failure = held_metadata_capture_create(f.root, f.parent, f.scope, custody)
				}
				if denial == 0 {
					if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) ||
					   !testing.expect(t, fd >= 0) {
						return
					}
					if checked do testing.expect_value(t, pin.stamp.tag, legacy_stamp.tag)
					legacy_stamp = pin.stamp
					testing.expect_value(t, posix.close(fd), .OK)
					testing.expect_value(t, s.custody, 3)
				} else {
					testing.expect_value(t, fd, posix.FD(-1))
					testing.expect_value(t, pin, Held_Metadata_Pin{})
					testing.expect_value(t, failure, Held_Metadata_Create_Failure{primary = .Authority, entry_may_exist = denial == 3})
					testing.expect_value(t, s.custody, denial)
				}
				testing.expect_value(t, s.latch, engine_ok())
				testing.expect_value(t, c.stopped, false)
				created := denial == 0 || denial == 3
				create_test_target(t, &f, created)
				if created do create_test_remove_target(t, &f)
			}
		}
	}

	// A FIFO at the requested slot is an occupied name. Test both exclusive
	// operations with no retry, read or adoption of the FIFO.
	if !testing.expect_value(t, posix.mkfifoat(f.parent, "target", transmute(posix.mode_t)u16(0o600)), .OK) do return
	before, after: posix.stat_t
	if !testing.expect_value(t, posix.fstatat(f.parent, "target", &before, {.SYMLINK_NOFOLLOW}), .OK) do return
	for kind in ([2]Held_Metadata_Kind{.File, .Directory}) {
		f.scope.kind = kind
		create_test_init(&f, &s, &c)
		fd, pin, collision := held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, {&s, create_test_current})
		testing.expect_value(t, fd, posix.FD(-1))
		testing.expect_value(t, pin, Held_Metadata_Pin{})
		testing.expect_value(t, collision, Held_Metadata_Create_Failure{primary = .Identity})
		testing.expect_value(t, s.custody, 2)
		testing.expect_value(t, s.latch, engine_ok())
	}
	testing.expect_value(t, posix.fstatat(f.parent, "target", &after, {.SYMLINK_NOFOLLOW}), .OK)
	testing.expect(t, held_metadata_stable(before, after))

	// Argument refusal precedes the first callback; an actual bad root fd
	// fails at the stat attempt, so the following scheduled sample never runs.
	create_test_init(&f, &s, &c)
	bad := f.scope
	bad.slot = "ancestor/../target"
	_, _, invalid := held_metadata_capture_create_checked(&c, -1, f.parent, bad, {&s, create_test_current})
	testing.expect_value(t, invalid, Held_Metadata_Create_Failure{primary = .Pin})
	testing.expect_value(t, s.samples, 0)
	s.stop_at = 4
	_, _, io := held_metadata_capture_create_checked(&c, -1, f.parent, f.scope, {&s, create_test_current})
	testing.expect_value(t, io, Held_Metadata_Create_Failure{primary = .IO})
	testing.expect_value(t, s.samples, 3)
	testing.expect_value(t, s.latch, engine_ok())

	create_test_init(&f, &s, &c)
	fifo_route := f.scope
	fifo_route.slot = "ancestor/z-fifo/target"
	s.scope = fifo_route
	_, _, route := held_metadata_capture_create_checked(&c, f.root, f.parent, fifo_route, {&s, create_test_current})
	testing.expect_value(t, route, Held_Metadata_Create_Failure{primary = .Identity})
	testing.expect_value(t, s.custody, 1)
	testing.expect_value(t, s.latch, engine_ok())
}

@(private = "file")
Create_Test_Memory :: struct {
	underlying: mem.Allocator,
	script: ^Create_Test_Script,
	fail_alloc, fail_free, advance_at, allocations, frees, live: int,
	sample_at: [8]int,
}

@(private = "file")
create_test_allocate :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
	loc: runtime.Source_Code_Location,
) -> ([]u8, mem.Allocator_Error) {
	m := (^Create_Test_Memory)(data)
	allocating := mode == .Alloc || mode == .Alloc_Non_Zeroed
	if allocating {
		if m.allocations < len(m.sample_at) do m.sample_at[m.allocations] = m.script.samples
		m.allocations += 1
		if m.allocations == m.fail_alloc do return nil, .Out_Of_Memory
		if m.allocations == m.advance_at do m.script.clock += 100_000_000
	}
	bytes, err := m.underlying.procedure(m.underlying.data, mode, size, alignment, old, old_size, loc)
	if err == nil {
		if allocating do m.live += 1
		if mode == .Free {
			m.live -= 1
			m.frees += 1
			if m.frees == m.fail_free do return nil, .Invalid_Argument
		}
	}
	return bytes, err
}

@(private = "file")
create_test_with_allocator :: proc(
	f: ^Create_Test_Fixture, s: ^Create_Test_Script, c: ^Read_Checks, m: ^Create_Test_Memory,
	units: u64 = 4080,
) -> (posix.FD, Held_Metadata_Pin, Held_Metadata_Create_Failure) {
	m.underlying, m.script = context.allocator, s
	c.units = units
	context.allocator = {create_test_allocate, m}
	return held_metadata_capture_create_checked(c, f.root, f.parent, f.scope, {s, create_test_current})
}

@(test)
read_create_native_growth_sort_and_allocation_faults :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	// 272 siblings force three allocations per scan and a multi-block
	// growth copy. The unrelated names exceed the fixed image layout.
	for i := 269; i >= 0; i -= 1 {
		name := [5]u8{'s', '0' + u8(i / 100), '0' + u8(i / 10 % 10), '0' + u8(i % 10), 0}
		if !testing.expect_value(t, posix.mkfifoat(f.parent, cstring(raw_data(name[:])), transmute(posix.mode_t)u16(0o600)), .OK) do return
	}
	s: Create_Test_Script
	c: Read_Checks
	m: Create_Test_Memory
	create_test_init(&f, &s, &c)
	fd, _, failure := create_test_with_allocator(&f, &s, &c, &m)
	if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) || !testing.expect(t, fd >= 0) do return
	testing.expect_value(t, m.allocations, 8)
	testing.expect_value(t, m.live, 0)
	testing.expect(t, s.polls > 0)
	allocation_samples := m.sample_at
	testing.expect_value(t, posix.close(fd), .OK)
	create_test_remove_target(t, &f)

	for fault in 1..=8 {
		create_test_init(&f, &s, &c)
		m = {fail_alloc = fault}
		failed, pin, alloc := create_test_with_allocator(&f, &s, &c, &m)
		risk := fault >= 5
		testing.expect_value(t, failed, posix.FD(-1))
		testing.expect_value(t, pin, Held_Metadata_Pin{})
		testing.expect_value(t, alloc, Held_Metadata_Create_Failure{primary = .Allocation, entry_may_exist = risk})
		testing.expect_value(t, m.allocations, fault)
		testing.expect_value(t, m.live, 0)
		testing.expect_value(t, s.samples, m.sample_at[fault - 1])
		testing.expect_value(t, s.latch, engine_ok())
		create_test_target(t, &f, risk)
		if risk do create_test_remove_target(t, &f)
	}

	// Independently locate growth and sort in both directory passes using
	// allocator observations. Veto before and after productive blocks.
	for allocation in ([4]int{3, 4, 7, 8}) {
		for offset in ([4]int{1, 2, 3, 4}) {
			create_test_init(&f, &s, &c)
			// The first growth has freed one older buffer. A failed free
			// during the next growth unwind must accompany the first veto.
			inject_free := allocation == 3
			m = {fail_free = 2 if inject_free else 0}
			s.stop_at = allocation_samples[allocation - 1] + offset
			stopped, pin, veto := create_test_with_allocator(&f, &s, &c, &m)
			risk := allocation >= 5
			testing.expect_value(t, stopped, posix.FD(-1))
			testing.expect_value(t, pin, Held_Metadata_Pin{})
			cleanup := veto.cleanup
			cleanup = .IO if inject_free else .None
			testing.expect_value(t, veto, Held_Metadata_Create_Failure{.Invalid, cleanup, risk})
			testing.expect_value(t, m.allocations, allocation)
			testing.expect_value(t, m.live, 0)
			testing.expect_value(t, s.samples, s.stop_at)
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
			create_test_target(t, &f, risk)
			if risk do create_test_remove_target(t, &f)
		}
	}

	// Force the real Read_Checks age poll on return from one growth and
	// one post-create sort allocation. The allocator supplies time only.
	for allocation in ([2]int{3, 8}) {
		create_test_init(&f, &s, &c)
		m = {advance_at = allocation}
		s.poll_denial = true
		// Start with a fresh unit allowance so age is the first trigger.
		result_fd, pin, veto := create_test_with_allocator(&f, &s, &c, &m, units = 0)
		risk := allocation >= 5
		testing.expect_value(t, result_fd, posix.FD(-1))
		testing.expect_value(t, pin, Held_Metadata_Pin{})
		testing.expect_value(t, veto, Held_Metadata_Create_Failure{primary = .Invalid, entry_may_exist = risk})
		testing.expect_value(t, s.polls, 1)
		testing.expect_value(t, s.samples, m.sample_at[allocation - 1] + 1)
		testing.expect_value(t, m.live, 0)
		create_test_target(t, &f, risk)
		if risk do create_test_remove_target(t, &f)
	}
}

@(private = "file")
create_test_failed_close :: proc "c"(fd: posix.FD) -> posix.result {
	_ = posix.close(fd)
	return .FAIL
}

@(private = "file")
create_test_first_named_eintr :: proc "c"(_: posix.FD, _: cstring, _: ^posix.stat_t, _: posix.AT_Flags) -> posix.result {
	posix.set_errno(.EINTR)
	return .FAIL
}

@(test)
read_create_native_poll_and_late_close_precedence :: proc(t: ^testing.T) {
	f: Create_Test_Fixture
	opened := create_test_open(t, &f)
	defer create_test_close(t, &f)
	if !opened do return
	f.scope.kind = .Directory
	s: Create_Test_Script
	c: Read_Checks
	create_test_init(&f, &s, &c)
	s.poll_denial = true
	c.units = 4096
	fd, pin, veto := held_metadata_capture_create_checked(&c, f.root, f.parent, f.scope, {&s, create_test_current})
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, pin, Held_Metadata_Pin{})
	testing.expect_value(t, veto, Held_Metadata_Create_Failure{primary = .Invalid})
	testing.expect_value(t, s.samples, 1)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.custody, 0)
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
	create_test_target(t, &f, false)

	// Fault at the mandatory nofollow lookup. EINTR must be classified
	// immediately without a forward sample or any adoption attempt.
	create_test_init(&f, &s, &c)
	fd, pin, veto = held_metadata_test_capture_create(&c, f.root, f.parent, f.scope, {&s, create_test_current},
		posix.close, create_test_first_named_eintr)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, pin, Held_Metadata_Pin{})
	testing.expect_value(t, veto, Held_Metadata_Create_Failure{.IO, .None, true})
	testing.expect_value(t, s.latch, engine_ok())
	testing.expect_value(t, s.custody, 2)
	first_effect := s.samples + 1
	create_test_target(t, &f, true)
	create_test_remove_target(t, &f)

	create_test_init(&f, &s, &c)
	s.stop_at = first_effect
	fd, pin, veto = held_metadata_test_capture_create(&c, f.root, f.parent, f.scope, {&s, create_test_current}, create_test_failed_close, posix.fstatat)
	testing.expect_value(t, fd, posix.FD(-1))
	testing.expect_value(t, pin, Held_Metadata_Pin{})
	testing.expect_value(t, veto, Held_Metadata_Create_Failure{.Invalid, .IO, true})
	testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
	testing.expect_value(t, s.samples, first_effect)
	testing.expect_value(t, s.custody, 2)
	create_test_target(t, &f, true)
}
