package main

import "base:runtime"
import "core:mem"
import routine "../../../odin/routine"
import routinestore "../../../odin/routine/store"

permit_fixture :: proc(_: rawptr) -> bool { return true }

Allocation_Budget :: struct {
	backing: mem.Allocator,
	left: int,
}

bounded_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr,
	old_size: int, loc: runtime.Source_Code_Location) -> ([]byte, mem.Allocator_Error) {
	budget := (^Allocation_Budget)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.left == 0 { return nil, .Out_Of_Memory }
		budget.left -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old, old_size, loc)
}


// Frozen legacy create framing (action, target, expected, five texts, flags,
// interval, overlap, authority and sequence). Version 2 adds only metadata.
legacy_commands :: proc(command: routine.Command) {
	COMMON :: "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" +
		"\x05\x00opted\x07\x00fixture\x07\x00example" +
		"\x00\x00\x00\x00\x00\x00" +
		"\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00" +
		"\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x00\x00\x00\x00"
	META :: "\x00\x00\x03\x00UTC\x00\x00\x00\x01\x00"
	c := command
	c.mode, c.binding, c.meta = .Ordinary, {}, {}
	body: [routine.COMMAND_MAX]u8
	n, ok := routine.encode_command(c, body[:])
	expect(ok && string(body[:n]) == "\x01" + COMMON, "exact v1 command bytes")
	c.meta = command.meta
	n, ok = routine.encode_command(c, body[:])
	expect(ok && string(body[:n]) == "\x02" + COMMON + META, "exact v2 command bytes")
}

