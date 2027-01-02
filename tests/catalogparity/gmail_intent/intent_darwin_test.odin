package gmail_draft_consumer

import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"

import gmailwrite "../../../odin/connectors/gmailwrite"
import intent "../../../odin/connectors/gmailwrite/intent"

MAIL :: `{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":"Body"}`

@(test)
reviewed_mail_uses_closed_shape :: proc(t: ^testing.T) {
	body, problem := gmailwrite.prepare_reviewed(transmute([]u8)string(MAIL), context.allocator)
	if !testing.expect_value(t, problem.problem, .None) {return}
	defer delete(body)
	testing.expect(t, strings.has_prefix(string(body), `{"message":{"raw":"`))
	testing.expect(t, strings.has_suffix(string(body), `"}}`))
	for rejected in ([?]string{
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":"Body","cc":[]}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":"Body","attachments":[]}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":"Body","send":true}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":"Body","text":"Other"}`,
		`{"from":"author@example.test","to":["reader@example.test","other@example.test"],"subject":"Review","text":"Body"}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"","text":"Body"}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review","text":""}`,
		`{"from":"","to":["reader@example.test"],"subject":"Review","text":"Body"}`,
		`{"from":"author@example.test","to":["reader@example.test"],"subject":"Review\r\nBcc:attacker@example.test","text":"Body"}`,
	}) {
		bad, why := gmailwrite.prepare_reviewed(transmute([]u8)rejected, context.allocator)
		testing.expect(t, bad == nil && why.problem != .None)
		if bad != nil {delete(bad)}
	}
}

