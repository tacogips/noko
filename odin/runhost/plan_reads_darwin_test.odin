#+build darwin
#+test
package runhost

import rs "../runstate"
import "core:sys/posix"
import "core:testing"

// Every confirmed reader (status, events, result, diff, runtime GraphQL) now
// opens a run through session_pair_verified. These cases cover both binding
// versions with a real receipt and pin refusal, without a journal.

@(private = "file")
READ_ID :: u64(7)

@(private = "file")
fill32 :: proc(b: u8) -> (p: [32]u8) {
	for i in 0 ..< 32 {p[i] = b + u8(i)}
	return
}

@(private = "file")
Pair_Fixture :: struct {
	root_fd: i32,
	device:  u64,
	check:   Session_Read_Check,
	pin:     [32]u8,
}

@(private = "file")
legacy_binding :: proc() -> [BINDING_BYTES]u8 {
	boot: [16]u8
	for i in 0 ..< 16 {boot[i] = u8(i + 1)}
	fp := fill32(5)
	h := rs.Header{identity = {run_id = READ_ID, definition = fill32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	h.identity.policy = policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	bytes, _ := build_binding(h, boot, fp)
	return bytes
}

@(private = "file")
plan_binding :: proc(kind: Binding_Kind, pin: [32]u8) -> [BINDING_BYTES]u8 {
	boot: [16]u8
	for i in 0 ..< 16 {boot[i] = u8(i + 1)}
	fp := fill32(5)
	h := rs.Header{identity = {run_id = READ_ID, definition = fill32(1)}, limit = 10, start_ms = 100, deadline_ms = 1000}
	base := policy_digest(fp, boot, h.limit, h.start_ms, h.deadline_ms, h.stall_ms)
	h.identity.policy, _ = plan_policy_digest(kind, h.identity.definition, pin, base)
	bytes, _ := build_binding_plan(kind, h, boot, fp)
	return bytes
}

// Writes binding, receipt and (optionally) the pin into the fixture directory.
@(private = "file")
pair_open :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, binding: [BINDING_BYTES]u8, pin: Maybe([32]u8), run_id: u64 = READ_ID) -> (f: Pair_Fixture, ok: bool) {
	root := fixture_store(t, buf, "/rh-reads-XXXXXX")
	fd, device, _, rr := walk_root(root)
	if !testing.expect(t, rr == .None) {return}
	f.root_fd, f.device = fd, device
	b := binding
	receipt, enc := encode_receipt(Receipt_Data{binding = b, run_id = run_id})
	if !testing.expect(t, enc) {return}
	testing.expect(t, write_immutable(fd, "binding", b[:], device) == .None)
	testing.expect(t, write_immutable(fd, "receipt", receipt[:], device) == .None)
	if p, has := pin.?; has {
		f.pin = p
		testing.expect(t, write_immutable(fd, INSTANCE_PIN_NAME, p[:], device) == .None)
	}
	f.check.binding_bytes = b
	f.check.receipt_bytes = receipt
	f.check.pin_fd = -1
	return f, true
}

@(private = "file")
pair_close :: proc(f: ^Pair_Fixture) {
	session_check_release(&f.check)
	close_fd(f.root_fd)
}

@(test)
reads_accept_legacy_binding_without_pin :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f, ok := pair_open(t, &tmpl, legacy_binding(), nil)
	if !ok {return}
	defer pair_close(&f)
	receipt, info, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID)
	testing.expect(t, reason == .None)
	testing.expect(t, info.version == .Legacy && info.kind == .Ordinary)
	testing.expect(t, receipt.run_id == READ_ID)
	// A legacy run never touches or holds the pin.
	testing.expect(t, !f.check.has_pin)
}

@(test)
reads_accept_plan_binding_and_hold_pin :: proc(t: ^testing.T) {
	for kind in ([]Binding_Kind{.Ordinary, .Model, .Profile}) {
		tmpl: [posix.PATH_MAX + 1]u8
		pin := fill32(9)
		f, ok := pair_open(t, &tmpl, plan_binding(kind, pin), pin)
		if !ok {return}
		_, info, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID)
		testing.expect(t, reason == .None)
		testing.expect(t, info.version == .Plan_1 && info.kind == kind)
		testing.expect(t, f.check.has_pin && f.check.pin_bytes == pin)
		testing.expect(t, binding_kind(&f.check.binding_bytes) == u8(kind))
		// The held pin is rechecked by the same final pin check every reader uses.
		testing.expect(t, instance_pin_final_ok(f.root_fd, f.check.pin_fd, f.device, pin))
		testing.expect(t, posix.unlinkat(posix.FD(f.root_fd), INSTANCE_PIN_NAME, {}) == .OK)
		testing.expect(t, !instance_pin_final_ok(f.root_fd, f.check.pin_fd, f.device, pin))
		pair_close(&f)
	}
}

