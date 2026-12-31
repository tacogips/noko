#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
READ_FIXTURE_LEAF :: "Payload.dmg"
@(private = "file")
READ_FIXTURE_TICKET :: "com.example.noko.read-ticket"

@(private = "file")
READ_FIXTURE_CONTENT_DIGEST :: dd.Digest{
	0xba, 0x78, 0x16, 0xbf, 0x8f, 0x01, 0xcf, 0xea,
	0x41, 0x41, 0x40, 0xde, 0x5d, 0xae, 0x22, 0x23,
	0xb0, 0x03, 0x61, 0xa3, 0x96, 0x17, 0x7a, 0x9c,
	0xb4, 0x10, 0xff, 0x61, 0xf2, 0x00, 0x15, 0xad,
}

@(private = "file")
READ_FIXTURE_TICKET_DIGEST :: dd.Digest{
	0x14, 0x06, 0x94, 0x29, 0x15, 0x0a, 0xbc, 0xbf,
	0x24, 0x4c, 0x4c, 0x2f, 0xb2, 0xc4, 0xc4, 0x6a,
	0x49, 0xc9, 0x3c, 0xa9, 0x45, 0x72, 0x63, 0xec,
	0xd9, 0xeb, 0xb1, 0x76, 0xde, 0x3a, 0x58, 0xbb,
}

@(private = "file")
Read_File_Fixture :: struct {
	path: [1024]u8,
	created: bool,
	parent, fd: posix.FD,
	request: Held_File_Request,
	pin: Held_Metadata_Pin,
}

@(private = "file")
read_fixture_current :: proc(data: rawptr, scope: Held_Metadata_Scope) -> dd.Error {
	return .None if scope == (^Held_Metadata_Scope)(data)^ else .Authority
}

@(private = "file")
read_fixture_init :: proc(t: ^testing.T, f: ^Read_File_Fixture) -> bool {
	f.parent, f.fd = -1, -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return false
	base := string(tmp)
	suffix :: "/noko passive read.XXXXXXXX"
	if !testing.expect(t, len(base) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], base)
	copy(f.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) do return false
	f.created = true
	f.parent = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, f.parent >= 0) do return false
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.parent, &st), posix.result.OK) do return false
	id := dd.Root_ID{u64(u32(st.st_dev)), u64(st.st_ino)}
	scope := Held_Metadata_Scope{root = id, parent = id, slot = READ_FIXTURE_LEAF, kind = .File}
	scope.run[0], scope.attempt[0], scope.request[0] = 1, 2, 3
	// lifetime: scope stays live through the synchronous creation measurement.
	custody := Held_Metadata_Custody{&scope, read_fixture_current}
	failure: Held_Metadata_Create_Failure
	f.fd, f.pin, failure = held_metadata_capture_create(f.parent, f.parent, scope, custody)
	if !testing.expect_value(t, failure, Held_Metadata_Create_Failure{}) ||
	   !testing.expect(t, f.fd >= 0) {
		return false
	}
	// lifetime: the request borrows the creation pin in the stationary fixture.
	f.request = {
		parent_id = id, leaf = READ_FIXTURE_LEAF, uid = posix.geteuid(), mode = 0o600,
		max_length = READ_FILE_BYTE_LIMIT + 1, metadata_scope = scope,
		metadata_policy = .Creation_Pin, creation_pin = &f.pin, ticket = {mode = .No_Ticket},
	}
	bytes := [3]u8{'a', 'b', 'c'}
	return testing.expect_value(t, posix.write(f.fd, raw_data(bytes[:]), 3), 3)
}