@(test)
reviewed_intent_keeps_authenticated_evidence :: proc(t: ^testing.T) {
	folder, made := os.make_directory_temp("", "gmail-draft-intent-", context.allocator)
	if !testing.expect(t, made == nil) {return}
	defer delete(folder)
	defer _ = os.remove_all(folder)
	path, encoded := strings.clone_to_cstring(folder, context.allocator)
	if !testing.expect(t, encoded == nil) {return}
	defer delete(path)
	app := posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) {return}
	defer testing.expect(t, posix.close(app) == .OK)
	if !testing.expect(t, posix.fchmod(app, transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	dir := intent.open_at(app, true)
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	key: intent.Key
	defer mem.zero_explicit(&key, size_of(key))
	if !testing.expect(t, intent.key_at(dir, true, &key)) {return}
	body, trouble := gmailwrite.prepare_reviewed(transmute([]u8)string(MAIL), context.allocator)
	if !testing.expect_value(t, trouble.problem, .None) {return}
	defer {
		mem.zero_explicit(raw_data(body), len(body))
		delete(body)
	}
	subject := intent.Subject{account = {0 = 'a'}, snapshot_id = {0 = 's'}, step = {0 = 'd'},
		snapshot_authority = {0 = 1}, login = {0 = 2}, sequence = 1, source = {0 = 3},
		instance = {0 = 4}, mail = ([32]u8)(intent.digest(transmute([]u8)string(MAIL))), store = {1, 2, 3, 4, 5, 6}}
	id := intent.ID{0 = 1}
	plan, signed := intent.sign(id, subject, intent.storage_at(dir), body, 1000, &key)
	if !testing.expect(t, signed && intent.save(dir, &plan, &key, body)) {return}
	expiry_id := intent.ID{0 = 2}
	expiring, signed_expiry := intent.sign(expiry_id, subject, intent.storage_at(dir), body, 1000, &key)
	if !testing.expect(t, signed_expiry && intent.save(dir, &expiring, &key, body)) {return}
	_, expired := intent.status(dir, &expiring, &key, 1300)
	testing.expect_value(t, expired, .Expired)
	testing.expect(t, !intent.load_body(dir, &expiring, body))
	saved: intent.Plan
	if !testing.expect(t, intent.load(dir, id, &key, &saved)) {return}
	testing.expect(t, saved == plan && intent.current(&saved, 1000) && !intent.current(&saved, 999))
	physical := intent.Physical{device = 2, inode = 3, run = 4, serial = 5, policy = {0 = 1}}
	testing.expect(t, !intent.consume(dir, &saved, &key, physical, body, 1300))
	testing.expect(t, intent.unused(dir, &saved))
	testing.expect(t, intent.consume(dir, &saved, &key, physical, body, 1299))
	testing.expect(t, !intent.unused(dir, &saved) && !intent.load_body(dir, &saved, body))
	other := physical
	other.run += 1
	testing.expect(t, !intent.consume(dir, &saved, &key, other, body, 1299))
	testing.expect(t, !intent.finish(dir, &saved, &key, other, .Created, "draft-1"))
	_, unknown := intent.status(dir, &saved, &key, 1300)
	testing.expect_value(t, unknown, .Outcome_Unknown)
	if !testing.expect(t, intent.finish(dir, &saved, &key, physical, .Created, "draft-1")) {return}
	receipt, created := intent.status(dir, &saved, &key, 1600)
	testing.expect_value(t, created, .Created)
	testing.expect_value(t, string(receipt.id[:int(receipt.length)]), "draft-1")
	testing.expect(t, !intent.finish(dir, &saved, &key, physical, .Rejected, ""))

	race_id := intent.ID{0 = 3}
	racing, signed_race := intent.sign(race_id, subject, intent.storage_at(dir), body, 1000, &key)
	if !testing.expect(t, signed_race && intent.save(dir, &racing, &key, body)) {return}
	gate: sync.Sema
	calls := [2]Consume_Call{
		{dir = dir, plan = &racing, key = &key, physical = physical, body = body, gate = &gate},
		{dir = dir, plan = &racing, key = &key, physical = other, body = body, gate = &gate},
	}
	// lifetime: this scope owns calls, gate, body, key and plan until both workers join.
	first := thread.create_and_start_with_poly_data(&calls[0], consume_worker)
	if !testing.expect(t, first != nil) {return}
	// lifetime: the second call and its borrowed inputs outlive thread.destroy below.
	second := thread.create_and_start_with_poly_data(&calls[1], consume_worker)
	if !testing.expect(t, second != nil) {
		sync.sema_post(&gate)
		thread.destroy(first)
		return
	}
	sync.sema_post(&gate)
	sync.sema_post(&gate)
	thread.destroy(first)
	thread.destroy(second)
	testing.expect(t, calls[0].won != calls[1].won)
	testing.expect(t, intent.dispatch_matches(dir, &racing, &key, physical) == calls[0].won)
	testing.expect(t, intent.dispatch_matches(dir, &racing, &key, other) == calls[1].won)

}

@(private)
Consume_Call :: struct {
	dir: posix.FD,
	plan: ^intent.Plan,
	key: ^intent.Key,
	physical: intent.Physical,
	body: []u8,
	gate: ^sync.Sema,
	won: bool,
}

@(private)
consume_worker :: proc(call: ^Consume_Call) {
	if sync.sema_wait_with_timeout(call.gate, 10 * time.Second) {
		call.won = intent.consume(call.dir, call.plan, call.key, call.physical, call.body, 1299)
	}
}

@(private)
Refuse_Allocation :: struct {
	backing: mem.Allocator,
	at, seen: int,
}

@(private)
refuse_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
                         loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	failure := (^Refuse_Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		failure.seen += 1
		if failure.seen == failure.at {return nil, .Out_Of_Memory}
	}
	return failure.backing.procedure(failure.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
reviewed_mail_allocation_failure_never_publishes_partial_body :: proc(t: ^testing.T) {
	backing := context.allocator
	for at in 1..=128 {
		failure := Refuse_Allocation{backing = backing, at = at}
		allocator := mem.Allocator{refuse_allocation, &failure}
		body, trouble := prepare_with_allocator(allocator)
		if body != nil {
			testing.expect(t, trouble.problem == .None)
			testing.expect(t, strings.has_prefix(string(body), `{"message":{"raw":"`))
			mem.zero_explicit(raw_data(body), len(body))
			delete(body, allocator)
		} else {
			testing.expect(t, trouble.problem != .None)
		}
		if failure.seen < at {return}
	}
	testing.expect(t, false, "allocation sweep did not reach the end of preparation")
}

@(private)
prepare_with_allocator :: proc(a: mem.Allocator) -> ([]u8, gmailwrite.Trouble) {
	context.allocator = a
	return gmailwrite.prepare_reviewed(transmute([]u8)string(MAIL), a)
}
