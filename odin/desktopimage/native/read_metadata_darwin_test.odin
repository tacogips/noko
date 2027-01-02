#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:mem"
import "core:slice"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Metadata_Operation :: enum {
	Stat, ACL_Get, ACL_Entry, ACL_Free,
	Visible_Size, Visible_List, Ordinary_Size, Ordinary_List,
	Provenance_Size, Provenance_Bytes, Ticket_Size, Ticket_Bytes, Visible_Ticket_Size, Visible_Ticket_Bytes,
}

@(private = "file")
METADATA_ROUND :: [?]Metadata_Operation{
	.ACL_Get, .ACL_Entry, .ACL_Free,
	.Visible_Size, .Visible_List, .Ordinary_Size, .Ordinary_List,
	.Provenance_Size, .Provenance_Bytes, .Provenance_Size,
	.Ticket_Size, .Ticket_Bytes, .Ticket_Size,
	.Visible_Ticket_Size, .Visible_Ticket_Bytes, .Visible_Ticket_Size,
}

@(private = "file")
Metadata_Script :: struct {
	clock, high_water: u64,
	latch: Engine_Outcome,
	calls, polls, stop_at, operations: int,
	at_sample: [34]int,
	trace: [34]Metadata_Operation,
	fault_at, drift_at: int,
	errno: posix.Errno,
	free_fault_at: int,
	bad_call, empty_metadata: bool,
}

@(private = "file")
metadata_script_local :: proc(data: rawptr, _: Engine_Boundary) -> (u64, Engine_Outcome) {
	s := (^Metadata_Script)(data)
	s.calls += 1
	if s.calls == s.stop_at do return s.clock, {.Unknown, .Authority, .None}
	return s.clock, engine_ok()
}

@(private = "file")
metadata_script_poll :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	s := (^Metadata_Script)(data)
	s.polls += 1
	return boundary.grant, s.clock, engine_ok()
}

@(private = "file")
metadata_script_init :: proc(s: ^Metadata_Script, c: ^Read_Checks) {
	s^ = {clock = 1, high_water = 1, latch = engine_ok(), errno = .EINTR}
	boundary := Engine_Boundary{
		grant = {operation = .Produce, namespace = .Fixture, deadline = 1_000_000_000},
		step = .Source_Recheck,
	}
	boundary.grant.nonce[0] = 1
	// lifetime: c borrows the stationary script and its latch during each call.
	c^ = {
		data = s, boundary = boundary, local = metadata_script_local, poll = metadata_script_poll,
		high_water = &s.high_water, failure = &s.latch, sampled = s.clock,
	}
}

@(private = "file")
metadata_script_op :: proc(s: ^Metadata_Script, op: Metadata_Operation) -> bool {
	i := s.operations
	s.operations += 1
	if i >= len(s.trace) {
		s.bad_call = true
		return true
	}
	s.at_sample[i], s.trace[i] = s.calls, op
	return s.operations == s.fault_at
}

@(private = "file")
metadata_script_stat :: proc(user: rawptr, _: posix.FD, st: ^posix.stat_t) -> posix.result {
	s := (^Metadata_Script)(user)
	if metadata_script_op(s, .Stat) {
		posix.set_errno(s.errno)
		return .FAIL
	}
	st^ = {}
	st.st_dev, st.st_ino, st.st_nlink = 1, 3, 1
	st.st_mode = posix.S_IFREG
	if s.operations == s.drift_at do st.st_gen = 1
	return .OK
}

@(private = "file")
metadata_script_acl_get :: proc(user: rawptr, _: posix.FD) -> (rawptr, posix.Errno) {
	s := (^Metadata_Script)(user)
	if metadata_script_op(s, .ACL_Get) do return nil, s.errno
	if s.empty_metadata do return nil, .ENOENT
	return user, .NONE
}

@(private = "file")
metadata_script_acl_entry :: proc(user, acl: rawptr) -> (i32, posix.Errno, rawptr) {
	s := (^Metadata_Script)(user)
	s.bad_call |= user != acl
	if metadata_script_op(s, .ACL_Entry) do return -1, s.errno, nil
	if s.operations == s.drift_at do return 0, .NONE, acl
	return -1, .EINVAL, nil
}

@(private = "file")
metadata_script_acl_free :: proc(user, acl: rawptr) -> i32 {
	s := (^Metadata_Script)(user)
	s.bad_call |= user != acl
	return -1 if metadata_script_op(s, .ACL_Free) || s.operations == s.free_fault_at else 0
}