@(private = "file")
read_fixture_destroy :: proc(t: ^testing.T, f: ^Read_File_Fixture) {
	if f.fd >= 0 do testing.expect_value(t, posix.close(f.fd), posix.result.OK)
	if f.parent >= 0 {
		for name in ([?]cstring{READ_FIXTURE_LEAF, "Alias", "Unrelated"}) {
			status := posix.unlinkat(f.parent, name, {})
			testing.expect(t, status == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(f.parent), posix.result.OK)
	}
	if f.created do testing.expect_value(t, posix.rmdir(cstring(raw_data(f.path[:]))), posix.result.OK)
}

@(private = "file")
Read_File_Script :: struct {
	clock, high_water: u64,
	latch: Engine_Outcome,
	locals, polls, stop_at: int,
	stop: Engine_Outcome,
	poll_remaining: int,
	block_calls, interruptions, interrupt_limit, short_size: int,
	fault_call, fault_count: int,
	fault_errno: posix.Errno,
	expire_call: int,
	offsets: [32]u64,
	sizes: [32]int,
}

@(private = "file")
read_file_script_local :: proc(data: rawptr, _: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Read_File_Script)(data)
	s.locals += 1
	if s.locals == s.stop_at do return s.clock, s.stop
	return s.clock, engine_ok()
}

@(private = "file")
read_file_script_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Read_File_Script)(data)
	s.polls += 1
	if s.poll_remaining == 0 do return {}, 0, s.stop
	s.poll_remaining -= 1
	return boundary.grant, s.clock, engine_ok()
}

@(private = "file")
read_file_script_init :: proc(s: ^Read_File_Script, c: ^Read_Checks) {
	s^ = {clock = 1, high_water = 1, latch = engine_ok(), poll_remaining = 2, stop = engine_refuse(.Timeout)}
	boundary := Engine_Boundary{
		grant = {operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
		step = .Source_Recheck,
	}
	boundary.grant.nonce[0] = 1
	// lifetime: script state and its clock and latch stay live through the read.
	c^ = {
		data = s, boundary = boundary, local = read_file_script_local, poll = read_file_script_poll,
		high_water = &s.high_water, sampled = s.clock, failure = &s.latch,
	}
}

@(private = "file")
read_file_script_pread :: proc(data: rawptr, fd: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	s := (^Read_File_Script)(data)
	i := s.block_calls
	if i < len(s.offsets) {
		s.offsets[i] = offset
		s.sizes[i] = len(bytes)
	}
	s.block_calls += 1
	if s.block_calls == s.expire_call do s.clock = 1_000_000_000
	if s.block_calls == s.fault_call do return s.fault_count, s.fault_errno
	if s.interruptions < s.interrupt_limit {
		s.interruptions += 1
		return -1, .EINTR
	}
	count := len(bytes)
	if s.short_size > 0 do count = min(count, s.short_size)
	return held_file_system_pread(nil, fd, bytes[:count], offset)
}

@(private = "file")
Read_File_Allocator :: struct {
	backing: mem.Allocator,
	allocs, frees, allocated_size, free_size: int,
	fail_alloc, fail_free: bool,
}

@(private = "file")
read_file_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr,
	old_size: int, location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	s := (^Read_File_Allocator)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		s.allocs += 1
		s.allocated_size = size
		if s.fail_alloc do return nil, .Out_Of_Memory
	}
	if mode == .Free {
		s.frees += 1
		s.free_size = old_size
	}
	bytes, err := s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, location)
	if mode == .Free && s.fail_free && err == .None do return nil, .Invalid_Argument
	return bytes, err
}

@(private = "file")
read_file_expect_empty :: proc(t: ^testing.T, out: ^Held_File_Observation, got, want: Held_File_Error) {
	testing.expect_value(t, got, want)
	testing.expect(t, out.pin == {} && out.bytes == nil && out.allocator.procedure == nil)
	testing.expect_value(t, destroy_held_file(out), Held_File_Error.None)
}