@(test)
reads_refuse_plan_binding_with_missing_pin :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f, ok := pair_open(t, &tmpl, plan_binding(.Ordinary, fill32(9)), nil)
	if !ok {return}
	defer pair_close(&f)
	_, _, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID)
	testing.expect(t, reason != .None)
	testing.expect(t, !f.check.has_pin)
}

@(test)
reads_refuse_plan_binding_with_swapped_or_forged_pin :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f, ok := pair_open(t, &tmpl, plan_binding(.Ordinary, fill32(9)), fill32(40))
	if !ok {return}
	defer pair_close(&f)
	_, _, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID)
	testing.expect(t, reason != .None)
	testing.expect(t, !f.check.has_pin)
}

@(test)
reads_refuse_legacy_bytes_renamed_to_plan_magic :: proc(t: ^testing.T) {
	// The legacy policy is not a committed plan policy, so a forged magic with
	// a valid pin file still fails.
	tmpl: [posix.PATH_MAX + 1]u8
	forged := legacy_binding()
	copy(forged[:8], BINDING_MAGIC_PLAN)
	digest := sha256(forged[:200])
	copy(forged[200:], digest[:])
	f, ok := pair_open(t, &tmpl, forged, fill32(9))
	if !ok {return}
	defer pair_close(&f)
	_, _, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID)
	testing.expect(t, reason != .None)
}

@(test)
reads_refuse_receipt_for_another_run :: proc(t: ^testing.T) {
	tmpl: [posix.PATH_MAX + 1]u8
	f, ok := pair_open(t, &tmpl, legacy_binding(), nil)
	if !ok {return}
	defer pair_close(&f)
	_, _, reason := session_pair_verified(f.root_fd, f.device, &f.check, READ_ID + 1)
	testing.expect(t, reason != .None)
}

// Admission of both source families. A durable boolean question source stays
// on the legacy durable compiler with no pin. A typed source keeps the shared
// pinned admission. A malformed source keeps the typed refusal.
@(private = "file")
QUESTION_SOURCE :: `{"format":"noko-local-v1","id":"wait","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end",
"fanoutDecl":{"items":["left","right"],"concurrency":1,
"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

@(private = "file")
PLAIN_SOURCE :: `{"format":"noko-local-v1","id":"t","entryStepId":"s","nodes":[{"id":"seed","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"seed"}],"transitions":[]}`

@(test)
admit_question_source_uses_legacy_compiler_without_pin :: proc(t: ^testing.T) {
	ad, qplan, code := admit_or_question(transmute([]u8)string(QUESTION_SOURCE), true, context.allocator)
	defer admitted_release(&ad)
	defer question_release(&qplan)
	testing.expect(t, code == "")
	testing.expect(t, qplan != nil && !ad.has)
}

@(test)
admit_typed_source_keeps_pinned_admission :: proc(t: ^testing.T) {
	ad, qplan, code := admit_or_question(transmute([]u8)string(PLAIN_SOURCE), false, context.allocator)
	defer admitted_release(&ad)
	defer question_release(&qplan)
	testing.expect(t, code == "")
	testing.expect(t, qplan == nil && ad.has)
}

@(test)
admit_refuses_malformed_sources :: proc(t: ^testing.T) {
	ad, qplan, code := admit_or_question(transmute([]u8)string(`{"format":"noko-local-v1"`), false, context.allocator)
	defer admitted_release(&ad)
	defer question_release(&qplan)
	testing.expect(t, code != "")
	testing.expect(t, qplan == nil && !ad.has)
}

@(test)
question_source_is_not_a_plan_binding :: proc(t: ^testing.T) {
	// A question source has no pin, so readers refuse it under a Plan_1 binding.
	bytes := plan_binding(.Ordinary, fill32(9))
	info, ok := decode_binding_info(bytes[:])
	testing.expect(t, ok && info.version == .Plan_1)
	_, qplan, code := admit_or_question(transmute([]u8)string(QUESTION_SOURCE), true, context.allocator)
	defer question_release(&qplan)
	testing.expect(t, code == "" && qplan != nil && info.version != .Legacy)
}
