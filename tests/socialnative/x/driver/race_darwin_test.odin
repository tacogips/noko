package main

import "core:encoding/json"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import auth "../../../../odin/connectors/auth"
import sa "../../../../odin/connectors/socialauth"
import soc "../../../../odin/connectors/soceffects"
import transport "../../../../odin/connectors/transport"
import "../../../../odin/connectors/x"
import spec "../../../../odin/connectors/x/spec"

import journal "../../../../odin/connectors/intentstore"

// These imports are used by the audit build.
_ :: json
_ :: mem
_ :: os
_ :: strings
_ :: sync
_ :: posix
_ :: testing
_ :: time
_ :: auth
_ :: sa
_ :: soc
_ :: transport
_ :: x
_ :: spec

when journal.RACE_AUDIT {
	Race_Test_Fixture :: struct {
		host: x.Environment,
		path: string,
		dir: posix.FD,
		apply: x.Command,
		intent: string,
		transport_setup: transport.Test_Setup,
	}

	race_test_fixture :: proc(t: ^testing.T, run: proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator),
	                         right_control := false) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		tmp, found := os.lookup_env_alloc("TMPDIR", a)
		if !testing.expect(t, found && strings.starts_with(tmp, "/")) {return}
		path, error := os.make_directory_temp(tmp, "x-race-audit-*", a)
		if !testing.expect(t, error == nil) {return}
		defer testing.expect(t, os.remove_all(path) == nil)
		root, allocated := strings.clone_to_cstring(path, a)
		if !testing.expect(t, allocated == nil) {return}
		dir := posix.open(root, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, dir >= 0) {return}
		defer testing.expect(t, posix.close(dir) == .OK)
		if !testing.expect_value(t, posix.fchmod(dir, {.IRUSR, .IWUSR, .IXUSR}), .OK) {return}
		if !testing.expect(t, journal.private_directory(dir), "validate private race fixture directory") {return}
		account_path, joined := strings.concatenate({path, "/credentials"}, a)
		if !testing.expect(t, joined == nil) {return}
		accounts, opened := auth.open(account_path, true)
		if !testing.expect_value(t, opened, .Ok) {return}
		defer auth.close(&accounts)
		deadline := time.tick_add(time.tick_now(), 10*time.Second)
		env := sa.Env{store = &accounts, owner = "local", catalog = x.account_catalog,
			scopes_allow = x.account_scopes_allow, now = now, gate = {live = live, active = live, deadline = deadline},
			provider = {verify = verify}}
		rights := [1]sa.Right{{sa.Operation(spec.ID.create_post), "create_post"}}
		targets, roots := [1]string{""}, [1]string{""}
		policy := sa.Policy{version = 1, profile = .X_Writer, origin = .X, credential = .Bearer,
			account = "xw", owner = "local", issuer = "https://api.x.com", subject = "9",
			client = "fixture", scopes = "tweet.read tweet.write users.read",
			rights = rights[:], targets = targets[:], roots = roots[:],
			// Match the native create_post plan's default 30000 ms timeout.
			limits = {request_bytes = spec.MAX_DOCUMENT, response_bytes = spec.MAX_JSON_BYTES, requests = 1, seconds = 30}}
		if right_control {policy = race_create_post_policy(rights[:], targets[:], roots[:])}
		if !testing.expect_value(t, login_fixture_account(&env, policy, false), "") {return}
		key: soc.Digest
		defer mem.zero_explicit(&key, size_of(key))
		if !testing.expect(t, x.open_key(dir, true, &key)) {return}
		fixture := Race_Test_Fixture{path = path, dir = dir,
			host = {account = &env, origin = .X, credential = .Bearer,
				effects = {dir = dir, key = &key, deadline = deadline, live = live,
					wall_seconds = now}},
			transport_setup = {dialed = race_dialed, first_write_admitted = race_first_write,
				resolve = proc(_: rawptr, _: string, _: []transport.Address) -> int {return 0}}}
		fixture.host.effects.test_transport = &fixture.transport_setup
		preview, parsed := x.parse({"create_post", "--account", "xw", "--grant", "create_post",
			"--arguments", `{"text":"Hi"}`, "--select", "id", "--correlation", "concurrent", "--plan"}, a)
		if !testing.expect(t, parsed) {return}
		output: [2048]u8
		code, planned := x.execute(&fixture.host, preview, output[:], a)
		if !testing.expectf(t, code == 0 && planned.category == .Complete && planned.durable,
			"create_post plan exit=%d category=%v phase=%d durable=%v written=%d timeout_ms=%d grant_seconds=%d",
			code, planned.category, planned.phase, planned.durable, planned.written,
			preview.operands.timeout_ms, policy.limits.seconds) {return}
		if !testing.expect(t, planned.written > 0 && planned.written <= len(output)) {return}
		first, _, _ := strings.partition(string(output[:planned.written]), "\n")
		frame: struct {intent, confirm: string}
		if !testing.expect(t, json.unmarshal_string(first, &frame, allocator = a) == nil,
			"decode the plan's approval frame") {return}
		approval, decoded := x.workflow_approval(frame.intent, frame.confirm)
		if !testing.expect(t, decoded && approval.id == planned.intent,
			"verify the approval frame names the planned intent") {return}
		fixture.apply, fixture.intent = preview, frame.intent
		fixture.apply.verb, fixture.apply.approval = .Apply, approval
		run(t, &fixture, a)
	}

	race_test_mapping :: proc(t: ^testing.T, fixture: ^Race_Test_Fixture, run: proc(rawptr), user: rawptr,
	                           verify_slots: proc(^testing.T, []journal.Race_Slot)) {
		dir := fixture.dir
		event_fd := posix.openat(dir, "native-audit-events", {.RDWR, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, event_fd >= 0) {return}
		defer testing.expect(t, posix.close(event_fd) == .OK)
		ticket_fd := posix.openat(dir, "native-audit-ticket", {.RDWR, .CREAT, .EXCL, .CLOEXEC}, {.IRUSR, .IWUSR})
		if !testing.expect(t, ticket_fd >= 0) {return}
		defer testing.expect(t, posix.close(ticket_fd) == .OK)
		if !testing.expect(t, posix.ftruncate(event_fd, size_of(journal.Race_Area)) == .OK &&
		   posix.ftruncate(ticket_fd, size_of(u64)) == .OK) {return}
		info: posix.stat_t
		if !testing.expect(t, posix.fstat(dir, &info) == .OK) {return}
		header := journal.Race_Header{magic = {'N','X','R','A','U','D','0','1'}, version = 1, role = 1,
			nonce = {0 = 1}, invocation = {0 = 2}, binary = {0 = 3},
			device = u64(u32(info.st_dev)), inode = u64(info.st_ino)}
		if !testing.expect(t, posix.pwrite(event_fd, cast([^]u8)&header, size_of(header), 0) == size_of(header)) {return}
		mapping: Race_Mapping
		if !testing.expect(t, race_map(&mapping, event_fd, ticket_fd, dir)) {return}
		// The reader uses an independent shared view even after the writer unmaps.
		raw := posix.mmap(nil, size_of(journal.Race_Area), {.READ}, {.SHARED}, event_fd)
		usable := raw != rawptr(uintptr(max(uintptr))) && raw != nil
		if !testing.expect(t, usable) {
			_ = race_unmap(&mapping)
			return
		}
		reader := cast(^journal.Race_Area)raw
		defer testing.expect(t, posix.munmap(reader, size_of(journal.Race_Area)) == .OK)
		// The mapping is owned here through the synchronous execution and its transport callbacks.
		fixture.transport_setup.ctx = &mapping
		run(user)
		fixture.transport_setup.ctx = nil
		unmapped := race_unmap(&mapping)
		testing.expect_value(t, sync.atomic_load_explicit(&reader.header.sealed, .Acquire), 1)
		testing.expect_value(t, sync.atomic_load(&reader.header.invalid), 0)
		count := sync.atomic_load(&reader.header.count)
		if !testing.expectf(t, unmapped, "unmap and seal native audit after %d events", count) {return}
		if !testing.expectf(t, count > 0 && count <= u64(len(reader.slots)), "native audit event count=%d", count) {return}
		for &slot, i in reader.slots[:count] {
			if !testing.expect_value(t, sync.atomic_load_explicit(&slot.published, .Acquire), u64(i + 1)) {return}
			testing.expect_value(t, slot.ticket, u64(i + 1))
			if slot.stage == 2 {
				if !testing.expect(t, slot.operation > 0 && slot.operation <= u64(i)) {return}
				begin := &reader.slots[slot.operation - 1]
				testing.expect(t, begin.stage == 1 && begin.code == slot.code && begin.parent == slot.parent)
			}
		}
		verify_slots(t, reader.slots[:count])
	}

	Race_Test_Call :: struct {
		fixture: ^Race_Test_Fixture,
		a: mem.Allocator,
		code: int,
		result: soc.Outcome,
		status_code: int,
		status: soc.Outcome,
	}

	race_apply :: proc(user: rawptr) {
		call := cast(^Race_Test_Call)user
		out: [1024]u8
		call.code, call.result = x.execute(&call.fixture.host, call.fixture.apply, out[:], call.a)
	}

	@(test)
	x_race_audit_wrong_confirmation_preserves_denial :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			fixture.apply.approval.confirm[0] ~= 1
			fixture.apply.approval.confirm[1] |= 1
			call := Race_Test_Call{fixture = fixture, a = a}
			race_test_mapping(t, fixture, race_apply, &call, proc(t: ^testing.T, slots: []journal.Race_Slot) {
				preview_reads, refusals := 0, 0
				for slot in slots {
					testing.expect(t, slot.code != .Journal_Create && slot.code != .Private_Lock &&
						slot.code != .Exchange && slot.code != .Dialed && slot.code != .First_Write)
					if slot.code == .Journal_Read && slot.stage == 2 {
						begin := slots[slot.operation - 1]
						testing.expect(t, begin.values[0] == 1 && slot.result == 2)
						preview_reads += 1
					}
					if slot.code == .Predicate && slot.values[0] == 5 && slot.result == 0 {refusals += 1}
				}
				testing.expectf(t, preview_reads == 1 && refusals == 1,
					"wrong confirmation preview reads=%d confirmation refusals=%d", preview_reads, refusals)
			})
			testing.expectf(t, call.code == 2 && call.result.category == .Denied && !call.result.durable,
				"wrong confirmation apply exit=%d category=%v durable=%v", call.code, call.result.category, call.result.durable)
		})
	}

	@(test)
	x_race_audit_short_consumed_preserves_invalid_read :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			raw, joined := strings.concatenate({"social-v1-", fixture.intent, "-2"}, a)
			if !testing.expect(t, joined == nil) {return}
			leaf, allocated := strings.clone_to_cstring(raw, a)
			if !testing.expect(t, allocated == nil) {return}
			if !testing.expect_value(t, journal.create_once(fixture.dir, leaf, {0x41}), .Durable) {return}
			call := Race_Test_Call{fixture = fixture, a = a}
			race_test_mapping(t, fixture, race_apply, &call, proc(t: ^testing.T, slots: []journal.Race_Slot) {
				short, invalid, exact_size, closed := false, false, false, false
				descriptor: u64
				for slot in slots {
					testing.expect(t, slot.code != .Journal_Create && slot.code != .Private_Lock &&
						slot.code != .Exchange && slot.code != .Dialed && slot.code != .First_Write)
					if slot.code == .Stat && slot.stage == 2 && slot.values[5] == 1 && slot.descriptor != 0 {
						short, descriptor = true, slot.descriptor
						testing.expect(t, slot.result == 0 && slot.values[1] != 0)
					}
					if short && slot.code == .Metadata && slot.values[0] == 3 && slot.result == 0 {
						exact_size = slot.values[1] == 1 && slot.values[2] > 1
					}
					if slot.code == .Close && slot.stage == 2 && slot.descriptor == descriptor && descriptor != 0 {
						closed = slot.result == 0
					}
					if slot.code == .Journal_Read && slot.stage == 2 && slots[slot.operation - 1].values[0] == 2 {
						invalid = slot.result == 1
					}
				}
				testing.expectf(t, short && exact_size && closed && invalid,
					"short consumed leaf stat=%v size refusal=%v closed=%v invalid read=%v", short, exact_size, closed, invalid)
			})
			testing.expectf(t, call.code == 1 && call.result.category == .Unknown && call.result.phase == 0,
				"short consumed leaf apply exit=%d category=%v phase=%d", call.code, call.result.category, call.result.phase)
		})
	}

	@(test)
	x_race_audit_busy_preserves_raw_flock_and_close :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			raw, joined := strings.concatenate({"social-v1-", fixture.intent, "-7"}, a)
			if !testing.expect(t, joined == nil) {return}
			leaf, allocated := strings.clone_to_cstring(raw, a)
			if !testing.expect(t, allocated == nil) {return}
			held := journal.lock_private(fixture.dir, leaf)
			if !testing.expect(t, held >= 0) {return}
			defer testing.expect(t, posix.close(held) == .OK)
			call := Race_Test_Call{fixture = fixture, a = a}
			race_test_mapping(t, fixture, race_apply, &call, proc(t: ^testing.T, slots: []journal.Race_Slot) {
				descriptor: u64
				busy, released, missing := false, false, false
				for slot in slots {
					testing.expect(t, slot.code != .Journal_Create && slot.code != .Exchange &&
						slot.code != .Dialed && slot.code != .First_Write)
					if slot.code == .Journal_Read && slot.stage == 2 && slots[slot.operation - 1].values[0] == 2 {
						missing = slot.result == 0
					}
					if slot.code == .Flock && slot.stage == 2 {
						descriptor = slot.descriptor
						begin := slots[slot.operation - 1]
						busy = missing && slot.result == -1 && slot.error == i64(posix.Errno.EWOULDBLOCK) &&
							begin.values[1] == 6 && descriptor != 0
						testing.expect(t, begin.parent > 0 && begin.parent < slot.operation &&
							slots[begin.parent - 1].code == .Private_Lock &&
							slots[begin.parent - 1].values[0] == 1)
						testing.expectf(t, busy, "submission flock descriptor=%d flags=%d result=%d errno=%d consumed missing=%v",
							descriptor, begin.values[1], slot.result, slot.error, missing)
					}
					if slot.code == .Close && slot.stage == 2 && slot.descriptor == descriptor && descriptor != 0 {
						released = slot.result == 0
					}
				}
				testing.expectf(t, busy && released, "submission lock busy=%v closed=%v", busy, released)
			})
			testing.expectf(t, call.code == 1 && call.result.category == .Unknown && call.result.phase == 0,
				"busy lock apply exit=%d category=%v phase=%d", call.code, call.result.category, call.result.phase)
		})
	}
	@(test)
	x_race_audit_claim_cut_and_status_use_authenticated_prefix :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			fixture.host.effects.fault = proc(_: rawptr, point: soc.Fault, _: u32) -> bool {
				return point != .Before_Wire
			}
			call := Race_Test_Call{fixture = fixture, a = a}
			race_test_mapping(t, fixture, proc(user: rawptr) {
				race_apply(user)
				call := cast(^Race_Test_Call)user
				cmd := call.fixture.apply
				status := x.Command{verb = .Status, id = cmd.id, account = cmd.account, origin = cmd.origin,
					credential = cmd.credential, primary = cmd.primary, approval = {id = cmd.approval.id}}
				out: [1024]u8
				call.status_code, call.status = x.execute(&call.fixture.host, status, out[:], call.a)
			}, &call, proc(t: ^testing.T, slots: []journal.Race_Slot) {
				created, reopened: bit_set[0..<9]
				next_kind := i64(2)
				for slot in slots {
					testing.expect(t, slot.code != .Exchange && slot.code != .Dialed && slot.code != .First_Write)
					if slot.stage != 2 {continue}
					begin := &slots[slot.operation - 1]
					if slot.code == .Journal_Create {
						kind := begin.values[0]
						testing.expectf(t, kind == next_kind && slot.result == 2,
							"claim cut journal create kind=%d expected kind=%d publication=%d", kind, next_kind, slot.result)
						if 2 <= kind && kind <= 4 {created += {int(kind)}}
						next_kind += 1
					}
					if slot.code == .Journal_Read && slot.result == 2 &&
					   begin.parent > 0 && begin.parent < slot.operation && slots[begin.parent - 1].code == .Reopen {
						kind := begin.values[0]
						if 2 <= kind && kind <= 4 {reopened += {int(kind)}}
					}
				}
				testing.expectf(t, created == {2, 3, 4} && reopened == created,
					"claim cut journal kinds created=%v reopened=%v", created, reopened)
			})
			testing.expectf(t, call.code == 1 && call.result.category == .Unknown && call.result.phase == 1,
				"claim cut apply exit=%d category=%v phase=%d", call.code, call.result.category, call.result.phase)
			testing.expectf(t, call.status_code == 1 && call.status.category == .Unknown && call.status.phase == 1 && !call.status.durable,
				"claim cut status exit=%d category=%v phase=%d durable=%v",
				call.status_code, call.status.category, call.status.phase, call.status.durable)
		})
	}
}