@(test)
read_file_retained_and_streamed_parity :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	original, old_err := observe_held_file(f.parent, f.fd, f.request, {})
	defer testing.expect_value(t, destroy_held_file(&original), Held_File_Error.None)
	if !testing.expect_value(t, old_err, Held_File_Error.None) do return
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(f.fd, &st), posix.result.OK) do return
	expected := READ_FIXTURE_CONTENT_DIGEST
	testing.expect_value(t, original.pin.content, Held_File_Content{3, expected})
	testing.expect_value(t, original.pin.id.inode, u64(st.st_ino))
	for retain in ([?]bool{false, true}) {
		req := f.request
		req.expected, req.retain = original.pin, retain
		s: Read_File_Script
		c: Read_Checks
		read_file_script_init(&s, &c)
		memory := Read_File_Allocator{backing = context.allocator}
		// lifetime: the allocator borrows memory until out is destroyed.
		a := mem.Allocator{read_file_allocator, &memory}
		out, err := read_file(&c, f.parent, f.fd, req, a, nil)
		testing.expect_value(t, err, Held_File_Error.None)
		testing.expect_value(t, out.pin, original.pin)
		testing.expect_value(t, s.latch, engine_ok())
		testing.expect(t, s.locals > 0 && s.polls == 0)
		if retain {
			testing.expect_value(t, string(out.bytes), "abc")
			testing.expect_value(t, memory.allocated_size, 3)
		} else {
			testing.expect(t, out.bytes == nil)
			testing.expect_value(t, memory.allocs, 0)
		}
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
		testing.expect_value(t, memory.frees, int(retain))
		if retain do testing.expect_value(t, memory.free_size, 3)
		testing.expect_value(t, posix.lseek(f.fd, 0, .CUR), 3)
	}
}

@(test)
read_file_preserves_refusal_order_and_bounds :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	memory := Read_File_Allocator{backing = context.allocator}
	// lifetime: no result outlives this allocator and its counter state.
	a := mem.Allocator{read_file_allocator, &memory}
	for bound in ([?]u64{0, 2, 3, 4, HELD_SHA256_MAX_BYTES, HELD_SHA256_MAX_BYTES + 1}) {
		req := f.request
		req.max_length = bound
		original, old_err := observe_held_file(f.parent, f.fd, req, {})
		out, err := read_file(&c, f.parent, f.fd, req, a, nil)
		testing.expect_value(t, err, old_err)
		testing.expect_value(t, out.pin, original.pin)
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
		testing.expect_value(t, destroy_held_file(&original), Held_File_Error.None)
	}
	req := f.request
	req.retain = true
	req.max_length = dd.MAX_IMAGE_BYTES + 1
	out, err := read_file(nil, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Bounds)
	req.leaf = "bad/name"
	out, err = read_file(nil, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Invalid)
	req = f.request
	out, err = read_file(nil, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Invalid)

	// A failing fstat must win over a veto armed for its return.
	read_file_script_init(&s, &c)
	s.stop_at = 2
	out, err = read_file(&c, posix.FD(max(i32)), f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .IO)
	testing.expect_value(t, s.locals, 1)
	testing.expect_value(t, s.latch, engine_ok())
	read_file_script_init(&s, &c)

	req.retain = true
	req.expected = Held_File_Content{3, {}}
	out, err = read_file(&c, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Mismatch)
	bad_pin := f.pin
	bad_pin.identity.generation += 1
	req.creation_pin = &bad_pin
	out, err = read_file(&c, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Invalid)
	req = f.request
	req.retain = true
	if !testing.expect_value(t, posix.linkat(f.parent, READ_FIXTURE_LEAF, f.parent, "Alias", {}), posix.result.OK) do return
	req.mode = 0o644
	out, err = read_file(&c, f.parent, f.fd, req, a, nil)
	read_file_expect_empty(t, &out, err, .Identity)
	testing.expect_value(t, memory.allocs, 0)
	testing.expect_value(t, s.latch, engine_ok())
}

foreign import read_fixture_libc "system:System"
foreign read_fixture_libc {
	@(private, link_name = "fsetxattr")
	read_fixture_setxattr :: proc(fd: i32, name: cstring, bytes: rawptr, count: uint, offset: u32, flags: i32) -> i32 ---
}