@(private = "file")
metadata_script_list :: proc(user: rawptr, _: posix.FD, out: []u8, flags: i32) -> (int, posix.Errno) {
	s := (^Metadata_Script)(user)
	s.bad_call |= flags != 0 && flags != 0x0020
	op: Metadata_Operation
	if flags == 0 {
		op = .Ordinary_Size if out == nil else .Ordinary_List
	} else {
		op = .Visible_Size if out == nil else .Visible_List
	}
	if metadata_script_op(s, op) do return -1, s.errno
	names := "" if s.empty_metadata else HELD_META_TEST_P + HELD_META_TEST_T
	if out != nil {
		s.bad_call |= len(out) != HELD_METADATA_TEST_LIST_MAX
		copy(out, names)
	}
	if s.operations == s.drift_at do return len(names) - 1, .NONE
	return len(names), .NONE
}

@(private = "file")
metadata_script_get :: proc(user: rawptr, _: posix.FD, name: cstring, out: []u8, flags: i32) -> (int, posix.Errno) {
	s := (^Metadata_Script)(user)
	op: Metadata_Operation
	bytes: string
	switch string(name) {
	case "com.apple.provenance":
		op = .Provenance_Size if out == nil else .Provenance_Bytes
		bytes = HELD_META_TEST_BYTES
		s.bad_call |= flags != 0
	case HELD_META_TEST_TICKET:
		if flags == 0 {
			op = .Ticket_Size if out == nil else .Ticket_Bytes
		} else {
			op = .Visible_Ticket_Size if out == nil else .Visible_Ticket_Bytes
		}
		bytes = "ticket"
		s.bad_call |= flags != 0 && flags != 0x0020
	case:
		s.bad_call = true
		return -1, .EIO
	}
	if metadata_script_op(s, op) do return -1, s.errno
	if s.empty_metadata do return -1, posix.Errno(93)
	if out != nil {
		s.bad_call |= len(out) != len(bytes)
		copy(out, bytes)
		if s.operations == s.drift_at && len(out) > 0 do out[0] += 1
	} else if s.operations == s.drift_at {
		return len(bytes) + 1, .NONE
	}
	return len(bytes), .NONE
}

@(private = "file")
metadata_script_read :: proc(s: ^Metadata_Script, c: ^Read_Checks, scratch: ^Held_Metadata_Scratch) ->
	(Held_Metadata_Observation, Held_Metadata_Failure) {
	scope := Held_Metadata_Scope{root = {1, 2}, parent = {1, 2}, slot = "app", kind = .File}
	scope.run[0], scope.attempt[0], scope.request[0] = 1, 2, 3
	ticket := Held_Metadata_Ticket{.Required, scope.slot, HELD_META_TEST_TICKET}
	if s.empty_metadata do ticket.mode = .Forbidden
	reader := Held_Metadata_Test_Reader{
		s, metadata_script_acl_get, metadata_script_acl_entry, metadata_script_acl_free,
		metadata_script_list, metadata_script_get,
	}
	return held_metadata_test_reobserve(c, -1, scope, ticket, scratch, reader, metadata_script_stat)
}

@(test)
read_metadata_checks_every_cut_in_both_xattr_rounds :: proc(t: ^testing.T) {
	scratch, alloc := new(Held_Metadata_Scratch)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer testing.expect_value(t, free(scratch), mem.Allocator_Error.None)
	healthy: Metadata_Script
	c: Read_Checks
	metadata_script_init(&healthy, &c)
	observed, ok := metadata_script_read(&healthy, &c, scratch)
	if !testing.expect_value(t, ok, Held_Metadata_Failure{}) do return
	testing.expect_value(t, observed.identity.id, dd.Root_ID{1, 3})
	testing.expect_value(t, observed.stamp, Held_Metadata_Stamp{2, HELD_META_TEST_PROVENANCE_GOLDEN})
	testing.expect_value(t, observed.value, Held_Metadata_Ticket_Value{6, HELD_META_TEST_TICKET_GOLDEN})
	testing.expect_value(t, healthy.trace[0], Metadata_Operation.Stat)
	round := METADATA_ROUND
	testing.expect(t, slice.equal(healthy.trace[1:17], round[:]))
	testing.expect(t, slice.equal(healthy.trace[17:33], round[:]))
	testing.expect_value(t, healthy.trace[33], Metadata_Operation.Stat)
	testing.expect_value(t, healthy.operations, len(healthy.trace))
	testing.expect(t, !healthy.bad_call && healthy.polls == 0 && healthy.at_sample[33] < healthy.calls)
	last_sample := 0
	for op, i in healthy.trace {
		if op != .ACL_Free do testing.expect(t, healthy.at_sample[i] > last_sample)
		last_sample = healthy.at_sample[i]
	}

	for cut in 1..=healthy.calls {
		s: Metadata_Script
		metadata_script_init(&s, &c)
		s.stop_at = cut
		got, failure := metadata_script_read(&s, &c, scratch)
		testing.expect_value(t, got, Held_Metadata_Observation{})
		testing.expect_value(t, failure, Held_Metadata_Failure{primary = .Invalid})
		testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
		testing.expect(t, c.stopped && !s.bad_call && s.calls == cut && s.polls == 0)

		prefix := 0
		acl_owned := false
		for sample, i in healthy.at_sample {
			if sample >= cut do break
			#partial switch healthy.trace[i] {
			case .ACL_Get: acl_owned = true
			case .ACL_Free: acl_owned = false
			}
			prefix += 1
		}
		testing.expect(t, slice.equal(s.trace[:prefix], healthy.trace[:prefix]))
		testing.expect_value(t, s.operations, prefix + int(acl_owned))
		if acl_owned do testing.expect_value(t, s.trace[prefix], Metadata_Operation.ACL_Free)
	}
}