bound_consumer :: proc(root: string, legacy: routine.Record) {
	// Test both metadata versions using the same body, independent of SQLite.
	record := legacy
	record.owner = routine.LOCAL_OWNER
	record.link.authority[0] = 1
	record.binding = {{10, 1}, {10, 2}, {10, 3}}
	record.deactivate = true
	record.meta = {instruction = "instruction", has_instruction = true, timezone = "UTC", has_timezone = true}
	buffer: [routine.RECORD_MAX]u8
	n, encoded := routine.encode_record(record, buffer[:])
	expect(encoded && buffer[0] == 3, "version 3 record encoding")
	roundtrip, valid := routine.decode_record(buffer[:n])
	expect(valid && roundtrip == record, "version 3 record with metadata")
	for end in 0 ..< n {
		_, valid = routine.decode_record(buffer[:end])
		expect(!valid, "refuse truncated version 3")
	}
	_, valid = routine.decode_record(buffer[:n + 1])
	expect(!valid, "refuse trailing bytes")
	record.meta = {}
	n, encoded = routine.encode_record(record, buffer[:])
	expect(encoded, "version 3 record without metadata")
	roundtrip, valid = routine.decode_record(buffer[:n])
	expect(valid && roundtrip == record, "metadata absence")
	// After the common body the last 50 bytes are mode, six u64s and a tag.
	last := n - 50
	for i in ([]int{0, last, last + 1, n - 1}) {
		b := buffer[i]
		buffer[i] = 0 if i != n - 1 else 2
		_, valid = routine.decode_record(buffer[:n])
		expect(!valid, "refuse invalid version, mode, identity or presence")
		buffer[i] = b
	}
	record.deactivate = false
	record.binding = {}
	n, encoded = routine.encode_record(record, buffer[:])
	expect(encoded && buffer[0] == 1, "legacy record still uses v1")
	record.meta = {timezone = "UTC", has_timezone = true}
	n, encoded = routine.encode_record(record, buffer[:])
	expect(encoded && buffer[0] == 2, "metadata record still uses v2")

	request := "0000000000000000000000000000000b"
	created := routine.Command{
		action = .Create, name = "opted", workflow = "example", task = "fixture",
		step_minutes = 1, sequence = 1, authority = record.link.authority,
		mode = .Intent, binding = {{10, 1}, {10, 2}, {10, 3}},
		meta = record.meta,
	}
	legacy_commands(created)
	directory, dir_err := routinestore.private_directory_identity(root)
	expect(dir_err == .None, "registry identity")
	made, err := routinestore.apply_intent(root, request, created, 1000, &record.link, directory, permit_fixture, nil)
	expect(err == .None && made.record.deactivate, "store opted intent")
	defer routinestore.destroy(&made)
	current, registry, read_err := routinestore.bound_record(root, made.record.id)
	expect(read_err == .None && current.record == made.record, "opted record reopen")
	defer routinestore.destroy(&current)
	plain := created
	plain.mode, plain.binding = .Ordinary, {}
	_, _, err = routinestore.replay(root, routine.LOCAL_OWNER, request, plain)
	expect(err == .Request_Conflict, "same key with different intent conflicts")

	completion := routine.Command{action = .Complete, target = made.record.id, expected = 1, note = "done", has_note = true}
	_, err = routinestore.apply(root, "admin", request, completion, 2000, nil, admin = true)
	expect(err == .Unapproved, "Admin ordinary completion denied")
	_, err = routinestore.apply(root, "foreign", request, completion, 2000, nil)
	expect(err == .Missing, "foreign ordinary completion denied")
	_, err = routinestore.apply(root, routine.LOCAL_OWNER, "0000000000000000000000000000000c", completion, 2000, nil)
	expect(err == .Unapproved, "owner ordinary completion denied")

	completion.mode, completion.workflow = .Bound, "example"
	completion.authority, completion.sequence = record.link.authority, record.link.sequence
	completion.grant_id = "0000000000000000000000000000000d"
	request = "0000000000000000000000000000000e"
	_, err = routinestore.apply(root, routine.LOCAL_OWNER, request, completion, 2000, nil)
	expect(err == .Unapproved, "ordinary writer cannot submit bound mode")
	_, _, err = routinestore.replay(root, routine.LOCAL_OWNER, request, completion)
	expect(err == .Unapproved, "ordinary receipt API cannot submit bound mode")

	db := routine.File_Identity{10, 4}
	scope := routine.Completion_Scope{
		project = made.record.binding, catalog_db = db, registry = registry, owner = routine.LOCAL_OWNER,
		target = made.record.id, request = request, workflow = completion.workflow, grant_id = completion.grant_id,
		expected = 1, sequence = completion.sequence, authority = completion.authority,
	}
	write := routinestore.Bound_Write{scope, current.record, scope.project, db, permit_fixture, nil}
	write.prior.link.revision[0] = 1
	_, disposition, bad := routinestore.apply_bound(root, request, completion, 2000, &write)
	expect(bad == .Unapproved && disposition == .Refused, "preimage mismatch refused")
	write.prior = current.record

	for left in 0 ..< 2 {
		budget := Allocation_Budget{context.allocator, left}
		none, disposed, failed := routinestore.apply_bound(root, request, completion, 2000, &write,
			mem.Allocator{bounded_allocate, &budget})
		expect(failed == .Out_Of_Memory && disposed == .Refused && none.backing == nil, "allocation failure leaves no snapshot")
		_, found, replay_error := routinestore.replay_bound(root, request, completion)
		expect(!found && replay_error == .None, "allocation failure leaves no receipt")
	}
	committed, fresh, commit_err := routinestore.apply_bound(root, request, completion, 2000, &write)
	expect(commit_err == .None && fresh == .FreshCommitted && committed.record.status == .Completed, "only direct commit is fresh")
	defer routinestore.destroy(&committed)
	retry, replayed, retry_err := routinestore.apply_bound(root, request, completion, 3000, &write)
	expect(retry_err == .None && replayed == .Replay && retry.record == committed.record, "replay under the writer")
	defer routinestore.destroy(&retry)
	completion.note, completion.has_note = "", false
	_, _, err = routinestore.replay_bound(root, request, completion)
	expect(err == .Request_Conflict, "changed note presence conflicts")
}