@(test)
read_ticket_file_parity_and_pin_order :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	scratch, alloc := new(Held_Metadata_Scratch)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer testing.expect_value(t, free(scratch), mem.Allocator_Error.None)
	req := f.request
	req.ticket = {mode = .Required, host = READ_FIXTURE_LEAF, name = READ_FIXTURE_TICKET}
	req.ticket_check = {mode = .Measure}
	req.ticket_scratch = scratch
	bytes := [6]u8{'t', 'i', 'c', 'k', 'e', 't'}
	if !testing.expect_value(t, read_fixture_setxattr(i32(f.fd), READ_FIXTURE_TICKET, raw_data(bytes[:]), 6, 0, 0), 0) do return
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	out, err := read_file(&c, f.parent, f.fd, req, {}, nil)
	read_file_expect_empty(t, &out, err, .Invalid)
	out, err = read_ticket_file(&c, f.parent, f.fd, req, "wrong", {}, nil)
	read_file_expect_empty(t, &out, err, .Invalid)
	testing.expect_value(t, s.locals, 0)
	original, old_err := observe_held_file_with_ticket(f.parent, f.fd, req, READ_FIXTURE_TICKET, {})
	defer testing.expect_value(t, destroy_held_file(&original), Held_File_Error.None)
	if !testing.expect_value(t, old_err, Held_File_Error.None) do return
	digest := READ_FIXTURE_TICKET_DIGEST
	testing.expect_value(t, original.pin.ticket, Held_File_Content{6, digest})
	out, err = read_ticket_file(&c, f.parent, f.fd, req, READ_FIXTURE_TICKET, {}, nil)
	testing.expect_value(t, err, Held_File_Error.None)
	testing.expect_value(t, out.pin, original.pin)
	testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
	count := s.locals
	req.expected = original.pin
	out, err = read_ticket_file(&c, f.parent, f.fd, req, READ_FIXTURE_TICKET, {}, nil)
	read_file_expect_empty(t, &out, err, .Invalid)
	testing.expect_value(t, s.locals, count)
	req.ticket_check = {mode = .Pinned, value = {6, digest}}
	out, err = read_ticket_file(&c, f.parent, f.fd, req, READ_FIXTURE_TICKET, {}, nil)
	testing.expect_value(t, err, Held_File_Error.None)
	testing.expect_value(t, out.pin, original.pin)
	testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
}

@(test)
read_file_veto_at_each_successful_cut_and_cleanup :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	unrelated := posix.openat(f.parent, "Unrelated", {.CREAT, .EXCL, .CLOEXEC, .WRONLY}, {.IRUSR, .IWUSR})
	if !testing.expect(t, unrelated >= 0) do return
	if !testing.expect_value(t, posix.close(unrelated), posix.result.OK) do return
	f.request.retain = true
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	baseline, baseline_err := read_file(&c, f.parent, f.fd, f.request, context.allocator, nil)
	testing.expect_value(t, destroy_held_file(&baseline), Held_File_Error.None)
	if !testing.expect_value(t, baseline_err, Held_File_Error.None) do return
	last := s.locals
	if !testing.expect(t, last > 1) do return
	for cut in 1..=last {
		read_file_script_init(&s, &c)
		s.stop_at, s.stop = cut, {.Unknown, .Authority, .None}
		memory := Read_File_Allocator{backing = context.allocator, fail_free = cut == last}
		// lifetime: memory remains live for allocation and any unwind.
		a := mem.Allocator{read_file_allocator, &memory}
		detail: Held_File_Failure
		out, err := read_file(&c, f.parent, f.fd, f.request, a, &detail)
		if cut == last {
			read_file_expect_empty(t, &out, err, .Cleanup)
			testing.expect_value(t, detail, Held_File_Failure{.Invalid, .Cleanup})
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .IO})
			testing.expect_value(t, memory.free_size, 3)
		} else {
			read_file_expect_empty(t, &out, err, .Invalid)
			testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
		}
		testing.expect_value(t, memory.allocs, memory.frees)
		testing.expect_value(t, s.locals, cut)
		testing.expect(t, c.stopped)
		out, err = read_file(&c, f.parent, f.fd, f.request, a, nil)
		read_file_expect_empty(t, &out, err, .Invalid)
		testing.expect_value(t, s.locals, cut)
	}
	testing.expect_value(t, posix.lseek(f.fd, 0, .CUR), 3)
}