@(test)
read_metadata_preserves_local_errors_and_mandatory_acl_cleanup :: proc(t: ^testing.T) {
	scratch, alloc := new(Held_Metadata_Scratch)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer testing.expect_value(t, free(scratch), mem.Allocator_Error.None)
	healthy: Metadata_Script
	c: Read_Checks
	metadata_script_init(&healthy, &c)
	_, ok := metadata_script_read(&healthy, &c, scratch)
	if !testing.expect_value(t, ok, Held_Metadata_Failure{}) do return

	for why in ([?]posix.Errno{.EINTR, .EIO}) {
		for op, i in healthy.trace {
			s: Metadata_Script
			metadata_script_init(&s, &c)
			s.fault_at, s.stop_at, s.errno = i + 1, healthy.at_sample[i] + 1, why
			got, failure := metadata_script_read(&s, &c, scratch)
			expected := Held_Metadata_Failure{primary = .IO}
			if op == .ACL_Free do expected = {cleanup = .IO}
			testing.expect_value(t, failure, expected)
			testing.expect_value(t, got, Held_Metadata_Observation{})
			testing.expect(t, !c.stopped && !s.bad_call && s.calls < s.stop_at && s.polls == 0)
			testing.expect_value(t, s.latch, engine_ok())
			count := i + 1 + int(op == .ACL_Entry)
			testing.expect_value(t, s.operations, count)
			testing.expect(t, slice.equal(s.trace[:count], healthy.trace[:count]))
		}
	}

	for op, i in healthy.trace {
		if op != .ACL_Entry do continue
		s: Metadata_Script
		metadata_script_init(&s, &c)
		// Veto before acl_entry. The mandatory free takes its place.
		s.stop_at, s.free_fault_at = healthy.at_sample[i], i + 1
		got, failure := metadata_script_read(&s, &c, scratch)
		testing.expect_value(t, failure, Held_Metadata_Failure{.Invalid, .IO})
		testing.expect_value(t, got, Held_Metadata_Observation{})
		testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
		testing.expect_value(t, s.trace[i], Metadata_Operation.ACL_Free)
		testing.expect_value(t, s.operations, i + 1)
		testing.expect_value(t, s.calls, s.stop_at)
		testing.expect(t, c.stopped && !s.bad_call)
	}
}

@(test)
read_metadata_rejects_drift_before_later_callbacks :: proc(t: ^testing.T) {
	scratch, alloc := new(Held_Metadata_Scratch)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer testing.expect_value(t, free(scratch), mem.Allocator_Error.None)
	healthy: Metadata_Script
	c: Read_Checks
	metadata_script_init(&healthy, &c)
	_, ok := metadata_script_read(&healthy, &c, scratch)
	if !testing.expect_value(t, ok, Held_Metadata_Failure{}) do return
	for op, i in healthy.trace {
		#partial switch op {
		case .ACL_Entry, .Visible_List, .Ordinary_List:
		case .Provenance_Bytes, .Ticket_Bytes, .Visible_Ticket_Bytes:
			// Independent values are compared only after the exact final probe.
			if i < 17 && op != .Visible_Ticket_Bytes do continue
		case .Provenance_Size, .Ticket_Size, .Visible_Ticket_Size:
			previous := healthy.trace[i - 1]
			if previous != .Provenance_Bytes && previous != .Ticket_Bytes && previous != .Visible_Ticket_Bytes do continue
		case .Stat:
			if i == 0 do continue
		case:
			continue
		}
		s: Metadata_Script
		metadata_script_init(&s, &c)
		s.drift_at = i + 1
		extra := int(op == .ACL_Entry || op == .Provenance_Bytes || op == .Ticket_Bytes || op == .Visible_Ticket_Bytes)
		last := i + extra
		if last + 1 < len(healthy.trace) {
			s.stop_at = healthy.at_sample[last + 1]
		} else {
			s.stop_at = healthy.calls
		}
		got, failure := metadata_script_read(&s, &c, scratch)
		testing.expect_value(t, got, Held_Metadata_Observation{})
		expected: dd.Error = .Identity if op == .Stat else .Metadata
		testing.expect_value(t, failure, Held_Metadata_Failure{primary = expected})
		testing.expect(t, !c.stopped && !s.bad_call && s.calls < s.stop_at && s.polls == 0)
		testing.expect_value(t, s.operations, last + 1)
	}
}

@(test)
read_metadata_checks_empty_views_and_absence_probes :: proc(t: ^testing.T) {
	s: Metadata_Script
	c: Read_Checks
	metadata_script_init(&s, &c)
	s.empty_metadata = true
	// One stat fits before the shared unit budget next requires a poll.
	c.units = 4095
	observed, failure := metadata_script_read(&s, &c, nil)
	testing.expect_value(t, failure, Held_Metadata_Failure{})
	testing.expect_value(t, observed.stamp, HELD_METADATA_ABSENT)
	testing.expect_value(t, observed.value, Held_Metadata_Ticket_Value{})
	testing.expect_value(t, observed.ticket.mode, Held_Metadata_Ticket_Mode.Forbidden)
	testing.expect(t, !s.bad_call && !c.stopped && s.polls == 1)
	round := [?]Metadata_Operation{
		.ACL_Get, .Visible_Size, .Visible_List, .Ordinary_Size, .Ordinary_List,
		.Provenance_Size, .Ticket_Size, .Visible_Ticket_Size,
	}
	testing.expect_value(t, s.operations, 18)
	testing.expect_value(t, s.trace[0], Metadata_Operation.Stat)
	testing.expect(t, slice.equal(s.trace[1:9], round[:]))
	testing.expect(t, slice.equal(s.trace[9:17], round[:]))
	testing.expect_value(t, s.trace[17], Metadata_Operation.Stat)
}