@(test)
read_file_byte_poll_only_before_continuing_at_boundary :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	for length in ([?]u64{READ_FILE_BYTE_LIMIT - 1, READ_FILE_BYTE_LIMIT, READ_FILE_BYTE_LIMIT + 1}) {
		if !testing.expect_value(t, posix.ftruncate(f.fd, posix.off_t(length)), posix.result.OK) do return
		s: Read_File_Script
		c: Read_Checks
		read_file_script_init(&s, &c)
		original, old_err := observe_held_file(f.parent, f.fd, f.request, {})
		out, err := read_file(&c, f.parent, f.fd, f.request, {}, nil)
		testing.expect_value(t, old_err, Held_File_Error.None)
		testing.expect_value(t, err, Held_File_Error.None)
		testing.expect_value(t, out.pin, original.pin)
		testing.expect_value(t, out.pin.content.length, length)
		testing.expect_value(t, s.polls, int(length > READ_FILE_BYTE_LIMIT))
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
		testing.expect_value(t, destroy_held_file(&original), Held_File_Error.None)
	}
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	s.poll_remaining = 0
	out, err := held_file_observe(f.parent, f.fd, f.request, "", {}, nil, false, true, &c, read_file_script_pread)
	read_file_expect_empty(t, &out, err, .Invalid)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.block_calls, int(READ_FILE_BYTE_LIMIT / (64 * 1024)))
	testing.expect_value(t, s.latch, engine_refuse(.Timeout))
}

@(test)
read_file_pread_interruptions_and_short_progress :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	for interruptions in 15..=17 {
		s: Read_File_Script
		c: Read_Checks
		read_file_script_init(&s, &c)
		s.interrupt_limit, s.short_size = interruptions, 2
		out, err := held_file_observe(f.parent, f.fd, f.request, "", {}, nil, false, true, &c, read_file_script_pread)
		testing.expect_value(t, err, Held_File_Error.None)
		testing.expect_value(t, out.pin.content, Held_File_Content{3, READ_FIXTURE_CONTENT_DIGEST})
		testing.expect_value(t, s.polls, int(interruptions >= 16))
		testing.expect_value(t, s.block_calls, interruptions + 3)
		for offset in s.offsets[:interruptions + 1] do testing.expect_value(t, offset, 0)
		testing.expect_value(t, s.offsets[interruptions + 1], 2)
		testing.expect_value(t, s.offsets[interruptions + 2], 3)
		testing.expect_value(t, s.sizes[interruptions + 2], 1)
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
	}
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	s.interrupt_limit, s.poll_remaining = 1000, 0
	out, err := held_file_observe(f.parent, f.fd, f.request, "", {}, nil, false, true, &c, read_file_script_pread)
	read_file_expect_empty(t, &out, err, .Invalid)
	testing.expect_value(t, s.block_calls, 16)
	testing.expect_value(t, s.polls, 1)
	testing.expect_value(t, s.latch, engine_refuse(.Timeout))
}

@(test)
read_file_observed_io_and_eof_precede_late_veto :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	f.request.retain = true
	cases := [?]struct {
		call, count: int,
		why: posix.Errno,
		want: Held_File_Error,
	}{
		{1, -1, .EIO, .IO},
		{1, 4, .NONE, .IO},
		{1, 0, .NONE, .Identity},
		{2, 1, .NONE, .Identity},
		{2, 0, .NONE, .Invalid},
	}
	for row in cases {
		s: Read_File_Script
		c: Read_Checks
		read_file_script_init(&s, &c)
		s.fault_call, s.fault_count, s.fault_errno, s.expire_call = row.call, row.count, row.why, row.call
		memory := Read_File_Allocator{backing = context.allocator}
		// lifetime: memory remains live until the retained buffer is gone.
		a := mem.Allocator{read_file_allocator, &memory}
		out, err := held_file_observe(f.parent, f.fd, f.request, "", a, nil, false, true, &c, read_file_script_pread)
		read_file_expect_empty(t, &out, err, row.want)
		testing.expect_value(t, s.block_calls, row.call)
		testing.expect_value(t, memory.allocs, 1)
		testing.expect_value(t, memory.frees, 1)
		testing.expect_value(t, memory.free_size, 3)
		testing.expect_value(t, c.stopped, row.want == .Invalid)
		expected := engine_refuse(.Timeout) if c.stopped else engine_ok()
		testing.expect_value(t, s.latch, expected)
	}

	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	memory := Read_File_Allocator{backing = context.allocator, fail_alloc = true}
	// lifetime: the allocator borrows this local counter state.
	a := mem.Allocator{read_file_allocator, &memory}
	out, err := held_file_observe(f.parent, f.fd, f.request, "", a, nil, false, true, &c, read_file_script_pread)
	read_file_expect_empty(t, &out, err, .Allocation)
	testing.expect_value(t, s.block_calls, 0)
	testing.expect_value(t, memory.allocs, 1)
	testing.expect_value(t, memory.frees, 0)
	testing.expect_value(t, s.latch, engine_ok())
}