@(test)
read_metadata_native_ticket_observation_and_recheck_are_atomic :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") do return
	base := string(tmp)
	suffix :: "/noko passive metadata.XXXXXXXX"
	path: [1024]u8
	if !testing.expect(t, len(base) + len(suffix) < len(path)) do return
	copy(path[:], base)
	copy(path[len(base):], suffix)
	dir := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, dir != nil) do return
	defer testing.expect_value(t, posix.rmdir(dir), posix.result.OK)
	parent := posix.open(dir, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, parent >= 0) do return
	defer testing.expect_value(t, posix.close(parent), posix.result.OK)
	st: posix.stat_t
	if !testing.expect_value(t, posix.fstat(parent, &st), posix.result.OK) do return
	id := dd.Root_ID{u64(u32(st.st_dev)), u64(st.st_ino)}
	scope := Held_Metadata_Scope{root = id, parent = id, slot = "app", kind = .File}
	scope.run[0], scope.attempt[0], scope.request[0] = 1, 2, 3
	lease := Held_Meta_Test_Lease{run = scope.run, attempt = scope.attempt, request = scope.request}
	// lifetime: exclusive private fixture and its lease live through creation.
	custody := Held_Metadata_Custody{&lease, held_meta_test_lease}
	fd, pin, created := held_metadata_capture_create(parent, parent, scope, custody)
	defer {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), posix.result.OK)
		removed := posix.unlinkat(parent, "app", {})
		testing.expect(t, removed == .OK || posix.errno() == .ENOENT)
	}
	if !testing.expect_value(t, created, Held_Metadata_Create_Failure{}) || !testing.expect(t, fd >= 0) do return
	payload := [3]u8{'a', 'b', 'c'}
	if !testing.expect_value(t, posix.write(fd, raw_data(payload[:]), 3), 3) do return
	// lifetime: the local request borrows the fixture's pin and exclusive scratch.
	req := Held_File_Request{
		parent_id = id, leaf = scope.slot, uid = posix.geteuid(), mode = 0o600, max_length = 3,
		metadata_scope = scope, metadata_policy = .Creation_Pin, creation_pin = &pin, ticket = {mode = .No_Ticket},
	}

	s: Metadata_Script
	c: Read_Checks
	metadata_script_init(&s, &c)
	plain, plain_err := read_file(&c, parent, fd, req, {}, nil)
	defer testing.expect_value(t, destroy_held_file(&plain), Held_File_Error.None)
	if !testing.expect_value(t, plain_err, Held_File_Error.None) do return
	legacy, legacy_err := observe_held_file(parent, fd, req, {})
	defer testing.expect_value(t, destroy_held_file(&legacy), Held_File_Error.None)
	testing.expect_value(t, legacy_err, Held_File_Error.None)
	testing.expect_value(t, plain.pin, legacy.pin)
	testing.expect_value(t, plain.pin.provenance, held_meta_test_raw_stamp(t, fd))

	// Directory callers use the same trusted reader and retain responsibility for
	// their independently observed edge and pure policy comparison.
	dir_scope := scope
	dir_scope.kind, dir_scope.slot = .Directory, ""
	original_dir, dir_err := held_metadata_reobserve(parent, dir_scope, req.ticket, nil)
	testing.expect_value(t, dir_err, Held_Metadata_Failure{})
	checked_dir, checked_err := held_metadata_reobserve_checked(&c, parent, dir_scope, req.ticket, nil)
	testing.expect_value(t, checked_err, Held_Metadata_Failure{})
	testing.expect_value(t, checked_dir, original_dir)

	scratch, alloc := new(Held_Metadata_Scratch)
	if !testing.expect_value(t, alloc, mem.Allocator_Error.None) do return
	defer testing.expect_value(t, free(scratch), mem.Allocator_Error.None)
	req.ticket = {.Required, scope.slot, HELD_META_TEST_TICKET}
	req.ticket_scratch = scratch
	req.ticket_check = {.Pinned, {6, HELD_META_TEST_TICKET_GOLDEN}}

	metadata_script_init(&s, &c)
	missing, missing_err := read_ticket_file(&c, parent, fd, req, req.ticket.name, {}, nil)
	defer testing.expect_value(t, destroy_held_file(&missing), Held_File_Error.None)
	testing.expect_value(t, missing_err, Held_File_Error.Metadata)
	after_missing := s.calls + 1
	metadata_script_init(&s, &c)
	s.stop_at = after_missing
	refused, refused_err := read_ticket_file(&c, parent, fd, req, req.ticket.name, {}, nil)
	defer testing.expect_value(t, destroy_held_file(&refused), Held_File_Error.None)
	testing.expect_value(t, refused_err, Held_File_Error.Metadata)
	testing.expect(t, refused.pin == {} && refused.bytes == nil)
	testing.expect(t, !c.stopped && s.calls < after_missing)
	testing.expect_value(t, s.latch, engine_ok())

	ticket := transmute([]u8)string("ticket")
	if !testing.expect_value(t, held_meta_test_set(i32(fd), HELD_META_TEST_TICKET, raw_data(ticket), 6, 0, 0), 0) do return
	original, original_err := observe_held_file_with_ticket(parent, fd, req, req.ticket.name, {})
	defer testing.expect_value(t, destroy_held_file(&original), Held_File_Error.None)
	if !testing.expect_value(t, original_err, Held_File_Error.None) do return
	testing.expect_value(t, original.pin.ticket, Held_File_Content{6, HELD_META_TEST_TICKET_GOLDEN})
	req.expected = original.pin
	req.retain = true

	metadata_script_init(&s, &c)
	healthy, result := read_ticket_file(&c, parent, fd, req, req.ticket.name, context.allocator, nil)
	defer testing.expect_value(t, destroy_held_file(&healthy), Held_File_Error.None)
	if !testing.expect_value(t, result, Held_File_Error.None) do return
	testing.expect_value(t, healthy.pin, original.pin)
	testing.expect_value(t, string(healthy.bytes), "abc")
	last := s.calls
	for cut in 1..=last {
		metadata_script_init(&s, &c)
		s.stop_at = cut
		detail: Held_File_Failure
		observed, denied := read_ticket_file(&c, parent, fd, req, req.ticket.name, context.allocator, &detail)
		testing.expect_value(t, denied, Held_File_Error.Invalid)
		testing.expect(t, observed.pin == {} && observed.bytes == nil && observed.allocator.procedure == nil)
		testing.expect_value(t, destroy_held_file(&observed), Held_File_Error.None)
		testing.expect_value(t, detail, Held_File_Failure{})
		testing.expect_value(t, s.latch, Engine_Outcome{.Unknown, .Authority, .None})
		testing.expect(t, c.stopped && s.calls == cut && s.polls == 0)
	}
}