@(private = "file")
read_file_fail_closedir :: proc "c" (dir: posix.DIR) -> posix.result {
	result := posix.closedir(dir)
	return posix.result(-1) if result == .OK else result
}

@(test)
read_file_listing_cleanup_and_unit_boundary :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	out, err := read_file(&c, f.parent, f.fd, f.request, {}, nil)
	testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
	if !testing.expect_value(t, err, Held_File_Error.None) do return
	units := c.units
	if !testing.expect(t, units > 1 && units < 4096) do return

	// Each additional unrelated directory entry adds one attempt to each edge.
	other := posix.openat(f.parent, "Unrelated", {.CREAT, .EXCL, .CLOEXEC, .WRONLY}, {.IRUSR, .IWUSR})
	if !testing.expect(t, other >= 0) do return
	if !testing.expect_value(t, posix.close(other), posix.result.OK) do return
	read_file_script_init(&s, &c)
	out, err = read_file(&c, f.parent, f.fd, f.request, {}, nil)
	inode := out.pin.id.inode
	testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
	if !testing.expect_value(t, err, Held_File_Error.None) do return
	testing.expect_value(t, c.units, units + 4)
	units = c.units
	if !testing.expect(t, units > 1 && units < 4096) do return
	for total in 4095..=4097 {
		read_file_script_init(&s, &c)
		c.units = u64(total) - units
		out, err = read_file(&c, f.parent, f.fd, f.request, {}, nil)
		testing.expect_value(t, err, Held_File_Error.None)
		testing.expect_value(t, s.polls, int(total > 4096))
		testing.expect_value(t, destroy_held_file(&out), Held_File_Error.None)
	}

	read_file_script_init(&s, &c)
	s.stop_at = 4 // Successful fdopendir has already taken the listing descriptor.
	detail: Held_File_Failure
	err = held_file_exact_entry_impl(f.parent, READ_FIXTURE_LEAF, inode, read_file_fail_closedir, &detail, true, &c)
	testing.expect_value(t, err, Held_File_Error.Cleanup)
	testing.expect_value(t, detail, Held_File_Failure{.Invalid, .Cleanup})
	testing.expect_value(t, s.locals, 4)
	testing.expect_value(t, s.latch, engine_refuse(.Timeout))
}

@(private = "file")
read_file_drift_after_probe :: proc(data: rawptr, fd: posix.FD, bytes: []u8, offset: u64) -> (int, posix.Errno) {
	n, why := read_file_script_pread(data, fd, bytes, offset)
	if n == 0 && posix.fchmod(fd, {.IRUSR, .IWUSR, .IRGRP}) != .OK do return -1, posix.errno()
	return n, why
}

@(test)
read_file_post_read_edge_precedes_content_mismatch :: proc(t: ^testing.T) {
	f: Read_File_Fixture
	ready := read_fixture_init(t, &f)
	defer read_fixture_destroy(t, &f)
	if !ready do return
	f.request.expected = Held_File_Content{3, dd.Digest{0 = 1}}
	s: Read_File_Script
	c: Read_Checks
	read_file_script_init(&s, &c)
	out, err := read_file(&c, f.parent, f.fd, f.request, {}, nil)
	read_file_expect_empty(t, &out, err, .Mismatch)
	read_file_script_init(&s, &c)
	out, err = held_file_observe(f.parent, f.fd, f.request, "", {}, nil, false, true, &c, read_file_drift_after_probe)
	read_file_expect_empty(t, &out, err, .Metadata)
	testing.expect_value(t, s.block_calls, 2)
	testing.expect_value(t, s.latch, engine_ok())
}
